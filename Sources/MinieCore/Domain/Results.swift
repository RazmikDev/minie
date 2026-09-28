import Foundation

/// Terminal completion status (spec §18.1).
public enum CompletionStatus: String, Hashable, Sendable, Codable {
    case completed, partial, failed, cancelled
}

/// Stable failure codes (spec §18.1).
public enum FailureCode: String, Hashable, Sendable, Codable, CaseIterable {
    case modelUnavailable
    case modelBusy
    case modelRefused
    case contextTooLarge
    case invalidStructuredOutput
    case timeout
    case budgetExceeded
    case toolUnavailable
    case toolExecutionFailed
    case networkUnavailable
    case permissionRequired
    case permissionDenied
    case invalidInput
    case unsupportedCapability
    case dependencyFailed
    case conflict
    case interrupted
    case effectUnknown
}

/// How a failure may be recovered from.
public enum RecoveryClass: String, Hashable, Sendable, Codable {
    /// Plausibly transient; may be retried if the work is safely repeatable.
    case transient
    /// Retrying the same work will not help.
    case permanent
    /// Requires a user decision (permission, configuration, conflict resolution).
    case userAction
}

public struct TaskFailure: Error, Hashable, Sendable, Codable, CustomStringConvertible {
    public var code: FailureCode
    /// Safe, user-presentable message. Must not contain credentials or private content.
    public var message: String
    public var details: [String: String]
    public var recovery: RecoveryClass

    public init(_ code: FailureCode, _ message: String, details: [String: String] = [:], recovery: RecoveryClass? = nil) {
        self.code = code
        self.message = message
        self.details = details
        self.recovery = recovery ?? Self.defaultRecovery(for: code)
    }

    public var description: String { "\(code.rawValue): \(message)" }

    static func defaultRecovery(for code: FailureCode) -> RecoveryClass {
        switch code {
        case .modelBusy, .networkUnavailable, .timeout: .transient
        case .permissionRequired, .permissionDenied, .conflict, .effectUnknown: .userAction
        default: .permanent
        }
    }
}

public struct TaskWarning: Hashable, Sendable, Codable, CustomStringConvertible {
    public var code: String
    public var message: String

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }

    public static func missingInput(_ message: String) -> TaskWarning { TaskWarning("missingInput", message) }
    public static func truncated(_ message: String) -> TaskWarning { TaskWarning("truncated", message) }
}

public enum ResultValue: Hashable, Sendable, Codable {
    case text(String)
    case structured(JSONValue)

    public var text: String? {
        if case .text(let text) = self { return text }
        return nil
    }

    /// The structured value decoded as `type`, or nil when this is text or the shape does not match.
    public func decoded<T: Decodable>(_ type: T.Type = T.self) -> T? {
        guard case .structured(let value) = self else { return nil }
        return try? value.decode(type)
    }

    // Wire format: {"kind": "text", "text": "..."} or {"kind": "structured", "value": {...}}.
    private enum CodingKeys: String, CodingKey { case kind, text, value }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "text": self = .text(try container.decode(String.self, forKey: .text))
        default: self = .structured(try container.decode(JSONValue.self, forKey: .value))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .kind)
            try container.encode(text, forKey: .text)
        case .structured(let value):
            try container.encode("structured", forKey: .kind)
            try container.encode(value, forKey: .value)
        }
    }
}

/// The result of one task (spec §18.1).
public struct TaskResult: Hashable, Sendable, Codable {
    public var status: CompletionStatus
    public var value: ResultValue?
    public var warnings: [TaskWarning]
    public var failures: [TaskFailure]
    public var missingCapabilities: [Capability]
    public var sources: [SourceReference]
    public var artifacts: [ArtifactID]
    public var effects: [EffectRecord]

    public init(
        status: CompletionStatus,
        value: ResultValue? = nil,
        warnings: [TaskWarning] = [],
        failures: [TaskFailure] = [],
        missingCapabilities: [Capability] = [],
        sources: [SourceReference] = [],
        artifacts: [ArtifactID] = [],
        effects: [EffectRecord] = []
    ) {
        self.status = status
        self.value = value
        self.warnings = warnings
        self.failures = failures
        self.missingCapabilities = missingCapabilities
        self.sources = sources
        self.artifacts = artifacts
        self.effects = effects
    }

    public static func completed(_ value: ResultValue?, sources: [SourceReference] = [], warnings: [TaskWarning] = []) -> TaskResult {
        TaskResult(status: .completed, value: value, warnings: warnings, sources: sources)
    }

    public static func failed(_ failure: TaskFailure, effects: [EffectRecord] = []) -> TaskResult {
        TaskResult(status: .failed, failures: [failure], effects: effects)
    }

    public static func cancelled(effects: [EffectRecord] = []) -> TaskResult {
        TaskResult(status: .cancelled, effects: effects)
    }

    /// A value or artifact exists that is useful to the requester.
    public var hasUsefulOutput: Bool { value != nil || !artifacts.isEmpty }
}
