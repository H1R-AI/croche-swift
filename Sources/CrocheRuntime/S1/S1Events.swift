import Foundation

// The reader types are GENERATED from Core's Rust contract (GeneratedAppStream.swift), as in TS
// (APP-API: AgentEvent, MessageEnd and InputDisposition).
/// One subscription event. A type this SDK does not know arrives as `.unknown(type:fields:)` with
/// every field kept.
public typealias AgentEvent = AppStreamContract.AgentEvent
/// The end of one agent reply, with its final text and status.
public typealias MessageEnd = AppStreamContract.MessageEnd
/// A file kept with a conversation: an image the user sent, or one a tool produced.
public typealias Attachment = AppStreamContract.Attachment
/// What happened to one input: its status and, when it failed, the error.
public typealias InputDisposition = AppStreamContract.InputDisposition
/// `send`'s answer: Core has ACCEPTED the input. `error` is set when the input already failed.
public typealias SendReceipt = AppStreamContract.SendReceipt
/// `request`'s answer: the input is final. `gap` is true when Core says so, nil when absent.
public typealias RequestResult = AppStreamContract.RequestResult
/// `{code, category, message}` on a failed receipt, result, input or message.
public typealias EventError = AppStreamContract.EventError

/// Options for ``CrocheAgent/subscribe(_:)``. Give `initialMessages` or `after`, not both.
public struct SubscribeOptions: Sendable {
    /// How many of the latest messages to deliver before the `snapshot`: 0-256, default 50.
    public var initialMessages: Int?
    /// Resume after a cursor from an earlier subscription. Missed events arrive first, as events or as a `gap`.
    /// A cursor from another log, or past its end, gets one `error` event with `cursor_reset` and the subscription ends.
    public var after: Cursor?
    /// Update the transcript and controls together as the agent makes progress.
    ///
    /// A throw reaches Core as the delivery's `threw` fact; Core decides what follows.
    public var onEvent: @Sendable (AgentEvent) async throws -> Void
    /// Creates subscribe options. Core validates them when you subscribe.
    public init(initialMessages: Int? = nil, after: Cursor? = nil,
                onEvent: @escaping @Sendable (AgentEvent) async throws -> Void) {
        self.initialMessages = initialMessages; self.after = after; self.onEvent = onEvent
    }
}
