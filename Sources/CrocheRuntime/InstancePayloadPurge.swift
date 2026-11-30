import Foundation

/// Prepared physical I/O only; Core retains exact instance custody and owns scope selection.
struct InstancePayloadPlan {
    let eraseTemps: () throws -> Void
    let durable: () throws -> Void
    let eraseValues: () throws -> Void
}

func planInstancePayloads(_ root: URL, area: String, prefix: String,
                          sync: @escaping (URL) throws -> Void) throws -> InstancePayloadPlan {
    guard PlatformStorage.valid(prefix), prefix.count > 1, prefix.hasSuffix("/") else {
        throw LegacyCrocheError("storage_error", "Invalid purge prefix.")
    }
    let base = root.appendingPathComponent(area, isDirectory: true).standardizedFileURL
    let manager = FileManager.default
    var temps: [URL] = [], values: [URL] = [], directories: Set<URL> = []
    func invalid() -> LegacyCrocheError { LegacyCrocheError("storage_error", "Invalid payload path.") }
    func decode(_ hex: String) throws -> String {
        let digits = Array(hex.utf8)
        guard !digits.isEmpty, digits.count % 2 == 0 else { throw invalid() }
        var bytes: [UInt8] = []
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[i..<i+2], as: UTF8.self), radix: 16) else { throw invalid() }
            bytes.append(byte)
        }
        guard let key = String(bytes: bytes, encoding: .utf8), PlatformStorage.valid(key) else { throw invalid() }
        return key
    }
    let exists: Bool
    do {
        // Check the backend-managed ancestor before following it into either area.
        let rootAttributes = try manager.attributesOfItem(atPath: root.path)
        guard rootAttributes[.type] as? FileAttributeType == .typeDirectory else { throw invalid() }
        let attributes = try manager.attributesOfItem(atPath: base.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw invalid() }
        exists = true
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
        exists = false
    }
    if exists {
        let canonicalBase = base.resolvingSymlinksInPath()
        var enumerationError: Error?
        guard let entries = manager.enumerator(at: canonicalBase, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey], errorHandler: { _, error in enumerationError = error; return false }) else { throw invalid() }
        for case let file as URL in entries {
            let kind = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            let components = file.standardizedFileURL.pathComponents
            guard components.starts(with: canonicalBase.pathComponents) else { throw invalid() }
            let parts = Array(components.dropFirst(canonicalBase.pathComponents.count))
            if kind.isDirectory == true, kind.isSymbolicLink != true {
                guard parts.count == 1 else { throw invalid() }
                let head = try decode(parts[0])
                // Include retained empty head dirs so retry durably acknowledges a prior temp unlink.
                if prefix.hasPrefix(head) || head.hasPrefix(prefix) { directories.insert(file) }
                continue
            }
            guard parts.count == 2, let dot = parts[1].firstIndex(of: ".") else { throw invalid() }
            let tail = parts[1], suffix = String(tail[dot...])
            guard parts[0].count <= 200, dot == tail.startIndex || parts[0].count == 200 else { throw invalid() }
            let key = try decode(parts[0] + tail[..<dot])
            guard key.hasPrefix(prefix) else { continue }
            guard kind.isRegularFile == true, kind.isSymbolicLink != true else { throw invalid() }
            if suffix == ".value" { values.append(file) }
            else if suffix.hasPrefix(".value.tmp-"), UUID(uuidString: String(suffix.dropFirst(".value.tmp-".count))) != nil { temps.append(file) }
            else { throw invalid() }
            directories.insert(file.deletingLastPathComponent())
        }
        if let enumerationError { throw enumerationError }
    }
    func erase(_ files: [URL]) throws {
        for file in files {
            do { try manager.removeItem(at: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { /* idempotent retry */ }
        }
    }
    return InstancePayloadPlan(eraseTemps: { try erase(temps) }, durable: { for directory in directories { try sync(directory) } }, eraseValues: { try erase(values) })
}

/// Erases every payload file of one instance, not log-floor pruning.
func eraseInstancePayloads(values: InstancePayloadPlan?, secrets: InstancePayloadPlan?,
                           deleteSecret: () throws -> Void = {}, deleteState: () throws -> Void = {}) throws {
    try values?.eraseTemps(); try secrets?.eraseTemps()
    try values?.durable(); try secrets?.durable()
    try deleteSecret()
    try secrets?.eraseValues(); try secrets?.durable()
    try deleteState()
    try values?.eraseValues(); try values?.durable()
}
