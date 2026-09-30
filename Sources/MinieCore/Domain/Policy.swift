import Foundation

/// Which surface submitted the request.
public enum InterfaceKind: String, Hashable, Sendable, Codable {
    case cli, chat, app, test
}

/// Effective settings captured at session admission (spec §21). Can only be tightened mid-session.
public struct SessionPolicy: Hashable, Sendable, Codable {
    public var budget: ExecutionBudget
    /// No network access at all, the default; online, each site is asked for.
    public var offline: Bool
    public var readOnly: Bool
    /// Canonical paths of the explicitly selected workspace/documents.
    public var workspaceRoots: [String]
    /// Whether a person can be asked. Noninteractive sessions never wait for approval.
    public var interactive: Bool

    public init(
        budget: ExecutionBudget = .standard,
        offline: Bool = true,
        readOnly: Bool = false,
        workspaceRoots: [String] = [],
        interactive: Bool = true
    ) {
        self.budget = budget
        self.offline = offline
        self.readOnly = readOnly
        self.workspaceRoots = workspaceRoots
        self.interactive = interactive
    }
}
