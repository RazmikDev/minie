import Foundation
import MinieCore
import MinieTools

/// A deterministic command that is exactly one tool call: the task input is the tool's arguments, the task value
/// its output. Used for `minie files list|search|info`.
struct ToolHandler<Tool: MinieTool>: TaskHandler {
    let kind: TaskKind
    let retrySafety: RetrySafety
    let tool: Tool
    /// How the output finishes the task; a search that hit a limit is partial, for example.
    let completion: @Sendable (Tool.Output) -> CompletionStatus

    init(_ kind: TaskKind, _ tool: Tool, retrySafety: RetrySafety = .readOnly, completion: @escaping @Sendable (Tool.Output) -> CompletionStatus = { _ in .completed }) {
        self.kind = kind
        self.tool = tool
        self.retrySafety = retrySafety
        self.completion = completion
    }

    func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(Tool.Arguments.self)
        let outcome = try await context.invoke(tool, arguments)
        return TaskResult(
            status: completion(outcome.value),
            value: .structured(try JSONValue.encode(outcome.value)),
            warnings: outcome.warnings,
            sources: outcome.sources,
            effects: outcome.effects
        )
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
