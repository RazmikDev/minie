import Foundation
import MinieCore
import MinieTools

extension WorkflowKind {
    /// Thinker: decides whether a message needs actions on this Mac and, if so, what the worker's task is.
    public static let think: TaskKind = "think"
}

/// The thinker (spec §12: intent classifier + planner), model-backed like the worker and the chat agent. It reads
/// the message, the root's compact conversation and memory, and one deterministic listing of the current folder,
/// and returns a typed `Decision`: respond now, a quick lookup (up to three read-only calls it chose itself), or
/// delegate to the worker with a self-contained goal. Deterministic rules settle the cheap cases (greetings,
/// session questions, acknowledgements) without a generation; everything that may concern this Mac costs one
/// guided decision (`think.decide`). It has no tools of its own.
public struct ThinkHandler: TaskHandler {
    public let kind = WorkflowKind.think
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(ThinkRequest.self)) ?? ThinkRequest()
        let decision = await Thinker.decide(context, request: input)
        return .completed(.structured(try JSONValue.encode(decision)))
    }
}

enum Thinker {
    // MARK: Decision

    static func decide(_ context: TaskContext, request: ThinkRequest) async -> Decision {
        let message = context.request.text
        let mayChange = asksForChange(message)
        if request.forceAct {
            await context.progress("Thinker: acting as asked (--agent)", kind: .agent)
            return .delegate(WorkRequest(goal: message, mayChange: mayChange), reason: "forced")
        }
        // Questions about Minie's own session are answered from the constants, without tools.
        if asksAboutSession(message) { return .respond("session question") }

        let signal = routingSignal(message)
        let namesIdentifiers = SearchTerms.extract(message).contains { $0.isFileName || $0.text.contains(where: \.isUppercase) }
        // Work happened in this conversation, or a recent message was about files: a follow-up may continue it
        // ("not the count, but the size"), so the model decides even without file wording.
        let workedBefore = !request.memory.isEmpty || request.history.suffix(6).contains { $0.role == .user && routingSignal($0.text) != .none }

        // Nothing points at this Mac: no file wording, no identifiers, nothing to follow up on.
        if signal == .none, !namesIdentifiers, !workedBefore { return .respond("no file wording") }
        if signal == .none, !namesIdentifiers, isAcknowledgement(message) { return .respond("acknowledgement") }
        // Bare identifiers ("What is SwiftUI?") in a fresh conversation: the worker checks deterministically
        // whether this folder defines them before anything else is spent.
        if signal == .none, !workedBefore {
            return .delegate(WorkRequest(goal: message, mayChange: mayChange, requireMatches: true), reason: "names an identifier; the worker checks whether this folder defines it")
        }

        // The model decides when the budget can pay for its decision plus a worker round and the reply.
        if await context.remainingBudget().generations >= 4, let decision = await consult(context, request: request, message: message, mayChange: mayChange) {
            return decision
        }
        // Tight budget (Instant) or no usable decision: the deterministic rules alone.
        switch signal {
        case .strong, .weak:
            await context.progress("Thinker: file wording, delegating", kind: .agent)
            return .delegate(WorkRequest(goal: message, mayChange: mayChange), reason: "file wording")
        case .none:
            return .respond("follow-up without file wording")
        }
    }

