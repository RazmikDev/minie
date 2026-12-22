import Darwin
import Foundation
import MinieCore
import MinieModels
import MinieTools
import MinieActors

/// The composed runtime of one `minie` process: the dispatcher with every handler, the session policy
/// derived from the options, and the signal routing that cancels the active session.
final class CLIRuntime: Sendable {
    let constants: RuntimeConstants
    let options: GlobalOptions
    let model: any ModelClient
    let dispatcher: Dispatcher
    let policy: SessionPolicy
    private let signals: SignalController

    init(options: GlobalOptions, constants: RuntimeConstants) {
        self.options = options
        self.constants = constants
        let interactive = !options.nonInteractive && TerminalPrompter.isAvailable
        if let name = options.ollamaModel { model = OllamaModelClient(name: name) }
        else { model = AppleModelClient() }
        dispatcher = Dispatcher(environment: RuntimeEnvironment(
            handlers: Actors.handlers(),
            model: model,
            prompter: interactive ? TerminalPrompter() : nil,
            constants: constants
        ))
        policy = SessionPolicy(
            offline: !options.online,
            readOnly: options.readOnly,
            workspaceRoots: [constants.workingDirectory],
            interactive: interactive
        )
        let dispatcher = self.dispatcher
        signals = SignalController { session in
            Task { await dispatcher.cancel(session) }
        }
        signals.install()
    }

    var workingDirectory: String { constants.workingDirectory }

    /// Runs one session to its result, rendering events in the selected format as they happen.
    func run(_ text: String, kind: TaskKind, input: JSONValue = .null) async -> SessionResult {
        let sessionID = SessionID()
        signals.begin(sessionID)
        defer { signals.end() }
        let dispatcher = self.dispatcher
        let tree = options.tree && options.format == .text && standardError.isTerminal
            ? DecisionTree(model: options.ollamaModel ?? "Apple on device", online: options.online, readOnly: options.readOnly)
            : nil
        let renderer = EventRenderer(format: options.format, tree: tree) {
            Task { await dispatcher.cancel(sessionID) }
        }
        let request = SessionRequest(text: text, rootKind: kind, input: input, interface: constants.interface, workingDirectory: workingDirectory)
        let result = await dispatcher.run(request, policy: policy, sessionID: sessionID, sink: renderer)
        await renderer.finish(result)
        return result
    }

    /// Runs one session with a typed root input.
    func run<Input: Encodable>(_ text: String, kind: TaskKind, input: Input) async throws -> SessionResult {
        await run(text, kind: kind, input: try JSONValue.encode(input))
    }

    /// Ends the process with the exit code the result maps to (spec §6.1).
    func exit(with result: SessionResult) -> Never {
        Darwin.exit(ExitCode.of(result, signal: signals.lastSignal))
    }
}
