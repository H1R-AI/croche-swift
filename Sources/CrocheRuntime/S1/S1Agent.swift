import Foundation
import CrocheFFI

/// One fact the agent remembers, as listed by ``CrocheAgent/Memory/list(_:)``.
public struct MemoryItem: Sendable, Equatable {
    /// Core's id for the item; pass it to ``CrocheAgent/Memory/delete(_:)``.
    public let id: String
    /// The remembered text.
    public let text: String
    /// The whole item, including fields this SDK does not read.
    public let fields: JSON
}

/// One instance, self-contained.
public final class CrocheAgent: Sendable {
    let handle: S1HandleOwner<CoreAgent>
    var core: CoreAgent { get throws { try handle.value() } }
    /// The agent id this handle was opened for.
    public let id: String
    /// nil = the default instance.
    public let instance: String?
    init(core: CoreAgent) { self.handle = S1HandleOwner(core); id = core.id(); instance = core.instance() }

    /// Load an attachment when someone opens it from this conversation.
    public func attachment(_ id: String) async throws -> AttachmentData { let core = try self.core; return try decode(AttachmentData.self, await blocking { try core.attachment(id: id) }) }
    /// Let a user remove a file they no longer want kept with this conversation.
    public func deleteAttachment(_ id: String) async throws { let core = try self.core; try await blocking { try core.deleteAttachment(id: id) } }
    /// Show the files a user can revisit from this conversation.
    public func listAttachments(_ options: ListOptions? = nil) async throws -> Page<Attachment> {
        let core = try self.core, options = options?.optionsJson
        return try page(try await blocking { try core.listAttachments(optionsJson: options) }, "attachment list") { try decode(Attachment.self, text($0)) }
    }
    /// Bring a file from another conversation into this one before sharing it here.
    public func copyAttachment(_ source: AttachmentSource) async throws -> Attachment { let core = try self.core, json = text(source.json); return try decode(Attachment.self, await blocking { try core.copyAttachment(sourceJson: json) }) }
    /// Let the app drop its hold on a file when the user removes it from a draft.
    public func releaseAttachment(_ id: String) async throws { let core = try self.core; try await blocking { try core.releaseAttachment(id: id) } }

    /// Accept input from chat without making the UI wait for the reply.
    ///
    /// Returns when Core has ACCEPTED the input. Cancelling the Task before acceptance = never
    /// queued; after it = `aborted` (the input continues).
    public func send(_ text: String, _ options: SendOptions = SendOptions()) async throws -> SendReceipt {
        try await send(SendInput(input: [.text(text)]), options)
    }
    /// Accept input from chat without making the UI wait for the reply.
    public func send(_ input: SendInput, _ options: SendOptions = SendOptions()) async throws -> SendReceipt {
        let core = try self.core, (input, images, options) = try Self.wire(input, options.responseFormat, wait: nil, maxWebSearchCalls: options.maxWebSearchCalls)
        return try Self.receipt(try await cancellable { try core.send(inputJson: input, images: images, optionsJson: options, cancel: $0) })
    }
    /// Core's reply decodes straight into the generated contract type, `error` included.
    static func receipt(_ value: String) throws -> SendReceipt { try decode(SendReceipt.self, value) }

    /// Wait for an outcome when an app workflow needs to decide what happens next.
    ///
    /// Returns when the input is final; with `wait: .idle`, when the agent is idle too.
    public func request(_ text: String, _ options: RequestOptions = RequestOptions()) async throws -> RequestResult {
        try await request(SendInput(input: [.text(text)]), options)
    }
    /// Wait for an outcome when an app workflow needs to decide what happens next.
    public func request(_ input: SendInput, _ options: RequestOptions = RequestOptions()) async throws -> RequestResult {
        let core = try self.core, (input, images, options) = try Self.wire(input, options.responseFormat, wait: options.wait, maxWebSearchCalls: options.maxWebSearchCalls)
        return try Self.requestResult(try await cancellable { try core.request(inputJson: input, images: images, optionsJson: options, cancel: $0) })
    }
    static func requestResult(_ value: String) throws -> RequestResult { try decode(RequestResult.self, value) }