    /// One guided generation. Its `goal` replaces the former brief: the model writes the worker's self-contained
    /// task from the conversation. Quick lookups are limited to read-only tools; a request for changes always
    /// goes to the worker, whose approvals and ordering handle them.
    static func consult(_ context: TaskContext, request: ThinkRequest, message: String, mayChange: Bool) async -> Decision? {
        // What "here" contains (one deterministic read inside the workspace), so "which class handles retries?"
        // inside a Swift package is recognized as a question about this code.
        let listing = try? await context.invoke(ListDirectoryTool(), .init(path: context.workingDirectory, limit: 30))
        let entries = listing?.value.entries.map { $0.kind == "directory" ? $0.name + "/" : $0.name } ?? []
        let prompt = Prompts.decide(message, history: request.history, memory: request.memory, workingDirectory: context.workingDirectory, entries: entries, constants: context.constants)
        guard let value = try? await context.generateStructured(prompt, schema: Prompts.decideSchema) else { return nil }

        let thought = value["thought"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !thought.isEmpty { await context.progress(thought, kind: .thought) }
        var goal = value["goal"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if goal.isEmpty { goal = message }
        // The user's own words travel along, so a lossy rewrite cannot drop the actual question.
        let workContext = goal == message ? [] : ["The user wrote: \(message.singleLine)"]

        switch value["action"]?.stringValue {
        case "respond":
            await context.progress("Thinker: answering from the conversation", kind: .agent)
            return .respond("model: answer directly")
        case "quick":
            let calls = (value["calls"]?.arrayValue ?? []).compactMap { call -> ToolCall? in
                guard let tool = call["tool"]?.stringValue, Prompts.quickTools.contains(where: { $0.rawValue == tool }) else { return nil }
                let path = call["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return ToolCall(tool: tool, path: path.isEmpty ? "." : path, query: call["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            }
            if !calls.isEmpty, !mayChange {
                await context.progress("Thinker: quick lookup", kind: .agent)
                return .quick(WorkRequest(goal: goal, context: workContext, mode: .quick, calls: Array(calls.prefix(Agent.maxParallelCalls))), reason: "model: quick lookup")
            }
            fallthrough
        default:
            await context.progress("Thinker: delegating to the worker", kind: .agent)
            return .delegate(WorkRequest(goal: goal, context: workContext, mayChange: mayChange), reason: "model: needs the worker")
        }
    }

    static let acknowledgements: Set<String> = [
        "thanks", "thank", "you", "ok", "okay", "great", "cool", "nice", "good", "perfect", "awesome", "fine", "sure",
        "yes", "yep", "bye", "got", "it", "that", "helps", "helped", "all", "a", "lot", "very", "much", "so",
    ]

    /// "thanks, great", "ok got it": nothing to act on, even right after work.
    static func isAcknowledgement(_ message: String) -> Bool {
        let words = message.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return !words.isEmpty && words.count <= 5 && words.allSatisfy { acknowledgements.contains($0) }
    }

    // MARK: Routing rules

    /// Words that almost always mean the request is about files, folders or the repository here.
    static let strongFileTerms: Set<String> = [
        "file", "files", "folder", "folders", "directory", "directories", "dir", "path", "paths", "readme",
        "downloads", "desktop", "documents", "repo", "repository", "codebase", "subfolder", "subfolders",
        "filename", "filenames",
        // Repository questions.
        "git", "commit", "commits", "branch", "branches", "diff", "staged", "unstaged", "uncommitted",
        // File changes.
        "rename", "mkdir",
    ]

    /// Words that may be about this folder or this Mac, or may be general knowledge ("what is a class?",
    /// "create a haiku"). Alone they are only a hint: the thinker asks the model before paying for the loop.
    static let weakFileTerms: Set<String> = [
        "project", "source", "sources", "contents", "extension",
        // Code-structure questions about the current project.
        "class", "classes", "struct", "structs", "function", "functions", "method", "methods", "defined", "defines",
        "implemented", "implementation", "declared", "declares", "module", "modules",
        // Command-line and build questions ("how do I run the tests?").
        "command", "commands", "terminal", "shell", "cli", "installed", "test", "tests", "build", "compile", "package", "dependencies",
        // File changes.
        "create", "move", "copy",
    ]

    enum RoutingSignal { case none, weak, strong }

    /// Deterministic routing first (spec §7.3, §12): only file- or repository-related requests pay for the agent
    /// loop. Only the current message counts; follow-ups that depend on earlier turns are rewritten by the brief,
    /// and looking back made "thanks" after a file question cost a whole worker round.
    static func routingSignal(_ request: String) -> RoutingSignal {
        if request.contains("~/") || request.range(of: #"(^|\s)\.{0,2}/[\w.-]+"#, options: .regularExpression) != nil { return .strong }
        if request.range(of: #"\b[\w-]+\.(swift|md|txt|json|ya?ml|toml|py|js|ts|tsx|jsx|pdf|csv|log|plist|sh|zsh|c|h|m|mm|cpp|hpp|rs|go|java|kt|rb|php|html|css|xml|sql|ini|conf|env)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return .strong
        }
        let words = request.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        if words.contains(where: { strongFileTerms.contains($0) }) { return .strong }
        return words.contains(where: { weakFileTerms.contains($0) }) ? .weak : .none
    }

    static func isFileRequest(_ request: String) -> Bool {
        routingSignal(request) != .none
    }

    static let anaphora: Set<String> = [
        "it", "its", "that", "this", "these", "those", "them", "they", "there", "same", "again", "also", "too",
        "one", "ones", "other", "others", "previous", "above", "earlier", "before", "instead", "more", "else",
        "he", "she", "his", "her", "their",
    ]

    /// Whether a message leans on the conversation ("what is its threshold?", "and the second one?"). The strict
    /// form ignores mere shortness, so "thanks" does not count as a follow-up.
    static func refersBack(_ message: String, strictly: Bool = false) -> Bool {
        let words = message.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        if words.contains(where: { anaphora.contains($0) }) { return true }
        // Sentence fragments and continuations ("and Handlers.swift?", "the tests?").
        if ["and ", "or ", "but ", "what about ", "how about "].contains(where: { message.lowercased().hasPrefix($0) }) { return true }
        return !strictly && words.count <= 3
    }

    static let sessionPatterns = [
        #"\bwhen did (you|minie|this (session|chat)) (start|begin|launch)"#,
        #"\bhow long (have|has) (you|minie|this (session|chat)) been (running|open|up|going)"#,
        #"\b(which|what) (folder|directory) (are you|is minie) (in|working in|running in|using)"#,
        #"\bwhere (are you|is minie) (working|running)"#,
        #"\b(your|minie's) (working (folder|directory)|start(ing)? time|uptime)"#,
        #"\bwhat version (are you|of minie)"#,
    ]

    /// Questions about this Minie session itself (start time, running time, working folder, version).
    static func asksAboutSession(_ message: String) -> Bool {
        let text = message.lowercased()
        return sessionPatterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    static let changeVerbs: Set<String> = [
        "create", "make", "write", "save", "move", "rename", "copy", "replace", "change", "edit", "update",
        "add", "run", "execute", "build", "install", "mkdir", "put", "archive", "organize", "organise",
    ]

    static let questionWords: Set<String> = [
        "what", "how", "why", "which", "where", "who", "when", "is", "are", "does", "do", "did", "should", "has", "have",
    ]

    /// Whether the user asked for changes; the worker is told not to change anything otherwise. A question that
    /// merely mentions a change verb ("what does the build do?", "how do I run tests?") is not such a request,
    /// unless it is a polite imperative ("can you create …", "could you rename …").
    static func asksForChange(_ message: String) -> Bool {
        let words = message.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard words.contains(where: { changeVerbs.contains($0) }) else { return false }
        guard let first = words.first else { return false }
        let politeImperative = ["can", "could", "would", "will"].contains(first) && words.dropFirst().first == "you"
        if politeImperative { return true }
        return !questionWords.contains(first) && !(["can", "could", "would", "will"].contains(first))
    }
}

// MARK: - Delegation shared by the roots

/// How a root (chat agent or headless respond) uses the thinker and the worker. Both are child tasks with their
/// own contexts; the root only sees the typed `Decision` and `WorkReport`.
enum Delegation {
    static func think(_ context: TaskContext, history: [ChatTurn], memory: [String], forceAct: Bool) async throws -> Decision {
        let request = ThinkRequest(history: history, memory: memory, forceAct: forceAct)
        let results = try await context.runChildren([
            TaskSpec(key: "think", kind: WorkflowKind.think, title: "Thinking", input: try JSONValue.encode(request)),
        ])
        guard case .structured(let value)? = results["think"]?.value, let decision = try? value.decode(Decision.self) else {
            // Without a decision the safe default is to answer; nothing is looked up or changed.
            return .respond("the thinker did not return a decision")
        }
        return decision
    }

    struct Work {
        var report: WorkReport
        var warnings: [TaskWarning]
        var sources: [SourceReference]
    }

    static func work(_ context: TaskContext, _ work: WorkRequest) async throws -> Work {
        // When routed only by an identifier, the worker first checks deterministically whether this folder defines
        // it; announcing a "worker" for what may be a general question confused users.
        if !work.requireMatches {
            await context.progress(work.mode == .quick ? "Worker: looking up \(work.calls.map(\.tool).joined(separator: ", "))" : "Worker: \(work.goal.singleLine)", kind: .agent)
        }
        let results = try await context.runChildren([
            TaskSpec(key: "work", kind: WorkflowKind.worker, title: (work.mode == .quick ? "Quick lookup: " : "Worker: ") + work.goal.singleLine, input: try JSONValue.encode(work)),
        ])
        let worker = results["work"]
        let report: WorkReport
        if case .structured(let value)? = worker?.value, let decoded = try? value.decode(WorkReport.self) {
            report = decoded
        } else {
            report = WorkReport(status: .failed, problems: worker?.failures.map(\.message) ?? ["The worker did not return a report."])
        }
        return Work(report: report, warnings: worker?.warnings ?? [], sources: worker?.sources ?? [])
    }
}
