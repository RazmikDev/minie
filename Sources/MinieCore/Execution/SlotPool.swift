import Foundation
import Synchronization

/// A counting semaphore that serves waiters in arrival order (spec §11.1).
final class SlotPool: Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var available: Int
        var waiters: [Waiter] = []
        var nextID: UInt64 = 0
        var cancelledBeforeEnqueue: Set<UInt64> = []
    }

    let name: String
    private let state: Mutex<State>

    init(name: String, capacity: Int) {
        precondition(capacity > 0)
        self.name = name
        state = Mutex(State(available: capacity))
    }

    /// Waits for a slot. Throws `CancellationError` if the calling task is cancelled while waiting.
    func acquire() async throws {
        try Task.checkCancellation()
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, wait }
                let action = state.withLock { state -> Action in
                    if state.cancelledBeforeEnqueue.remove(id) != nil { return .cancel }
                    if state.available > 0, state.waiters.isEmpty {
                        state.available -= 1
                        return .resume
                    }
                    state.waiters.append(Waiter(id: id, continuation: continuation))
                    return .wait
                }
                switch action {
                case .resume: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .wait: break
                }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else {
                    state.cancelledBeforeEnqueue.insert(id)
                    return nil
                }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
        // A cancellation that raced with a successful grant leaves a stale marker; drop it.
        state.withLock { _ = $0.cancelledBeforeEnqueue.remove(id) }
    }

    func release() {
        let next = state.withLock { state -> Waiter? in
            guard !state.waiters.isEmpty else {
                state.available += 1
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.continuation.resume()
    }

    var waitingCount: Int { state.withLock { $0.waiters.count } }

    func withSlot<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}
