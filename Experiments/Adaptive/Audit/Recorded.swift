import Foundation
import MinieCore

/// Test-only client. Use the planner's regular decoder and menu checks. It has
/// no access to the request, fixture values or expected result when picking.
actor Recorded: ModelClient {
    var plans: [[String]]

    init(_ line: String) throws {
        plans = try JSONDecoder().decode([[String]].self, from: Data(line.utf8))
    }
    func availability() async -> CapabilityState { .available }
    func contextSize() async -> Int { 8192 }
    func tokenCount(_ text: String) async -> Int { text.count }
    nonisolated func streamText(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: TaskFailure(.unsupportedCapability, "Structured only.")) }
    }
    func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue {
        guard !plans.isEmpty else { throw TaskFailure(.unsupportedCapability, "No decisions left.") }
        return ["steps": .array(plans.removeFirst().map(JSONValue.string))]
    }
}
