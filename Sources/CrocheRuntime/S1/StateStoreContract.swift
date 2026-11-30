import Foundation
import CrocheFFI

/// One write in a ``StateStore/commit(_:_:)`` batch. A batch never repeats a key.
public enum StateOp: Sendable, Equatable {
    /// Store `value` under `key`, replacing any earlier value.
    case put(key: String, value: String)
    /// Remove `key`. Deleting an absent key succeeds.
    case delete(key: String)

    var key: String {
        switch self {
        case .put(let key, _), .delete(let key): return key
        }
    }
}

/// The guard of a commit: the batch applies only if `key` is at `version` now.
public struct StateCondition: Sendable, Equatable {
    /// The guard key.
    public var key: String
    /// The version the key must have; `nil` means the key must be absent.
    public var version: String?
    /// Creates a commit condition.
    public init(key: String, version: String?) { self.key = key; self.version = version }
}

/// The outcome of a ``StateStore/commit(_:_:)``.
public enum StateCommitResult: Sendable, Equatable {
    /// The whole batch was applied. `version` is the guard key's resulting version.
    case committed(version: String?)
    /// The guard did not match and nothing was written. Do not retry or merge the batch: Core decides what follows.
    case conflict
}

/// How ``StateStore/list(_:_:)`` pages through a prefix.
public struct StateListOptions: Sendable, Equatable {
    /// Inclusive lower bound within the prefix. It stays a lower bound when `reverse` is set.
    public var start: String?
    /// List in descending UTF-8 key order instead of ascending.
    public var reverse: Bool
    /// Most entries in one page, up to 128.
    public var limit: UInt32?
    /// The previous page's ``StatePage/nextCursor``, used with the same prefix, start and direction.
    public var cursor: String?
    /// Creates list options.
    public init(start: String? = nil, reverse: Bool = false, limit: UInt32? = nil, cursor: String? = nil) {
        self.start = start
        self.reverse = reverse
        self.limit = limit
        self.cursor = cursor
    }
}

/// One key and value in a ``StatePage``.
public struct StateEntry: Sendable, Equatable {
    /// The full key.
    public var key: String
    /// The stored text.
    public var value: String
    /// Creates an entry.
    public init(key: String, value: String) { self.key = key; self.value = value }
}

/// One page of ``StateStore/list(_:_:)``.
public struct StatePage: Sendable, Equatable {
    /// The entries, in the requested order, no more than the limit.
    public var entries: [StateEntry]
    /// Opaque cursor to continue strictly past this page; `nil` when the range is exhausted. A page with a cursor
    /// holds at least one entry; a short page can still have one.
    public var nextCursor: String?
    /// Creates a page.
    public init(entries: [StateEntry], nextCursor: String? = nil) {
        self.entries = entries
        self.nextCursor = nextCursor
    }
}

func validateStateBatch(_ ops: [StateOp], _ condition: StateCondition) throws {
    try validateStateKey(condition.key)
    _ = try storageVersion(condition.version)
    guard !ops.isEmpty else { throw stateBatchError() }
    var keys: Set<String> = []
    for op in ops {
        try validateStateKey(op.key)
        guard keys.insert(op.key).inserted else { throw stateBatchError() }
    }
}

func validateStateKey(_ key: String) throws {
    guard PlatformStorage.valid(key) else { throw stateBatchError() }
}

private func stateBatchError() -> LegacyCrocheError { LegacyCrocheError("invalid_configuration", "Invalid StateStore batch or list range.") }

/// State keys are ASCII, so the database's BINARY collation matches UTF-8 order.
struct StateRange {
    private struct Cursor: Codable {
        let prefix: String
        let start: String?
        let reverse: Bool
        let after: String
    }

    private let prefix: String
    private let options: StateListOptions
    let lower: String
    let upper: String
    let after: String
    let limit: Int
    var reverse: Bool { options.reverse }

    // The two key bounds of this page (HLD storage, "Range reads"). A cursor replaces a bound.
    // Written as a third predicate it makes SQLite seek to the range start and filter every
    // earlier page again.
    private var resumed: Bool { options.cursor != nil }
    /// Lower bound: exclusive when an ascending walk resumes after its cursor, else inclusive.
    var from: String { !reverse && resumed ? after : lower }
    var fromExclusive: Bool { !reverse && resumed }
    /// Upper bound, always exclusive: the cursor when a descending walk resumes.
    var to: String { reverse && resumed ? after : upper }
    /// The page statement for a `(key, value)` table; binds `from`, `to`, then the row limit.
    func statement(table: String) -> String {
        "SELECT key, value FROM \(table) WHERE key \(fromExclusive ? ">" : ">=") ? AND key < ? "
            + "ORDER BY key \(reverse ? "DESC" : "ASC") LIMIT ?"
    }

    init(prefix: String, options: StateListOptions) throws {
        if !prefix.isEmpty { try validateStateKey(prefix) }
        if let start = options.start { try validateStateKey(start) }
        guard options.limit != 0 else { throw stateBatchError() }
        self.prefix = prefix
        self.options = options
        lower = max(prefix, options.start ?? prefix)
        if let last = prefix.utf8.last {
            upper = String(decoding: Array(prefix.utf8.dropLast()) + [last + 1], as: UTF8.self)
        } else {
            upper = "\u{7f}"
        }
        limit = Int(min(options.limit ?? 128, 128))
        if let token = options.cursor {
            let cursor = try JSONDecoder().decode(Cursor.self, from: Data(token.utf8))
            try validateStateKey(cursor.after)
            guard cursor.prefix == prefix, cursor.start == options.start, cursor.reverse == options.reverse,
                  cursor.after >= lower, cursor.after < upper else { throw stateBatchError() }
            after = cursor.after
        } else {
            after = options.reverse ? upper : ""
        }
    }

    func page(_ rows: [StateEntry]) throws -> StatePage {
        let entries = Array(rows.prefix(limit))
        guard rows.count > limit, let last = entries.last else { return StatePage(entries: entries) }
        let cursor = Cursor(prefix: prefix, start: options.start, reverse: reverse, after: last.key)
        return StatePage(entries: entries, nextCursor: String(decoding: try JSONEncoder().encode(cursor), as: UTF8.self))
    }
}

extension CoreStateOp {
    func app() -> StateOp {
        switch self {
        case .put(let key, let value): return .put(key: key, value: value)
        case .delete(let key): return .delete(key: key)
        }
    }
}

extension CoreStateCondition {
    func app() -> StateCondition { StateCondition(key: key, version: version) }
}

extension CoreStateListOptions {
    func app() -> StateListOptions { StateListOptions(start: start, reverse: reverse, limit: limit, cursor: cursor) }
}

extension StateCommitResult {
    func core() throws -> CoreStateCommit {
        switch self {
        case .committed(let version): return .committed(version: try storageVersion(version))
        case .conflict: return .conflict
        }
    }
}

extension StatePage {
    func core() -> CoreStatePage {
        CoreStatePage(entries: entries.map { CoreStateEntry(key: $0.key, value: $0.value) }, nextCursor: nextCursor)
    }
}
