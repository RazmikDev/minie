import Foundation

/// Runtime event (spec §10.2). Every event carries schema version, session, monotonically increasing sequence and timestamp.
public struct SessionEvent: Hashable, Sendable, Codable {
    public static let schemaVersion = 1

    public var schemaVersion: Int = SessionEvent.schemaVersion
    public var sessionID: SessionID
    public var sequence: UInt64
    public var timestamp: Date
    public var taskID: TaskID?
    public var toolInvocationID: ToolInvocationID?
    public var payload: EventPayload

    public init(sessionID: SessionID, sequence: UInt64, timestamp: Date = Date(), taskID: TaskID? = nil, toolInvocationID: ToolInvocationID? = nil, payload: EventPayload) {
        self.sessionID = sessionID
        self.sequence = sequence
        self.timestamp = timestamp
        self.taskID = taskID
        self.toolInvocationID = toolInvocationID
        self.payload = payload
    }

    public var type: String { payload.type }
}

public enum EventPayload: Hashable, Sendable, Codable {
    case sessionStarted(request: String, interface: InterfaceKind)
    case taskStateChanged(title: String, kind: TaskKind, parentID: TaskID?, state: String, attempt: Int)
    case progress(message: String, kind: StepKind = .note)
    /// One model generation, attributed to the task that asked for it. The model serves one generation at a time,
    /// so these events are the order in which the actors really used it: `queued` is the wait for the model slot,
    /// `seconds` the generation itself, `failure` why it produced nothing usable.
    case generation(purpose: String, queued: Double, seconds: Double, failure: String?)
    /// Streamed model text. `provisional` until the producing task validates it.
    case outputDelta(text: String, provisional: Bool)
    case toolOutput(toolName: String, stream: ProcessStream, text: String)
    // Associated values are labeled so the JSON/JSONL wire format uses named keys, not "_0".
    case permissionRequested(request: PermissionRequest)
    case permissionResolved(requestID: PermissionRequestID, decision: PermissionDecision)
    case artifactAvailable(artifact: Artifact)
    case warning(warning: TaskWarning)
    case sessionFinished(result: SessionResult)

    public var type: String {
        switch self {
        case .sessionStarted: "sessionStarted"
        case .taskStateChanged: "taskStateChanged"
        case .progress: "progress"
        case .generation: "generation"
        case .outputDelta: "outputDelta"
        case .toolOutput: "toolOutput"
        case .permissionRequested: "permissionRequested"
        case .permissionResolved: "permissionResolved"
        case .artifactAvailable: "artifactAvailable"
        case .warning: "warning"
        case .sessionFinished: "sessionFinished"
        }
    }

    /// Only plain notes may be coalesced: thoughts, decisions, tool and agent steps are the trace of what the actors
    /// did, and permission and final events must never be dropped.
    var isCoalescible: Bool {
        if case .progress(_, .note) = self { return true }
        return false
    }
}

/// Which output stream of a child process a piece of text came from.
public enum ProcessStream: String, Hashable, Sendable, Codable {
    case stdout, stderr
}

/// What a progress line is about, so interfaces can show the agents' steps distinctly.
public enum StepKind: String, Hashable, Sendable, Codable {
    /// The model's short, user-visible reasoning for a round.
    case thought
    /// A tool is being run (what is read, listed, searched, changed).
    case tool
    /// An agent-level step: delegating, splitting, condensing, replying.
    case agent
    /// Where control goes next: the action an agent chose (answer, run tools, hand to a worker, split, stop).
    case decision
    /// Anything else.
    case note
}

/// Destination of runtime events.
public protocol EventSink: Sendable {
    func send(_ event: SessionEvent) async
}

/// Bounded event buffer with backpressure (spec §10.2).
///
/// Producers suspend when the buffer is full; consecutive progress events for the same task are coalesced
/// instead of occupying extra slots. When the consumer stops iterating, further sends are dropped.
public final class EventChannel: EventSink, AsyncSequence, Sendable {
    public typealias Element = SessionEvent

    private let state: State

    public init(capacity: Int = 256) {
        precondition(capacity > 0)
        state = State(capacity: capacity)
    }

    public func send(_ event: SessionEvent) async {
        await state.send(event)
    }

    /// Ends the sequence after buffered events are consumed.
    public func finish() async {
        await state.finish()
    }

    /// Consumer detached: stop accepting events and release suspended producers.
    public func cancel() async {
        await state.cancel()
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(state: state)
    }

    public struct Iterator: AsyncIteratorProtocol {
        let state: State

        public mutating func next() async -> SessionEvent? {
            await state.next()
        }
    }

    actor State {
        let capacity: Int
        var buffer: [SessionEvent] = []
        var head = 0
        var finished = false
        var cancelled = false
        var consumer: CheckedContinuation<SessionEvent?, Never>?
        var producers: [CheckedContinuation<Void, Never>] = []

        init(capacity: Int) { self.capacity = capacity }

        var count: Int { buffer.count - head }

        func send(_ event: SessionEvent) async {
            guard !cancelled, !finished else { return }
            if let consumer {
                self.consumer = nil
                consumer.resume(returning: event)
                return
            }
            if event.payload.isCoalescible, count > 0, let last = buffer.last,
               last.payload.isCoalescible, last.taskID == event.taskID
            {
                buffer[buffer.count - 1] = event
                return
            }
            while count >= capacity, !cancelled {
                await withCheckedContinuation { producers.append($0) }
            }
            guard !cancelled else { return }
            if let consumer {
                self.consumer = nil
                consumer.resume(returning: event)
            } else {
                buffer.append(event)
            }
        }

        func next() async -> SessionEvent? {
            if count > 0 {
                let event = buffer[head]
                head += 1
                if head > 64, head * 2 > buffer.count {
                    buffer.removeFirst(head)
                    head = 0
                }
                if !producers.isEmpty { producers.removeFirst().resume() }
                return event
            }
            if finished || cancelled { return nil }
            return await withCheckedContinuation { consumer = $0 }
        }

        func finish() {
            finished = true
            if count == 0, let consumer {
                self.consumer = nil
                consumer.resume(returning: nil)
            }
        }

        func cancel() {
            cancelled = true
            buffer.removeAll()
            head = 0
            consumer?.resume(returning: nil)
            consumer = nil
            for producer in producers { producer.resume() }
            producers.removeAll()
        }
    }
}

/// Sink that fans out to several sinks in order.
public struct CompositeEventSink: EventSink {
    let sinks: [any EventSink]
    public init(_ sinks: [any EventSink]) { self.sinks = sinks }
    public func send(_ event: SessionEvent) async {
        for sink in sinks { await sink.send(event) }
    }
}

/// Sink that discards all events.
public struct NullEventSink: EventSink {
    public init() {}
    public func send(_ event: SessionEvent) async {}
}
