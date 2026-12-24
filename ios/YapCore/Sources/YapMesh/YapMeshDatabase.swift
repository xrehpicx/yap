import CryptoKit
import Foundation
import SQLite3
#if canImport(YapCore)
import YapCore
#endif

struct YapMeshDatabaseError: Error, Equatable { let code: Int32 }

/// Where the file is. Each platform has its own way of keeping a private one.
public protocol YapMeshFolderProviding: Sendable {
    /// Makes the folder and an empty file in it where there is none, closed to everybody else and out of
    /// backups, and says where the file is.
    func prepare() throws -> URL
    /// Whether there is a file, without making one.
    func exists() throws -> Bool
    /// The folder for the files of attachments, closed and kept out of backups like the one it is in. Nil
    /// when there is none and it was not to be made.
    func blobs(creating: Bool) throws -> URL?
    /// The file and all that SQLite put beside it, and the files of attachments.
    func remove() throws
}

/// One connection, used on one queue. What it holds of the file is gone when it is closed.
final class YapMeshDatabase {
    enum Value: Equatable {
        case blob(Data)
        case text(String)
        case int(Int64)
        case null

        static func number(_ value: UInt64) -> Value { .int(Int64(clamping: value)) }
        static func date(_ date: Date) -> Value { number(YapMesh.milliseconds(date)) }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func number(_ column: Int32) -> UInt64 { UInt64(clamping: int(column)) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
        func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    /// Nil once it is closed.
    private var key: SymmetricKey?

    init(url: URL, key: SymmetricKey) throws {
        // The file is there already: SQLite never makes it, and does not follow a link to another.
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN
        #endif
        var opened: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &opened, flags, nil)
        guard code == SQLITE_OK, let opened else {
            sqlite3_close_v2(opened)
            throw YapMeshDatabaseError(code: code)
        }
        handle = opened
        self.key = key
        // The page size and `auto_vacuum` only take on a file with nothing in it yet.
        try execute(
            """
            PRAGMA busy_timeout = 2000; PRAGMA auto_vacuum = INCREMENTAL; PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL; PRAGMA secure_delete = ON; PRAGMA foreign_keys = ON;
            PRAGMA temp_store = MEMORY; PRAGMA cache_size = -2000; PRAGMA wal_autocheckpoint = 500;
            """)
    }

    deinit { close() }

    func close() {
        statements.values.forEach { sqlite3_finalize($0) }
        statements = [:]
        sqlite3_close_v2(handle)
        handle = nil
        key = nil
    }

    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw YapMeshDatabaseError(code: code) }
    }

    private static let copies = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let known = statements[sql] { return known }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        guard code == SQLITE_OK, let statement else { throw YapMeshDatabaseError(code: code) }
        statements[sql] = statement
        return statement
    }

    /// Runs a statement and gives what `row` makes of each of its rows. `row` runs no other one like it.
    @discardableResult
    func all<T>(_ sql: String, _ values: [Value] = [], _ row: (Row) throws -> T) throws -> [T] {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            let code: Int32
            switch value {
            case .blob(let data):
                code = data.isEmpty ? sqlite3_bind_zeroblob(statement, place, 0)
                    : data.withUnsafeBytes { sqlite3_bind_blob(statement, place, $0.baseAddress, Int32($0.count), Self.copies) }
            case .text(let text): code = sqlite3_bind_text(statement, place, text, -1, Self.copies)
            case .int(let number): code = sqlite3_bind_int64(statement, place, number)
            case .null: code = sqlite3_bind_null(statement, place)
            }
            guard code == SQLITE_OK else { throw YapMeshDatabaseError(code: code) }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try row(Row(statement: statement)))
            case SQLITE_DONE: return rows
            case let code: throw YapMeshDatabaseError(code: code)
            }
        }
    }

    func first<T>(_ sql: String, _ values: [Value] = [], _ row: (Row) throws -> T) throws -> T? { try all(sql, values, row).first }
    func run(_ sql: String, _ values: [Value] = []) throws { try all(sql, values) { _ in } }
    func int(_ sql: String, _ values: [Value] = []) throws -> Int64 { try first(sql, values) { $0.int(0) } ?? 0 }

    /// All of it, or none.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Part of a transaction, which goes on when this fails.
    func attempt<T>(_ body: () throws -> T) throws -> T {
        try execute("SAVEPOINT attempt")
        do {
            let value = try body()
            try execute("RELEASE attempt")
            return value
        } catch {
            try execute("ROLLBACK TO attempt; RELEASE attempt")
            throw error
        }
    }

    // MARK: Sealed columns

    private static func associated(_ table: String, _ row: Data) -> Data { Data("\(table)/".utf8) + row }

    /// What holds words or a key. Bound to its table and row, so that it cannot be put anywhere else.
    func seal(_ plain: Data, _ table: String, _ row: Data) throws -> Value {
        guard let key else { throw YapMesh.Failure.locked }
        return .blob(try ChaChaPoly.seal(plain, using: key, authenticating: Self.associated(table, row)).combined)
    }

    func open(_ sealed: Data, _ table: String, _ row: Data) throws -> Data {
        guard let key else { throw YapMesh.Failure.locked }
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: Self.associated(table, row))
        else { throw YapMesh.Failure.unreadable }
        return plain
    }
}
