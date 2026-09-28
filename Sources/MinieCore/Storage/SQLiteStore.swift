import Darwin
import Foundation

/// Another process holds the conversation's ownership lease (spec §10.1).
public struct LeaseConflict: Error, Sendable, Equatable {
    public var conversationID: ConversationID
    public var owner: String
    public var expiresAt: Date
}

/// Saved history reached its configured limit. The user must prune/export or continue temporarily.
public struct StorageQuotaExceeded: Error, Sendable, Equatable {
    public var limit: Int
}

public struct ConversationLease: Sendable, Equatable {
    public var conversationID: ConversationID
    public var owner: String
    public var expiresAt: Date
}

/// Local SQLite store for saved conversations, session results, grants and ownership leases (spec §10.1).
public final class SQLiteStore: SessionStore, GrantStore, Sendable {
    public static let schemaVersion = 1

    public let database: SQLiteDatabase
    /// Maximum number of saved messages across all conversations.
    public let messageLimit: Int
    private let isOwnerAlive: @Sendable (String) -> Bool

    public init(path: String, messageLimit: Int = 50_000, isOwnerAlive: (@Sendable (String) -> Bool)? = nil) throws {
        database = try SQLiteDatabase(path: path)
        self.messageLimit = messageLimit
        self.isOwnerAlive = isOwnerAlive ?? SQLiteStore.processIsAlive
        try migrate()
    }

