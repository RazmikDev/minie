import Foundation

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
        try await withGeneration { model in
            var text = ""
            for try await event in model.streamText(request) {
                try Task.checkCancellation()
                switch event {
                case .snapshot(let snapshot):
                    let delta = snapshot.hasPrefix(text) ? String(snapshot.dropFirst(text.count)) : snapshot
                    text = snapshot
                    if streamToUser, !delta.isEmpty {
                        await dispatcher.emit(.outputDelta(text: delta, provisional: true), taskID: task.id, sessionID: sessionID)
                    }
                case .usage(let input, let output):
                    await dispatcher.recordTokens(sessionID: sessionID, input: input, output: output)
                }
            }
            // Cancellation may end a framework stream without an error (Phase 0 finding 0.5).
            try Task.checkCancellation()
            if await dispatcher.isCancelled(sessionID: sessionID) { throw CancellationError() }
            return text
        }
    }

    /// One guided generation into `schema`, returned as JSON for the caller to decode into its typed output.
    public func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue {
        try await withGeneration { model in
            let value = try await model.generateStructured(request, schema: schema)
            try Task.checkCancellation()
            return value
        }
    }

    /// Every generation: an available model, one reserved generation, the model slot, and the deadline running.
    private func withGeneration<T: Sendable>(_ body: (any ModelClient) async throws -> T) async throws -> T {
        let model = try await requireModel()
        try await dispatcher.reserveGeneration(sessionID: sessionID, taskID: task.id)
        return try await withWork { try await dispatcher.modelSlots.withSlot(priority: task.priority) { try await body(model) } }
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
