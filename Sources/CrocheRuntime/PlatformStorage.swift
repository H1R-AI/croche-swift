import Foundation
import CrocheFFI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Default StateStore, lifetime locks, and the separate file secret transport.
/// Core owns the keys and the instance scopes used for deletion.
final class PlatformStorage: @unchecked Sendable {
    private let root: URL
    private let state: PlatformStateStore
    private let guarded = NSLock()
    /// Tests stop a child after real fsync, before publication; unset in ordinary use.
    var beforeReplace: (() -> Void)?
    var beforeStateCommit: (() throws -> Void)? {
        get { state.beforeCommit }
        set { state.beforeCommit = newValue }
    }
    /// Held lock files by lock name. flock is per open file: another handle (or process) on the
    /// same directory contends even inside this process.
    private var held: [String: Int32] = [:]

    init(directory: URL) {
        let root = directory.appendingPathComponent("kv-v1", isDirectory: true)
        self.root = root
        state = PlatformStateStore(path: root.appendingPathComponent("state.db"))
    }

    /// Core's portable key grammar; anything else is a Core bug and never reaches the disk.
    static func valid(_ key: String) -> Bool {
        (1...200).contains(key.utf8.count) && key.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 46 || b == 95 || b == 47 || b == 45
        }
    }
    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    private func path(_ area: String, _ key: String, suffix: String) throws -> URL {
        guard Self.valid(key) else { throw LegacyCrocheError("storage_error", "Invalid storage key.") }
        let bytes = Array(key.utf8), split = min(100, bytes.count)
        return root.appendingPathComponent(area, isDirectory: true)
            .appendingPathComponent(Self.hex(bytes[..<split]), isDirectory: true)
            .appendingPathComponent(Self.hex(bytes[split...]) + suffix)
    }
    private static func decode(_ name: String) -> String? {
        guard name.utf8.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = [], digits = Array(name.utf8)
        var index = 0
        while index < digits.count {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte); index += 2
        }
        digits.removeAll()
        guard let key = String(bytes: bytes, encoding: .utf8), valid(key) else { return nil }
        return key
    }

    func readRaw(_ area: String, _ key: String) throws -> String? {
        let file = try path(area, key, suffix: ".value")
        do { return String(decoding: try Data(contentsOf: file), as: UTF8.self) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { throw LegacyCrocheError("storage_error", "Storage read failed.") }
    }

    /// Atomic replace, durable on return: temp file, fsync, rename, then the directory's fsync.
    /// A crash leaves the old value or the new one, never a mix.
    func writeRaw(_ area: String, _ key: String, _ value: String) throws {
        let file = try path(area, key, suffix: ".value"), dir = file.deletingLastPathComponent()
        try ensure(dir)
        let temp = dir.appendingPathComponent(file.lastPathComponent + ".tmp-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw LegacyCrocheError("storage_error", "Storage write failed.") }
        let bytes = Array(value.utf8)
        var written = 0, ok = true
        while written < bytes.count {
            let n = bytes.withUnsafeBufferPointer { posixWrite(fd, $0.baseAddress! + written, bytes.count - written) }
            if n <= 0 { ok = false; break }
            written += n
        }
        ok = ok && fsync(fd) == 0
        close(fd)
        if ok { beforeReplace?() }
        guard ok, rename(temp.path, file.path) == 0 else {
            unlink(temp.path)
            throw LegacyCrocheError("storage_error", "Storage write failed.")
        }
        try sync(dir)
    }

    /// Real deletion; absent is not an error.
    func removeRaw(_ area: String, _ key: String) throws {
        let file = try path(area, key, suffix: ".value")
        if unlink(file.path) != 0 && errno != ENOENT { throw LegacyCrocheError("storage_error", "Storage remove failed.") }
        if FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) { try sync(file.deletingLastPathComponent()) }
    }

    /// All and only the keys starting with `prefix`, in any order. Temporary files are not keys.
    func listRaw(_ area: String, _ prefix: String) throws -> [String] {
        let base = root.appendingPathComponent(area, isDirectory: true), files = FileManager.default
        guard let heads = try? files.contentsOfDirectory(atPath: base.path) else { return [] }
        var keys: [String] = []
        for head in heads {
            guard let tails = try? files.contentsOfDirectory(atPath: base.appendingPathComponent(head).path) else { continue }
            for tail in tails where tail.hasSuffix(".value") {
                guard let key = Self.decode(head + tail.dropLast(6)) else { throw LegacyCrocheError("storage_error", "Invalid storage filename.") }
                if key.hasPrefix(prefix) { keys.append(key) }
            }
        }
        return keys
    }

    /// Exclusive across handles and processes; contention is the fact `.held`, never an error
    /// and never a wait.
    @discardableResult func lock(_ name: String) throws -> PalLockOutcome {
        let file = try path("locks", name, suffix: ".lock")
        try ensure(file.deletingLastPathComponent())
        return try guarded.withLock {
            guard held[name] == nil else { return .held }
            let fd = open(file.path, O_RDWR | O_CREAT, 0o600)
            guard fd >= 0 else { throw LegacyCrocheError("storage_error", "Storage lock failed.") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let busy = errno == EWOULDBLOCK
                close(fd)
                if busy { return .held }
                throw LegacyCrocheError("storage_error", "Storage lock failed.")
            }
            held[name] = fd
            return .acquired
        }
    }
    func unlock(_ name: String) {
        guard let fd = guarded.withLock({ held.removeValue(forKey: name) }) else { return }
        flock(fd, LOCK_UN); close(fd)
    }

    func read(_ area: String, _ key: String) throws -> String? {
        _ = try logicalStorageKey(key)
        return area == "state" ? try state.get(key).value : try readRaw(area, key)
    }
    func write(_ area: String, _ key: String, _ value: String) throws {
        _ = try logicalStorageKey(key)
        if area == "state" { try state.write(key, value) } else { try writeRaw(area, key, value) }
    }
    func remove(_ area: String, _ key: String) throws {
        _ = try logicalStorageKey(key)
        if area == "state" { try state.remove(key) } else { try removeRaw(area, key) }
    }
    func list(_ area: String, _ prefix: String) throws -> [String] {
        _ = try logicalStorageKey(prefix)
        guard area == "state" else { return try listRaw(area, prefix) }
        var keys: [String] = []
        var options = StateListOptions()
        repeat {
            let page = try state.list(prefix, options)
            keys.append(contentsOf: page.entries.map(\.key))
            options.cursor = page.nextCursor
        } while options.cursor != nil
        return keys
    }
    func readVersioned(_ key: String) throws -> VersionedValue {
        try state.get(versionedStorageKey(key))
    }
    func writeIf(_ key: String, _ value: String?, _ expect: String?) throws -> WriteOutcome {
        try state.writeIf(versionedStorageKey(key), value, expect)
    }
    func commitState(_ ops: [StateOp], _ condition: StateCondition) throws -> StateCommitResult {
        try state.commit(ops, condition)
    }
    func listState(_ prefix: String, _ options: StateListOptions) throws -> StatePage {
        try state.list(prefix, options)
    }

    func instancePurgePlan(_ area: String, _ prefix: String) throws -> InstancePayloadPlan {
        let filePlan = try planInstancePayloads(root, area: area, prefix: prefix, sync: { try self.sync($0) })
        guard area == "state" else { return filePlan }
        return InstancePayloadPlan(eraseTemps: filePlan.eraseTemps, durable: filePlan.durable, eraseValues: {
            try filePlan.eraseValues()
            try self.state.purge(prefix)
        })
    }
    private func ensure(_ dir: URL) throws {
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { throw LegacyCrocheError("storage_error", "Storage directory failed.") }
    }
    private func sync(_ dir: URL) throws {
        let fd = open(dir.path, O_RDONLY)
        guard fd >= 0 else { throw LegacyCrocheError("storage_error", "Storage sync failed.") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw LegacyCrocheError("storage_error", "Storage sync failed.") }
    }
}

