import Foundation

/// A runtime capability whose availability is detected rather than assumed (spec §5.1).
public struct Capability: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }

    public static let localModel: Capability = "localModel"
    public static let files: Capability = "files"
    public static let text: Capability = "text"
    public static let shell: Capability = "shell"
    public static let git: Capability = "git"
    public static let search: Capability = "search"
    public static let http: Capability = "http"
    public static let browser: Capability = "browser"
    /// Facts about this computer, the clock and the locale; read from process and system metadata only.
    public static let system: Capability = "system"
}

/// Independent availability state of one capability.
public enum CapabilityState: Hashable, Sendable, Codable {
    case available
    case unavailable(reason: String)
    case permissionRequired(reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// Coarse risk classification of a tool; effective risk comes from `ToolEffects`.
public enum ToolRisk: Int, Hashable, Sendable, Codable, Comparable {
    case readOnly = 0
    case localMutation
    case external
    case destructive
    case privileged

    public static func < (lhs: ToolRisk, rhs: ToolRisk) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Retry safety declared by a tool (spec §14).
public enum RetrySafety: String, Hashable, Sendable, Codable {
    /// Safe to repeat with identical results or no additional effect.
    case idempotent
    /// No effects; repeatable.
    case readOnly
    /// Must reconcile current state before any retry; never blindly repeated.
    case requiresReconciliation
}
