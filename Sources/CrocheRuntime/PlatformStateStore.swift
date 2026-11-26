import Foundation
#if os(Linux)
import CSQLite
import Glibc
#else
import Darwin
import SQLite3
#endif

/// The default platform database. The lock protects the connection; SQLite
/// serializes writers opened by other handles or processes.
final class PlatformStateStore: @unchecked Sendable {
    private let path: URL
    private let gate = NSLock()
    private var connection: OpaquePointer?
    var beforeCommit: (() throws -> Void)?

    init(path: URL) { self.path = path }

    #if DEBUG
    /// SQLite's own step count for the latest `list`: how much of the table that page visited.
    /// Debug builds only, for the range-read test (HLD storage, "Range reads").
    private(set) var lastListSteps: Int32 = 0
    #endif

    deinit {
        if let connection { sqlite3_close(connection) }
    }

    private func database(create: Bool) throws -> OpaquePointer? {
        if let connection { return connection }
        let parent = path.deletingLastPathComponent()
        let manager = FileManager.default
        if create {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        do {
            let root = try manager.attributesOfItem(atPath: parent.path)
            guard root[.type] as? FileAttributeType == .typeDirectory else { throw Self.failure(SQLITE_CANTOPEN) }
            let current = try manager.attributesOfItem(atPath: path.path)
            guard current[.type] as? FileAttributeType == .typeRegular else { throw Self.failure(SQLITE_CANTOPEN) }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            if !create { return nil }
        }
        // SQLite's NOFOLLOW also rejects ancestors such as Darwin's /var.
        // Resolve only the parent so SQLite still checks the database file itself.
        guard let resolved = parent.path.withCString({ realpath($0, nil) }) else {
            throw Self.failure(SQLITE_CANTOPEN)
        }
        defer { free(resolved) }
        let databasePath = String(cString: resolved) + "/" + path.lastPathComponent
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        let status = sqlite3_open_v2(databasePath, &handle, flags, nil)
        guard status == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw Self.failure(status)
        }
        do {
            try Self.check(sqlite3_busy_timeout(db, 5_000), SQLITE_OK)
            if create {
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databasePath)
            }
            try execute(db, "PRAGMA journal_mode = WAL")
            try execute(db, "PRAGMA synchronous = NORMAL")
            try execute(db, "CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL, version TEXT NOT NULL)")
        } catch {
            sqlite3_close(db)
            throw error
        }
        connection = db
        return db
    }

    private static func failure(_ code: Int32) -> LegacyCrocheError {
        LegacyCrocheError("storage_error", "SQLite state operation failed (\(code)).")
    }

    private static func check(_ status: Int32, _ expected: Int32) throws {
        guard status == expected else { throw failure(status) }
    }

    private func execute(_ db: OpaquePointer, _ query: String) throws {
        try Self.check(sqlite3_exec(db, query, nil, nil, nil), SQLITE_OK)
    }

    private func statement<T>(_ db: OpaquePointer, _ query: String, _ bindings: [String],
                              _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        try Self.check(sqlite3_prepare_v2(db, query, -1, &handle, nil), SQLITE_OK)
        guard let statement = handle else { throw Self.failure(SQLITE_ERROR) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            let size = Int32(exactly: value.utf8.count)
            guard let size else { throw Self.failure(SQLITE_TOOBIG) }
            let status = value.utf8CString.withUnsafeBufferPointer { bytes in
                sqlite3_bind_text(statement, Int32(index + 1), bytes.baseAddress, size,
                                  unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            try Self.check(status, SQLITE_OK)
        }
        return try body(statement)
    }

    private func execute(_ db: OpaquePointer, _ query: String, _ bindings: [String]) throws {
        try statement(db, query, bindings) { try Self.check(sqlite3_step($0), SQLITE_DONE) }
    }

    private func text(_ row: OpaquePointer, _ column: Int32) throws -> String {
        guard let pointer = sqlite3_column_text(row, column) else { throw Self.failure(SQLITE_ERROR) }
        let bytes = UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(row, column)))
        guard let value = String(bytes: bytes, encoding: .utf8) else { throw Self.failure(SQLITE_CORRUPT) }
        return value
    }

    private func entry(_ db: OpaquePointer, _ key: String) throws -> VersionedValue {
        try statement(db, "SELECT value, version FROM state WHERE key = ?", [key]) { row in
            let status = sqlite3_step(row)
            if status == SQLITE_DONE { return VersionedValue(value: nil, version: nil) }
            try Self.check(status, SQLITE_ROW)
            return VersionedValue(value: try text(row, 0), version: try text(row, 1))
        }
    }

    func get(_ key: String) throws -> VersionedValue {
        try validateStateKey(key)
        return try gate.withLock {
            guard let db = try database(create: false) else { return VersionedValue(value: nil, version: nil) }
            return try entry(db, key)
        }
    }

    func list(_ prefix: String, _ options: StateListOptions) throws -> StatePage {
        let range = try StateRange(prefix: prefix, options: options)
        return try gate.withLock {
            guard let db = try database(create: false) else { return StatePage(entries: []) }
            let rows = try statement(
                db, range.statement(table: "state"), [range.from, range.to, String(range.limit + 1)]
            ) { row in
                var entries: [StateEntry] = []
                while true {
                    let status = sqlite3_step(row)
                    #if DEBUG
                    if status == SQLITE_DONE { lastListSteps = sqlite3_stmt_status(row, SQLITE_STMTSTATUS_VM_STEP, 0) }
                    #endif
                    if status == SQLITE_DONE { return entries }
                    try Self.check(status, SQLITE_ROW)
                    entries.append(StateEntry(key: try text(row, 0), value: try text(row, 1)))
                }
            }
            return try range.page(rows)
        }
    }

    private func version(_ db: OpaquePointer, _ key: String) throws -> String? {
        try statement(db, "SELECT version FROM state WHERE key = ?", [key]) { row in
            let status = sqlite3_step(row)
            if status == SQLITE_DONE { return nil }
            try Self.check(status, SQLITE_ROW)
            return try text(row, 0)
        }
    }

    private func apply(_ db: OpaquePointer, _ op: StateOp) throws -> String? {
        switch op {
        case .put(let key, let value):
            let version = UUID().uuidString.lowercased()
            try execute(db, "INSERT OR REPLACE INTO state(key, value, version) VALUES (?, ?, ?)", [key, value, version])
            return version
        case .delete(let key):
            try execute(db, "DELETE FROM state WHERE key = ?", [key])
            return nil
        }
    }

    private func transaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execute(db, "BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute(db, "COMMIT")
            return result
        } catch {
            if sqlite3_get_autocommit(db) == 0 {
                do {
                    try execute(db, "ROLLBACK")
                } catch {
                    // Do not let the next operation use a connection with an open batch.
                    sqlite3_close_v2(db)
                    connection = nil
                }
            }
            throw error
        }
    }

    func commit(_ ops: [StateOp], _ condition: StateCondition) throws -> StateCommitResult {
        try validateStateBatch(ops, condition)
        return try gate.withLock {
            guard let db = try database(create: true) else { throw Self.failure(SQLITE_CANTOPEN) }
            return try transaction(db) {
                var version = try version(db, condition.key)
                guard version == condition.version else { return .conflict }
                for op in ops {
                    let written = try apply(db, op)
                    if op.key == condition.key { version = written }
                }
                try beforeCommit?()
                return .committed(version: version)
            }
        }
    }

    func write(_ key: String, _ value: String) throws {
        try validateStateKey(key)
        try gate.withLock {
            guard let db = try database(create: true) else { throw Self.failure(SQLITE_CANTOPEN) }
            _ = try apply(db, .put(key: key, value: value))
        }
    }

    func remove(_ key: String) throws {
        try validateStateKey(key)
        try gate.withLock {
            if let db = try database(create: false) { _ = try apply(db, .delete(key: key)) }
        }
    }

    func writeIf(_ key: String, _ value: String?, _ expect: String?) throws -> WriteOutcome {
        try validateStateKey(key)
        _ = try storageVersion(expect)
        return try gate.withLock {
            guard let db = try database(create: true) else { throw Self.failure(SQLITE_CANTOPEN) }
            return try transaction(db) {
                let current = try version(db, key)
                guard current == expect else { return .conflict(version: current) }
                let operation: StateOp = value.map { .put(key: key, value: $0) } ?? .delete(key: key)
                let version = try apply(db, operation)
                try beforeCommit?()
                return .written(version: version)
            }
        }
    }

    func purge(_ prefix: String) throws {
        guard prefix.count > 1, prefix.hasSuffix("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        let range = try StateRange(prefix: prefix, options: StateListOptions())
        try gate.withLock {
            if let db = try database(create: false) {
                try execute(db, "DELETE FROM state WHERE key >= ? AND key < ?", [range.lower, range.upper])
            }
        }
    }
}
