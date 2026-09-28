import Foundation

public enum GrantLifetime: String, Hashable, Sendable, Codable, CaseIterable {
    case once, session, persistent
}

/// A request shown to the user (or answered by existing grants) before an effectful invocation.
public struct PermissionRequest: Hashable, Sendable, Codable {
    public var id: PermissionRequestID
    public var sessionID: SessionID
    public var taskID: TaskID
    public var toolName: String
    public var effects: ToolEffects
    /// Normalized argument summary used for display and narrow grant matching.
    public var normalizedArguments: String
    /// Human-readable description of exactly what will happen.
    public var summary: String
    public var allowedLifetimes: [GrantLifetime]
    /// The full text the user is approving when the arguments summary cannot show it (a new file's content).
    public var preview: String?

    public init(
        id: PermissionRequestID = PermissionRequestID(),
        sessionID: SessionID,
        taskID: TaskID,
        toolName: String,
        effects: ToolEffects,
        normalizedArguments: String,
        summary: String,
        allowedLifetimes: [GrantLifetime],
        preview: String? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.taskID = taskID
        self.toolName = toolName
        self.effects = effects
        self.normalizedArguments = normalizedArguments
        self.summary = summary
        self.allowedLifetimes = allowedLifetimes
        self.preview = preview
    }
}

public enum PermissionDecision: Hashable, Sendable, Codable {
    case allow(GrantLifetime)
    case deny

    // Wire format: {"decision": "allow", "lifetime": "session"} or {"decision": "deny"}.
    private enum CodingKeys: String, CodingKey { case decision, lifetime }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if try container.decode(String.self, forKey: .decision) == "allow" {
            self = .allow(try container.decode(GrantLifetime.self, forKey: .lifetime))
        } else {
            self = .deny
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .allow(let lifetime):
            try container.encode("allow", forKey: .decision)
            try container.encode(lifetime, forKey: .lifetime)
        case .deny:
            try container.encode("deny", forKey: .decision)
        }
    }
}

/// Authorization for a specific tool, effects, scope and lifetime (spec §19).
public struct PermissionGrant: Hashable, Sendable, Codable {
    public var id: GrantID
    /// Tool name or `"*"` for any tool.
    public var toolName: String
    public var effects: EffectSet
    /// Path prefixes (canonical) covered. Empty means the grant covers no paths.
    public var pathScopes: [String]
    /// Hosts covered; `*.example.com` matches subdomains. Empty means no hosts.
    public var hostScopes: [String]
    /// If set, the grant only covers this exact normalized argument string.
    public var exactArguments: String?
    public var lifetime: GrantLifetime
    public var createdAt: Date

    public init(
        id: GrantID = GrantID(),
        toolName: String,
        effects: EffectSet,
        pathScopes: [String] = [],
        hostScopes: [String] = [],
        exactArguments: String? = nil,
        lifetime: GrantLifetime,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.toolName = toolName
        self.effects = effects
        self.pathScopes = pathScopes.map(PathScope.canonical)
        self.hostScopes = hostScopes.map { $0.lowercased() }
        self.exactArguments = exactArguments
        self.lifetime = lifetime
        self.createdAt = createdAt
    }

    /// Builds the grant a decision creates. Pure reads approved beyond "once" cover reading the folder
    /// (see `readScope`) by any read-only tool; everything else stays bound to the exact tool and arguments.
    public static func covering(_ request: PermissionRequest, lifetime: GrantLifetime) -> PermissionGrant {
        if lifetime != .once, let folders = readScope(request) {
            return PermissionGrant(toolName: "*", effects: .localRead, pathScopes: folders, lifetime: lifetime)
        }
        return PermissionGrant(
            toolName: request.toolName,
            effects: request.effects.effects,
            pathScopes: request.effects.paths,
            hostScopes: request.effects.hosts,
            exactArguments: lifetime == .persistent ? nil : request.normalizedArguments,
            lifetime: lifetime
        )
    }

    /// For a request whose only effect is a local read: the folders a session/persistent grant would cover
    /// (a folder itself, or a file's parent folder). Nil for anything else.
    public static func readScope(_ request: PermissionRequest) -> [String]? {
        guard request.effects.effects == .localRead, !request.effects.isUnknown, !request.effects.paths.isEmpty else { return nil }
        return request.effects.paths.map { path in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            return exists && isDirectory.boolValue ? path : (path as NSString).deletingLastPathComponent
        }
    }

    func covers(_ request: PermissionRequest) -> Bool {
        guard toolName == "*" || toolName == request.toolName else { return false }
        guard effects.isSuperset(of: request.effects.effects) else { return false }
        if let exactArguments, exactArguments != request.normalizedArguments { return false }
        for path in request.effects.paths where !pathScopes.contains(where: { PathScope.contains($0, path) }) {
            return false
        }
        for host in request.effects.hosts where !hostScopes.contains(where: { HostScope.matches($0, host) }) {
            return false
        }
        return true
    }
}

public enum PathScope {
    /// Standardizes a path without resolving symlinks. Tools must resolve symlinks before computing effects.
    public static func canonical(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        return standardized.count > 1 && standardized.hasSuffix("/") ? String(standardized.dropLast()) : standardized
    }

