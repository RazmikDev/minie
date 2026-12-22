import Foundation
import MinieCore
import MinieModels

/// A follow-up measurement of intent alone. No target-specific route menu,
/// state, previous decision or expected outcome enters this process.
struct Classify: TaskHandler {
    let goals: [String]
    var kind: TaskKind { TaskKind("intent-study") }
    let retrySafety = RetrySafety.readOnly

    struct Intent: Decodable { let intent: String }
    func run(_ context: TaskContext) async throws -> TaskResult {
        let options = ["guide", "explain", "decline", "fact", "change"]
        let schema = StructuredSchema.object(name: "Intent", properties: [
            .init("intent", .string(choices: options))
        ])
        let request = ModelRequest(templateID: "workflow.intent", instructions: """
            Classify what help the user wants. Do not select any tools.
            guide: user asks for steps or how to do it personally.
            explain: user asks what an action means or what its consequences would be.
            decline: prohibition, unclear choice, or the final goal is unavailable. A related action is insufficient.
            fact: user wants an actual observation, lookup or current value.
            change: user wants you to perform an available action now, even when polite or subject to a condition.
            Examples: "Could you switch it on?" change. "How do I switch it on?" guide.
            "What would switching it on do?" explain. "Is it on?" fact. "Leave it alone." decline.
            """, prompt: """
            Available final goals, including via intermediate lookups:
            \(goals.joined(separator: "\n"))
            Request: \(context.request.text)
            """, maximumResponseTokens: 1024, temperature: 0)
        let label = try await context.generateStructured(request, schema: schema).decode(Intent.self).intent
        guard options.contains(label) else { throw TaskFailure(.invalidStructuredOutput, "Unknown intent.") }
        return .completed(.text(label))
    }
}

@main enum IntentRunner {
    struct Input: Decodable { let text: String; let goals: [String] }
    struct Output: Encodable { let intent: String?; let failure: String?; let ms: Double }

    static func main() async throws {
        let model: any ModelClient
        switch CommandLine.arguments.dropFirst().first {
        case "apple": model = AppleModelClient()
        case "oss": model = OllamaModelClient(name: "gpt-oss:20b")
        default: throw TaskFailure(.invalidInput, "Select a model.")
        }
        guard await model.availability().isAvailable, await model.contextSize() > 0 else {
            throw TaskFailure(.modelUnavailable, "Model unavailable.")
        }
        while let line = readLine() {
            let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
            let task = Classify(goals: input.goals)
            let dispatcher = Dispatcher(environment: RuntimeEnvironment(
                handlers: [task], model: model,
                constants: .capture(interface: .test, version: "intent-study",
                                    workingDirectory: FileManager.default.currentDirectoryPath)))
            let start = ContinuousClock.now
            let request = SessionRequest(text: input.text, rootKind: task.kind, interface: .test)
            let result = await dispatcher.run(request, policy: SessionPolicy())
            let elapsed = (ContinuousClock.now - start).components
            let output = Output(intent: result.output?.text, failure: result.failures.first?.message,
                                ms: Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(output) + Data([10]))
        }
    }
}
