import Foundation
import Synchronization

/// Executes one kind of task. Handlers run outside dispatcher isolation and reach capabilities only via `TaskContext`.
public protocol TaskHandler: Sendable {
    var kind: TaskKind { get }
    /// Whether a transient failure of this task may be retried.
    var retrySafety: RetrySafety { get }
    func run(_ context: TaskContext) async throws -> TaskResult
}

/// Everything a dispatcher needs from its host process.
public struct RuntimeEnvironment: Sendable {
    public var handlers: [TaskKind: any TaskHandler]
    public var model: (any ModelClient)?
    public var clock: any MonotonicClock
    public var prompter: (any PermissionPrompter)?
    public var sessionStore: (any SessionStore)?
    public var grantStore: (any GrantStore)?
    public var limits: ConcurrencyLimits
    /// Identifies this process for ownership records.
    public var ownerID: String
    /// Facts fixed at process start (start time, working folder, …), available to every task.
    public var constants: RuntimeConstants

    public init(
        handlers: [any TaskHandler],
        model: (any ModelClient)? = nil,
        clock: any MonotonicClock = SystemClock(),
        prompter: (any PermissionPrompter)? = nil,
        sessionStore: (any SessionStore)? = nil,
        grantStore: (any GrantStore)? = nil,
        limits: ConcurrencyLimits = .default,
        ownerID: String = "pid-\(ProcessInfo.processInfo.processIdentifier)",
        constants: RuntimeConstants = .capture(interface: .test, version: "dev")
    ) {
        self.handlers = Dictionary(handlers.map { ($0.kind, $0) }, uniquingKeysWith: { _, last in last })
        self.model = model
        self.clock = clock
        self.prompter = prompter
        self.sessionStore = sessionStore
        self.grantStore = grantStore
        self.limits = limits
        self.ownerID = ownerID
        self.constants = constants
    }
}

