import Foundation
import CrocheFFI

/// Atomic app state. The condition and all writes share one transaction.
public protocol StateStore: Adapter {
    /// Read saved state so a user can continue where they left off.
    func get(_ key: String) async throws -> StateValue?
    /// Load just the relevant records so a long conversation still opens promptly.
    func list(_ prefix: String, _ options: StateListOptions?) async throws -> StatePage
    /// Keep a saved reply and its related progress consistent if the app stops mid-write.
    func commit(_ ops: [StateOp], _ condition: StateCondition) async throws -> StateCommitResult
}
public extension StateStore {
    /// Always `"state"`.
    var kind: String { "state" }
}

/// A stored value with its version.
public struct StateValue: Sendable, Equatable {
    /// The stored text.
    public let value: String
    /// The store's opaque version of this key. Core passes it back unchanged in a ``StateCondition``.
    public let version: String
    /// Creates a stored value.
    public init(value: String, version: String) { self.value = value; self.version = version }
}

/// A storage failure reports facts only (ARCHITECTURE §2/§2a, Leo 12:39Z): its text, for
/// debugging. No code or category crosses, whatever the app threw; Core reports `storage_error`.
func storageFailure(_ error: Error) -> CoreStorageFailure {
    if let error = error as? CoreStorageFailure { return error }
    if let error = error as? CrocheError { return .Failure(detail: error.message) }
    if case let .Failure(_, message)? = error as? FfiError { return .Failure(detail: message) }
    return .Failure(detail: "\(error)")
}

private extension Result where Failure == Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

/// The platform default store as Core's storage argument (Keel 16:08Z): the argument always
/// carries a PAL, the app's or this one; Core has no storage default of its own. The options JSON
/// carries selected adapter-kind markers, so Core can tell the default from an app store.
final class PlatformStorageAdapter: CoreStoragePal, @unchecked Sendable {
    let pal: PlatformPal
    let state: (any StateStore)?
    private let keychainLock = NSLock()
    private var keychainSigningFailed = false

    init(_ pal: PlatformPal, state: (any StateStore)? = nil) {
        self.pal = pal
        self.state = state
    }

    private func call<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw storageFailure(error) }
    }

    private func secret<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch {
            if error is KeychainSigningRequired { keychainLock.withLock { keychainSigningFailed = true } }
            throw storageFailure(LegacyCrocheError(error).ffi)
        }
    }

    /// The default SDK Keychain can identify missing entitlement. App store callback text
    /// still stays behind Core's ordinary storage-error boundary.
    func openingError(_ error: CrocheError) -> CrocheError {
        guard error.code == "storage_error", keychainLock.withLock({ keychainSigningFailed }) else { return error }
        return CrocheError(code: error.code,
                           message: "Keychain unavailable. Sign the app with an entitlement that grants Keychain access, then open Croche again.",
                           category: error.category, path: error.path, retryAfter: error.retryAfter)
    }

    private func wait<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<T, Error>!
        appTask { result = await Result { try await body() }; done.signal() }
        done.wait()
        do { return try result.get() } catch { throw storageFailure(error) }
    }

    func commitState(ops: [CoreStateOp], condition: CoreStateCondition) throws -> CoreStateCommit {
        let batch = ops.map { $0.app() }, guardValue = condition.app()
        return try call {
            guard let state else { return try pal.commitState(ops: batch, condition: guardValue).core() }
            try validateStateBatch(batch, guardValue)
            return try wait { try await state.commit(batch, guardValue) }.core()
        }
    }

    func listState(prefix: String, options: CoreStateListOptions) throws -> CoreStatePage {
        let range = options.app()
        return try call {
            guard let state else { return try pal.listState(prefix: prefix, options: range).core() }
            _ = try StateRange(prefix: prefix, options: StateListOptions(start: range.start, reverse: range.reverse, limit: range.limit))
            return try wait { try await state.list(prefix, range) }.core()
        }
    }

    func readVersioned(key: String) throws -> CoreVersionedValue {
        try call {
            guard let state else { return try pal.readVersioned(key: key) }
            try validateStateKey(key)
            let row = try wait { try await state.get(key) }
            return try VersionedValue(value: row?.value, version: row?.version).core()
        }
    }

    func writeIf(key: String, value: String?, expect: String?) throws -> CoreWriteOutcome {
        try call {
            guard state != nil else { return try pal.writeIf(key: key, value: value, expect: expect) }
            let op: CoreStateOp = value.map { .put(key: key, value: $0) } ?? .delete(key: key)
            switch try commitState(ops: [op], condition: CoreStateCondition(key: key, version: expect)) {
            case .committed(let version): return .written(version: version)
            case .conflict: return .conflict(version: nil)
            }
        }
    }

    func read(key: String) throws -> String? {
        guard state != nil else { return try call { try pal.read(key: key) } }
        return try readVersioned(key: key).value
    }

    private func modify(_ key: String, _ value: String?) throws {
        let version = try readVersioned(key: key).version
        guard case .written = try writeIf(key: key, value: value, expect: version) else {
            throw CoreStorageFailure.Failure(detail: "StateStore key changed before commit.")
        }
    }

    func write(key: String, value: String) throws {
        if state == nil { try call { try pal.write(key: key, value: value) } }
        else { try modify(key, value) }
    }
    func remove(key: String) throws {
        if state == nil { try call { try pal.remove(key: key) } }
        else { try modify(key, nil) }
    }

    func list(prefix: String) throws -> [String] {
        guard state != nil else { return try call { try pal.list(prefix: prefix) } }
        var keys: [String] = [], cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try listState(prefix: prefix, options: CoreStateListOptions(start: nil, reverse: false, limit: nil, cursor: cursor))
            for row in page.entries {
                guard row.key.hasPrefix(prefix), keys.last.map({ $0 < row.key }) ?? true else {
                    throw CoreStorageFailure.Failure(detail: "StateStore returned invalid list order or scope.")
                }
                keys.append(row.key)
            }
            cursor = page.nextCursor
            if let cursor, !seen.insert(cursor).inserted {
                throw CoreStorageFailure.Failure(detail: "StateStore cursor did not advance.")
            }
        } while cursor != nil
        return keys
    }

    func purgeInstance(prefix: String, secretKey: String?) throws {
        try call {
            try pal.purgeStorage(prefix: prefix, localState: state == nil, localSecret: true, deleteState: {
                                     if state != nil {
                                         for key in try list(prefix: prefix) { try modify(key, nil) }
                                     }
                                 })
        }
    }
    func lock(name: String) throws -> PalLockOutcome { try call { try pal.lock(key: name) } }
    func unlock(name: String) throws { pal.unlock(key: name) }
    func readSecret(key: String) throws -> String? {
        return try secret { try pal.secrets.read(key) }
    }
    func writeSecret(key: String, value: String) throws {
        try secret { try pal.secrets.write(key, value) }
    }
    func removeSecret(key: String) throws {
        try call { try pal.removeSecret(key: key) }
    }
}
