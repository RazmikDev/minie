import Foundation
import MinieCore

/// The headless root for `minie "request"`: no chat agent. The thinker decides whether the request needs actions;
/// if so the worker runs and its report is shown as is (conclusion, changes, findings), otherwise one direct
/// generation answers. The `--agent` flag forces the worker.
public struct RespondHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        /// Delegate to the worker even when the thinker would answer directly.
        @Default public var forceAgent: Bool

        public init(forceAgent: Bool = false) {
            self.forceAgent = forceAgent
        }
    }

    public let kind = WorkflowKind.respond
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(Input.self)) ?? Input()
        let turn = try await RootTurn(context, contextTokens: await context.contextSize(), history: [])
        if let (_, done) = try await turn.work(history: [], memory: [], forceAct: input.forceAgent) {
            // Without a conversation there is nothing to rewrite the report into: it is the answer.
            let text = done.report.forDisplay(limit: TokenEstimate.bytes(forTokens: turn.contextTokens))
            return TaskResult(
                status: done.report.status.completion,
                value: Reply(text, report: done.report).value,
                warnings: done.warnings,
                sources: (turn.environment.sources + done.sources).deduplicated()
            )
        }
        let text = try await turn.respond(history: [])
        return .completed(Reply(text).value, sources: turn.environment.sources)
    }
}
