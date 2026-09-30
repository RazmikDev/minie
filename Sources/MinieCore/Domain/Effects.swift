import Foundation

/// Independent effect dimensions (spec §19). An invocation may carry several.
public struct EffectSet: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let localRead = EffectSet(rawValue: 1 << 0)
    public static let localMutation = EffectSet(rawValue: 1 << 1)
    public static let externalRetrieval = EffectSet(rawValue: 1 << 2)
    public static let externalMutation = EffectSet(rawValue: 1 << 3)
    public static let destructive = EffectSet(rawValue: 1 << 4)
    public static let privilegedExecution = EffectSet(rawValue: 1 << 5)

    public static let none: EffectSet = []
    public static let mutating: EffectSet = [.localMutation, .externalMutation, .destructive, .privilegedExecution]

    public var isReadOnly: Bool { isDisjoint(with: .mutating) }

    public var names: [String] {
        var result: [String] = []
        if contains(.localRead) { result.append("localRead") }
        if contains(.localMutation) { result.append("localMutation") }
        if contains(.externalRetrieval) { result.append("externalRetrieval") }
        if contains(.externalMutation) { result.append("externalMutation") }
        if contains(.destructive) { result.append("destructive") }
        if contains(.privilegedExecution) { result.append("privilegedExecution") }
        return result
    }
}

/// Effective effects computed from validated arguments, resolved paths/hosts, and execution mode (spec §14).
public struct ToolEffects: Hashable, Sendable, Codable {
    public var effects: EffectSet
    /// Canonical file-system paths the invocation touches.
    public var paths: [String]
    /// Lowercased destination hosts the invocation contacts.
    public var hosts: [String]
    /// Effects could not be determined; treated as privileged execution.
    public var isUnknown: Bool
    /// Why the invocation is risky, in words the approval prompt shows ("deletes files", "contacts example.com").
    /// Not part of grant matching.
    @Default public var reasons: [String]
    /// The OS can cut the invocation off from the network (a command under the no-network sandbox), so offline mode
    /// may run it. Not part of grant matching.
    @Default public var networkConfinable: Bool

    public init(effects: EffectSet, paths: [String] = [], hosts: [String] = [], isUnknown: Bool = false, reasons: [String] = [], networkConfinable: Bool = false) {
        self.effects = isUnknown ? effects.union(.privilegedExecution) : effects
        self.paths = paths
        self.hosts = hosts.map { $0.lowercased() }
        self.isUnknown = isUnknown
        self.reasons = reasons
        self.networkConfinable = networkConfinable
    }

    public static let none = ToolEffects(effects: .none)

    public static func unknown(paths: [String] = [], hosts: [String] = [], reasons: [String] = [], networkConfinable: Bool = false) -> ToolEffects {
        ToolEffects(effects: .privilegedExecution, paths: paths, hosts: hosts, isUnknown: true, reasons: reasons, networkConfinable: networkConfinable)
    }
}

/// A record of an effect the runtime knows was, was not, or may have been applied.
public struct EffectRecord: Hashable, Sendable, Codable {
    public enum Outcome: String, Hashable, Sendable, Codable {
        case applied, notApplied, unknown
    }

    /// Distinguishes otherwise identical effects of separate invocations.
    public var id: UUID
    public var summary: String
    public var effects: EffectSet
    public var outcome: Outcome
    public var taskID: TaskID?
    public var toolName: String?
    public var paths: [String]

    public init(id: UUID = UUID(), summary: String, effects: EffectSet, outcome: Outcome, taskID: TaskID? = nil, toolName: String? = nil, paths: [String] = []) {
        self.id = id
        self.summary = summary
        self.effects = effects
        self.outcome = outcome
        self.taskID = taskID
        self.toolName = toolName
        self.paths = paths
    }
}
