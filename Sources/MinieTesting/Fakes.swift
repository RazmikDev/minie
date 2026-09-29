import Foundation
import MinieCore
import Synchronization

/// Deterministic clock for deadline and timeout tests. Time only moves when `advance(by:)` is called.
public final class ManualClock: MonotonicClock, Sendable {
    private struct Sleeper {
        let id: UInt64
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .zero
        var sleepers: [Sleeper] = []
        var nextID: UInt64 = 0
        var cancelled: Set<UInt64> = []
    }

    private let state = Mutex(State())

    public init() {}

    public func now() -> Duration { state.withLock { $0.now } }

    public func sleep(for duration: Duration) async throws {
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case wait, resume, cancel }
                let action = state.withLock { state -> Action in
                    if state.cancelled.remove(id) != nil { return .cancel }
                    if duration <= .zero { return .resume }
                    state.sleepers.append(Sleeper(id: id, deadline: state.now + duration, continuation: continuation))
                    return .wait
                }
                switch action {
                case .wait: break
                case .resume: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward and wakes every sleeper whose deadline has passed.
    public func advance(by duration: Duration) async {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let due = state.sleepers.filter { $0.deadline <= state.now }
            state.sleepers.removeAll { $0.deadline <= state.now }
            return due
        }
        for sleeper in due { sleeper.continuation.resume() }
        await Task.yield()
    }