    /// Default store location: `~/Library/Application Support/Minie/minie.sqlite`.
    public static func defaultURL() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = base.appending(path: "Minie", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "minie.sqlite")
    }

    // MARK: Migrations

    private static let migrations: [Int: String] = [
        1: """
        CREATE TABLE conversations(
            id TEXT PRIMARY KEY, title TEXT NOT NULL, persistence TEXT NOT NULL,
            created_at REAL NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE messages(
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            session_id TEXT, role TEXT NOT NULL, text TEXT NOT NULL, created_at REAL NOT NULL);
        CREATE INDEX messages_by_conversation ON messages(conversation_id, created_at);
        CREATE TABLE facts(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            kind TEXT NOT NULL, statement TEXT NOT NULL, sources_json TEXT NOT NULL, created_at REAL NOT NULL);
        CREATE TABLE sessions(
            id TEXT PRIMARY KEY, conversation_id TEXT, request_json TEXT NOT NULL, owner TEXT NOT NULL,
            state TEXT NOT NULL, started_at REAL NOT NULL, finished_at REAL, result_json TEXT);
        CREATE INDEX sessions_by_state ON sessions(state);
        CREATE TABLE artifacts(
            id TEXT PRIMARY KEY, session_id TEXT NOT NULL, json TEXT NOT NULL, path TEXT, exported INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE grants(id TEXT PRIMARY KEY, json TEXT NOT NULL, created_at REAL NOT NULL);
        CREATE TABLE leases(conversation_id TEXT PRIMARY KEY, owner TEXT NOT NULL, expires_at REAL NOT NULL);
        """,
    ]

    private func migrate() throws {
        try database.transaction { db in
            try db.execute("CREATE TABLE IF NOT EXISTS schema_migrations(version INTEGER PRIMARY KEY, applied_at REAL NOT NULL)")
            let applied = Set(try db.query("SELECT version FROM schema_migrations").compactMap { $0[0].integer.map(Int.init) })
            for version in Self.migrations.keys.sorted() where !applied.contains(version) {
                try db.execute(Self.migrations[version]!)
                try db.run("INSERT INTO schema_migrations(version, applied_at) VALUES (?, ?)", [.integer(Int64(version)), .real(Date().timeIntervalSince1970)])
            }
        }
    }

    public func appliedSchemaVersion() throws -> Int {
        Int(try database.query("SELECT MAX(version) FROM schema_migrations").first?[0].integer ?? 0)
    }

    // MARK: Conversations

    public func saveConversation(_ conversation: Conversation) throws {
        precondition(conversation.persistence == .saved, "Temporary conversations are never persisted.")
        try database.run(
            """
            INSERT INTO conversations(id, title, persistence, created_at, updated_at) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at
            """,
            [.text(conversation.id.description), .text(conversation.title), .text(conversation.persistence.rawValue),
             .real(conversation.createdAt.timeIntervalSince1970), .real(conversation.updatedAt.timeIntervalSince1970)]
        )
    }

    public func conversations() throws -> [Conversation] {
        try database.query("SELECT id, title, persistence, created_at, updated_at FROM conversations ORDER BY updated_at DESC").compactMap { row in
            guard let id = row[0].text.flatMap(ConversationID.init(string:)), let title = row[1].text,
                  let persistence = row[2].text.flatMap(Conversation.Persistence.init(rawValue:)),
                  let created = row[3].real, let updated = row[4].real else { return nil }
            return Conversation(id: id, title: title, persistence: persistence,
                                createdAt: Date(timeIntervalSince1970: created), updatedAt: Date(timeIntervalSince1970: updated))
        }
    }

    public func deleteConversation(_ id: ConversationID) throws {
        try database.run("DELETE FROM conversations WHERE id = ?", [.text(id.description)])
    }

    /// Appends a message. Requires the caller to hold the conversation lease.
    public func appendMessage(_ message: ConversationMessage, owner: String) throws {
        try database.transaction { db in
            try Self.requireLease(db, message.conversationID, owner: owner)
            let count = try db.query("SELECT COUNT(*) FROM messages").first?[0].integer ?? 0
            guard count < messageLimit else { throw StorageQuotaExceeded(limit: messageLimit) }
            try db.run(
                "INSERT INTO messages(id, conversation_id, session_id, role, text, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                [.text(message.id.uuidString), .text(message.conversationID.description),
                 message.sessionID.map { .text($0.description) } ?? .null, .text(message.role.rawValue),
                 .text(message.text), .real(message.createdAt.timeIntervalSince1970)]
            )
            try db.run("UPDATE conversations SET updated_at = ? WHERE id = ?", [.real(Date().timeIntervalSince1970), .text(message.conversationID.description)])
        }
    }

    public func messages(in conversationID: ConversationID) throws -> [ConversationMessage] {
        try database.query(
            "SELECT id, session_id, role, text, created_at FROM messages WHERE conversation_id = ? ORDER BY created_at, rowid",
            [.text(conversationID.description)]
        ).compactMap { row in
            guard let id = row[0].text.flatMap(UUID.init(uuidString:)),
                  let role = row[2].text.flatMap(ConversationMessage.Role.init(rawValue:)),
                  let text = row[3].text, let created = row[4].real else { return nil }
            return ConversationMessage(id: id, conversationID: conversationID, sessionID: row[1].text.flatMap(SessionID.init(string:)),
                                       role: role, text: text, createdAt: Date(timeIntervalSince1970: created))
        }
    }

    public func saveFact(_ fact: Fact, conversationID: ConversationID, owner: String) throws {
        try database.transaction { db in
            try Self.requireLease(db, conversationID, owner: owner)
            try db.run(
                "INSERT INTO facts(conversation_id, kind, statement, sources_json, created_at) VALUES (?, ?, ?, ?, ?)",
                [.text(conversationID.description), .text(fact.kind.rawValue), .text(fact.statement),
                 .text(try Self.json(fact.sources)), .real(Date().timeIntervalSince1970)]
            )
        }
    }

    public func facts(in conversationID: ConversationID) throws -> [Fact] {
        try database.query("SELECT kind, statement, sources_json FROM facts WHERE conversation_id = ? ORDER BY id", [.text(conversationID.description)]).compactMap { row in
            guard let kind = row[0].text.flatMap(FactKind.init(rawValue:)), let statement = row[1].text, let sources = row[2].text else { return nil }
            return Fact(kind: kind, statement: statement, sources: (try? Self.decode([SourceReference].self, sources)) ?? [])
        }
    }

    /// Conversation reset: clears task facts used for model context. Visible history is untouched.
    public func clearFacts(in conversationID: ConversationID, owner: String) throws {
        try database.transaction { db in
            try Self.requireLease(db, conversationID, owner: owner)
            try db.run("DELETE FROM facts WHERE conversation_id = ?", [.text(conversationID.description)])
        }
    }

    // MARK: Leases

    /// Acquires or renews the per-conversation ownership lease. Expired leases of crashed owners are recovered.
    @discardableResult
    public func acquireLease(_ conversationID: ConversationID, owner: String, duration: TimeInterval = 60) throws -> ConversationLease {
        try database.transaction { db in
            let now = Date().timeIntervalSince1970
            if let row = try db.query("SELECT owner, expires_at FROM leases WHERE conversation_id = ?", [.text(conversationID.description)]).first,
               let holder = row[0].text, let expires = row[1].real, holder != owner, expires > now, isOwnerAlive(holder)
            {
                throw LeaseConflict(conversationID: conversationID, owner: holder, expiresAt: Date(timeIntervalSince1970: expires))
            }
            let expiresAt = now + duration
            try db.run(
                """
                INSERT INTO leases(conversation_id, owner, expires_at) VALUES (?, ?, ?)
                ON CONFLICT(conversation_id) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
                """,
                [.text(conversationID.description), .text(owner), .real(expiresAt)]
            )
            return ConversationLease(conversationID: conversationID, owner: owner, expiresAt: Date(timeIntervalSince1970: expiresAt))
        }
    }

    public func releaseLease(_ conversationID: ConversationID, owner: String) throws {
        try database.run("DELETE FROM leases WHERE conversation_id = ? AND owner = ?", [.text(conversationID.description), .text(owner)])
    }

    public func leaseHolder(_ conversationID: ConversationID) throws -> ConversationLease? {
        guard let row = try database.query("SELECT owner, expires_at FROM leases WHERE conversation_id = ?", [.text(conversationID.description)]).first,
              let owner = row[0].text, let expires = row[1].real, expires > Date().timeIntervalSince1970 else { return nil }
        return ConversationLease(conversationID: conversationID, owner: owner, expiresAt: Date(timeIntervalSince1970: expires))
    }

    private static func requireLease(_ db: SQLiteDatabase.Connection, _ conversationID: ConversationID, owner: String) throws {
        let row = try db.query("SELECT owner, expires_at FROM leases WHERE conversation_id = ?", [.text(conversationID.description)]).first
        guard let holder = row?[0].text, let expires = row?[1].real, holder == owner, expires > Date().timeIntervalSince1970 else {
            throw LeaseConflict(
                conversationID: conversationID,
                owner: row?[0].text ?? "",
                expiresAt: Date(timeIntervalSince1970: row?[1].real ?? 0)
            )
        }
    }

    // MARK: SessionStore

    public func recordSessionStarted(_ sessionID: SessionID, request: SessionRequest, owner: String) throws {
        try database.run(
            "INSERT OR IGNORE INTO sessions(id, conversation_id, request_json, owner, state, started_at) VALUES (?, ?, ?, ?, 'running', ?)",
            [.text(sessionID.description), request.conversationID.map { .text($0.description) } ?? .null,
             .text(try Self.json(request)), .text(owner), .real(Date().timeIntervalSince1970)]
        )
    }

    public func recordSessionFinished(_ result: SessionResult) throws {
        // Idempotent: only the first terminal result is kept.
        try database.run(
            """
            INSERT INTO sessions(id, conversation_id, request_json, owner, state, started_at, finished_at, result_json)
            VALUES (?, ?, '{}', '', 'finished', ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET state = 'finished', finished_at = excluded.finished_at, result_json = excluded.result_json
            WHERE sessions.result_json IS NULL
            """,
            [.text(result.sessionID.description), result.conversationID.map { .text($0.description) } ?? .null,
             .real(Date().timeIntervalSince1970), .real(Date().timeIntervalSince1970), .text(try Self.json(result))]
        )
    }

    public func sessionResult(_ sessionID: SessionID) throws -> SessionResult? {
        guard let json = try database.query("SELECT result_json FROM sessions WHERE id = ?", [.text(sessionID.description)]).first?[0].text else {
            return nil
        }
        return try Self.decode(SessionResult.self, json)
    }

    public func sessionState(_ sessionID: SessionID) throws -> String? {
        try database.query("SELECT state FROM sessions WHERE id = ?", [.text(sessionID.description)]).first?[0].text
    }

    /// Marks sessions left running by owners that are no longer alive as interrupted (spec §10.1).
    ///
    /// Recovery never reruns tools or resumes side effects; it records a failed `interrupted` result.
    @discardableResult
    public func recoverInterruptedSessions() throws -> [SessionID] {
        try database.transaction { db in
            let rows = try db.query("SELECT id, conversation_id, owner FROM sessions WHERE state = 'running'")
            var recovered: [SessionID] = []
            for row in rows {
                guard let id = row[0].text.flatMap(SessionID.init(string:)), let owner = row[2].text, !isOwnerAlive(owner) else { continue }
                let failure = TaskFailure(.interrupted, "The session was interrupted before it finished; no work was resumed.")
                let result = SessionResult(
                    sessionID: id,
                    conversationID: row[1].text.flatMap(ConversationID.init(string:)),
                    root: .failed(failure),
                    usage: BudgetUsage(),
                    taskCount: 0
                )
                try db.run(
                    "UPDATE sessions SET state = 'interrupted', finished_at = ?, result_json = ? WHERE id = ? AND result_json IS NULL",
                    [.real(Date().timeIntervalSince1970), .text(try Self.json(result)), .text(id.description)]
                )
                recovered.append(id)
            }
            return recovered
        }
    }

    // MARK: GrantStore

    public func persistentGrants() throws -> [PermissionGrant] {
        try database.query("SELECT json FROM grants ORDER BY created_at").compactMap { row in
            row[0].text.flatMap { try? Self.decode(PermissionGrant.self, $0) }
        }
    }

    public func saveGrant(_ grant: PermissionGrant) throws {
        precondition(grant.lifetime == .persistent, "Only persistent grants are stored.")
        try database.run(
            "INSERT OR REPLACE INTO grants(id, json, created_at) VALUES (?, ?, ?)",
            [.text(grant.id.description), .text(try Self.json(grant)), .real(grant.createdAt.timeIntervalSince1970)]
        )
    }

    public func revokeGrant(_ id: GrantID) throws {
        try database.run("DELETE FROM grants WHERE id = ?", [.text(id.description)])
    }

    // MARK: Artifacts

    public func saveArtifact(_ artifact: Artifact, path: String?) throws {
        try database.run(
            "INSERT OR REPLACE INTO artifacts(id, session_id, json, path, exported) VALUES (?, ?, ?, ?, ?)",
            [.text(artifact.id.description), .text(artifact.sessionID.description), .text(try Self.json(artifact)),
             path.map { .text($0) } ?? .null, .integer(artifact.exported ? 1 : 0)]
        )
    }

    public func artifacts(in sessionID: SessionID) throws -> [Artifact] {
        try database.query("SELECT json FROM artifacts WHERE session_id = ?", [.text(sessionID.description)]).compactMap { row in
            row[0].text.flatMap { try? Self.decode(Artifact.self, $0) }
        }
    }

    // MARK: Helpers

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// Owner IDs of the form `pid-<n>` are checked with `kill(pid, 0)`; unknown formats are assumed alive.
    public static let processIsAlive: @Sendable (String) -> Bool = { owner in
        guard owner.hasPrefix("pid-"), let pid = Int32(owner.dropFirst(4)) else { return true }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
