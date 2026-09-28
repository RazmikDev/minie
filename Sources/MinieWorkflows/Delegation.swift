import Foundation
import MinieCore

/// How a root (chat agent or headless respond) uses the thinker and the worker. Both are child tasks with their
/// own contexts; the root only sees the typed `Decision` and `WorkReport`.
enum Delegation {
    static func think(_ context: TaskContext, _ request: ThinkRequest) async throws -> Decision {
        let result = try await context.runChild(TaskSpec(key: "think", kind: WorkflowKind.think, title: "Thinking", input: try JSONValue.encode(request)))
        // Without a decision the safe default is to answer; nothing is looked up or changed.
        return result.value?.decoded(Decision.self) ?? .respond("the thinker did not return a decision")
    }

    static func work(_ context: TaskContext, _ work: WorkRequest) async throws -> WorkOutcome {
        // When routed only by an identifier, the worker first checks deterministically whether this folder defines
        // it; announcing a "worker" for what may be a general question confused users.
        if !work.requireMatches {
            await context.progress(work.mode == .quick ? "Worker: looking up \(work.calls.map(\.tool.rawValue).joined(separator: ", "))" : "Worker: \(work.goal.singleLine)", kind: .agent)
        }
        let title = (work.mode == .quick ? "Quick lookup: " : "Worker: ") + work.goal.singleLine
        let worker = try await context.runChild(TaskSpec(key: "work", kind: WorkflowKind.worker, title: title, input: try JSONValue.encode(work)))
        let report = worker.value?.decoded(WorkReport.self) ?? WorkReport(status: .failed, problems: worker.failures.map(\.message))
        return WorkOutcome(report: report, warnings: worker.warnings, sources: worker.sources)
    }
}
