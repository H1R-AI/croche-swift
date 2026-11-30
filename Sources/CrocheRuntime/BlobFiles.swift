import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Private transport for Core's blob keys. Object files contain the original bytes.
final class BlobFiles: Sendable {
    struct Entry { let key: String; let size: UInt64 }
    struct Page { let entries: [Entry]; let nextCursor: String? }

    private let root: URL

    init(directory: URL) { root = directory.appendingPathComponent("blobs", isDirectory: true) }

    private static func valid(_ segment: Substring) -> Bool {
        segment.utf8.first.map { (48...57).contains($0) || (97...122).contains($0) || $0 == 126 } == true
            && segment.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || [45, 46, 95, 126].contains($0) }
    }

    private func directory(_ key: String, create: Bool) throws -> URL? {
        let segments = key.isEmpty ? [] : key.split(separator: "/", omittingEmptySubsequences: false)
        guard key.utf8.count <= 1024, segments.allSatisfy(Self.valid) else { throw CocoaError(.fileWriteInvalidFileName) }
        var path = root
        for segment in [""] + segments.map(String.init) {
            if !segment.isEmpty { path.appendPathComponent(segment, isDirectory: true) }
            if create {
                do {
                    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
                    try sync(path.deletingLastPathComponent())
                } catch let error as CocoaError where error.code == .fileWriteFileExists {}
            }
            do {
                let facts = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard facts.isDirectory == true, facts.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile && !create { return nil }
        }
        return path
    }

    func put(_ key: String, _ bytes: Data) throws {
        guard !key.isEmpty, let dir = try directory(key, create: true) else { throw CocoaError(.fileWriteInvalidFileName) }
        let temporary = dir.appendingPathComponent(".tmp-" + UUID().uuidString)
        try bytes.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try sync(temporary)
        guard rename(temporary.path, dir.appendingPathComponent("object").path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try sync(dir)
    }

    func get(_ key: String) throws -> Data? {
        guard !key.isEmpty, let dir = try directory(key, create: false) else { return nil }
        let file = dir.appendingPathComponent("object")
        do {
            let facts = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard facts.isRegularFile == true, facts.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func delete(_ key: String) throws {
        guard !key.isEmpty, let dir = try directory(key, create: false) else { return }
        if unlink(dir.appendingPathComponent("object").path) == 0 { try sync(dir) }
        else if errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    }

    func list(_ prefix: String, cursor: String?) throws -> Page {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var entries: [Entry] = []
        func walk(_ dir: URL, key: String) throws {
            for child in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) {
                let name = child.lastPathComponent
                let facts = try child.resourceValues(forKeys: keys)
                if facts.isSymbolicLink == true { continue }
                if name == "object", facts.isRegularFile == true, key.hasPrefix(prefix), cursor.map({ key > $0 }) ?? true {
                    guard let size = facts.fileSize, size >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                    entries.append(Entry(key: key, size: UInt64(size)))
                } else if facts.isDirectory == true, Self.valid(name[...]) {
                    let next = key.isEmpty ? name : key + "/" + name
                    if next.hasPrefix(prefix) || prefix.hasPrefix(next + "/") { try walk(child, key: next) }
                }
            }
        }
        let parent = prefix.lastIndex(of: "/").map { String(prefix[..<$0]) } ?? ""
        if let dir = try directory(parent, create: false) { try walk(dir, key: parent) }
        entries.sort { $0.key < $1.key }
        let page = Array(entries.prefix(1_000))
        return Page(entries: page, nextCursor: entries.count > page.count ? page.last?.key : nil)
    }

    /// Core has drained the exact owner scope before invoking this.
    func purgeStaging(_ prefix: String) throws {
        guard prefix.count > 1, prefix.hasSuffix("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        guard let dir = try directory(String(prefix.dropLast()), create: false) else { return }
        try removeStagedFiles(dir)
    }

    private func removeStagedFiles(_ dir: URL) throws {
        // The exact owner lease covers the no-follow check and subsequent unlink.
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let child = dir.appendingPathComponent(name)
            var info = stat()
            guard lstat(child.path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadUnknown)
            }
            let type = info.st_mode & mode_t(S_IFMT)
            if type == mode_t(S_IFREG), name.hasPrefix(".tmp-") {
                guard unlink(child.path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
            } else if type == mode_t(S_IFDIR), Self.valid(name[...]) {
                try removeStagedFiles(child)
            }
        }
        try sync(dir)
    }

    private func sync(_ path: URL) throws {
        let fd = open(path.path, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
