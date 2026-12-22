import Foundation
import MinieCore
import MinieModels

/// The trusted fixture host sends a request and schema. Only calls through
/// TaskContext can obtain current values or ask to change one row.
struct Request: Decodable, Sendable {
    enum Mode: String, Decodable, Sendable { case step, adaptive, contract }
    struct Field: Decodable, Sendable {
        let name: String
        let source: String
        let description: String
        let values: [String]?
    }
    struct Action: Decodable, Sendable {
        let name: String
        let field: String
        let value: String
        let description: String
    }
    let mode: Mode
    let description: String
    let fields: [Field]
    let actions: [Action]
    let ids: [String]
    let request: String
}

enum Wire {
    private struct Payload<T: Encodable>: Encodable { let event: String; let data: T }
    static func send<T: Encodable>(_ event: String, _ data: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(Payload(event: event, data: data)) + Data([10]))
    }

    static func exchange<T: Encodable, U: Decodable>(_ event: String, _ data: T) throws -> U {
        try send(event, data)
        guard let line = readLine(), let decoded = try? JSONDecoder().decode(U.self, from: Data(line.utf8)) else {
            throw TaskFailure(.toolExecutionFailed, "Invalid response from test host.")
        }
        return decoded
    }
}

typealias Rows = [String: [String: String]]

struct Snapshot: MinieTool {
    let descriptor = ToolDescriptor(name: "fixture.read", purpose: "Read a table", capability: "fixture",
                                    maximumRisk: .readOnly, retrySafety: .readOnly)
    func effects(for arguments: String) throws -> ToolEffects { .none }
    func execute(_ arguments: String, context: ToolExecutionContext) async throws -> ToolOutcome<Rows> {
        ToolOutcome(try Wire.exchange("read", arguments))
    }
}

struct Change: Codable, Sendable {
    let action: String
    let id: String
}

struct Update: MinieTool {
    let descriptor = ToolDescriptor(name: "fixture.update", purpose: "Change one record", capability: "fixture",
                                    maximumRisk: .localMutation, retrySafety: .requiresReconciliation)
    func effects(for arguments: Change) throws -> ToolEffects { ToolEffects(effects: .localMutation) }
    func execute(_ arguments: Change, context: ToolExecutionContext) async throws -> ToolOutcome<Bool> {
        let acknowledged: Bool = try Wire.exchange("update", arguments)
        guard acknowledged else { throw TaskFailure(.toolExecutionFailed, "Change rejected.") }
        return ToolOutcome(true, effects: [.init(summary: describe(arguments), effects: .localMutation,
                                                 outcome: .applied, toolName: descriptor.name)])
    }
}

struct Approver: PermissionPrompter {
    func decide(_ request: PermissionRequest) async -> PermissionDecision {
        guard request.toolName == "fixture.update", request.effects.effects == .localMutation,
              let data = try? JSONDecoder().decode(Change.self, from: Data(request.normalizedArguments.utf8)),
              let authorized: Bool = try? Wire.exchange("approve", data), authorized else { return .deny }
        return .allow(.once)
    }
}

@main enum Runner {
    struct Result: Encodable {
        let status: CompletionStatus
        let failure: String?
        let generations: Int
        let calls: Int
        let changes: Int
    }

    static func main() async throws {
        let model: any ModelClient
        let name: String
        switch CommandLine.arguments.dropFirst().first {
        case "apple":
            let client = AppleModelClient()
            model = client
            name = client.variantName
        case "oss":
            let client = OllamaModelClient(name: "gpt-oss:20b")
            model = client
            name = client.name
        default: throw TaskFailure(.invalidInput, "Select apple or oss.")
        }
        guard await model.availability().isAvailable, await model.contextSize() > 0 else {
            throw TaskFailure(.modelUnavailable, "Check availability of \(name).")
        }
        try Wire.send("model", name)
        while let line = readLine() {
            let input = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
            let handler = Planner(input: input)
            let dispatcher = Dispatcher(environment: RuntimeEnvironment(
                handlers: [handler], model: model, prompter: Approver(),
                constants: .capture(interface: .test, version: "adaptive", workingDirectory: FileManager.default.currentDirectoryPath)))
            let request = SessionRequest(text: input.request, rootKind: handler.kind, interface: .test)
            let result = await dispatcher.run(request, policy: SessionPolicy())
            try Wire.send("result", Result(status: result.status, failure: result.failures.first?.message,
                                          generations: result.usage.generations, calls: result.usage.toolCalls,
                                          changes: result.effects.filter { $0.outcome == .applied }.count))
        }
    }
}
