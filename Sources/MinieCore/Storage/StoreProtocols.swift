import Foundation

/// Persists session lifecycle for saved conversations and crash recovery (spec §10.1).
public protocol SessionStore: Sendable {
    func recordSessionStarted(_ sessionID: SessionID, request: SessionRequest, owner: String) throws
    /// Idempotent: storing the same session result twice has no further effect.
    func recordSessionFinished(_ result: SessionResult) throws
    func sessionResult(_ sessionID: SessionID) throws -> SessionResult?
}

/// Persistent, revocable permission grants (spec §19).
public protocol GrantStore: Sendable {
    func persistentGrants() throws -> [PermissionGrant]
    func saveGrant(_ grant: PermissionGrant) throws
    func revokeGrant(_ id: GrantID) throws
}
