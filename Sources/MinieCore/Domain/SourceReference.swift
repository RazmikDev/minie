import CryptoKit
import Foundation

/// Identity, locator, retrieval time and immutable revision of a source (spec §13).
public struct SourceReference: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case file, git, http, search, tool, artifact, conversation
    }

    public var kind: Kind
    /// Path, URL, repository object, or tool name.
    public var identity: String
    /// Line range, byte range, anchor, or similar locator inside the identity.
    public var locator: String?
    public var retrievedAt: Date?
    /// Content digest or immutable revision (Git object ID, snapshot digest).
    public var revision: String?
    public var title: String?

    public init(kind: Kind, identity: String, locator: String? = nil, retrievedAt: Date? = nil, revision: String? = nil, title: String? = nil) {
        self.kind = kind
        self.identity = identity
        self.locator = locator
        self.retrievedAt = retrievedAt
        self.revision = revision
        self.title = title
    }

    public static func file(path: String, lines: ClosedRange<Int>? = nil, digest: String, retrievedAt: Date = Date()) -> SourceReference {
        SourceReference(
            kind: .file,
            identity: path,
            locator: lines.map { "L\($0.lowerBound)-L\($0.upperBound)" },
            retrievedAt: retrievedAt,
            revision: digest
        )
    }
}

/// Distinguishes observed facts, model inferences and unresolved assumptions (spec §13).
public enum FactKind: String, Hashable, Sendable, Codable {
    case observed, inferred, assumption
}

public struct Fact: Hashable, Sendable, Codable {
    public var kind: FactKind
    public var statement: String
    public var sources: [SourceReference]

    public init(kind: FactKind, statement: String, sources: [SourceReference]) {
        self.kind = kind
        self.statement = statement
        self.sources = sources
    }
}

public enum ContentDigest {
    public static func sha256(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(_ string: String) -> String {
        sha256(Data(string.utf8))
    }
}
