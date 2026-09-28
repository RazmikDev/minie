import Foundation
import MinieCore
import MinieTools

public enum WorkflowKind {
    public static let respond: TaskKind = "respond"
    public static let summarize: TaskKind = "summarize"
    public static let summarizeChunk: TaskKind = "summarize.chunk"
    public static let listFiles: TaskKind = "files.list"
    public static let replaceText: TaskKind = "text.replace"
    public static let searchFiles: TaskKind = "files.search"
    public static let fileInfo: TaskKind = "files.info"
}

/// Every handler the runtime ships with.
public enum Workflows {
    public static func handlers() -> [any TaskHandler] {
        [
            RespondHandler(), SummarizeHandler(), SummarizeChunkHandler(), ListFilesHandler(), ReplaceTextHandler(),
            SearchFilesHandler(), FileInfoHandler(), WorkerHandler(), ExtractHandler(),
            GitStatusHandler(), ReviewHandler(), ReviewDiffHandler(), ExecHandler(),
        ]
    }
}

// MARK: - Respond (single model call)

/// The chat agent: the human-facing loop with its own compact context (recent turns + memory of earlier work).
/// It answers directly, or hands a self-contained `WorkRequest` to the worker (a child task with a separate
/// context) and answers from the compact `WorkReport`. Raw tool output never enters this context.
public struct RespondHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        public var history: [ChatTurn]
        /// Compact results of earlier work (`WorkReport` records), oldest first. Never raw tool output.
        public var memory: [String]
        /// Delegate to the worker even when routing would answer directly.
        public var forceAgent: Bool

        public init(history: [ChatTurn] = [], memory: [String] = [], forceAgent: Bool = false) {
            self.history = history
            self.memory = memory
            self.forceAgent = forceAgent
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            history = try container.decodeIfPresent([ChatTurn].self, forKey: .history) ?? []
            memory = try container.decodeIfPresent([String].self, forKey: .memory) ?? []
            forceAgent = try container.decodeIfPresent(Bool.self, forKey: .forceAgent) ?? false
        }
    }

    public let kind = WorkflowKind.respond
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(Input.self)) ?? Input()
        let contextTokens = await context.model?.contextSize() ?? 4096
        // Reserve 25 % for output; spend at most half of the rest on history.
        let promptBudget = contextTokens * 3 / 4
        let requestTokens = TokenEstimate.tokens(context.request.text) + TokenEstimate.tokens(Prompts.assistantInstructions)
        guard requestTokens < promptBudget else {
            throw TaskFailure(.contextTooLarge, "The request is too long for the local model (about \(requestTokens) tokens, limit \(promptBudget)).")
        }
        var history: [ChatTurn] = []
        var spent = requestTokens
        var dropped = 0
        for turn in input.history.reversed() {
            let cost = TokenEstimate.tokens(turn.text) + 4
            if spent + cost > promptBudget / 2 + requestTokens { dropped += 1; continue }
            history.insert(turn, at: 0)
            spent += cost
        }
        var environment = await EnvironmentContext.gather(context, includeComputer: EnvironmentContext.asksAboutComputer(context.request.text, history: history))
        environment.lines.insert("Session: " + context.constants.summary(), at: 0)
        // File-related wording routes to the file tools; bare identifiers ("SQLiteStore") only if they occur here.
        // Questions about Minie's own session are answered from the constants, without the worker.
        let aboutSession = !input.forceAgent && Self.asksAboutSession(context.request.text)
        let fileRequest = !aboutSession && (input.forceAgent || Agent.isFileRequest(context.request.text, history: history))
        let namesIdentifiers = SearchTerms.extract(context.request.text).contains { $0.isFileName || $0.text.contains(where: \.isUppercase) }
        let trimmed = dropped > 0 ? [TaskWarning("contextTrimmed", "\(dropped) older turn(s) were left out of the model context.")] : []
        let memory = Self.boundedMemory(input.memory, bytes: TokenEstimate.bytes(forTokens: contextTokens / 5))
        if !aboutSession, fileRequest || namesIdentifiers,
           let result = try await delegate(context, history: history, memory: memory, environment: environment, requireMatches: !fileRequest)
        {
            return TaskResult(status: result.status, value: result.value, warnings: trimmed + result.warnings, failures: result.failures, sources: result.sources)
        }
        let request = Prompts.respond(context.request.text, history: history, environment: environment.lines)
        let text = try await context.generateText(request, streamToUser: true)
        return .completed(.structured(["reply": .string(text)]), sources: environment.sources, warnings: trimmed)
    }

    /// Hands the request to the worker and answers from its report. Nil when the worker reports the request
    /// does not concern this folder (the chat agent then answers directly).
    func delegate(_ context: TaskContext, history: [ChatTurn], memory: [String], environment: (lines: [String], sources: [SourceReference]), requireMatches: Bool) async throws -> TaskResult? {
        let message = context.request.text
        // A first message is already self-contained; follow-ups are rewritten so the worker needs no chat context.
        var goal = message
        if !history.isEmpty, let brief = try? await context.generateText(Prompts.withConstants(Prompts.brief(message, history: history, memory: memory), context.constants)) {
            let cleaned = brief.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { goal = cleaned }
        }
        let work = WorkRequest(goal: goal, mayChange: Self.asksForChange(message), requireMatches: requireMatches)
        await context.progress("Worker: \(goal.singleLine)")
        let results = try await context.runChildren([
            TaskSpec(key: "work", kind: WorkflowKind.worker, title: "Worker: \(goal.singleLine)", input: try JSONValue.encode(work)),
        ])
        let worker = results["work"]
        let report: WorkReport
        if case .structured(let value)? = worker?.value, let decoded = try? value.decode(WorkReport.self) {
            report = decoded
        } else {
            report = WorkReport(status: .failed, problems: worker?.failures.map(\.message) ?? ["The worker did not return a report."])
        }
        if report.status == .notApplicable { return nil }

        let contextTokens = await context.model?.contextSize() ?? 4096
        let rendered = report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens * 7 / 20))
        let reply = try await context.generateText(
            Prompts.chatReply(message, history: history, memory: memory, work: work, report: rendered, environment: environment.lines),
            streamToUser: true
        )
        // What the chat agent keeps for later turns: the task and its compact report, never raw output.
        let remembered = "Asked worker: \(goal.singleLine)\n" + report.rendered(limit: 600)
        let status: CompletionStatus = report.status == .done ? .completed : .partial
        return TaskResult(
            status: status,
            value: .structured(["reply": .string(reply), "memory": .string(remembered), "report": try JSONValue.encode(report)]),
            warnings: worker?.warnings ?? [],
            sources: Agent.dedupe(environment.sources + (worker?.sources ?? []))
        )
    }

    /// Most recent memory entries that fit `bytes`, oldest first.
    static func boundedMemory(_ memory: [String], bytes: Int) -> [String] {
        var kept: [String] = []
        var used = 0
        for entry in memory.reversed() {
            if used + entry.utf8.count > bytes { break }
            kept.insert(entry, at: 0)
            used += entry.utf8.count
        }
        return kept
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

    /// Whether the user asked for changes; the worker is told not to change anything otherwise.
    static func asksForChange(_ message: String) -> Bool {
        message.lowercased().split(whereSeparator: { !$0.isLetter }).contains { changeVerbs.contains(String($0)) }
    }
}

