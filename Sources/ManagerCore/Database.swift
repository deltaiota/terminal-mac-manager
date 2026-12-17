import Foundation
import SQLite3

/// One synchronous connection per CLI or MCP process. SQLite serializes writers across processes.
final class Database {
    enum Value {
        case text(String), integer(Int64), date(Date), null
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String {
            String(cString: sqlite3_column_text(statement, column))
        }

        func integer(_ column: Int32) -> Int64 {
            sqlite3_column_int64(statement, column)
        }

        func isNull(_ column: Int32) -> Bool {
            sqlite3_column_type(statement, column) == SQLITE_NULL
        }

        func date(_ column: Int32) -> Date {
            Date(timeIntervalSince1970: sqlite3_column_double(statement, column))
        }
    }

    private let handle: OpaquePointer
    var totalChanges: Int64 { sqlite3_total_changes64(handle) }

    init(url: URL) throws {
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        let code = sqlite3_open_v2(url.path, &connection, flags, nil)
        guard code == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw ManagerError("Cannot open lease database: \(String(cString: sqlite3_errstr(code)))")
        }
        handle = connection
        // A competing writer may be waiting for terminal-mac to finish a cold start.
        sqlite3_busy_timeout(handle, 35000)
    }

    deinit { sqlite3_close(handle) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try script("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try script("COMMIT")
            return result
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try script("ROLLBACK") }
            throw error
        }
    }

    func script(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    @discardableResult
    func execute(_ sql: String, _ values: [Value] = []) throws -> Int32 {
        try statement(sql, values) { row in
            guard sqlite3_step(row.statement) == SQLITE_DONE else { throw failure }
            return sqlite3_changes(handle)
        }
    }

    func first<T>(_ sql: String, _ values: [Value] = [], _ decode: (Row) throws -> T) throws -> T? {
        try statement(sql, values) { row -> T? in
            switch sqlite3_step(row.statement) {
            case SQLITE_ROW: try decode(row)
            case SQLITE_DONE: nil
            default: throw failure
            }
        }
    }

    func all<T>(_ sql: String, _ values: [Value] = [], _ decode: (Row) throws -> T) throws -> [T] {
        try statement(sql, values) { row in
            var result: [T] = []
            while true {
                switch sqlite3_step(row.statement) {
                case SQLITE_ROW: try result.append(decode(row))
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    private func statement<T>(_ sql: String, _ values: [Value], _ body: (Row) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else { throw failure }
        defer { sqlite3_finalize(pointer) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32 = switch value {
            case let .text(text):
                // The temporary UTF-8 pointer is valid only for this bind call.
                sqlite3_bind_text(
                    pointer,
                    index,
                    text,
                    Int32(text.utf8.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            case let .integer(number): sqlite3_bind_int64(pointer, index, number)
            case let .date(date): sqlite3_bind_double(pointer, index, date.timeIntervalSince1970)
            case .null: sqlite3_bind_null(pointer, index)
            }
            guard code == SQLITE_OK else { throw failure }
        }
        return try body(Row(statement: pointer))
    }

    private var failure: ManagerError {
        ManagerError("Lease database: \(String(cString: sqlite3_errmsg(handle)))")
    }
}
