import Foundation

/// Monotonic time source injected into the runtime so deadline behavior is testable.
public protocol MonotonicClock: Sendable {
    /// Monotonic time since an arbitrary fixed origin.
    func now() -> Duration
    /// Suspends until at least `duration` has elapsed. Throws `CancellationError` when cancelled.
    func sleep(for duration: Duration) async throws
}

public struct SystemClock: MonotonicClock {
    private let origin: ContinuousClock.Instant

    public init() {
        origin = ContinuousClock.now
    }

    public func now() -> Duration {
        ContinuousClock.now - origin
    }

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

extension Duration {
    public var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