/// Trusted, deterministic facts about "now", this Mac and its language/region, gathered through the dispatcher
/// so each lookup is counted and observable. A failed lookup is simply left out; it never fails the answer.
enum EnvironmentContext {
    static let computerTerms: Set<String> = [
        "mac", "macs", "macbook", "imac", "computer", "machine", "laptop", "desktop", "chip", "cpu", "processor",
        "cores", "core", "memory", "ram", "disk", "storage", "ssd", "battery", "charging", "plugged", "macos",
        "uptime", "hardware", "specs", "specifications", "thermal",
    ]

    static func asksAboutComputer(_ request: String, history: [ChatTurn]) -> Bool {
        let recent = ([request] + history.suffix(2).filter { $0.role == .user }.map(\.text)).joined(separator: " ")
        let words = recent.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.contains { computerTerms.contains(String($0)) }
    }

    static func gather(_ context: TaskContext, includeComputer: Bool) async -> (lines: [String], sources: [SourceReference]) {
        var lines: [String] = []
        var sources: [SourceReference] = []
        if let clock = try? await context.invoke(ClockTool(), .init()) {
            lines.append("Current date and time: " + clock.value.summary)
            sources += clock.sources
        }
        if let locale = try? await context.invoke(LocaleInfoTool(), .init()) {
            lines.append("Language and region settings: " + locale.value.summary)
            sources += locale.sources
        }
        if let dates = try? await context.invoke(DateResolverTool(), .init(text: context.request.text)), !dates.value.dates.isEmpty {
            lines.append("Dates mentioned in the request, already resolved (use these exactly): " + dates.value.summary + ".")
            sources += dates.sources
        }
        if includeComputer, let computer = try? await context.invoke(ComputerInfoTool(), .init()) {
            lines.append("Computer: " + computer.value.summary)
            sources += computer.sources
        }
        return (lines, sources)
    }
}

