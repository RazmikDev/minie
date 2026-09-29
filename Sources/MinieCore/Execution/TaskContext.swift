import Foundation
import Synchronization

/// The only way a running task reaches models, tools, children and events.
///
/// Every call crosses the dispatcher's permission, budget, concurrency, cancellation and serialization gates.
public struct TaskContext: Sendable {
    public let task: MinieTask
    public let request: SessionRequest
    public let policy: SessionPolicy
    /// Results of dependencies keyed by the sibling key used when the group was proposed.
    public let dependencyResults: [String: TaskResult]
    public let sessionID: SessionID
    let dispatcher: Dispatcher

    init(task: MinieTask, request: SessionRequest, policy: SessionPolicy, dependencyResults: [String: TaskResult], sessionID: SessionID, dispatcher: Dispatcher) {
        self.task = task
        self.request = request
        self.policy = policy
        self.dependencyResults = dependencyResults
        self.sessionID = sessionID
        self.dispatcher = dispatcher
    }

    // MARK: Events

    /// User-visible progress summary. Never hidden reasoning. `kind` says whether it is a thought, a tool call or
    /// an agent step, so interfaces can render them distinctly.
    public func progress(_ message: String, kind: StepKind = .note) async {
        await dispatcher.emit(.progress(message: message, kind: kind), taskID: task.id, sessionID: sessionID)
    }

    public func warn(_ warning: TaskWarning) async {
        await dispatcher.emit(.warning(warning: warning), taskID: task.id, sessionID: sessionID)
    }

    /// Facts fixed at process start: start time, working folder, home, time zone, locale, OS, version.
    public var constants: RuntimeConstants { dispatcher.environment.constants }

    /// The folder `.` refers to for this request: the request's own, else the one Minie started in.
    public var workingDirectory: String { request.workingDirectory ?? constants.workingDirectory }

    /// Session counters left (shared by every task of the session).
    public func remainingBudget() async -> BudgetRemaining {
        await dispatcher.remainingBudget(sessionID: sessionID)
    }

    /// Time left before the session deadline; nil when the session has none (the default).
    public func remainingTime() async -> Duration? {
        await dispatcher.remainingTime(sessionID: sessionID)
    }

    // MARK: Model

    /// Planning figure used when no model adapter is configured.
    public static let fallbackContextSize = 4096

    /// Context capacity of the local model in tokens; handlers size prompts and scratchpads from it.
    public func contextSize() async -> Int {
        await dispatcher.environment.model?.contextSize() ?? Self.fallbackContextSize
    }

    public func modelAvailability() async -> CapabilityState {
        guard let model = dispatcher.environment.model else { return .unavailable(reason: "No local model adapter is configured.") }
        return await model.availability()
    }

    /// Streams one generation. Deltas are emitted as provisional output when `streamToUser` is set.
    public func generateText(_ request: ModelRequest, streamToUser: Bool = false) async throws -> String {
        try await generateTextWithUsage(request, streamToUser: streamToUser).text
    }

    /// `generateText` that also returns the tokens the model reported for the generation.
    public func generateTextWithUsage(_ request: ModelRequest, streamToUser: Bool = false) async throws -> GeneratedText {
        let dispatcher = self.dispatcher
        let sessionID = self.sessionID
        let taskID = task.id
        return try await withGeneration(request.templateID) { model in
            var text = ""
            var usage: TokenUsage?
            do {
                for try await event in model.streamText(request) {
                    try Task.checkCancellation()
                    switch event {
                    case .snapshot(let snapshot):
                        let delta = snapshot.hasPrefix(text) ? String(snapshot.dropFirst(text.count)) : snapshot
                        text = snapshot
                        if streamToUser, !delta.isEmpty {
                            await dispatcher.emit(.outputDelta(text: delta, provisional: true), taskID: taskID, sessionID: sessionID)
                        }
                    case .usage(let input, let output):
                        usage = TokenUsage(input: input, output: output)
                        await dispatcher.recordTokens(sessionID: sessionID, input: input, output: output)
                    }
                }
            } catch let failure as TaskFailure where !text.isEmpty && failure.recovery == .transient {
                // Part of the answer already reached the user: a retry would repeat it, so this is final.
                throw TaskFailure(failure.code, failure.message, details: failure.details, recovery: .permanent)
            }
            // Cancellation may end a framework stream without an error (Phase 0 finding 0.5).
            try Task.checkCancellation()
            if await dispatcher.isCancelled(sessionID: sessionID) { throw CancellationError() }
            return GeneratedText(text: text, usage: usage)
        }
    }

    /// One guided generation into `schema`, returned as JSON for the caller to decode into its typed output.
    public func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue {
        return try await withGeneration(request.templateID) { model in
            let value = try await model.generateStructured(request, schema: schema)
            try Task.checkCancellation()
            return value
        }
    }

