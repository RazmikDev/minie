import Foundation
import MinieCore
import MinieModels
import MinieTools

/// Line-oriented messages to a trusted local test host. Only one request runs
/// at once. The host retains all test expectations and the provider state.
enum Wire {
    private struct Message<T: Encodable>: Encodable { let event: String; let data: T }
    static func send<T: Encodable>(_ event: String, _ data: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(Message(event: event, data: data)) + Data([10]))
    }

    static func ask(_ event: String, _ call: Call) throws -> String {
        try send(event, call)
        guard let line = readLine(), let value = try? JSONDecoder().decode(String.self, from: Data(line.utf8)) else {
            throw TaskFailure(.toolExecutionFailed, "Provider returned no value.")
        }
        return value
    }
}

struct Approver: PermissionPrompter {
    func decide(_ request: PermissionRequest) async -> PermissionDecision {
        guard request.effects.effects == .localMutation,
              let call = try? JSONDecoder().decode(Call.self, from: Data(request.normalizedArguments.utf8)),
              call.id == request.toolName,
              (try? Wire.ask("approve", call)) == "allow" else { return .deny }
        return .allow(.once)
    }
}

/// Native adapter for the existing file metadata tool. All other capabilities
/// in this study use the same host interface, including registrations after freeze.
enum NativeFiles {
    static func run(_ call: Call, in context: TaskContext) async throws -> String? {
        guard ["disk.size", "disk.kind", "disk.items"].contains(call.id) else { return nil }
        guard let path = call.args["path"] else { throw TaskFailure(.invalidInput, "Missing path.") }
        let absolute = CanonicalPath.resolved(path, relativeTo: context.workingDirectory)
        guard PathScope.contains(context.workingDirectory, absolute) else {
            throw TaskFailure(.invalidInput, "Path outside fixture.")
        }
        let info = try await context.invoke(FileInfoTool(), .init(path: absolute)).value
        if call.id == "disk.kind" { return info.kind.rawValue }
        if call.id == "disk.items", let count = info.itemCount { return String(count) }
        if call.id == "disk.size", let bytes = info.sizeBytes, !info.sizeIsLowerBound { return String(bytes) }
        throw TaskFailure(.invalidInput, "Property unavailable.")
    }
}

@main enum Runner {
    struct Input: Decodable {
        let question: String
        let strategy: Strategy
        let tools: [Provider]
    }

    struct Output: Encodable {
        let status: CompletionStatus
        let value: String?
        let failure: String?
        let generations: Int
        let calls: Int
        let changes: Int
    }

    static func main() async throws {
        let model = AppleModelClient()
        guard await model.availability().isAvailable, await model.contextSize() > 0 else {
            throw TaskFailure(.modelUnavailable, "Apple Intelligence unavailable.")
        }
        try Wire.send("model", model.variantName)
        let root = CanonicalPath.resolved(FileManager.default.currentDirectoryPath)
        while let line = readLine() {
            let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
            let experiment = Experiment(strategy: input.strategy, catalog: try Catalog(input.tools))
            let dispatcher = Dispatcher(environment: RuntimeEnvironment(
                handlers: [experiment], model: model, prompter: Approver(),
                constants: .capture(interface: .test, version: "experiment", workingDirectory: root)))
            let request = SessionRequest(text: input.question, rootKind: experiment.kind,
                                         interface: .test, workingDirectory: root)
            let result = await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [root]))
            try Wire.send("result", Output(status: result.status, value: result.output?.text,
                                         failure: result.failures.first?.message, generations: result.usage.generations,
                                         calls: result.usage.toolCalls, changes: result.effects.filter { $0.outcome == .applied }.count))
        }
    }
}
