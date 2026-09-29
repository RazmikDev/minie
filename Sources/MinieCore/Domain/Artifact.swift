import Foundation

/// Generated or referenced file, patch, report, or structured value (spec §9).
public struct Artifact: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case file, patch, report, structured, command
    }

    public var id: ArtifactID
    public var sessionID: SessionID
    public var kind: Kind
    public var title: String
    public var mediaType: String
    public var byteCount: Int
    public var digest: String
    public var createdAt: Date
    /// Whether the user exported it; exported artifacts are never reclaimed.
    public var exported: Bool

    public init(id: ArtifactID = ArtifactID(), sessionID: SessionID, kind: Kind, title: String, mediaType: String, byteCount: Int, digest: String, createdAt: Date = Date(), exported: Bool = false) {
        self.id = id
        self.sessionID = sessionID
        self.kind = kind
        self.title = title
        self.mediaType = mediaType
        self.byteCount = byteCount
        self.digest = digest
        self.createdAt = createdAt
        self.exported = exported
    }
}
