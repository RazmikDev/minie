import Foundation
import SQLite3
import Synchronization

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct StorageError: Error, Sendable, CustomStringConvertible {
    public var message: String
    public var code: Int32
    public var description: String { "SQLite error \(code): \(message)" }
}

public enum SQLValue: Sendable, Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    public var text: String? {
        if case .text(let value) = self { return value }
        return nil
    }

    public var integer: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }

    public var real: Double? {
        switch self {
        case .real(let value): value
        case .integer(let value): Double(value)
        default: nil
        }
    }
}

/// Minimal serialized SQLite wrapper over the system library. One connection, guarded by a mutex.
public final class SQLiteDatabase: Sendable {
    private struct Handle: @unchecked Sendable { let pointer: OpaquePointer }
    private let handle: Mutex<Handle>
    public let path: String

    public init(path: String) throws {
        self.path = path
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &pointer, flags, nil)
        guard status == SQLITE_OK, let pointer else {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open database"
            if let pointer { sqlite3_close(pointer) }
            throw StorageError(message: message, code: status)
        }
        sqlite3_busy_timeout(pointer, 5_000)
        handle = Mutex(Handle(pointer: pointer))
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA synchronous=NORMAL")
    }

    deinit {
        handle.withLock { _ = sqlite3_close_v2($0.pointer) }
    }

    public func execute(_ sql: String) throws {
        try withConnection { try $0.execute(sql) }
    }

    @discardableResult
    public func run(_ sql: String, _ parameters: [SQLValue] = []) throws -> Int {
        try withConnection { try $0.run(sql, parameters) }
    }

    public func query(_ sql: String, _ parameters: [SQLValue] = []) throws -> [[SQLValue]] {
        try withConnection { try $0.query(sql, parameters) }
    }

    /// Runs `body` inside an IMMEDIATE transaction, holding the connection for its duration, so writers in this
    /// process and in other processes serialize.
    public func transaction<T>(_ body: (Connection) throws -> T) throws -> T {
        try withConnection { connection in
            try connection.execute("BEGIN IMMEDIATE")
            do {
                let value = try body(connection)
                try connection.execute("COMMIT")
                return value
            } catch {
                try? connection.execute("ROLLBACK")
                throw error
            }
        }
    }

    private func withConnection<T>(_ body: (Connection) throws -> T) throws -> T {
        try handle.withLock { try body(Connection(db: $0.pointer)) }
    }

    /// A borrowed connection. Valid only inside the closure it was passed to; do not store it.
    public struct Connection {
        let db: OpaquePointer

        public func execute(_ sql: String) throws {
            var error: UnsafeMutablePointer<CChar>?
            let status = sqlite3_exec(db, sql, nil, nil, &error)
            if status != SQLITE_OK {
                let message = error.map { String(cString: $0) } ?? "unknown error"
                sqlite3_free(error)
                throw StorageError(message: message, code: status)
            }
        }

        @discardableResult
        public func run(_ sql: String, _ parameters: [SQLValue] = []) throws -> Int {
            let statement = try SQLiteDatabase.prepare(db, sql, parameters)
            defer { sqlite3_finalize(statement) }
            let status = sqlite3_step(statement)
            guard status == SQLITE_DONE || status == SQLITE_ROW else {
                throw StorageError(message: String(cString: sqlite3_errmsg(db)), code: status)
            }
            return Int(sqlite3_changes(db))
        }

        public func query(_ sql: String, _ parameters: [SQLValue] = []) throws -> [[SQLValue]] {
            let statement = try SQLiteDatabase.prepare(db, sql, parameters)
            defer { sqlite3_finalize(statement) }
            var rows: [[SQLValue]] = []
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else {
                    throw StorageError(message: String(cString: sqlite3_errmsg(db)), code: status)
                }
                let count = sqlite3_column_count(statement)
                rows.append((0 ..< count).map { SQLiteDatabase.column(statement, $0) })
            }
            return rows
        }
    }

    fileprivate static func prepare(_ db: OpaquePointer, _ sql: String, _ parameters: [SQLValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else {
            throw StorageError(message: String(cString: sqlite3_errmsg(db)), code: status)
        }
        for (offset, parameter) in parameters.enumerated() {
            let index = Int32(offset + 1)
            switch parameter {
            case .null: sqlite3_bind_null(statement, index)
            case .integer(let value): sqlite3_bind_int64(statement, index, value)
            case .real(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
            case .blob(let value):
                _ = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
                }
            }
        }
        return statement
    }

    fileprivate static func column(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(statement, index)))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }
}
