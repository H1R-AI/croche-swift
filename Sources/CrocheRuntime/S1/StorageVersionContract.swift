import Foundation
import CrocheFFI

struct VersionedValue: Sendable, Equatable {
    let value: String?, version: String?
    init(value: String?, version: String?) { self.value = value; self.version = version }
}
enum WriteOutcome: Sendable, Equatable { case written(version: String?), conflict(version: String?) }

func logicalStorageKey(_ key: String) throws -> String {
    guard key.split(separator: "/", omittingEmptySubsequences: true).last != ".p1" else {
        throw CoreStorageFailure.Failure(detail: "Reserved storage sibling")
    }
    return key
}
func versionedStorageKey(_ key: String) throws -> String {
    _ = try logicalStorageKey(key)
    guard PlatformStorage.valid(key), key.utf8.count <= 196, !key.split(separator: "/").contains("secret-index") else {
        throw CoreStorageFailure.Failure(detail: "Invalid versioned storage key")
    }
    return key
}
func storageVersion(_ token: String?) throws -> String? {
    if let token {
        guard (1...128).contains(token.utf8.count), token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw CoreStorageFailure.Failure(detail: "Invalid storage version")
        }
    }
    return token
}
extension VersionedValue {
    func core() throws -> CoreVersionedValue {
        let token = try storageVersion(version)
        guard (value == nil) == (token == nil) else { throw CoreStorageFailure.Failure(detail: "Unpaired storage value and version") }
        return CoreVersionedValue(value: value, version: token)
    }
}
extension WriteOutcome {
    func core(for requestedValue: String?) throws -> CoreWriteOutcome {
        switch self {
        case let .conflict(version): return .conflict(version: try storageVersion(version))
        case let .written(version):
            let token = try storageVersion(version)
            guard (requestedValue == nil) == (token == nil) else { throw CoreStorageFailure.Failure(detail: "Written version does not match request") }
            guard token != "legacy" else { throw CoreStorageFailure.Failure(detail: "Written must return a new storage version") }
            return .written(version: token)
        }
    }
}

func storageNullableString(_ value: Any?) throws -> String? {
    guard let value else { throw CoreStorageFailure.Failure(detail: "Missing storage field") }
    if value is NSNull { return nil }
    guard let text = value as? String else { throw CoreStorageFailure.Failure(detail: "Invalid storage field") }
    return text
}
func decodeStorageValue(_ value: Any) throws -> CoreVersionedValue {
    guard let row = value as? [String: Any] else { throw CoreStorageFailure.Failure(detail: "Invalid versioned reply") }
    return try VersionedValue(value: storageNullableString(row["value"]), version: storageNullableString(row["version"])).core()
}
func decodeStorageOutcome(_ value: Any, for request: String?) throws -> CoreWriteOutcome {
    guard let row = value as? [String: Any] else { throw CoreStorageFailure.Failure(detail: "Invalid conditional reply") }
    let version = try storageNullableString(row["version"])
    switch row["type"] as? String {
    case "written": return try WriteOutcome.written(version: version).core(for: request)
    case "conflict": return try WriteOutcome.conflict(version: version).core(for: request)
    default: throw CoreStorageFailure.Failure(detail: "Invalid conditional outcome")
    }
}
