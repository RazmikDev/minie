import Foundation

/// Destination scope of network access (spec §15.5).
public enum NetworkScope: Hashable, Sendable, Codable {
    case none
    case searchProviderOnly
    case approvedDomains([String])
    case any
}

/// Consent mode for network access in scope.
public enum NetworkConsent: String, Hashable, Sendable, Codable {
    case ask, session, persistent
}

public struct NetworkPolicy: Hashable, Sendable, Codable {
    public var scope: NetworkScope
    public var consent: NetworkConsent

    public init(scope: NetworkScope, consent: NetworkConsent) {
        self.scope = scope
        self.consent = consent
    }

    // User-facing presets that preserve the Draft 0.1 choices.
    public static let offline = NetworkPolicy(scope: .none, consent: .ask)
    public static let askBeforeAccess = NetworkPolicy(scope: .any, consent: .ask)
    public static let searchOnly = NetworkPolicy(scope: .searchProviderOnly, consent: .session)
    public static func approvedDomainsOnly(_ domains: [String]) -> NetworkPolicy {
        NetworkPolicy(scope: .approvedDomains(domains.map { $0.lowercased() }), consent: .session)
    }
    public static let allowForSession = NetworkPolicy(scope: .any, consent: .session)
    public static let alwaysAllow = NetworkPolicy(scope: .any, consent: .persistent)
}

public enum ResourceProfile: String, Hashable, Sendable, Codable {
    case performance, balanced, batterySaver
}

/// Which surface submitted the request.
public enum InterfaceKind: String, Hashable, Sendable, Codable {
    case cli, chat, app, test
}

/// Effective settings captured at session admission (spec §21). Can only be tightened mid-session.
public struct SessionPolicy: Hashable, Sendable, Codable {
    public var profile: ExecutionProfile
    public var budget: ExecutionBudget
    public var network: NetworkPolicy
    public var offline: Bool
    public var readOnly: Bool
    public var resource: ResourceProfile
    /// Canonical paths of the explicitly selected workspace/documents.
    public var workspaceRoots: [String]
    /// Host of the configured search provider, used for `searchProviderOnly`.
    public var searchProviderHost: String?
    /// Whether a person can be asked. Noninteractive sessions never wait for approval.
    public var interactive: Bool

    public init(
        profile: ExecutionProfile = .standard,
        budget: ExecutionBudget? = nil,
        network: NetworkPolicy = .askBeforeAccess,
        offline: Bool = false,
        readOnly: Bool = false,
        resource: ResourceProfile = .balanced,
        workspaceRoots: [String] = [],
        searchProviderHost: String? = nil,
        interactive: Bool = true
    ) {
        self.profile = profile
        self.budget = budget ?? .profile(profile)
        self.network = offline ? .offline : network
        self.offline = offline
        self.readOnly = readOnly
        self.resource = resource
        self.workspaceRoots = workspaceRoots
        self.searchProviderHost = searchProviderHost?.lowercased()
        self.interactive = interactive
    }
}