// MARK: - Summarize

/// Bounded read → one call if it fits, otherwise chunk extraction as child tasks → synthesis (spec §13).
public struct SummarizeHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        public var path: String
        public var focus: String?
        public init(path: String, focus: String? = nil) {
            self.path = path
            self.focus = focus
        }
    }

    public let kind = WorkflowKind.summarize
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = try context.task.input.decode(Input.self)
        await context.progress("Reading \(input.path)")
        let read = try await context.invoke(ReadFileTool(), .init(path: input.path))
        let file = read.value
        guard !file.text.isEmpty else {
            return TaskResult(status: .completed, value: .text("The file is empty."), sources: read.sources)
        }
        let contextTokens = await context.model?.contextSize() ?? 4096
        // Instructions + wrapper + output reserve (25 %) leave roughly half the window for document text.
        let chunkBytes = TokenEstimate.bytes(forTokens: contextTokens / 2)
        let name = (file.path as NSString).lastPathComponent
        var warnings = read.warnings

        if file.text.utf8.count <= chunkBytes {
            await context.progress("Summarizing \(name)")
            let summary = try await context.generateText(Prompts.withConstants(Prompts.summarize(file.text, source: name, focus: input.focus), context.constants), streamToUser: true)
            return TaskResult(status: file.truncated ? .partial : .completed, value: .text(summary), warnings: warnings, sources: read.sources)
        }

        let chunks = Chunker.split(file.text, maxBytes: chunkBytes, firstLine: file.lines?.lowerBound ?? 1)
        let budget = context.policy.budget
        // One child per chunk plus a final synthesis generation must fit the session's limits.
        let maxChunks = min(budget.maxChildrenPerTask, budget.maxGenerations - 1, budget.maxTasks - 1)
        guard maxChunks >= 1 else {
            throw TaskFailure(.budgetExceeded, "The \(context.policy.profile.rawValue) profile cannot summarize a document this large; try --profile standard.")
        }
        let used = Array(chunks.prefix(maxChunks))
        if used.count < chunks.count {
            let lastLine = used.last?.lines.upperBound ?? 0
            warnings.append(.truncated("Summarized lines 1-\(lastLine) only; the \(context.policy.profile.rawValue) budget allows \(maxChunks) part(s)."))
        }
        await context.progress("Summarizing \(name) in \(used.count) parts")
        let specs = used.enumerated().map { index, chunk in
            TaskSpec(
                key: "part\(index + 1)",
                kind: WorkflowKind.summarizeChunk,
                title: "Summarize \(name) lines \(chunk.lines.lowerBound)-\(chunk.lines.upperBound)",
                input: (try? JSONValue.encode(SummarizeChunkHandler.Input(
                    text: chunk.text, source: name, part: index + 1, of: used.count, focus: input.focus
                ))) ?? .null
            )
        }
        let results = try await context.runChildren(specs)
        var parts: [String] = []
        var sources: [SourceReference] = []
        for (index, chunk) in used.enumerated() {
            if let text = results["part\(index + 1)"]?.value?.text, results["part\(index + 1)"]?.status == .completed {
                parts.append(text)
                sources.append(.file(path: file.path, lines: chunk.lines, digest: file.digest))
            } else {
                warnings.append(.missingInput("Part \(index + 1) (lines \(chunk.lines.lowerBound)-\(chunk.lines.upperBound)) could not be summarized."))
            }
        }
        guard !parts.isEmpty else {
            throw TaskFailure(.dependencyFailed, "No part of \(name) could be summarized.")
        }
        await context.progress("Combining \(parts.count) partial summaries")
        let combined = try await context.generateText(Prompts.withConstants(Prompts.combineSummaries(parts, source: name), context.constants), streamToUser: true)
        let complete = parts.count == chunks.count && !file.truncated
        return TaskResult(status: complete ? .completed : .partial, value: .text(combined), warnings: warnings, sources: sources)
    }
}

