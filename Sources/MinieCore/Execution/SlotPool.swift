import Foundation
import Synchronization

/// A counting semaphore with interactive-first ordering and aging so background work is not starved (spec §11.1).
final class SlotPool: Sendable {
    /// After this many interactive grants overtake the oldest background waiter, it is served next.
    static let agingThreshold = 4

    private struct Waiter {
        let id: UInt64
        let priority: TaskPriority
        var overtaken: Int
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
    func acquire(priority: TaskPriority) async throws {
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
                    state.waiters.append(Waiter(id: id, priority: priority, overtaken: 0, continuation: continuation))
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
            let index = Self.nextIndex(state.waiters)
            for i in state.waiters.indices where i < index { state.waiters[i].overtaken += 1 }
            return state.waiters.remove(at: index)
        }
        next?.continuation.resume()
    }

    var waitingCount: Int { state.withLock { $0.waiters.count } }

    private static func nextIndex(_ waiters: [Waiter]) -> Int {
        if let starving = waiters.firstIndex(where: { $0.priority == .background && $0.overtaken >= agingThreshold }) {
            return starving
        }
        return waiters.firstIndex(where: { $0.priority == .interactive }) ?? 0
    }

    func withSlot<T: Sendable>(priority: TaskPriority, _ body: () async throws -> T) async throws -> T {
        try await acquire(priority: priority)
        defer { release() }
        return try await body()
    }
}
