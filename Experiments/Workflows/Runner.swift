import Foundation
import MinieCore
import MinieModels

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

@main enum Runner {
    struct Input: Decodable {
        let text: String
        let tools: [Provider]
        let states: [String: [String]]
        let mode: String
        let reset: Bool
        let injected: Proposal?
    }
    struct Output: Encodable {
        let status: CompletionStatus
        let answer: String?
        let failure: String?
        let calls: Int
        let changes: Int
    }

    static func main() async throws {
        let model: (any ModelClient)?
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
        case "scripted":
            model = nil
            name = "scripted"
        default: throw TaskFailure(.invalidInput, "Specify apple, oss or scripted.")
        }
        if let model {
            guard await model.availability().isAvailable, await model.contextSize() > 0 else {
                throw TaskFailure(.modelUnavailable, "Check availability of \(name).")
            }
        }
        try Wire.send("model", name)
        var samples = Samples()
        while let line = readLine() {
            let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
            guard ["rules", "blind", "self"].contains(where: {
                input.mode == $0 || input.mode == $0 + "+repair"
            }) else { throw TaskFailure(.invalidInput, "Unsupported policy.") }
            if input.reset { samples = Samples() }
            let catalog = try Catalog(input.tools)
            let routes = try Routes(catalog: catalog, request: input.text, states: input.states)
            let workflow = Workflow(catalog: catalog, routes: routes, samples: samples,
                                    mode: input.mode, injected: input.injected)
            let dispatcher = Dispatcher(environment: RuntimeEnvironment(
                handlers: [workflow], model: model, prompter: Approver(),
                constants: .capture(interface: .test, version: "workflow",
                                    workingDirectory: FileManager.default.currentDirectoryPath)))
            let request = SessionRequest(text: input.text, rootKind: workflow.kind, interface: .test)
            let result = await dispatcher.run(request, policy: SessionPolicy())
            try Wire.send("result", Output(status: result.status, answer: result.output?.text,
                                         failure: result.failures.first?.message, calls: result.usage.toolCalls,
                                         changes: result.effects.filter { $0.outcome == .applied }.count))
        }
    }
}
