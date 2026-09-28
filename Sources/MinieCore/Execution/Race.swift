import Foundation
import Synchronization

/// Resumes a continuation at most once.
final class ResumeOnce<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, any Error>?>

    init(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation = Mutex(continuation)
    }

    @discardableResult
    func resume(with result: Result<Value, any Error>) -> Bool {
        guard let continuation = continuation.withLock({ value in
            defer { value = nil }
            return value
        }) else { return false }
        continuation.resume(with: result)
        return true
    }
}

public struct OperationTimedOut: Error, Sendable {}

private struct RaceHandles<Value: Sendable>: ~Copyable {
    var once: ResumeOnce<Value>?
    var work: Task<Void, Never>?
    var timer: Task<Void, Never>?
    var cancelled = false
}

/// Runs `operation` in an unstructured task and returns its result, throws `OperationTimedOut` after `timeout`,
/// or throws `CancellationError` as soon as the caller is cancelled.
///
/// Unlike a task group, this does not wait for an operation that ignores cancellation: the caller regains control
/// at the deadline and the operation is cancelled. Callers must treat effects of an abandoned operation as unknown.
func raceWithTimeout<Value: Sendable>(
    clock: any MonotonicClock,
    timeout: Duration?,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let handles = Mutex(RaceHandles<Value>())
    defer {
        handles.withLock {
            $0.work?.cancel()
            $0.timer?.cancel()
        }
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
            let once = ResumeOnce(continuation)
            let alreadyCancelled = handles.withLock { handles -> Bool in
                handles.once = once
                guard !handles.cancelled else { return true }
                handles.work = Task {
                    do { once.resume(with: .success(try await operation())) } catch { once.resume(with: .failure(error)) }
                }
                if let timeout {
                    handles.timer = Task {
                        do {
                            try await clock.sleep(for: timeout)
                            once.resume(with: .failure(OperationTimedOut()))
                        } catch {}
                    }
                }
                return false
            }
            if alreadyCancelled { once.resume(with: .failure(CancellationError())) }
        }
    } onCancel: {
        let once = handles.withLock { handles -> ResumeOnce<Value>? in
            handles.cancelled = true
            handles.work?.cancel()
            handles.timer?.cancel()
            return handles.once
        }
        once?.resume(with: .failure(CancellationError()))
    }
}
