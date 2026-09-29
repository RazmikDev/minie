import Foundation

/// The session deadline (spec §11.2): monotonic, includes queueing, and pauses only while the whole session is
/// waiting for the user's permission. A watchdog task cancels the session when it expires. Without a deadline
/// (the default) no watchdog runs; elapsed time is still tracked for the result.
extension Dispatcher {
    /// Time left before the deadline; nil when the session has none.
    func remainingTime(sessionID: SessionID) -> Duration? {
        guard let session = sessions[sessionID] else { return .zero }
        guard let deadline = session.policy.budget.deadline else { return nil }
        return max(.zero, deadline - elapsed(session))
    }

    func elapsed(_ session: SessionState) -> Duration {
        session.deadline.elapsed(now: clock.now())
    }

    /// Re-evaluates whether the deadline clock should run, after any change to task states, approvals or work.
    func updateDeadlineClock(_ session: SessionState) {
        guard !session.finished else { return }
        let now = clock.now()
        if session.deadline.shouldPause(hasSchedulableWork: session.hasSchedulableWork) {
            guard session.deadline.isRunning else { return }
            session.deadline.pause(now: now)
            session.watchdog?.cancel()
            session.watchdog = nil
        } else if !session.deadline.isRunning {
            session.deadline.resume(now: now)
            armWatchdog(session)
        }
    }

    private func armWatchdog(_ session: SessionState) {
        guard let deadline = session.policy.budget.deadline else { return }
        let remaining = max(.zero, deadline - session.deadline.elapsed(now: clock.now()))
        let id = session.id
        let clock = self.clock
        session.watchdog = Task {
            do {
                try await clock.sleep(for: remaining)
                self.deadlineReached(id)
            } catch {}
        }
    }

    func deadlineReached(_ sessionID: SessionID) {
        guard let session = sessions[sessionID], !session.finished, session.deadline.isRunning else { return }
        guard let deadline = session.policy.budget.deadline else { return }
        guard elapsed(session) >= deadline else {
            // Early wake-up (e.g. clock skew between watchdog and accounting): fold elapsed time in and re-arm.
            session.deadline.pause(now: clock.now())
            updateDeadlineClock(session)
            return
        }
        if session.cancelReason == nil { session.cancelReason = .deadline }
        session.rootHandle?.cancel()
    }

    /// Marks model or tool work in flight; the deadline never pauses while something is actually running.
    func beginWork(sessionID: SessionID) {
        guard let session = sessions[sessionID] else { return }
        session.deadline.beginWork()
        updateDeadlineClock(session)
    }

    func endWork(sessionID: SessionID) {
        guard let session = sessions[sessionID] else { return }
        session.deadline.endWork()
        updateDeadlineClock(session)
    }
}