    public var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    /// Waits (in real time, bounded) until at least `count` sleepers are registered.
    public func waitForSleepers(_ count: Int, timeout: Duration = .seconds(5)) async throws {
        let start = ContinuousClock.now
        while sleeperCount < count {
            if ContinuousClock.now - start > timeout { throw FakeError("Timed out waiting for \(count) sleepers (have \(sleeperCount)).") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

public struct FakeError: Error, Sendable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Scripted model. Each request is answered by the `respond` closure.
public final class FakeModel: ModelClient, Sendable {
    public enum Response: Sendable {
        /// Streams cumulative snapshots built from `chunks`.
        case text([String])
        /// Streams the given chunks, then never finishes until cancelled.
        case hang(after: [String])
        case failure(TaskFailure)
        case structured(JSONValue)
    }

    private let state: Mutex<(availability: CapabilityState, requests: [ModelRequest])>
    private let respond: @Sendable (ModelRequest) -> Response
    public let contextTokens: Int

    public init(availability: CapabilityState = .available, contextTokens: Int = 8192, respond: @escaping @Sendable (ModelRequest) -> Response) {
        state = Mutex((availability, []))
        self.respond = respond
        self.contextTokens = contextTokens
    }

    public convenience init(reply: String) {
        self.init { _ in .text([reply]) }
    }

    public var requests: [ModelRequest] { state.withLock { $0.requests } }

    public func setAvailability(_ availability: CapabilityState) {
        state.withLock { $0.availability = availability }
    }

    public func availability() async -> CapabilityState { state.withLock { $0.availability } }
    public func contextSize() async -> Int { contextTokens }
    public func tokenCount(_ text: String) async throws -> Int { max(1, text.utf8.count / 4) }

    public func streamText(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, any Error> {
        state.withLock { $0.requests.append(request) }
        let response = respond(request)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var text = ""
                switch response {
                case .text(let chunks), .hang(let chunks):
                    for chunk in chunks {
                        if Task.isCancelled { break }
                        text += chunk
                        continuation.yield(.snapshot(text))
                        await Task.yield()
                    }
                    if case .hang = response {
                        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                    }
                    // Mirror the framework: cancellation ends the stream without an error.
                    continuation.yield(.usage(inputTokens: request.prompt.utf8.count / 4, outputTokens: text.utf8.count / 4))
                    continuation.finish()
                case .failure(let failure):
                    continuation.finish(throwing: failure)
                case .structured(let value):
                    continuation.yield(.snapshot(String(describing: value)))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue {
        state.withLock { $0.requests.append(request) }
        switch respond(request) {
        case .structured(let value): return value
        case .failure(let failure): throw failure
        case .text(let chunks): return .string(chunks.joined())
        case .hang:
            while !Task.isCancelled { try await Task.sleep(for: .milliseconds(5)) }
            throw CancellationError()
        }
    }
}

/// A tool whose behavior is supplied by closures. Arguments and output are JSON.
public struct FakeTool: MinieTool {
    public typealias Arguments = JSONValue
    public typealias Output = JSONValue

    public let descriptor: ToolDescriptor
    let computeEffects: @Sendable (JSONValue) throws -> ToolEffects
    let body: @Sendable (JSONValue, ToolExecutionContext) async throws -> ToolOutcome<JSONValue>
    let available: CapabilityState

    public init(
        name: String,
        risk: ToolRisk = .readOnly,
        retrySafety: RetrySafety = .readOnly,
        timeout: Duration? = nil,
        availability: CapabilityState = .available,
        effects: @escaping @Sendable (JSONValue) throws -> ToolEffects = { _ in .none },
        execute: @escaping @Sendable (JSONValue, ToolExecutionContext) async throws -> ToolOutcome<JSONValue>
    ) {
        descriptor = ToolDescriptor(name: name, purpose: "test", capability: Capability(name), maximumRisk: risk, retrySafety: retrySafety, timeout: timeout)
        computeEffects = effects
        body = execute
        available = availability
    }

    public func availability() async -> CapabilityState { available }
    public func effects(for arguments: JSONValue) throws -> ToolEffects { try computeEffects(arguments) }
    public func execute(_ arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolOutcome<JSONValue> {
        try await body(arguments, context)
    }
}

/// A handler defined by a closure.
public struct ClosureHandler: TaskHandler {
    public let kind: TaskKind
    public let retrySafety: RetrySafety
    let body: @Sendable (TaskContext) async throws -> TaskResult

    public init(_ kind: TaskKind, retrySafety: RetrySafety = .idempotent, _ body: @escaping @Sendable (TaskContext) async throws -> TaskResult) {
        self.kind = kind
        self.retrySafety = retrySafety
        self.body = body
    }

    public func run(_ context: TaskContext) async throws -> TaskResult {
        try await body(context)
    }
}

/// Records every event in order.
public actor EventRecorder: EventSink {
    public private(set) var events: [SessionEvent] = []

    public init() {}

    public func send(_ event: SessionEvent) async {
        events.append(event)
    }

    public var types: [String] { events.map(\.type) }

    public func states(of taskID: TaskID) -> [String] {
        events.compactMap { event in
            guard event.taskID == taskID, case .taskStateChanged(_, _, _, let state, _) = event.payload else { return nil }
            return state
        }
    }
}

/// Answers permission prompts from a script and records the requests it saw.
public final class ScriptedPrompter: PermissionPrompter, Sendable {
    private let state: Mutex<(decisions: [PermissionDecision], requests: [PermissionRequest])>
    private let hang: Bool

    public init(_ decisions: [PermissionDecision] = [], hang: Bool = false) {
        state = Mutex((decisions, []))
        self.hang = hang
    }

    public var requests: [PermissionRequest] { state.withLock { $0.requests } }

    public func decide(_ request: PermissionRequest) async -> PermissionDecision {
        let decision = state.withLock { state -> PermissionDecision in
            state.requests.append(request)
            return state.decisions.isEmpty ? .deny : state.decisions.removeFirst()
        }
        if hang {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return .deny
        }
        return decision
    }
}

/// Thread-safe counter for assertions from concurrent closures.
public final class Counter: Sendable {
    private let value = Mutex(0)
    public init() {}
    @discardableResult public func increment() -> Int { value.withLock { $0 += 1; return $0 } }
    @discardableResult public func decrement() -> Int { value.withLock { $0 -= 1; return $0 } }
    /// Raises the value to at least `candidate` (for tracking maxima).
    public func raise(to candidate: Int) { value.withLock { $0 = max($0, candidate) } }
    public var current: Int { value.withLock { $0 } }
}

extension ExecutionBudget {
    /// The former Instant limits (2 generations, 60 s, 8 tasks, 8 tool calls). The standard budget caps neither generations
    /// nor time, so tests of budget-aware behavior and of the ledger and watchdog set these explicitly.
    public static let capped = ExecutionBudget(deadline: .seconds(60), maxTasks: 8, maxGenerations: 2, maxToolCalls: 8)
    /// More fan-out than `standard`, for tests whose actors split into many child actors.
    public static let generous = ExecutionBudget(maxTasks: 64, maxToolCalls: 96)
}