public struct SummarizeChunkHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        public var text: String
        public var source: String
        public var part: Int
        public var of: Int
        public var focus: String?
    }

    public let kind = WorkflowKind.summarizeChunk
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = try context.task.input.decode(Input.self)
        let summary = try await context.generateText(Prompts.summarize(input.text, source: input.source, part: (input.part, input.of), focus: input.focus))
        return .completed(.text(summary))
    }
}

enum Chunker {
    struct Chunk {
        var text: String
        var lines: ClosedRange<Int>
    }

    /// Splits on line boundaries into chunks of at most `maxBytes` (a single overlong line is hard-split).
    static func split(_ text: String, maxBytes: Int, firstLine: Int) -> [Chunk] {
        var chunks: [Chunk] = []
        var current: [Substring] = []
        var bytes = 0
        var start = firstLine
        var lineNumber = firstLine
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let cost = line.utf8.count + 1
            if bytes + cost > maxBytes, !current.isEmpty {
                chunks.append(Chunk(text: current.joined(separator: "\n"), lines: start ... lineNumber - 1))
                current = []
                bytes = 0
                start = lineNumber
            }
            current.append(line.utf8.count > maxBytes ? line.prefix(maxBytes / 2) : line)
            bytes += min(cost, maxBytes)
            lineNumber += 1
        }
        if !current.isEmpty {
            chunks.append(Chunk(text: current.joined(separator: "\n"), lines: start ... max(start, lineNumber - 1)))
        }
        return chunks
    }
}

// MARK: - Deterministic operations

public struct ListFilesHandler: TaskHandler {
    public let kind = WorkflowKind.listFiles
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(ListDirectoryTool.Arguments.self)
        let outcome = try await context.invoke(ListDirectoryTool(), arguments)
        return TaskResult(status: .completed, value: .structured(try JSONValue.encode(outcome.value)), warnings: outcome.warnings, sources: outcome.sources)
    }
}

public struct SearchFilesHandler: TaskHandler {
    public let kind = WorkflowKind.searchFiles
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(SearchFilesTool.Arguments.self)
        let outcome = try await context.invoke(SearchFilesTool(), arguments)
        return TaskResult(
            status: outcome.value.incomplete ? .partial : .completed,
            value: .structured(try JSONValue.encode(outcome.value)),
            warnings: outcome.warnings,
            sources: outcome.sources
        )
    }
}

public struct FileInfoHandler: TaskHandler {
    public let kind = WorkflowKind.fileInfo
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(FileInfoTool.Arguments.self)
        let outcome = try await context.invoke(FileInfoTool(), arguments)
        return TaskResult(status: .completed, value: .structured(try JSONValue.encode(outcome.value)), sources: outcome.sources)
    }
}