#if canImport(Darwin)
private let posixWrite = Darwin.write
#else
private let posixWrite = Glibc.write
#endif

/// Where secrets live: apart from state, never through `read` or `list`.
protocol PlatformSecrets: Sendable {
    func instancePurgePlan(_ prefix: String) throws -> InstancePayloadPlan
    func read(_ key: String) throws -> String?
    func write(_ key: String, _ value: String) throws
    func remove(_ key: String) throws
}

/// Files in their own area: hosts without a Keychain, and Croche's own tests.
struct FileSecrets: PlatformSecrets {
    let storage: PlatformStorage
    func instancePurgePlan(_ prefix: String) throws -> InstancePayloadPlan { try storage.instancePurgePlan("secrets", prefix) }
    func read(_ key: String) throws -> String? { try storage.read("secrets", key) }
    func write(_ key: String, _ value: String) throws { try storage.write("secrets", key, value) }
    func remove(_ key: String) throws { try storage.remove("secrets", key) }
}

struct KeychainSigningRequired: Error {}

#if canImport(Security) && !os(Linux)
import Security

/// One Keychain generic-password item per Core secret key, readable after first unlock on
/// this device only (never in a backup or on another device).
struct KeychainSecrets: PlatformSecrets {
    var service = "ai.croche.pal"
    // Instance-local seams keep erasure sensitivity tests out of the real Keychain.
    var copyItem: @Sendable ([String: Any], UnsafeMutablePointer<CFTypeRef?>) -> OSStatus = {
        SecItemCopyMatching($0 as CFDictionary, $1)
    }
    var deleteItem: @Sendable ([String: Any]) -> OSStatus = { SecItemDelete($0 as CFDictionary) }
    var updateItem: @Sendable ([String: Any], [String: Any]) -> OSStatus = { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) }
    // Attribute-only query seam; tests supply accounts without touching the real Keychain.
    var listAccounts: @Sendable (String) throws -> [String] = { service in
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw LegacyCrocheError("storage_error", "Keychain enumeration failed.")
        }
        return try items.map { item in
            guard let account = item[kSecAttrAccount as String] as? String else {
                throw LegacyCrocheError("storage_error", "Invalid Keychain account.")
            }
            return account
        }
    }
    func instancePurgePlan(_ prefix: String) throws -> InstancePayloadPlan {
        guard PlatformStorage.valid(prefix), prefix.count > 1, prefix.hasSuffix("/") else {
            throw LegacyCrocheError("storage_error", "Invalid purge prefix.")
        }
        let keys = try listAccounts(service).filter { $0.hasPrefix(prefix) }
        guard keys.allSatisfy(PlatformStorage.valid) else { throw LegacyCrocheError("storage_error", "Invalid Keychain account.") }
        return InstancePayloadPlan(eraseTemps: {}, durable: {}, eraseValues: { for key in keys { try self.remove(key) } })
    }
    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }
    func read(_ key: String) throws -> String? {
        var lookup = query(key)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = copyItem(lookup, &item)
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement { throw KeychainSigningRequired() }
        guard status == errSecSuccess, let data = item as? Data else { throw LegacyCrocheError("storage_error", "Keychain read failed (\(status)).") }
        return String(decoding: data, as: UTF8.self)
    }
    func write(_ key: String, _ value: String) throws {
        let data = Data(value.utf8)
        let update = updateItem(query(key), [kSecValueData as String: data])
        if update == errSecSuccess { return }
        if update == errSecMissingEntitlement { throw KeychainSigningRequired() }
        guard update == errSecItemNotFound else { throw LegacyCrocheError("storage_error", "Keychain write failed (\(update)).") }
        var add = query(key)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecMissingEntitlement { throw KeychainSigningRequired() }
        guard status == errSecSuccess else { throw LegacyCrocheError("storage_error", "Keychain write failed (\(status)).") }
    }
    func remove(_ key: String) throws {
        let status = deleteItem(query(key))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LegacyCrocheError("storage_error", "Keychain delete failed (\(status)).") }
    }
}
#endif
