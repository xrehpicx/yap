import Foundation
import SQLite3

struct YapSearchDatabaseError: Error, Equatable {
    let code: Int32

    /// The file is not a database any more. Nothing else is a reason to throw it away: on a locked
    /// iPhone it simply cannot be opened.
    var isCorrupt: Bool { [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff) }
    var isInterrupted: Bool { code & 0xff == SQLITE_INTERRUPT }
}

/// One connection. Used on one queue at a time; only `interrupt` may come from another.
final class YapSearchDatabase: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL, flags: Int32) throws {
        var opened: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &opened, flags | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK, let opened else {
            sqlite3_close_v2(opened)
            throw YapSearchDatabaseError(code: code)
        }
        handle = opened
    }

    deinit { close() }

    /// Stops what is running on it, from any thread.
    func interrupt() {
        lock.withLock { if let handle { sqlite3_interrupt(handle) } }
    }

    func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements = [:]
        lock.withLock {
            // Nothing is open on it any more, so this closes it, and unmaps the file, right here.
            sqlite3_close_v2(handle)
            handle = nil
        }
    }

    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw YapSearchDatabaseError(code: code) }
    }

    enum Value {
        case text(String)
        case int(Int64)
        case real(Double)
        case null
    }

    /// Runs a statement and hands over its rows. The statement is kept for the next time.
    func run(_ sql: String, _ values: [Value] = [], row: ((Row) throws -> Void)? = nil) throws {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            let code: Int32
            switch value {
            case .text(let text): code = sqlite3_bind_text(statement, place, text, -1, Self.copies)
            case .int(let number): code = sqlite3_bind_int64(statement, place, number)
            case .real(let number): code = sqlite3_bind_double(statement, place, number)
            case .null: code = sqlite3_bind_null(statement, place)
            }
            guard code == SQLITE_OK else { throw YapSearchDatabaseError(code: code) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row?(Row(statement: statement))
            case SQLITE_DONE: return
            case let code: throw YapSearchDatabaseError(code: code)
            }
        }
    }

    var changes: Int { Int(sqlite3_changes(handle)) }

    func int(_ sql: String) throws -> Int64 {
        var value: Int64 = 0
        try run(sql) { value = $0.int(0) }
        return value
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }

        func optionalText(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    }

    private static let copies = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let known = statements[sql] { return known }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        guard code == SQLITE_OK, let statement else { throw YapSearchDatabaseError(code: code) }
        statements[sql] = statement
        return statement
    }
}
