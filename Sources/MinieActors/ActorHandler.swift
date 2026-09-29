import Foundation
import MinieCore

/// Runs one actor as the dispatcher's task: decodes the request the task carries, lets the actor answer it, and
/// returns the response as the task's result. One handler for every actor, so each actor declares only what differs.
struct ActorHandler<Role: TaskActor>: TaskHandler {
    var kind: TaskKind { Role.kind }
    var retrySafety: RetrySafety { Role.retrySafety }

    func run(_ context: TaskContext) async throws -> TaskResult {
        // A task without input carries an empty request: every field takes its default, or decoding names the
        // field that is missing.
        let input = context.task.input == .null ? JSONValue.object([:]) : context.task.input
        let request = try input.decode(Role.Request.self)
        return try await Role(context, request: request).run().taskResult()
    }
}

/// What an actor produced: the response to its request, how its task ends, and what it warned about and read.
struct ActorOutcome<Value: Encodable & Sendable>: Sendable {
    var value: Value
    var status: CompletionStatus = .completed
    var warnings: [TaskWarning] = []
    var sources: [SourceReference] = []

    /// The outcome as the dispatcher records it.
    func taskResult() throws -> TaskResult {
        TaskResult(status: status, value: .structured(try JSONValue.encode(value)), warnings: warnings, sources: sources)
    }
}
