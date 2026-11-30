import Foundation
import CrocheFFI

// Founder 2026-11-22 02:31:47Z.
/// How Croche Cloud verified this installation (``Croche/verification()``).
/// Verification is not access: a withheld key leaves it unchanged. The strings match TS/RN and Kotlin,
/// and the set is open (`String`, like `RunToolResult.costStatus`).
public struct Verification: Sendable, Equatable, Decodable {
    /// `attested`, `server`, `development`, `unverified`, or `unknown` (not registered yet, or Cloud did not say).
    public let status: String
    /// The device-side code of the last attestor attempt without a usable proof, or nil.
    /// Nil does not mean Cloud accepted a proof; read `status` for that.
    public let lastAttestation: String?

    /// Creates a verification value.
    public init(status: String, lastAttestation: String?) {
        self.status = status; self.lastAttestation = lastAttestation
    }
}

extension Croche {
    /// Let the app show how Croche Cloud verified this installation, or explain a withheld key.
    /// Read-only, from stored registration state; it never calls Cloud.
    public func verification() async throws -> Verification {
        let core = try self.core
        return try decode(Verification.self, await blocking { try core.verification() })
    }
}
