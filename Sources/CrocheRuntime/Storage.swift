import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// acquire must provide exclusive ownership until release. save must atomically replace
/// the whole JSON snapshot or throw; it must never be interrupted by cancellation.
protocol RuntimeStorage: Sendable {
    func acquire() throws
    func load() throws -> JSON
    func save(_ state: JSON) throws
    func release()
    /// Deletes the snapshot for real; absence succeeds. Required, with no tombstone default.
    func remove() throws
}

/// A RuntimeStorage that also keeps named entries beside the snapshot, such as `held`: the sends
/// waiting behind a running turn (F19). Each entry is replaced atomically and independently of the
/// snapshot, under the same ownership. `load(entry:)` returns `.null` for an entry never saved.
/// A storage without entries still works; the Runtime then cannot keep sends that arrive while a
/// turn runs, and refuses them (`storage_error`) rather than overwrite the snapshot.
protocol KeyedRuntimeStorage: RuntimeStorage {
    func load(entry: String) throws -> JSON
    func save(entry: String, _ value: JSON) throws
    /// Deletes an entry for real; absence succeeds.
    func remove(entry: String) throws
}

/// Private local file storage with a process-safe advisory lock and atomic replacement.
/// Use an application-private directory; snapshots include runtime credentials.
final class FileRuntimeStorage: KeyedRuntimeStorage, @unchecked Sendable {
    private let url: URL
    private let mutex = NSLock()
    private var descriptor: Int32 = -1
    init(url: URL) { self.url = url }
    func acquire() throws {
        mutex.lock(); defer { mutex.unlock() }
        guard descriptor == -1 else { throw LegacyCrocheError("store_busy", "Storage is already owned") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw LegacyCrocheError("storage_error", "Could not open storage lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(fd); throw LegacyCrocheError("store_busy", "Storage is already owned")
        }
        descriptor = fd
    }
    func load() throws -> JSON {
        mutex.lock(); defer { mutex.unlock() }
        guard descriptor >= 0 else { throw LegacyCrocheError("storage_error", "Storage is not owned") }
        if !FileManager.default.fileExists(atPath: url.path) { return .null }
        let saved = try JSON(data: Data(contentsOf: url))
        guard saved.object != nil else { throw LegacyCrocheError("storage_error", "Existing Runtime snapshot must be an object") }
        return saved
    }
    func save(_ state: JSON) throws {
        mutex.lock(); defer { mutex.unlock() }
        guard descriptor >= 0 else { throw LegacyCrocheError("storage_error", "Storage is not owned") }
        try state.encoded().write(to: url, options: .atomic)
        _ = chmod(url.path, S_IRUSR | S_IWUSR)
    }
    func load(entry: String) throws -> JSON {
        mutex.lock(); defer { mutex.unlock() }
        let file = try sidecar(entry)
        if !FileManager.default.fileExists(atPath: file.path) { return .null }
        return try JSON(data: Data(contentsOf: file))
    }
    func save(entry: String, _ value: JSON) throws {
        mutex.lock(); defer { mutex.unlock() }
        let file = try sidecar(entry)
        try value.encoded().write(to: file, options: .atomic)
        _ = chmod(file.path, S_IRUSR | S_IWUSR)
    }
    private func sidecar(_ entry: String) throws -> URL {
        guard descriptor >= 0 else { throw LegacyCrocheError("storage_error", "Storage is not owned") }
        guard !entry.isEmpty, entry.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) }) else { throw LegacyCrocheError("storage_error", "Invalid storage entry") }
        return URL(fileURLWithPath: url.path + "." + entry)
    }
    func remove(entry: String) throws {
        mutex.lock(); defer { mutex.unlock() }
        try unlinkIfPresent(try sidecar(entry))
    }
    private func unlinkIfPresent(_ file: URL) throws {
        if unlink(file.path) != 0 && errno != ENOENT { throw LegacyCrocheError("storage_error", "Could not delete the storage entry") }
    }
    func remove() throws {
        try mutex.withLock {
            guard descriptor >= 0 else { throw LegacyCrocheError("storage_error", "Storage is not owned") }
            try unlinkIfPresent(url)
        }
    }

    func release() {
        mutex.lock(); defer { mutex.unlock() }
        if descriptor >= 0 { _ = flock(descriptor, LOCK_UN); _ = close(descriptor); descriptor = -1 }
    }
    deinit { release() }
}
