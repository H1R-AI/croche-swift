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
        /// `true` when your app already received this id's result: a same-id replay, or another caller
        /// of the same concurrent purchase. Core sends it only as `true`; only a process stop can lose the
        /// one unmarked delivery (an under-bill, never a second bill). Bill `cost` only from a result where this is `false`.
        public let replayed: Bool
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
        /// `true` when your app already received this id's result: a same-id replay, or another caller
        /// of the same concurrent purchase. Core sends it only as `true`; only a process stop can lose the
        /// one unmarked delivery (an under-bill, never a second bill). Bill `cost` only from a result where this is `false`.
        public let replayed: Bool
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
        /// `true` when your app already received this id's result: a same-id replay, or another caller
        /// of the same concurrent purchase. Core sends it only as `true`; only a process stop can lose the
        /// one unmarked delivery (an under-bill, never a second bill). A lost call has no cost.
        public let replayed: Bool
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
        let replayed = value["replayed"].bool == true
        switch try string("status") {
        case "ok":
            guard value.object?["output"] != nil else { throw malformed("runTool output") }
            let attachments = try JSONDecoder().decode([AppStreamContract.Attachment].self,
                from: Data(text(value["attachments"]).utf8))
            self = .ok(Ok(id: try string("id"), output: value["output"], attachments: attachments,
                cost: value["cost"].number, costStatus: try string("costStatus"), replayed: replayed))
        case "failed":
            self = .failed(Failed(id: try string("id"), code: try string("code"), message: try string("message"),
                category: try category(), cost: value["cost"].number, costStatus: try string("costStatus"), replayed: replayed))
        case "lost":
            self = .lost(Lost(id: try string("id"), code: try string("code"), message: try string("message"), category: try category(), replayed: replayed))
        case let status: self = .unknown(status: status, fields: value)
        }
    }
}

public extension Croche {
    /// Run a Core command outside a conversation: `image.generate`, `web.search`, or `web.open_reference`.
    /// An agent calls app-defined tools during a turn. A name outside the Core registry fails with
    /// `invalid_request`. A Core command closed to apps fails with `tool_unauthorized`.
    ///
    /// Core keeps only the last finished call. Its ID with the same command and arguments
    /// replays the result without buying again. Changing those inputs with that ID returns
    /// `idempotency_conflict`. Reusing an older ID starts a new purchase.
    ///
    /// Cancelling the Task detaches this caller; Core owns the dispatched effect.
    func runTool(_ name: String, args: [String: JSON], id: String) async throws -> RunToolResult {
        try await runTool(name, args: args, options: ["id": .string(id)])
    }

    /// The same call with reference images for `image.generate`, as TS `runTool(name, args, {id, references})`
    /// (Lark D1, 0.8.1: an iOS port of "generate this character from this photo" could not pass the photo).
    /// A separate overload so the existing signature and its callers stay unchanged.
    ///
    /// One to four references (an empty list is refused, as in TS), used in order, at most 3 MiB each and 6 MiB together. References must be
    /// `ImageInput`s made from bytes; a URI `ImageInput` is refused with `invalid_input`, as is any other
    /// command. They count in the ID's identity: the same ID with other, reordered or no references is
    /// `idempotency_conflict`. Croche does not store them.
    func runTool(_ name: String, args: [String: JSON], id: String, references: [ImageInput]) async throws -> RunToolResult {
        try await runTool(name, args: args, options: ["id": .string(id), "references": .array(references.map(\.referenceJSON))])
    }

    private func runTool(_ name: String, args: [String: JSON], options: [String: JSON]) async throws -> RunToolResult {
        let core = try self.core, arguments = text(.object(args)), options = text(.object(options))
        return try RunToolResult(reply(try await cancellable {
            try core.runTool(name: name, argsJson: arguments, optionsJson: options, cancel: $0)
        }))
    }
}

extension ImageInput {
    /// A runTool reference: `{type:'image', data, alt?}` with the bytes inline. Core sniffs the media type.
    /// A URI image goes as `{type:'image', uri, alt?}` and Core refuses it, so the app sees Core's code.
    var referenceJSON: JSON {
        var fields: [String: JSON] = ["type": .string("image")]
        if let bytes = capturedBytes { fields["data"] = .string(bytes.base64EncodedString()) }
        else if let uri { fields["uri"] = .string(uri) }
        if let alt { fields["alt"] = .string(alt) }
        return .object(fields)
    }
}
