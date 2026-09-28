import Foundation

/// A typed UUID-backed identifier. `Tag` only distinguishes identifier kinds at compile time.
public struct Identifier<Tag>: Hashable, Sendable, Codable, CustomStringConvertible, Comparable {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init?(string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.rawValue = uuid
    }

    public var description: String { rawValue.uuidString.lowercased() }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.uuidString < rhs.rawValue.uuidString
    }
}

public enum ConversationTag {}
public enum SessionTag {}
public enum TaskTag {}
public enum ToolInvocationTag {}
public enum ToolResultTag {}
public enum ArtifactTag {}
public enum PermissionRequestTag {}
public enum GrantTag {}
public enum FileSnapshotTag {}
public enum ChunkTag {}

public typealias ConversationID = Identifier<ConversationTag>
public typealias SessionID = Identifier<SessionTag>
public typealias TaskID = Identifier<TaskTag>
public typealias ToolInvocationID = Identifier<ToolInvocationTag>
public typealias ToolResultID = Identifier<ToolResultTag>
public typealias ArtifactID = Identifier<ArtifactTag>
public typealias PermissionRequestID = Identifier<PermissionRequestTag>
public typealias GrantID = Identifier<GrantTag>
public typealias FileSnapshotID = Identifier<FileSnapshotTag>
public typealias ChunkID = Identifier<ChunkTag>