    /// Byte images ride beside the JSON as owned bytes indexed into `input` (the element is
    /// `{type: image, alt?}`; Core joins the position); never base64. Core sniffs and validates them.
    static func wire(_ input: SendInput, _ responseFormat: JSON?, wait: RequestWait?, maxWebSearchCalls: Int?) throws -> (String, [CoreAttachmentInput], String?) {
        let images = input.imageCaptures().map { CoreAttachmentInput(element: UInt32($0.element), bytes: $0.bytes) }
        var options: [String: JSON] = [:]
        if let responseFormat { options["responseFormat"] = responseFormat }
        if let maxWebSearchCalls { options["maxWebSearchCalls"] = .number(Double(maxWebSearchCalls)) }
        if wait == .idle { options["wait"] = .string("idle") }
        return (text(try input.wireJSON()), images, options.isEmpty ? nil : text(.object(options)))
    }

    /// Keep a chat screen in step with the agent as messages and tool activity arrive.
    ///
    /// `onEvent` runs serially on the main thread; a delivery counts as handled once it returns.
    /// Core's refusal is thrown unchanged, as in every SDK.
    public func subscribe(_ options: SubscribeOptions) throws -> Subscription {
        var selection: [String: JSON] = [:]
        if let initialMessages = options.initialMessages { selection["initialMessages"] = .number(Double(initialMessages)) }
        if let after = options.after { selection["after"] = .object(["logId": .string(after.logId), "seq": .number(Double(after.seq))]) }
        let selectionJson = text(.object(selection))
        do {
            let subscription = Subscription(core: try core.subscribe(selectionJson: selectionJson, eventSink: EventSinkAdapter(options.onEvent)))
            try handle.adopt(subscription.handle)
            return subscription
        }
        catch { throw CrocheError(error) }
    }

    /// Let the user stop a reply or withdraw input they no longer want processed.
    ///
    /// The one cross-handle cancel; returns once Core has durably recorded it.
    public func cancel(_ id: String? = nil) async throws {
        let core = try self.core
        try await blocking { try core.cancel(inputId: id) }
    }
    /// Let a user clear the conversation they see while keeping the agent available.
    ///
    /// Clears the whole conversation. The app empties its list on the `cleared` event.
    public func clearHistory() async throws {
        let core = try self.core
        try await blocking { try core.clearHistory(optionsJson: nil) }
    }
    /// The agent's memory for this instance: list, delete, clear and turn it on or off.
    public var memory: Memory { Memory(handle: handle) }

    /// Limit an agent to the actions appropriate for the user’s current workflow.
    ///
    /// As if `agent()` had opened with this list, from the NEXT turn; may widen past it.
    public func setTools(_ scope: ToolScope) async throws {
        let core = try self.core, scope = text(scope.json(\.json))
        try await blocking { try core.setTools(scopeJson: scope) }
    }
    /// Restore the usual actions after the user leaves a restricted workflow.
    ///
    /// Back to `agent()`'s open scope.
    public func resetTools() async throws {
        let core = try self.core
        try await blocking { try core.resetTools() }
    }
    /// Give an agent help material relevant to the screen or workspace the user is in.
    public func setWiki(_ scope: WikiScope) async throws {
        let core = try self.core, scope = text(scope.json(\.json))
        try await blocking { try core.setWiki(scopeJson: scope) }
    }
    /// Restore the usual help material after the user leaves a specialized workspace.
    public func resetWiki() async throws {
        let core = try self.core
        try await blocking { try core.resetWiki() }
    }
    /// Release an agent when the app leaves its conversation and no longer needs the handle.
    public func close() async throws {
        let handle = self.handle
        try await blocking { try handle.shutdown { try $0.shutdown() } }
    }

    /// Memory operations for one agent instance. It shares the agent's handle, so it stops working once the agent is closed.
    public struct Memory: Sendable {
        let handle: S1HandleOwner<CoreAgent>
        var core: CoreAgent { get throws { try handle.value() } }
        /// Show the user what the agent remembers so they can review it.
        public func list(_ options: ListOptions? = nil) async throws -> Page<MemoryItem> {
            let core = try self.core, options = options?.optionsJson
            return try page(try await blocking { try core.memoryList(optionsJson: options) }, "memory list") { item in
                guard let id = item["id"].string, let text = item["text"].string else { throw malformed("memory item") }
                return MemoryItem(id: id, text: text, fields: item)
            }
        }
        /// Let the user remove one remembered fact without clearing the rest.
        public func delete(_ id: String) async throws {
            let core = try self.core
            try await blocking { try core.memoryDelete(id: id) }
        }
        /// Let the user start over with a clean memory while keeping their conversation.
        public func clear() async throws {
            let core = try self.core
            try await blocking { try core.memoryClear() }
        }
        /// Let the user choose whether the agent uses memory in this conversation.
        public func enabled(_ on: Bool) async throws {
            let core = try self.core
            try await blocking { try core.memoryEnabled(on: on) }
        }
    }

