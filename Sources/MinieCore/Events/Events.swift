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
    /// An actual branch taken by a handler, with the other possible destinations
    /// for context. The reason is a public description of the routing rule.
    case route(choices: [String], selected: String, reason: String)
    /// Only the registered name. Arguments and results can contain private data.
    case toolStarted(name: String)
    /// One model generation, attributed to the task that asked for it. The model serves one generation at a time,
    /// so these events are the order in which the actors really used it: `queued` is the wait for the model slot,
    /// `seconds` the generation itself, `failure` why it produced nothing usable.
    case generation(purpose: String, queued: Double, seconds: Double, failure: String?)
    /// Streamed model text. `provisional` until the producing task validates it.
    case outputDelta(text: String, provisional: Bool)
    // Associated values are labeled so the JSON wire format uses named keys, not "_0".
    case permissionRequested(request: PermissionRequest)
    case permissionResolved(requestID: PermissionRequestID, decision: PermissionDecision)
    case warning(warning: TaskWarning)
    case sessionFinished(result: SessionResult)

    public var type: String {
        switch self {
        case .sessionStarted: "sessionStarted"
        case .taskStateChanged: "taskStateChanged"
        case .progress: "progress"
        case .route: "route"
        case .toolStarted: "toolStarted"
        case .generation: "generation"
        case .outputDelta: "outputDelta"
        case .permissionRequested: "permissionRequested"
        case .permissionResolved: "permissionResolved"
        case .warning: "warning"
        case .sessionFinished: "sessionFinished"
        }
    }
}

/// What a progress line is about, so interfaces can show the actors' steps distinctly.
public enum StepKind: String, Hashable, Sendable, Codable {
    /// The model's short, user-visible reasoning for a round.
    case thought
    /// A tool is being run (what is read, listed, searched, changed).
    case tool
    /// An actor's own step: delegating, splitting, condensing, replying.
    case actor
    /// Where control goes next: the action an actor chose (answer, run tools, hand to a worker, split, stop).
    case decision
    /// Anything else.
    case note
}

/// Destination of runtime events.
public protocol EventSink: Sendable {
    func send(_ event: SessionEvent) async
}

/// Sink that discards all events.
public struct NullEventSink: EventSink {
    public init() {}
    public func send(_ event: SessionEvent) async {}
}
