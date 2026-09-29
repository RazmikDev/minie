import Foundation

/// Everything the dispatcher tracks for one running session. Owned by the dispatcher actor; never shared.
final class SessionState {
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
    var isCancelled = false
    var rootHandle: Task<TaskResult, Never>?
    var finished = false
    /// When the session started on the dispatcher's clock, for the elapsed time in the result.
    let startedAt: Duration

    init(id: SessionID, request: SessionRequest, policy: SessionPolicy, sink: any EventSink, startedAt: Duration) {
        self.id = id
        self.request = request
        self.policy = policy
        self.emitter = OrderedEmitter(sessionID: id, sink: sink)
        self.ledger = BudgetLedger(limits: policy.budget)
        self.startedAt = startedAt
    }
}