    /// Times a busy model is asked again, and the first wait (doubled each time).
    static let busyRetries = 3
    static let busyBackoff: Duration = .milliseconds(400)
    /// Longest single wait for a busy model.
    static let busyWaitCap: Duration = .seconds(10)

    /// Every generation: an available model, one reserved generation, the model slot, and a time limit.
    ///
    /// The model serves one generation at a time (one model slot); every agent's request queues for it. Two rules
    /// keep that queue moving: a generation that exceeds `generationTimeout` is abandoned and frees the slot (it
    /// fails as a transient timeout), and a busy model (another session, the framework's own queue) is retried
    /// with backoff outside the slot, so waiting never holds it. The budget is charged once per generation,
    /// however many attempts it takes.
    ///
    /// Each generation is reported as a `generation` event for this task, with `purpose` (the prompt template),
    /// the wait for the slot and the time in it, so the trace shows which actor held the model and for how long.
    private func withGeneration<T: Sendable>(_ purpose: String, _ body: @escaping @Sendable (any ModelClient) async throws -> T) async throws -> T {
        let model = try await requireModel()
        try await dispatcher.reserveGeneration(sessionID: sessionID, taskID: task.id)
        let dispatcher = self.dispatcher
        let clock = dispatcher.clock
        let requested = clock.now()
        // The time the slot was entered, from inside it; the wait and the generation are reported apart.
        let entered = SlotEntry()
        func report(_ failure: String?) async {
            let end = clock.now()
            let start = entered.time.withLock { $0 } ?? end
            await dispatcher.emit(.generation(purpose: purpose, queued: (start - requested).seconds, seconds: (end - start).seconds, failure: failure),
                                  taskID: task.id, sessionID: sessionID)
        }
        do {
            let value = try await attempts(model, entered: entered, body)
            await report(nil)
            return value
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as TaskFailure {
            await report(failure.message)
            throw failure
        } catch {
            await report("\(error)")
            throw error
        }
    }

    private func attempts<T: Sendable>(_ model: any ModelClient, entered: SlotEntry, _ body: @escaping @Sendable (any ModelClient) async throws -> T) async throws -> T {
        let dispatcher = self.dispatcher
        let timeout = policy.budget.generationTimeout
        let priority = task.priority
        var attempt = 0
        while true {
            do {
                return try await withWork {
                    try await dispatcher.modelSlots.withSlot(priority: priority) {
                        entered.time.withLock { $0 = dispatcher.clock.now() }
                        return try await raceWithTimeout(clock: dispatcher.clock, timeout: timeout) { try await body(model) }
                    }
                }
            } catch is OperationTimedOut {
                throw TaskFailure(.timeout, "The local model did not answer within \(timeout.components.seconds) s; the request was abandoned.", recovery: .transient)
            } catch let failure as TaskFailure where failure.code == .modelBusy && failure.recovery == .transient && attempt < Self.busyRetries {
                attempt += 1
                // Wait at least as long as the framework asked (its rate-limit reset date), capped so one busy spell
                // cannot stall a turn indefinitely.
                let backoff = Self.busyBackoff * (1 << (attempt - 1))
                let asked = failure.details["retryAfter"].flatMap(Double.init).map { Duration.milliseconds(Int64($0 * 1000)) } ?? .zero
                try await dispatcher.clock.sleep(for: min(max(backoff, asked), Self.busyWaitCap))
            }
        }
    }

    private func requireModel() async throws -> any ModelClient {
        guard let model = dispatcher.environment.model else {
            throw TaskFailure(.modelUnavailable, "No local model adapter is configured.")
        }
        if case .unavailable(let reason) = await model.availability() {
            throw TaskFailure(.modelUnavailable, "The local model is unavailable: \(reason)")
        }
        return model
    }

    // MARK: Tools

    /// Invokes a tool after computing its effective effects, authorizing them, reserving budget and a concurrency slot.
    ///
    /// Tool invocations are never retried here; a transient failure propagates to the owning task's retry policy.
    public func invoke<Tool: MinieTool>(_ tool: Tool, _ arguments: Tool.Arguments) async throws -> ToolOutcome<Tool.Output> {
        let descriptor = tool.descriptor
        if case .unavailable(let reason) = await tool.availability() {
            throw TaskFailure(.toolUnavailable, "\(descriptor.name) is unavailable: \(reason)", details: ["tool": descriptor.name])
        }
        let effects: ToolEffects
        do {
            effects = try tool.effects(for: arguments)
        } catch let failure as TaskFailure {
            throw failure
        } catch {
            throw TaskFailure(.invalidInput, "Invalid arguments for \(descriptor.name): \(error)")
        }
        let description = tool.describe(arguments)
        let permission = PermissionRequest(
            sessionID: sessionID,
            taskID: task.id,
            toolName: descriptor.name,
            effects: effects,
            normalizedArguments: description,
            summary: "\(descriptor.name) \(description)",
            allowedLifetimes: Self.allowedLifetimes(for: effects),
            preview: tool.preview(arguments)
        )
        try await dispatcher.authorize(permission, sessionID: sessionID)
        try await dispatcher.reserveToolCall(sessionID: sessionID, taskID: task.id)

        let pool = effects.effects.isReadOnly ? dispatcher.readSlots : dispatcher.mutationSlots
        let invocationID = ToolInvocationID()
        let configured = tool.timeout(for: arguments) ?? policy.budget.defaultToolTimeout
        let dispatcher = self.dispatcher
        let sessionID = self.sessionID
        let taskID = task.id
        return try await withWork { try await pool.withSlot(priority: task.priority) {
            let remaining = await dispatcher.remainingTime(sessionID: sessionID)
            // A tool never outlives the session deadline when there is one; its own timeout always applies.
            let timeout = remaining.map { min(configured, $0) } ?? configured
            let context = ToolExecutionContext(
                sessionID: sessionID,
                taskID: taskID,
                invocationID: invocationID,
                policy: policy,
                timeout: timeout,
                effects: effects,
                emitOutput: { stream, text in
                    await dispatcher.emit(.toolOutput(toolName: descriptor.name, stream: stream, text: text), taskID: taskID, toolInvocationID: invocationID, sessionID: sessionID)
                }
            )
            let unknownEffect = EffectRecord(
                summary: "\(descriptor.name) may have been applied: \(description)",
                effects: effects.effects,
                outcome: .unknown,
                taskID: taskID,
                toolName: descriptor.name,
                paths: effects.paths
            )
            do {
                let outcome = try await raceWithTimeout(clock: dispatcher.clock, timeout: timeout) {
                    try await tool.execute(arguments, context: context)
                }
                await dispatcher.recordEffects(outcome.effects, sessionID: sessionID)
                return outcome
            } catch is OperationTimedOut {
                if effects.effects.isReadOnly {
                    throw TaskFailure(.timeout, "\(descriptor.name) timed out after \(timeout).", details: ["tool": descriptor.name])
                }
                // A timeout after a possibly successful side effect is not permission to rerun it (spec §18.2).
                await dispatcher.recordEffects([unknownEffect], sessionID: sessionID)
                throw TaskFailure(.effectUnknown, "\(descriptor.name) timed out; its effects are unknown.", details: ["tool": descriptor.name], recovery: .userAction)
            } catch is CancellationError {
                if !effects.effects.isReadOnly {
                    await dispatcher.recordEffects([unknownEffect], sessionID: sessionID)
                }
                throw CancellationError()
            } catch let failure as TaskFailure {
                throw failure
            } catch {
                throw TaskFailure(.toolExecutionFailed, "\(descriptor.name) failed: \(error)", details: ["tool": descriptor.name])
            }
        } }
    }

    /// Marks model or tool work in flight for the duration of `body`, so the session deadline never pauses while
    /// something is actually running (spec §11.2).
    private func withWork<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await dispatcher.beginWork(sessionID: sessionID)
        do {
            let value = try await body()
            await dispatcher.endWork(sessionID: sessionID)
            return value
        } catch {
            await dispatcher.endWork(sessionID: sessionID)
            throw error
        }
    }