/// `minie text replace`: read snapshot → prepare → authorize → recheck preimage and write atomically → verify.
public struct ReplaceTextHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        public var path: String
        public var find: String
        public var replacement: String
        public init(path: String, find: String, replacement: String) {
            self.path = path
            self.find = find
            self.replacement = replacement
        }
    }

    public let kind = WorkflowKind.replaceText
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = try context.task.input.decode(Input.self)
        let snapshot = try await context.invoke(ReadFileTool(), .init(path: input.path, maxBytes: .max))
        let occurrences = snapshot.value.text.components(separatedBy: input.find).count - 1
        guard occurrences > 0 else {
            throw TaskFailure(.invalidInput, "The text to find does not occur in \(snapshot.value.path).")
        }
        await context.progress("Prepared \(occurrences) replacement(s) in \(snapshot.value.path)")
        let outcome = try await context.invoke(ReplaceTextTool(), .init(
            path: input.path, find: input.find, replacement: input.replacement, expectedDigest: snapshot.value.digest
        ))
        return TaskResult(
            status: .completed,
            value: .structured(try JSONValue.encode(outcome.value)),
            sources: outcome.sources,
            effects: outcome.effects
        )
    }
}

// MARK: - Git

extension WorkflowKind {
    public static let gitStatus: TaskKind = "git.status"
    public static let review: TaskKind = "review"
    public static let reviewDiff: TaskKind = "review.diff"
    public static let exec: TaskKind = "exec"
}

public struct GitStatusHandler: TaskHandler {
    public let kind = WorkflowKind.gitStatus
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let directory = context.task.input["directory"]?.stringValue ?? context.workingDirectory
        let outcome = try await context.invoke(GitTool(), .init(.status, directory: directory))
        guard let status = outcome.value.status else { throw TaskFailure(.toolExecutionFailed, "Could not parse git status.") }
        return TaskResult(status: .completed, value: .text(Self.render(status, repository: outcome.value.repository)), sources: outcome.sources)
    }

    static func render(_ status: GitStatus, repository: String) -> String {
        var lines = ["\((repository as NSString).lastPathComponent) on \(status.branch ?? "detached HEAD")"
            + (status.upstream.map { " ↔ \($0) (+\(status.ahead)/-\(status.behind))" } ?? "")]
        let staged = status.entries.filter { $0.staged != "." }
        let unstaged = status.entries.filter { $0.unstaged != "." }
        if staged.isEmpty, unstaged.isEmpty, status.untracked.isEmpty, status.conflicted.isEmpty {
            lines.append("clean")
        }
        if !staged.isEmpty {
            lines.append("staged:")
            lines += staged.map { "  \($0.staged) \($0.path)" }
        }
        if !unstaged.isEmpty {
            lines.append("unstaged:")
            lines += unstaged.map { "  \($0.unstaged) \($0.path)" }
        }
        if !status.conflicted.isEmpty {
            lines.append("conflicted:")
            lines += status.conflicted.map { "  \($0)" }
        }
        if !status.untracked.isEmpty {
            lines.append("untracked (not read):")
            lines += status.untracked.prefix(50).map { "  \($0)" }
            if status.untracked.count > 50 { lines.append("  … \(status.untracked.count - 50) more") }
        }
        return lines.joined(separator: "\n")
    }
}

/// `minie review`: staged and unstaged tracked changes reviewed separately; untracked files are listed, not read.
public struct ReviewHandler: TaskHandler {
    public let kind = WorkflowKind.review
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let directory = context.workingDirectory
        await context.progress("Inspecting repository")
        let status = try await context.invoke(GitTool(), .init(.status, directory: directory))
        let staged = try await context.invoke(GitTool(), .init(.diffStaged, directory: directory))
        let unstaged = try await context.invoke(GitTool(), .init(.diffUnstaged, directory: directory))

