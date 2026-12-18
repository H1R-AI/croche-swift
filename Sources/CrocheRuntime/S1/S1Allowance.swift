import Foundation
import CrocheFFI

extension Croche {
    /// The per-user daily spending limit for this Croche's user.
    public var allowance: Allowance { Allowance(handle: handle) }

    /// This Croche's user's allowance. All validation and admission logic is Core's.
    public struct Allowance: Sendable {
        let handle: S1HandleOwner<CoreCroche>
        var core: CoreCroche { get throws { try handle.value() } }
        // Founder 2026-11-21; the same call as TS/RN `croche.allowance.set` and Kotlin `allowance.set`.
        /// Set this user's allowance: the most credits the runtime lets this user spend per UTC day.
        /// Absolute, it replaces the earlier value; `nil` returns the user to Studio's default. The runtime
        /// counts and enforces it from its own storage; Croche Cloud keeps no per-user ledger.
        /// When Studio's "Let the app set each user's allowance" is off, it throws `user_allowance_disabled`
        /// and stores nothing, so a call that returns means the limit took effect.
        public func set(_ limit: Double?) async throws {
            let core = try self.core, input = text(limit.map(JSON.number) ?? .null)
            try await blocking { try core.allowanceSet(limitJson: input) }
        }
    }
}