    /// Component-wise prefix check: `/a/b` contains `/a/b/c` but not `/a/bc`.
    public static func contains(_ scope: String, _ path: String) -> Bool {
        let scope = canonical(scope)
        let path = canonical(path)
        if scope == "/" { return path.hasPrefix("/") }
        return path == scope || path.hasPrefix(scope + "/")
    }
}

public enum HostScope {
    public static func matches(_ pattern: String, _ host: String) -> Bool {
        let pattern = pattern.lowercased()
        let host = host.lowercased()
        if pattern == "*" { return true }
        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(1))
            return host.hasSuffix(suffix) || host == String(pattern.dropFirst(2))
        }
        return pattern == host
    }
}

/// Outcome of evaluating a request against policy and grants.
public enum PermissionEvaluation: Hashable, Sendable {
    case allow(grant: GrantID?)
    case deny(TaskFailure)
    case ask
}

/// Deterministic permission evaluation (spec §19). The model cannot alter this order or create grants.
///
/// Order: platform availability → hard policy prohibitions → canonical effects → existing grant → ask.
public struct PermissionEngine: Sendable {
    public init() {}

    public func evaluate(
        _ request: PermissionRequest,
        policy: SessionPolicy,
        grants: [PermissionGrant],
        platformDenial: String? = nil
    ) -> PermissionEvaluation {
        if let platformDenial {
            return .deny(TaskFailure(.permissionDenied, platformDenial, details: ["reason": "platform"]))
        }
        if let prohibition = hardProhibition(request, policy: policy) {
            return .deny(prohibition)
        }
        let effects = request.effects.effects
        if effects.isEmpty {
            return .allow(grant: nil)
        }
        // Local reads inside the selected workspace are allowed by default.
        if effects == .localRead, !request.effects.paths.isEmpty,
           request.effects.paths.allSatisfy({ path in policy.workspaceRoots.contains { PathScope.contains($0, path) } })
        {
            return .allow(grant: nil)
        }
        // Retrieval to the search provider is pre-authorized by the search-only preset.
        if effects == .externalRetrieval, case .searchProviderOnly = policy.network.scope,
           policy.network.consent != .ask, let provider = policy.searchProviderHost,
           !request.effects.hosts.isEmpty, request.effects.hosts.allSatisfy({ $0 == provider })
        {
            return .allow(grant: nil)
        }
        if effects == .externalRetrieval, policy.network.consent != .ask, !request.effects.hosts.isEmpty,
           case .approvedDomains = policy.network.scope
        {
            return .allow(grant: nil)
        }
        if effects == .externalRetrieval, policy.network.consent != .ask, !request.effects.hosts.isEmpty,
           case .any = policy.network.scope
        {
            return .allow(grant: nil)
        }
        if let grant = grants.first(where: { $0.covers(request) }) {
            return .allow(grant: grant.id)
        }
        return .ask
    }

    func hardProhibition(_ request: PermissionRequest, policy: SessionPolicy) -> TaskFailure? {
        let effects = request.effects.effects
        if policy.offline, !effects.isDisjoint(with: [.externalRetrieval, .externalMutation]) || !request.effects.hosts.isEmpty {
            return TaskFailure(.permissionDenied, "Network access is disabled in offline mode.", details: ["policy": "offline"])
        }
        if policy.offline || policy.readOnly, effects.contains(.privilegedExecution) {
            let mode = policy.offline ? "offline" : "read-only"
            return TaskFailure(
                .permissionDenied,
                "Arbitrary execution is blocked in \(mode) mode because its effects cannot be confined.",
                details: ["policy": mode]
            )
        }
        if policy.readOnly, !effects.isDisjoint(with: [.localMutation, .externalMutation, .destructive]) {
            return TaskFailure(.permissionDenied, "Changes are disabled in read-only mode.", details: ["policy": "readOnly"])
        }
        if !request.effects.hosts.isEmpty || !effects.isDisjoint(with: .network) {
            switch policy.network.scope {
            case .none:
                return TaskFailure(.permissionDenied, "Network access is disabled by policy.", details: ["policy": "network"])
            case .searchProviderOnly:
                let provider = policy.searchProviderHost
                if request.effects.hosts.isEmpty || request.effects.hosts.contains(where: { $0 != provider }) {
                    return TaskFailure(
                        .permissionDenied,
                        "Only the configured search provider may be contacted in search-only mode.",
                        details: ["policy": "searchProviderOnly"]
                    )
                }
            case .approvedDomains(let domains):
                if request.effects.hosts.contains(where: { host in !domains.contains { HostScope.matches($0, host) } }) {
                    return TaskFailure(.permissionDenied, "Destination is outside the approved domains.", details: ["policy": "approvedDomains"])
                }
            case .any:
                break
            }
        }
        return nil
    }
}

/// Collects a user decision. CLI and app implement this; UI code never evaluates policy itself.
public protocol PermissionPrompter: Sendable {
    func decide(_ request: PermissionRequest) async -> PermissionDecision
}
