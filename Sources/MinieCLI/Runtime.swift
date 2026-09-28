import Darwin
import Foundation
import MinieCore
import MinieModels
import MinieTools
import MinieWorkflows

/// The composed runtime of one `minie` process: the store, the dispatcher with every handler, the session policy
/// derived from the options, and the signal routing that cancels the active session.
final class CLIRuntime: Sendable {
    let constants: RuntimeConstants
    let options: GlobalOptions
    let store: SQLiteStore?
    /// Why the store could not be opened, for `minie doctor`.
    let storeError: String?
    let dispatcher: Dispatcher
    let policy: SessionPolicy
    private let signals: SignalController

    init(options: GlobalOptions, constants: RuntimeConstants) {
        self.options = options
        self.constants = constants
        var storeError: String?
        let store: SQLiteStore? = {
            do {
                let store = try SQLiteStore(path: try SQLiteStore.defaultURL().path)
                try store.recoverInterruptedSessions()
                return store
            } catch {
                storeError = "\(error)"
                return nil
            }
        }()
        self.store = store
        self.storeError = storeError

        let interactive = !options.nonInteractive && TerminalPrompter.isAvailable
        dispatcher = Dispatcher(environment: RuntimeEnvironment(
            handlers: Workflows.handlers(),
            model: AppleModelClient(),
            prompter: interactive ? TerminalPrompter() : nil,
            sessionStore: store,
            grantStore: store,
            constants: constants
        ))
        policy = SessionPolicy(
            profile: options.profile,
            network: options.offline ? .offline : .askBeforeAccess,
            offline: options.offline,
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
        let renderer = EventRenderer(format: options.format) {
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