    /// Nested: a top-level `Subscription` collides with Combine's.
    public final class Subscription: Sendable {
        let handle: S1HandleOwner<CoreSubscription>
        var core: CoreSubscription { get throws { try handle.value() } }
        init(core: CoreSubscription) { self.handle = S1HandleOwner(core) }
        /// Load older messages into the same chat view when the user scrolls back.
        ///
        /// Older pages, as `page` events on the same `onEvent`.
        public func history(before: Int? = nil, limit: Int) async throws {
            let core = try self.core
            var options: [String: JSON] = ["limit": .number(Double(limit))]
            if let before { options["before"] = .number(Double(before)) }
            let text = text(.object(options))
            try await blocking { try core.history(optionsJson: text) }
        }
        /// Stop routing updates to a chat view that has been dismissed.
        public func close() { try? handle.shutdown { $0.shutdown() } }
        /// `true` once the subscription delivers no more events: after ``close()``, after an `error` or `replaced`
        /// event, or once its agent handle is released.
        public var ended: Bool { (try? handle.value().ended()) ?? true }
    }
}

func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
    do { return try JSONDecoder().decode(type, from: Data(text.utf8)) }
    catch { throw CrocheError(code: "internal", message: "Core's reply is malformed.", category: .internal) }
}

/// Core's event delivery. Decodes with the GENERATED reader, posts to the main thread; on THAT
/// stack, `tryEnter` immediately before the app's handler (false = no entry), then reports how it
/// finished: `returned`, or `threw` with the thrown value's facts (TS events.ts). Core assigns the
/// codes (`handler_failed`). No SDK queue, no wait at close: queue and close policy are Core's.
final class EventSinkAdapter: CoreEventSink, @unchecked Sendable {
    private let onEvent: @Sendable (AgentEvent) async throws -> Void
    init(_ onEvent: @escaping @Sendable (AgentEvent) async throws -> Void) { self.onEvent = onEvent }

    static let returned = #"{"outcome":"returned"}"#
    /// `{outcome:"threw", error:{name, message, code?}}`: facts only, as TS `thrownFacts`.
    static func threw(_ error: Error) -> String {
        var facts: [String: JSON] = ["name": .string(String(reflecting: type(of: error)))]
        if let error = error as? CrocheError {
            facts["message"] = .string(error.message); facts["code"] = .string(error.code)
        } else {
            facts["message"] = .string("\(error)")
        }
        return (strictText(.object(["outcome": .string("threw"), "error": .object(facts)]))) ?? #"{"outcome":"threw"}"#
    }

    func deliver(deliveryId: String, eventJson: String, delivery: CoreDelivery) throws {
        try deliver(eventJson, delivery)
    }

    /// The seam tests drive with a fake gate (Keel 14:40Z); Core's side of the fence is proven in
    /// Rust/WASM with `for_tests`. Returns the main-actor task.
    @discardableResult
    func deliver(_ eventJson: String, _ delivery: any DeliveryGate) throws -> Task<Void, Never> {
        let event: AgentEvent
        do { event = try JSONDecoder().decode(AgentEvent.self, from: Data(eventJson.utf8)) }
        catch { throw MalformedEvent(reason: "\(error)") }
        let onEvent = self.onEvent
        return Task { @MainActor in
            guard delivery.tryEnter() else { return }
            do { try await onEvent(event); delivery.complete(outcomeJson: Self.returned) }
            catch { delivery.complete(outcomeJson: Self.threw(error)) }
        }
    }
}

/// A Core event the generated reader cannot read. The sink has NO error codes (Atlas's PAL error
/// contract): this untyped transport exception reaches Core, which classifies it (`internal`).
struct MalformedEvent: Error, CustomStringConvertible {
    let reason: String
    var description: String { "Core's event is not an AgentEvent: \(reason)" }
}

/// Core's per-delivery fence: entry is checked on the handler's own stack, then the outcome reported.
protocol DeliveryGate: Sendable {
    func tryEnter() -> Bool
    func complete(outcomeJson: String)
}
extension CoreDelivery: DeliveryGate {}
