import Foundation
import MinieCore
import MinieTools

extension WorkflowKind {
    /// Thinker: decides whether a message needs actions on this Mac and, if so, what the worker's task is.
    public static let think: TaskKind = "think"
}

/// The thinker (spec §12: intent classifier + planner). It has no tools of its own: it reads the message, the
/// root's compact conversation and one deterministic listing of the current folder, and returns a typed
/// `Decision`. Deterministic rules go first (paths, file names, unambiguous words); the model is asked only when
/// the wording merely hints at files (`think.route`) or a follow-up must be rewritten so the worker needs no
/// chat context (`think.brief`). Most interactions do not lead to actions, so the common case costs nothing.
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
        // Questions about Minie's own session are answered from the constants, without the worker.
        if !request.forceAct, asksAboutSession(message) { return .respond("session question") }

        var signal = routingSignal(message)
        var reason: String
        if request.forceAct {
            reason = "forced"
        } else {
            switch signal {
            case .strong: reason = "file, folder or repository wording"
            case .weak: reason = "wording hints at files"
            case .none: reason = "no file wording"
            }
        }
        if signal == .none, refersBack(message, strictly: true),
           let previous = request.history.last(where: { $0.role == .user }), routingSignal(previous.text) != .none
        {
            // "What is its threshold?" after a file question is about that file, but "thanks, that helps" is not:
            // a follow-up inherits only a hint, and the model decides.
            signal = .weak
            reason = "follow-up to a file question"
        }
        var act = request.forceAct || signal == .strong
        if !act, signal == .weak {
            // One tiny guided decision instead of paying for a whole worker round, or answering a file question
            // from memory.
            act = await needsFiles(context)
            reason += act ? "; model: needs files" : "; model: no files needed"
        }
        // Bare identifiers ("SQLiteStore") route only if this folder defines them; the worker checks that first.
        let namesIdentifiers = SearchTerms.extract(message).contains { $0.isFileName || $0.text.contains(where: \.isUppercase) }
        guard act || namesIdentifiers else { return .respond(reason) }
        if !act { reason = "names an identifier; the worker checks whether this folder defines it" }

        let (goal, workContext) = await brief(context, message: message, history: request.history, memory: request.memory)
        let work = WorkRequest(goal: goal, context: workContext, mayChange: asksForChange(message), requireMatches: !act)
        return .act(work, reason: reason)
    }

    /// A self-contained message is its own goal; a follow-up that refers back ("its threshold", "that file") is
    /// rewritten so the worker needs no chat context. The brief costs a generation, so it runs only when the
    /// message refers back and the budget can still pay for a worker round and the reply.
    static func brief(_ context: TaskContext, message: String, history: [ChatTurn], memory: [String]) async -> (goal: String, context: [String]) {
        guard !history.isEmpty, refersBack(message), await context.remainingBudget().generations >= 4,
              let brief = try? await context.generateText(Prompts.withConstants(Prompts.brief(message, history: history, memory: memory), context.constants))
        else { return (message, []) }
        let cleaned = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != message else { return (message, []) }
        // The user's own words travel along, so a lossy rewrite cannot drop the actual question.
        return (cleaned, ["The user wrote: \(message.singleLine)"])
    }

    /// One guided yes/no about whether a weakly worded message needs files. Falls back to acting (the previous
    /// behavior) when the decision fails or the budget is too small to spend a generation on it.
    static func needsFiles(_ context: TaskContext) async -> Bool {
        guard await context.remainingBudget().generations >= 4 else { return true }
        // What "here" contains (one deterministic read inside the workspace, never a prompt), so "which class
        // handles retries?" inside a Swift package is recognized as a question about this code.
        let listing = try? await context.invoke(ListDirectoryTool(), .init(path: context.workingDirectory, limit: 30))
        let entries = listing?.value.entries.map { $0.kind == "directory" ? $0.name + "/" : $0.name } ?? []
        let request = Prompts.route(context.request.text, workingDirectory: context.workingDirectory, entries: entries)
        guard let value = try? await context.generateStructured(request, schema: Prompts.routeSchema) else { return true }
        return value["needs_files"]?.boolValue ?? true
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
        if !work.requireMatches { await context.progress("Working on: \(work.goal.singleLine)") }
        let results = try await context.runChildren([
            TaskSpec(key: "work", kind: WorkflowKind.worker, title: "Worker: \(work.goal.singleLine)", input: try JSONValue.encode(work)),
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
