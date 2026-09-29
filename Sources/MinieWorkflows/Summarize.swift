import Foundation
import MinieCore
import MinieTools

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
        await context.progress("Reading \(input.path)", kind: .tool)
        let read = try await context.invoke(ReadFileTool(), .init(path: input.path))
        let file = read.value
        guard !file.text.isEmpty else {
            return TaskResult(status: .completed, value: .text("The file is empty."), sources: read.sources)
        }
        // Instructions + wrapper + output reserve (25 %) leave roughly half the window for document text.
        let chunkBytes = TokenEstimate.bytes(forTokens: await context.contextSize() / 2)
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
        let maxChunks = min(budget.maxChildrenPerTask, (budget.maxGenerations ?? .max) - 1, budget.maxTasks - 1)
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
            if let result = results["part\(index + 1)"], result.status == .completed, let text = result.value?.text {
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
