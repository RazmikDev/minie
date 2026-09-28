import Foundation

/// Static metadata every tool declares (spec §14).
public struct ToolDescriptor: Hashable, Sendable {
    public var name: String
    public var purpose: String
    public var capability: Capability
    public var maximumRisk: ToolRisk
    public var retrySafety: RetrySafety
    public var reversible: Bool
    /// Default timeout; the effective timeout is the lesser of this and the remaining session time.
    public var timeout: Duration?
    /// Captured-output ceiling in bytes.
    public var outputLimit: Int

    public init(
        name: String,
        purpose: String,
        capability: Capability,
        maximumRisk: ToolRisk,
        retrySafety: RetrySafety,
        reversible: Bool = false,
        timeout: Duration? = nil,
        outputLimit: Int = 1 << 20
    ) {
        self.name = name
        self.purpose = purpose
        self.capability = capability
        self.maximumRisk = maximumRisk
        self.retrySafety = retrySafety
        self.reversible = reversible
        self.timeout = timeout
        self.outputLimit = outputLimit
    }
}

/// Truncation metadata attached to bounded results (spec §13.1).
public struct Truncation: Hashable, Sendable, Codable {
    public var originalSize: Int?
    public var retainedRange: ClosedRange<Int>
    /// Opaque continuation token if the source can be reread; nil if the omitted data is unavailable.
    public var continuation: String?

    public init(originalSize: Int?, retainedRange: ClosedRange<Int>, continuation: String?) {
        self.originalSize = originalSize
        self.retainedRange = retainedRange
        self.continuation = continuation
    }
}

/// Per-invocation information handed to a tool. Tools never touch the dispatcher directly.
public struct ToolExecutionContext: Sendable {
    public var sessionID: SessionID
    public var taskID: TaskID
    public var invocationID: ToolInvocationID
    public var policy: SessionPolicy
    /// Effective timeout for this invocation.
    public var timeout: Duration
    /// Streams incremental child-process output as events.
    public var emitOutput: @Sendable (_ stream: ProcessStream, _ text: String) async -> Void

    public init(sessionID: SessionID, taskID: TaskID, invocationID: ToolInvocationID, policy: SessionPolicy, timeout: Duration, emitOutput: @escaping @Sendable (ProcessStream, String) async -> Void) {
        self.sessionID = sessionID
        self.taskID = taskID
        self.invocationID = invocationID
        self.policy = policy
        self.timeout = timeout
        self.emitOutput = emitOutput
    }
}

/// Result envelope every tool returns (spec §14).
public struct ToolOutcome<Value: Sendable>: Sendable {
    public var value: Value
    public var sources: [SourceReference]
    public var truncation: Truncation?
    public var effects: [EffectRecord]
    public var warnings: [TaskWarning]

    public init(_ value: Value, sources: [SourceReference] = [], truncation: Truncation? = nil, effects: [EffectRecord] = [], warnings: [TaskWarning] = []) {
        self.value = value
        self.sources = sources
        self.truncation = truncation
        self.effects = effects
        self.warnings = warnings
    }
}

/// A typed capability. The dispatcher authorizes `effects(for:)` before `execute` is ever called.
public protocol MinieTool: Sendable {
    associatedtype Arguments: Codable & Sendable
    associatedtype Output: Codable & Sendable

    var descriptor: ToolDescriptor { get }

    /// Current availability (e.g. Git installed, credentials configured).
    func availability() async -> CapabilityState

    /// Effective effects computed from validated arguments. Throw `TaskFailure(.invalidInput, …)` for invalid arguments.
    func effects(for arguments: Arguments) throws -> ToolEffects

    /// Normalized argument summary used in permission prompts and narrow grants.
    func describe(_ arguments: Arguments) -> String

    /// Longer text shown with the permission prompt when the summary cannot carry it (the content of a new file).
    /// Not part of grant matching.
    func preview(_ arguments: Arguments) -> String?

    func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output>
}

extension MinieTool {
    public func availability() async -> CapabilityState { .available }

    public func preview(_ arguments: Arguments) -> String? { nil }

    public func describe(_ arguments: Arguments) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? String(decoding: encoder.encode(arguments), as: UTF8.self)) ?? descriptor.name
    }
}
