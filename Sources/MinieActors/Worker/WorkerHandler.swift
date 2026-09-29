import Foundation
import MinieCore

/// The worker as a dispatcher task: `WorkRequest` → `WorkReport`, in its own context.
public struct WorkerHandler: TaskHandler {
    public let kind = WorkflowKind.worker
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let request = try context.task.input.decode(WorkRequest.self)
        let outcome = try await WorkerAgent(context, request: request).run()
        return TaskResult(
            status: outcome.report.status.completion,
            value: .structured(try JSONValue.encode(outcome.report)),
            warnings: outcome.warnings,
            sources: outcome.sources
        )
    }
}
