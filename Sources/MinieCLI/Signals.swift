import Darwin
import Foundation
import MinieCore
import Synchronization

/// Routes SIGINT/SIGTERM: cancel the active session if there is one, otherwise exit with the signal's code.
///
/// Deliberately nonisolated and `Sendable`: dispatch signal handlers run on a global queue, never the main actor.
final class SignalController: Sendable {
    private struct State {
        var activeSession: SessionID?
        var lastSignal: Int32?
    }

    private let state = Mutex(State())
    private let cancel: @Sendable (SessionID) -> Void
    private let sources: Mutex<[DispatchSourceSignal]> = Mutex([])

    init(cancel: @escaping @Sendable (SessionID) -> Void) {
        self.cancel = cancel
    }

    func install() {
        let handlers = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in handle(number) }
            source.resume()
            return source
        }
        sources.withLock { $0 = handlers }
    }

    private func handle(_ number: Int32) {
        let session = state.withLock { state -> SessionID? in
            state.lastSignal = number
            return state.activeSession
        }
        if let session {
            cancel(session)
        } else {
            standardError.write("\n")
            exit(number == SIGTERM ? ExitCode.sigterm : ExitCode.sigint)
        }
    }

    func begin(_ session: SessionID) {
        state.withLock {
            $0.activeSession = session
            $0.lastSignal = nil
        }
    }

    func end() {
        state.withLock { $0.activeSession = nil }
    }

    var lastSignal: Int32? { state.withLock { $0.lastSignal } }
}
