import Foundation
import Synchronization

/// A reference to content stored outside the prompt (spec §13). Resolved to selected content before generation.
public enum ContextReference: Hashable, Sendable, Codable {
    /// 1-based inclusive line range in an exact file snapshot.
    case fileSlice(FileSnapshotID, ClosedRange<Int>)
    case toolResult(ToolResultID)
    case artifact(ArtifactID)
    case taskResult(TaskID)
    case textChunk(ChunkID)
}

/// Content stored once and referenced by ID, bounded by a per-session byte quota (spec §13.1).
public final class ContentStore: Sendable {
    public struct Entry: Sendable {
        public var digest: String
        public var data: Data
        public var source: SourceReference?
    }

    public struct QuotaExceeded: Error, Sendable {
        public var quota: Int
        public var requested: Int
    }

    public static let defaultQuota = 32 << 20

    public let quota: Int
    private let state: Mutex<(entries: [ChunkID: Entry], byDigest: [String: ChunkID], bytes: Int)>

    public init(quota: Int = ContentStore.defaultQuota) {
        self.quota = quota
        state = Mutex(([:], [:], 0))
    }

    /// Stores content, deduplicating by digest. Throws if the quota would be exceeded.
    @discardableResult
    public func put(_ data: Data, source: SourceReference? = nil) throws -> ChunkID {
        let digest = ContentDigest.sha256(data)
        return try state.withLock { state in
            if let existing = state.byDigest[digest] { return existing }
            guard state.bytes + data.count <= quota else {
                throw QuotaExceeded(quota: quota, requested: data.count)
            }
            let id = ChunkID()
            state.entries[id] = Entry(digest: digest, data: data, source: source)
            state.byDigest[digest] = id
            state.bytes += data.count
            return id
        }
    }

    public func get(_ id: ChunkID) -> Entry? {
        state.withLock { $0.entries[id] }
    }

    public var usedBytes: Int { state.withLock { $0.bytes } }
}