        var specs: [TaskSpec] = []
        for (key, title, diff) in [("staged", "Review staged changes", staged.value), ("unstaged", "Review unstaged changes", unstaged.value)]
        where !diff.text.isEmpty {
            specs.append(TaskSpec(key: key, kind: WorkflowKind.reviewDiff, title: title, input: ["label": .string(key), "diff": .string(diff.text)]))
        }
        let untracked = status.value.status?.untracked ?? []
        guard !specs.isEmpty else {
            let note = untracked.isEmpty ? "" : "\n\(untracked.count) untracked file(s) were not reviewed: \(untracked.prefix(10).joined(separator: ", "))"
            return TaskResult(status: .completed, value: .text("No tracked changes to review.\(note)"), sources: status.sources)
        }
        await context.progress("Reviewing \(specs.map(\.key).joined(separator: " and ")) changes")
        let results = try await context.runChildren(specs)

        var sections: [String] = []
        var warnings = staged.warnings + unstaged.warnings
        var complete = !staged.value.truncated && !unstaged.value.truncated
        for spec in specs {
            if let result = results[spec.key], result.status == .completed, let text = result.value?.text {
                sections.append("## \(spec.key.capitalized) changes\n\(text)")
                warnings += result.warnings
            } else {
                complete = false
                warnings.append(.missingInput("The \(spec.key) diff could not be reviewed."))
            }
        }
        if !untracked.isEmpty {
            sections.append("## Untracked files (not read)\n" + untracked.prefix(20).map { "- \($0)" }.joined(separator: "\n"))
        }
        guard !sections.isEmpty else { throw TaskFailure(.dependencyFailed, "No diff could be reviewed.") }
        return TaskResult(
            status: complete ? .completed : .partial,
            value: .text(sections.joined(separator: "\n\n")),
            warnings: warnings,
            sources: status.sources + staged.sources + unstaged.sources
        )
    }
}

public struct ReviewDiffHandler: TaskHandler {
    public let kind = WorkflowKind.reviewDiff
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let label = context.task.input["label"]?.stringValue ?? "changes"
        var diff = context.task.input["diff"]?.stringValue ?? ""
        let contextTokens = await context.model?.contextSize() ?? 4096
        let maxBytes = TokenEstimate.bytes(forTokens: contextTokens / 2)
        var warnings: [TaskWarning] = []
        if diff.utf8.count > maxBytes {
            diff = String(decoding: Array(diff.utf8.prefix(maxBytes)), as: UTF8.self)
            warnings.append(.truncated("The \(label) diff was too large; only its first \(maxBytes / 1024) KB were reviewed."))
        }
        let text = try await context.generateText(Prompts.withConstants(Prompts.review(diff, label: label), context.constants))
        return TaskResult(status: warnings.isEmpty ? .completed : .partial, value: .text(text), warnings: warnings)
    }
}

// MARK: - Exec

public struct ExecHandler: TaskHandler {
    public let kind = WorkflowKind.exec
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(ExecTool.Arguments.self)
        let outcome = try await context.invoke(ExecTool(), arguments)
        let output = outcome.value
        let value = ResultValue.structured([
            "exitStatus": output.exitStatus.map { .number(Double($0)) } ?? .null,
            "signal": output.terminatingSignal.map { .number(Double($0)) } ?? .null,
            "stdoutBytes": .number(Double(output.stdoutBytes)),
            "stderrBytes": .number(Double(output.stderrBytes)),
        ])
        guard output.succeeded else {
            let code = output.exitStatus.map { "exit status \($0)" } ?? "signal \(output.terminatingSignal ?? 0)"
            return TaskResult(
                status: .failed,
                value: value,
                warnings: outcome.warnings,
                failures: [TaskFailure(.toolExecutionFailed, "\(arguments.program) finished with \(code).", details: ["childExitStatus": output.exitStatus.map(String.init) ?? ""])],
                sources: outcome.sources,
                effects: outcome.effects
            )
        }
        return TaskResult(status: .completed, value: value, warnings: outcome.warnings, sources: outcome.sources, effects: outcome.effects)
    }
}
