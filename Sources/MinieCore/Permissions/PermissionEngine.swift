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
        if effects.contains(.privilegedExecution), policy.readOnly || (policy.offline && !request.effects.networkConfinable) {
            let mode = policy.readOnly ? "read-only" : "offline"
            return TaskFailure(
                .permissionDenied,
                "Arbitrary execution is blocked in \(mode) mode because its effects cannot be confined.",
                details: ["policy": mode]
            )
        }
        if policy.readOnly, !effects.isDisjoint(with: [.localMutation, .externalMutation, .destructive]) {
            return TaskFailure(.permissionDenied, "Changes are disabled in read-only mode.", details: ["policy": "readOnly"])
        }
        return nil
    }
}

/// Collects a user decision. CLI and app implement this; UI code never evaluates policy itself.
public protocol PermissionPrompter: Sendable {
    func decide(_ request: PermissionRequest) async -> PermissionDecision
}
