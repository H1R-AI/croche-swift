import Foundation
import CrocheFFI

/// Core's one result envelope. A plugin's output remains arbitrary JSON.
public enum RunToolResult: Sendable {
    /// The tool ran and returned a value.
    public struct Ok: Sendable {
        /// The call id passed to `runTool`.
        public let id: String
        /// The tool's output, as the tool returned it.
        public let output: JSON
        /// Files the tool produced.
        public let attachments: [AppStreamContract.Attachment]
        /// Cost in credits; `nil` unless reported.
        public let cost: Double?
        /// `reported`, `unknown`, `none`, or a status this SDK does not know yet.
        public let costStatus: String
    }
    /// The tool ran and failed.
    public struct Failed: Sendable {
        /// The call id passed to `runTool`.
        public let id: String
        /// Core's error code.
        public let code: String
        /// Core's description of the failure.
        public let message: String
        /// The error's category.
        public let category: ErrorCategory
        /// Cost in credits; `nil` unless reported.
        public let cost: Double?
        /// `reported`, `unknown`, `none`, or a status this SDK does not know yet.
        public let costStatus: String
    }
    /// The process stopped while this call was running, so its outcome is unknown. Core does not run the same id again.
    public struct Lost: Sendable {
        /// The call id passed to `runTool`.
        public let id: String
        /// `outcome_unknown`.
        public let code: String
        /// Core's description.
        public let message: String
        /// `.closed`.
        public let category: ErrorCategory
    }
    /// See ``Ok``.
    case ok(Ok)
    /// See ``Failed``.
    case failed(Failed)
    /// See ``Lost``.
    case lost(Lost)
    /// A status this SDK does not know, with every field kept.
    case unknown(status: String, fields: JSON)

    init(_ value: JSON) throws {
        func string(_ key: String) throws -> String {
            guard let result = value[key].string else { throw malformed("runTool \(key)") }
            return result
        }
        func category() throws -> ErrorCategory {
            guard let result = ErrorCategory(rawValue: try string("category")) else { throw malformed("runTool category") }
            return result
        }
        switch try string("status") {
        case "ok":
            guard value.object?["output"] != nil else { throw malformed("runTool output") }
            let attachments = try JSONDecoder().decode([AppStreamContract.Attachment].self,
                from: Data(text(value["attachments"]).utf8))
            self = .ok(Ok(id: try string("id"), output: value["output"], attachments: attachments,
                cost: value["cost"].number, costStatus: try string("costStatus")))
        case "failed":
            self = .failed(Failed(id: try string("id"), code: try string("code"), message: try string("message"),
                category: try category(), cost: value["cost"].number, costStatus: try string("costStatus")))
        case "lost":
            self = .lost(Lost(id: try string("id"), code: try string("code"), message: try string("message"), category: try category()))
        case let status: self = .unknown(status: status, fields: value)
        }
    }
}

public extension Croche {
    /// Let an app button run a tool outside chat, such as generating an image for a form.
    ///
    /// Cancelling the Task detaches this caller; Core owns the dispatched effect.
    func runTool(_ name: String, args: [String: JSON], id: String) async throws -> RunToolResult {
        let core = try self.core, arguments = text(.object(args)), options = text(.object(["id": .string(id)]))
        return try RunToolResult(reply(try await cancellable {
            try core.runTool(name: name, argsJson: arguments, optionsJson: options, cancel: $0)
        }))
    }
}