/// Owns all asynchronous work of its sessions: ordering, ownership, permissions, budgets, retries,
/// timeouts, cancellation and finalization (spec §11).
///
/// Long work (model generation, tool execution) never runs while holding this actor's isolation.
public actor Dispatcher {
    enum CancelReason: Sendable {
        case user, deadline
    }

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
        var artifacts: [Artifact] = []
        var cancelReason: CancelReason?
        var rootHandle: Task<TaskResult, Never>?
        var finished = false
        // Deadline accounting on the monotonic clock; paused while only waiting for permission.
        var accumulated: Duration = .zero
        var runningSince: Duration?
        var permissionWaits = 0
        /// Approval waits per task; a task with parallel tool calls may have several at once.
        var permissionWaitsByTask: [TaskID: Int] = [:]
        /// Tool invocations and generations in flight; the deadline never pauses while any is active.
        var activeWork = 0
        var watchdog: Task<Void, Never>?

        init(id: SessionID, request: SessionRequest, policy: SessionPolicy, sink: any EventSink) {
            self.id = id
            self.request = request
            self.policy = policy
            self.emitter = OrderedEmitter(sessionID: id, sink: sink)
            self.ledger = BudgetLedger(limits: policy.budget)
        }
    }

    let environment: RuntimeEnvironment
    let engine = PermissionEngine()
    nonisolated let modelSlots: SlotPool
    nonisolated let readSlots: SlotPool
    nonisolated let mutationSlots: SlotPool
    /// One approval prompt at a time: parallel tool calls must not interleave questions to the user.
    nonisolated let approvalSlots = SlotPool(name: "approvals", capacity: 1)
    var sessions: [SessionID: SessionState] = [:]
    /// Final task snapshots of recently finished sessions, for inspection and tests.
    var finishedSnapshots: [(SessionID, [MinieTask])] = []

    public init(environment: RuntimeEnvironment) {
        self.environment = environment
        modelSlots = SlotPool(name: "model", capacity: environment.limits.modelGenerations)
        readSlots = SlotPool(name: "readOnlyTools", capacity: environment.limits.readOnlyTools)
        mutationSlots = SlotPool(name: "mutatingTools", capacity: environment.limits.mutatingTools)
    }

    nonisolated var clock: any MonotonicClock { environment.clock }

    // MARK: - Public API

    /// Runs one session to its single terminal result. Cancelling the calling task cancels the session.
    public func run(
        _ request: SessionRequest,
        policy: SessionPolicy,
        sessionID: SessionID = SessionID(),
        sink: any EventSink = NullEventSink()
    ) async -> SessionResult {
        let session = SessionState(id: sessionID, request: request, policy: policy, sink: sink)
        sessions[sessionID] = session
        await session.emitter.emit(payload: .sessionStarted(request: request.text, interface: request.interface))
        do {
            try environment.sessionStore?.recordSessionStarted(sessionID, request: request, owner: environment.ownerID)
        } catch {
            await session.emitter.emit(payload: .warning(warning: TaskWarning("storage", "Session history could not be recorded.")))
        }

        let root = MinieTask(parentID: nil, depth: 0, kind: request.rootKind, title: request.text, input: request.input, priority: .interactive)
        session.rootID = root.id
        session.tasks[root.id] = root
        try? session.ledger.reserveTasks(1)
        await emitState(root, in: session)
        updateDeadlineClock(session)

        let handle = Task { await self.execute(root.id, sessionID: sessionID, dependencyResults: [:], dependencyWarnings: []) }
        session.rootHandle = handle
        if session.cancelReason != nil { handle.cancel() }

        let rootResult = await withTaskCancellationHandler {
            await handle.value
        } onCancel: {
            Task { await self.cancel(sessionID) }
        }

        session.finished = true
        session.watchdog?.cancel()
        session.ledger.setElapsed(elapsed(session))
        let result = SessionResult(
            sessionID: sessionID,
            conversationID: request.conversationID,
            root: rootResult,
            usage: session.ledger.usage,
            taskCount: session.tasks.count,
            extraEffects: session.effects
        )
        do {
            try environment.sessionStore?.recordSessionFinished(result)
        } catch {
            await session.emitter.emit(payload: .warning(warning: TaskWarning("storage", "Session result could not be persisted.")))
        }
        await session.emitter.emit(payload: .sessionFinished(result: result))
        sessions[sessionID] = nil
        finishedSnapshots.append((sessionID, Array(session.tasks.values)))
        if finishedSnapshots.count > 16 { finishedSnapshots.removeFirst() }
        return result
    }

    /// Requests cancellation: stops admission, invalidates pending approvals and propagates to owned work.
    public func cancel(_ sessionID: SessionID) {
        guard let session = sessions[sessionID], !session.finished else { return }
        if session.cancelReason == nil { session.cancelReason = .user }
        session.rootHandle?.cancel()
    }

    /// Current (or final, for recently finished sessions) task snapshot.
    public func tasks(of sessionID: SessionID) -> [MinieTask] {
        if let session = sessions[sessionID] { return Array(session.tasks.values) }
        return finishedSnapshots.last(where: { $0.0 == sessionID })?.1 ?? []
    }

    // MARK: - Task execution

    func execute(_ taskID: TaskID, sessionID: SessionID, dependencyResults: [String: TaskResult], dependencyWarnings: [TaskWarning]) async -> TaskResult {
        guard let session = sessions[sessionID], let task = session.tasks[taskID] else {
            return .failed(TaskFailure(.invalidInput, "Unknown task."))
        }
        guard let handler = environment.handlers[task.kind] else {
            let result = TaskResult.failed(TaskFailure(.unsupportedCapability, "No handler for task kind '\(task.kind)'."))
            await finish(taskID, result, in: session)
            return result
        }
        var result: TaskResult
        while true {
            if session.cancelReason != nil || Task.isCancelled {
                result = .cancelled()
                break
            }
            session.tasks[taskID]?.attempt += 1
            await transition(taskID, to: .running, in: session)
            let context = TaskContext(
                task: session.tasks[taskID]!,
                request: session.request,
                policy: session.policy,
                dependencyResults: dependencyResults,
                sessionID: sessionID,
                dispatcher: self
            )
            do {
                result = try await handler.run(context)
                break
            } catch let failure as TaskFailure {
                if failure.recovery == .transient, handler.retrySafety != .requiresReconciliation,
                   let current = session.tasks[taskID], session.ledger.canRetry(current),
                   !Task.isCancelled, session.cancelReason == nil
                {
                    session.ledger.recordRetry()
                    await transition(taskID, to: .pending, in: session)
                    try? await clock.sleep(for: .milliseconds(100 * current.attempt))
                    continue
                }
                result = .failed(failure)
                break
            } catch is CancellationError {
                result = .cancelled()
                break
            } catch {
                result = .failed(TaskFailure(.toolExecutionFailed, "Unexpected error: \(error)"))
                break
            }
        }
        result.warnings.insert(contentsOf: dependencyWarnings, at: 0)
        result = normalizeForCancellation(result, in: session)
        await finish(taskID, result, in: session)
        return result
    }

    /// User cancellation always yields `cancelled`; deadline expiry yields `partial` with useful output, else `failed`.
    func normalizeForCancellation(_ result: TaskResult, in session: SessionState) -> TaskResult {
        var result = result
        switch session.cancelReason {
        case .user?:
            result.status = .cancelled
        case .deadline?:
            if result.status == .cancelled || result.status == .failed {
                result.status = result.hasUsefulOutput ? .partial : .failed
                if !result.failures.contains(where: { $0.code == .timeout }) {
                    result.failures.append(TaskFailure(.timeout, "The session deadline was reached.", recovery: .permanent))
                }
            }
        case nil:
            break
        }
        return result
    }

    func finish(_ taskID: TaskID, _ result: TaskResult, in session: SessionState) async {
        // A parent cannot finish while it owns active work; finish any stragglers as cancelled.
        for child in session.childrenByParent[taskID] ?? [] {
            if let state = session.tasks[child]?.state, !state.isTerminal {
                await finish(child, .cancelled(), in: session)
            }
        }
        await transition(taskID, to: .finished(result), in: session)
    }

    func transition(_ taskID: TaskID, to next: TaskState, in session: SessionState) async {
        guard let current = session.tasks[taskID] else { return }
        guard current.state.canTransition(to: next) else {
            assertionFailure("Illegal task transition \(current.state.label) → \(next.label)")
            return
        }
        session.tasks[taskID]?.state = next
        updateDeadlineClock(session)
        await emitState(session.tasks[taskID]!, in: session)
    }

    func emitState(_ task: MinieTask, in session: SessionState) async {
        await session.emitter.emit(
            taskID: task.id,
            payload: .taskStateChanged(title: task.title, kind: task.kind, parentID: task.parentID, state: task.state.label, attempt: task.attempt)
        )
    }

    // MARK: - Children

    func runChildren(_ specs: [TaskSpec], parentID: TaskID, sessionID: SessionID) async throws -> [String: TaskResult] {
        guard let session = sessions[sessionID], let parent = session.tasks[parentID] else {
            throw TaskFailure(.invalidInput, "Unknown parent task.")
        }
        guard session.cancelReason == nil, !Task.isCancelled else { throw CancellationError() }
        let existing = session.childrenByParent[parentID]?.count ?? 0
        let ordered = try TaskGraph.validateGroup(specs, parentDepth: parent.depth, budget: session.ledger.limits, existingChildren: existing)
        guard !ordered.isEmpty else { return [:] }

        var ids: [String: TaskID] = [:]
        for spec in ordered { ids[spec.key] = TaskID() }
        let children = ordered.map { spec in
            MinieTask(
                id: ids[spec.key]!,
                parentID: parentID,
                depth: parent.depth + 1,
                kind: spec.kind,
                title: spec.title,
                input: spec.input,
                dependencies: spec.dependsOn.map {
                    TaskDependency(ids[$0]!, isRequired: !spec.optionalDependencies.contains($0), acceptsPartial: spec.acceptsPartialFrom.contains($0))
                },
                budget: spec.budget,
                priority: spec.priority
            )
        }
        // Defense in depth: validate the whole session graph including implicit parent waits.
        let nodes = (Array(session.tasks.values) + children).map {
            TaskGraph.Node(id: $0.id, parentID: $0.parentID, dependencies: $0.dependencies.map(\.taskID))
        }
        try TaskGraph.validateSession(nodes)
        try session.ledger.reserveTasks(children.count)

        for child in children {
            session.tasks[child.id] = child
            session.childrenByParent[parentID, default: []].append(child.id)
            await emitState(child, in: session)
        }
        await transition(parentID, to: .waitingForChildren, in: session)

        let results = await withTaskGroup(of: (String, TaskResult).self) { group in
            var results: [String: TaskResult] = [:]
            var started = Set<String>()
            while results.count < ordered.count {
                for spec in ordered where !started.contains(spec.key) && spec.dependsOn.allSatisfy({ results[$0] != nil }) {
                    started.insert(spec.key)
                    let id = ids[spec.key]!
                    var inputs: [String: TaskResult] = [:]
                    var warnings: [TaskWarning] = []
                    var blocking: String?
                    for dependency in spec.dependsOn {
                        let result = results[dependency]!
                        let usable = result.status == .completed || (result.status == .partial && spec.acceptsPartialFrom.contains(dependency))
                        if usable {
                            inputs[dependency] = result
                        } else if spec.optionalDependencies.contains(dependency) {
                            warnings.append(.missingInput("Optional input '\(dependency)' is unavailable (\(result.status.rawValue))."))
                        } else {
                            blocking = dependency
                        }
                    }
                    if let blocking {
                        let failure = TaskResult.failed(TaskFailure(.dependencyFailed, "Required input '\(blocking)' did not complete."))
                        group.addTask {
                            await self.finishWithoutRunning(id, failure, sessionID: sessionID)
                            return (spec.key, failure)
                        }
                    } else {
                        group.addTask {
                            (spec.key, await self.execute(id, sessionID: sessionID, dependencyResults: inputs, dependencyWarnings: warnings))
                        }
                    }
                }
                guard let (key, result) = await group.next() else { break }
                results[key] = result
            }
            return results
        }
        if session.tasks[parentID]?.state == .waitingForChildren {
            await transition(parentID, to: .running, in: session)
        }
        return results
    }

    func finishWithoutRunning(_ taskID: TaskID, _ result: TaskResult, sessionID: SessionID) async {
        guard let session = sessions[sessionID] else { return }
        await finish(taskID, normalizeForCancellation(result, in: session), in: session)
    }

    // MARK: - Budgets and deadline

    func reserveGeneration(sessionID: SessionID, taskID: TaskID) throws {
        guard let session = sessions[sessionID], let task = session.tasks[taskID] else { throw CancellationError() }
        guard session.cancelReason == nil else { throw CancellationError() }
        try session.ledger.reserveGeneration(for: task)
    }

    func reserveToolCall(sessionID: SessionID, taskID: TaskID) throws {
        guard let session = sessions[sessionID], let task = session.tasks[taskID] else { throw CancellationError() }
        guard session.cancelReason == nil else { throw CancellationError() }
        try session.ledger.reserveToolCall(for: task)
    }

    func recordTokens(sessionID: SessionID, input: Int, output: Int) {
        sessions[sessionID]?.ledger.recordTokens(input: input, output: output)
    }

    func isCancelled(sessionID: SessionID) -> Bool {
        guard let session = sessions[sessionID] else { return true }
        return session.cancelReason != nil
    }

    func remainingBudget(sessionID: SessionID) -> BudgetRemaining {
        sessions[sessionID]?.ledger.remaining ?? BudgetRemaining(generations: 0, toolCalls: 0, tasks: 0)
    }

    func remainingTime(sessionID: SessionID) -> Duration {
        guard let session = sessions[sessionID] else { return .zero }
        return max(.zero, session.policy.budget.deadline - elapsed(session))
    }

    func elapsed(_ session: SessionState) -> Duration {
        session.accumulated + (session.runningSince.map { clock.now() - $0 } ?? .zero)
    }

    /// Pauses the deadline only while the whole session is waiting for user permission (spec §11.2).
    func updateDeadlineClock(_ session: SessionState) {
        guard !session.finished else { return }
        let anyRunning = session.tasks.values.contains { $0.state == .running || $0.state == .pending }
        let paused = session.permissionWaits > 0 && !anyRunning && session.activeWork == 0
        let now = clock.now()
        if paused, let since = session.runningSince {
            session.accumulated += now - since
            session.runningSince = nil
            session.watchdog?.cancel()
            session.watchdog = nil
        } else if !paused, session.runningSince == nil {
            session.runningSince = now
            let remaining = max(.zero, session.policy.budget.deadline - session.accumulated)
            let id = session.id
            let clock = self.clock
            session.watchdog = Task {
                do {
                    try await clock.sleep(for: remaining)
                    self.deadlineReached(id)
                } catch {}
            }
        }
    }

    func deadlineReached(_ sessionID: SessionID) {
        guard let session = sessions[sessionID], !session.finished, session.runningSince != nil else { return }
        guard elapsed(session) >= session.policy.budget.deadline else {
            // Early wake-up (e.g. clock skew between watchdog and accounting); fold elapsed time in and re-arm.
            if let since = session.runningSince { session.accumulated += clock.now() - since }
            session.runningSince = nil
            updateDeadlineClock(session)
            return
        }
        if session.cancelReason == nil { session.cancelReason = .deadline }
        session.rootHandle?.cancel()
    }

    // MARK: - Permissions

    func authorize(_ request: PermissionRequest, sessionID: SessionID) async throws {
        guard let session = sessions[sessionID] else { throw CancellationError() }
        guard session.cancelReason == nil else { throw CancellationError() }
        let persistent = (try? environment.grantStore?.persistentGrants()) ?? []
        switch engine.evaluate(request, policy: session.policy, grants: session.grants + persistent) {
        case .allow:
            return
        case .deny(let failure):
            throw failure
        case .ask:
            break
        }
        guard session.policy.interactive, let prompter = environment.prompter else {
            throw TaskFailure(
                .permissionRequired,
                "Approval required: \(request.summary)",
                details: ["tool": request.toolName, "effects": request.effects.effects.names.joined(separator: ",")]
            )
        }
        // Wait for any other approval in flight, then re-evaluate: a sibling call's "this session" grant may
        // already cover this request, in which case the user is not asked twice.
        await beginPermissionWait(request, in: session)
        do {
            try await approvalSlots.acquire(priority: session.tasks[request.taskID]?.priority ?? .interactive)
        } catch {
            await endPermissionWait(request, in: session)
            throw CancellationError()
        }
        defer { approvalSlots.release() }
        if session.cancelReason != nil || Task.isCancelled {
            await endPermissionWait(request, in: session)
            throw CancellationError()
        }
        if case .allow = engine.evaluate(request, policy: session.policy, grants: session.grants + ((try? environment.grantStore?.persistentGrants()) ?? [])) {
            await endPermissionWait(request, in: session)
            return
        }
        await session.emitter.emit(taskID: request.taskID, payload: .permissionRequested(request: request))

        var decision: PermissionDecision
        var expired = false
        do {
            decision = try await raceWithTimeout(clock: clock, timeout: session.policy.budget.approvalTimeout) {
                await prompter.decide(request)
            }
        } catch is OperationTimedOut {
            decision = .deny
            expired = true
        } catch {
            decision = .deny
        }
        let cancelled = Task.isCancelled || session.cancelReason != nil
        if cancelled { decision = .deny }
        await session.emitter.emit(taskID: request.taskID, payload: .permissionResolved(requestID: request.id, decision: decision))
        await endPermissionWait(request, in: session)
        if cancelled { throw CancellationError() }

        switch decision {
        case .allow(let lifetime):
            guard request.allowedLifetimes.contains(lifetime) else {
                throw TaskFailure(.permissionDenied, "The selected grant lifetime is not allowed for this operation.")
            }
            switch lifetime {
            case .once:
                break
            case .session:
                session.grants.append(.covering(request, lifetime: .session))
            case .persistent:
                let grant = PermissionGrant.covering(request, lifetime: .persistent)
                session.grants.append(grant)
                try? environment.grantStore?.saveGrant(grant)
            }
        case .deny:
            if expired {
                throw TaskFailure(.permissionDenied, "The approval request expired.", details: ["expired": "true"])
            }
            throw TaskFailure(.permissionDenied, "The request was declined: \(request.summary)")
        }
    }

    /// The task shows as waiting while at least one of its calls waits for approval.
    func beginPermissionWait(_ request: PermissionRequest, in session: SessionState) async {
        session.permissionWaits += 1
        session.permissionWaitsByTask[request.taskID, default: 0] += 1
        if session.permissionWaitsByTask[request.taskID] == 1, session.tasks[request.taskID]?.state == .running {
            await transition(request.taskID, to: .waitingForPermission(request.id), in: session)
        } else {
            updateDeadlineClock(session)
        }
    }

    func endPermissionWait(_ request: PermissionRequest, in session: SessionState) async {
        session.permissionWaits -= 1
        session.permissionWaitsByTask[request.taskID, default: 1] -= 1
        if session.permissionWaitsByTask[request.taskID] == 0, case .waitingForPermission? = session.tasks[request.taskID]?.state {
            await transition(request.taskID, to: .running, in: session)
        } else {
            updateDeadlineClock(session)
        }
    }

    func beginWork(sessionID: SessionID) {
        guard let session = sessions[sessionID] else { return }
        session.activeWork += 1
        updateDeadlineClock(session)
    }

    func endWork(sessionID: SessionID) {
        guard let session = sessions[sessionID] else { return }
        session.activeWork -= 1
        updateDeadlineClock(session)
    }

    // MARK: - Effects, artifacts, events

    func recordEffects(_ effects: [EffectRecord], sessionID: SessionID) {
        sessions[sessionID]?.effects.append(contentsOf: effects)
    }

    func recordArtifact(_ artifact: Artifact, sessionID: SessionID) async {
        guard let session = sessions[sessionID] else { return }
        session.artifacts.append(artifact)
        await session.emitter.emit(payload: .artifactAvailable(artifact: artifact))
    }

    func emit(_ payload: EventPayload, taskID: TaskID?, toolInvocationID: ToolInvocationID? = nil, sessionID: SessionID) async {
        guard let session = sessions[sessionID] else { return }
        // Discard late streamed output after cancellation.
        if session.cancelReason != nil, case .outputDelta = payload { return }
        await session.emitter.emit(taskID: taskID, toolInvocationID: toolInvocationID, payload: payload)
    }
}

/// Assigns per-session sequence numbers and delivers events to the sink strictly in sequence order,
/// propagating sink backpressure to the emitting caller.
final class OrderedEmitter: Sendable {
    private struct State: ~Copyable {
        var sequence: UInt64 = 0
        var tail: Task<Void, Never>?
    }

    let sessionID: SessionID
    let sink: any EventSink
    private let state = Mutex(State())

    init(sessionID: SessionID, sink: any EventSink) {
        self.sessionID = sessionID
        self.sink = sink
    }

    func emit(taskID: TaskID? = nil, toolInvocationID: ToolInvocationID? = nil, payload: EventPayload) async {
        let delivery = state.withLock { state -> Task<Void, Never> in
            state.sequence += 1
            let event = SessionEvent(sessionID: sessionID, sequence: state.sequence, taskID: taskID, toolInvocationID: toolInvocationID, payload: payload)
            let previous = state.tail
            let sink = self.sink
            let task = Task {
                await previous?.value
                await sink.send(event)
            }
            state.tail = task
            return task
        }
        await delivery.value
    }
}
