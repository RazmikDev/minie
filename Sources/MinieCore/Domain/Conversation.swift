import Foundation

/// User-visible multi-turn history; contains zero or more sessions (spec §9).
public struct Conversation: Hashable, Sendable, Codable {
    public enum Persistence: String, Hashable, Sendable, Codable {
        case temporary, saved
    }

    public var id: ConversationID
    public var title: String
    public var persistence: Persistence
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: ConversationID = ConversationID(), title: String, persistence: Persistence, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.persistence = persistence
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct ConversationMessage: Hashable, Sendable, Codable {
    public enum Role: String, Hashable, Sendable, Codable {
        case user, assistant, system
    }

    public var id: UUID
    public var conversationID: ConversationID
    public var sessionID: SessionID?
    public var role: Role
    public var text: String
    public var createdAt: Date

    public init(id: UUID = UUID(), conversationID: ConversationID, sessionID: SessionID?, role: Role, text: String, createdAt: Date = Date()) {
        self.id = id
        self.conversationID = conversationID
        self.sessionID = sessionID
        self.role = role
        self.text = text
        self.createdAt = createdAt
    }
}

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
