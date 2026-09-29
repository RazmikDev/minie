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
        self.pathScopes = pathScopes.map(CanonicalPath.standardized)
        self.hostScopes = hostScopes.map { $0.lowercased() }
        self.exactArguments = exactArguments
        self.lifetime = lifetime
        self.createdAt = createdAt
    }

    /// Builds the grant a decision creates. Pure reads approved beyond "once" cover reading the folder
    /// (see `readScope`) by any read-only tool; pure retrieval covers the same tool on those hosts (see
    /// `hostScope`); everything else stays bound to the exact tool and arguments.
    public static func covering(_ request: PermissionRequest, lifetime: GrantLifetime) -> PermissionGrant {
        if lifetime != .once, let folders = readScope(request) {
            return PermissionGrant(toolName: "*", effects: .localRead, pathScopes: folders, lifetime: lifetime)
        }
        if lifetime != .once, let hosts = hostScope(request) {
            return PermissionGrant(toolName: request.toolName, effects: .externalRetrieval, hostScopes: hosts, lifetime: lifetime)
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

    /// For a request whose only effect is retrieval from known hosts (fetching a page): the hosts a session or
    /// persistent grant covers, so reading a second page of the same site does not ask again. Nil otherwise.
    public static func hostScope(_ request: PermissionRequest) -> [String]? {
        guard request.effects.effects == .externalRetrieval, !request.effects.isUnknown, !request.effects.hosts.isEmpty else { return nil }
        return request.effects.hosts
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
    /// Component-wise prefix check on standardized paths: `/a/b` contains `/a/b/c` but not `/a/bc`.
    public static func contains(_ scope: String, _ path: String) -> Bool {
        let scope = CanonicalPath.standardized(scope)
        let path = CanonicalPath.standardized(path)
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
