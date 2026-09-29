import Foundation
import MinieCore

/// The remaining subtasks when the worker's memory runs short (`worker.plan`).
struct PlanOutput: Codable, Hashable, Sendable {
    @Default var subtasks: [String]

    var namedSubtasks: [String] { WorkerStep.distinct(subtasks, limit: WorkerStep.maxSubtasks) }

    static let schema = StructuredSchema.object(name: "Plan", properties: [
        .init("subtasks", .array(of: .string(), maxItems: WorkerStep.maxSubtasks), description: "Self-contained subtasks still to do; empty if none."),
    ])
}
