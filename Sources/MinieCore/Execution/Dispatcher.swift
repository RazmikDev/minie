import Foundation

/// Owns all asynchronous work of its sessions: ordering, ownership, permissions, budgets, retries,
/// timeouts, cancellation and finalization (spec §11).
///
/// Long work (model generation, tool execution) never runs while holding this actor's isolation. Children,
/// permissions and the deadline live in their own extensions.
public actor Dispatcher {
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
        if session.isCancelled { handle.cancel() }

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
            if session.isCancelled || Task.isCancelled {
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
                   !Task.isCancelled, !session.isCancelled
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

    // MARK: - Budgets

    /// The session and task a `TaskContext` call refers to; cancelled or finished sessions end the caller's work.
    func liveTask(sessionID: SessionID, taskID: TaskID) throws -> (SessionState, MinieTask) {
        guard let session = sessions[sessionID], let task = session.tasks[taskID], !session.isCancelled else { throw CancellationError() }
        return (session, task)
    }

    func reserveGeneration(sessionID: SessionID, taskID: TaskID) throws {
        let (session, task) = try liveTask(sessionID: sessionID, taskID: taskID)
        try session.ledger.reserveGeneration(for: task)
    }

    func reserveToolCall(sessionID: SessionID, taskID: TaskID) throws {
        let (session, task) = try liveTask(sessionID: sessionID, taskID: taskID)
        try session.ledger.reserveToolCall(for: task)
    }

    func recordTokens(sessionID: SessionID, input: Int, output: Int) {
        sessions[sessionID]?.ledger.recordTokens(input: input, output: output)
    }

    func isCancelled(sessionID: SessionID) -> Bool {
        sessions[sessionID]?.isCancelled ?? true
    }

    func remainingBudget(sessionID: SessionID) -> BudgetRemaining {
        sessions[sessionID]?.ledger.remaining ?? BudgetRemaining(generations: 0, toolCalls: 0, tasks: 0)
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
        if session.isCancelled, case .outputDelta = payload { return }
        await session.emitter.emit(taskID: taskID, toolInvocationID: toolInvocationID, payload: payload)
    }
}
