import Foundation

// Test-only redirection keeps host gates inside their own worktree, out of Keychain/private app storage.
enum NativeProjectFiles {
    nonisolated(unsafe) static var testing: URL?
    static func directory(projectDirectory: URL?) throws -> URL {
        if let testing { return testing }
        #if os(Linux)
        guard let projectDirectory else { throw LegacyCrocheError("storage_error", "This platform requires projectDirectory") }
        return projectDirectory
        #else
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let url = base.appendingPathComponent("croche", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var excluded = url, values = URLResourceValues(); values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        return url
        #endif
    }
}
