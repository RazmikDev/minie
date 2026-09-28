import Foundation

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
