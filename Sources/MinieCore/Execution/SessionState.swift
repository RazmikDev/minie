import Foundation

/// Everything the dispatcher tracks for one running session. Owned by the dispatcher actor; never shared.
final class SessionState {
    enum CancelReason: Sendable {
        case user, deadline
    }

    let id: SessionID
    let request: SessionRequest
    let policy: SessionPolicy
    let emitter: OrderedEmitter
    var ledger: BudgetLedger
    var tasks: [TaskID: MinieTask] = [:]
    var childrenByParent: [TaskID: [TaskID]] = [:]
    var rootID: TaskID?
    var grants: [PermissionGrant] = []
    var effects: [EffectRecord] = []
    var artifacts: [Artifact] = []
    var cancelReason: CancelReason?
    var rootHandle: Task<TaskResult, Never>?
    var finished = false
    var deadline = DeadlineAccount()
    var watchdog: Task<Void, Never>?

    init(id: SessionID, request: SessionRequest, policy: SessionPolicy, sink: any EventSink) {
        self.id = id
        self.request = request
        self.policy = policy
        self.emitter = OrderedEmitter(sessionID: id, sink: sink)
        self.ledger = BudgetLedger(limits: policy.budget)
    }

    var isCancelled: Bool { cancelReason != nil }

    /// Whether any task could make progress right now; the deadline runs whenever this is true.
    var hasSchedulableWork: Bool {
        tasks.values.contains { $0.state == .running || $0.state == .pending }
    }
}

/// Deadline accounting on the monotonic clock (spec §11.2): time counts while work runs and pauses only while
/// the whole session is waiting for the user's permission.
struct DeadlineAccount {
    /// Time counted so far, excluding the current running stretch.
    private(set) var accumulated: Duration = .zero
    /// Start of the current running stretch; nil while paused.
    private(set) var runningSince: Duration?
    /// Approval prompts in flight across the session.
    private(set) var permissionWaits = 0
    /// Approval prompts in flight per task; a task with parallel tool calls may have several at once.
    private var permissionWaitsByTask: [TaskID: Int] = [:]
    /// Tool invocations and generations in flight; the deadline never pauses while any is active.
    private(set) var activeWork = 0

    var isRunning: Bool { runningSince != nil }

    func elapsed(now: Duration) -> Duration {
        accumulated + (runningSince.map { now - $0 } ?? .zero)
    }

    /// Whether the clock should be paused given the session's other activity.
    func shouldPause(hasSchedulableWork: Bool) -> Bool {
        permissionWaits > 0 && !hasSchedulableWork && activeWork == 0
    }

    mutating func pause(now: Duration) {
        guard let since = runningSince else { return }
        accumulated += now - since
        runningSince = nil
    }

    mutating func resume(now: Duration) {
        runningSince = now
    }

    mutating func beginWork() { activeWork += 1 }
    mutating func endWork() { activeWork -= 1 }

    /// Returns true when this is the task's first open approval, so its state should show as waiting.
    mutating func beginPermissionWait(for task: TaskID) -> Bool {
        permissionWaits += 1
        permissionWaitsByTask[task, default: 0] += 1
        return permissionWaitsByTask[task] == 1
    }

    /// Returns true when the task has no approval left open, so it may resume running.
    mutating func endPermissionWait(for task: TaskID) -> Bool {
        permissionWaits -= 1
        permissionWaitsByTask[task, default: 1] -= 1
        return permissionWaitsByTask[task] == 0
    }
}