    /// Destructive or unknown effects are approved once; arbitrary execution never gets a blanket persistent grant.
    static func allowedLifetimes(for effects: ToolEffects) -> [GrantLifetime] {
        if effects.isUnknown || effects.effects.contains(.destructive) { return [.once] }
        if effects.effects.contains(.privilegedExecution) { return [.once, .session] }
        return GrantLifetime.allCases
    }

    // MARK: Children and artifacts

    /// Proposes, validates, admits and runs a group of children with sibling dependencies, then returns
    /// every child's terminal result keyed by spec key. The parent waits without holding concurrency slots.
    public func runChildren(_ specs: [TaskSpec]) async throws -> [String: TaskResult] {
        try await dispatcher.runChildren(specs, parentID: task.id, sessionID: sessionID)
    }

    /// Runs one child (a delegated role, a subagent) and returns its terminal result.
    public func runChild(_ spec: TaskSpec) async throws -> TaskResult {
        try await runChildren([spec])[spec.key] ?? .failed(TaskFailure(.dependencyFailed, "The child task '\(spec.key)' produced no result."))
    }

    public func recordArtifact(_ artifact: Artifact) async {
        await dispatcher.recordArtifact(artifact, sessionID: sessionID)
    }
}

/// When a generation entered the model slot, written from inside the slot and read after it.
private final class SlotEntry: Sendable {
    let time = Mutex<Duration?>(nil)
}
