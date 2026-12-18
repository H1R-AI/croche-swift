import Foundation
import CrocheFFI

/// What the model asked for. Bound arguments are already merged in by Core.
public struct ToolCall: Sendable {
    /// The manifest command key the model called.
    public let key: String
    /// The call's arguments, bound values included.
    public let args: [String: JSON]
}

/// The source owner and id for an explicit app-held attachment copy.
public struct AttachmentSource: Sendable {
    /// The agent that holds the attachment.
    public let agent: String
    /// The attachment id.
    public let id: String
    /// The instance that holds it, or `nil` for the default instance.
    public let instance: String?
    /// Creates an attachment source.
    public init(agent: String, id: String, instance: String? = nil) { self.agent = agent; self.id = id; self.instance = instance }
    var json: JSON { var value: [String: JSON] = ["agent": .string(agent), "id": .string(id)]; if let instance { value["instance"] = .string(instance) }; return .object(value) }
}
/// An original attachment read through Core's scoped capability. `data` is base64.
public struct AttachmentData: Sendable, Decodable, Equatable {
    /// The original's media type, such as `image/png`.
    public let mediaType: String
    /// The original bytes, base64-encoded.
    public let data: String
}
/// Who the call works for. Cancellation is the Task's: it fires on cancel, agent close and teardown.
public struct ToolContext: Sendable {
    /// The call id, matching the agent's tool event.
    public let callId: String
    let attachments: any CoreAttachmentReader
    /// Let an app tool read the file the user shared for that action.
    ///
    /// Reads from the calling instance only; a missing attachment fails with `unknown_id`.
    public func attachment(_ id: String) async throws -> AttachmentData {
        try decode(AttachmentData.self, await blocking { try attachments.attachment(id: id) })
    }
    /// The agent that made the call.
    public let agentId: String
    /// nil = the default instance.
    public let instance: String?
    /// The Croche's user, or `nil` when it was opened without one.
    public let user: String?
    /// The input ids this call works for (avoid buying twice).
    public let causedBy: [String]
}

/// One part of a tool's ``ToolResult/content(_:)`` result.
///
/// For images, `attach: true` keeps the original on the final message; omit it for model-only input. Any other
/// explicit value is refused with `invalid_tool_result`.
public enum ToolContent: Sendable, Equatable {
    /// Text for the model.
    case text(String)
    /// Base64 bytes.
    case image(mediaType: String, data: String, alt: String? = nil, attach: Bool? = nil)
    /// A `file://` URL, read by the native host.
    case imageFile(mediaType: String, uri: String, alt: String? = nil, attach: Bool? = nil)
}

/// A tool's tagged result. Returning nil is the empty result.
public enum ToolResult: Sendable, Equatable {
    /// Text and images for the model.
    case content([ToolContent])
    /// A JSON value for the model.
    case json(JSON)
}

/// Its message reaches the model verbatim. Core chooses every code.
public struct ToolError: Error, Sendable {
    /// The text the model sees.
    public let message: String
    /// Creates a tool error with the text the model sees.
    public init(_ message: String) { self.message = message }
}

/// Let the app apply its own permissions and use its own data for an action the agent requests.
public typealias ToolExecute = @Sendable (ToolCall, ToolContext) async throws -> ToolResult?

/// A manifest (JSON, the same on every SDK) plus its execute. Core validates the manifest
/// here: an invalid one throws `invalid_tool` with Core's path.
public final class ToolDefinition: Sendable {
    private let make: @Sendable () throws -> CoreToolDefinition
    /// The registered tool name, from the manifest.
    public let name: String
    init(make: @escaping @Sendable () throws -> CoreToolDefinition) throws {
        self.make = make
        // A validation export lasts only for this call; reusable public tools hold immutable inputs.
        name = try make().name()
    }
    convenience init(manifest: JSON, execute: @escaping ToolExecute) throws {
        let encoded = text(manifest)
        do { try self.init(make: { try CoreToolDefinition(manifestJson: encoded, execute: ToolExecuteAdapter(execute)) }) }
        catch { throw CrocheError(error) }
    }
    func core() throws -> CoreToolDefinition { try make() }
}

/// Let the agent use app-owned features such as looking up an order.
public func defineTool(_ manifest: JSON, _ execute: @escaping ToolExecute) throws -> ToolDefinition {
    try ToolDefinition(manifest: manifest, execute: execute)
}

// Leo 17:23Z.
/// Let the agent use app-owned features such as looking up an order.
///
/// The same, for a handler that returns a plain Swift value: String, a number,
/// Bool, nil, a Dictionary or Array of those, or any `Encodable`. It is serialized to JSON
/// mechanically (no policy); a `ToolResult` passes through and nil is "nothing to report", as
/// for `ToolExecute`. A value that has no JSON form (a non-finite number, a non-string key, a
/// class instance) reaches Core as `invalid_result`; Core chooses the code.
public func defineTool(_ manifest: JSON, _ execute: @escaping @Sendable (ToolCall, ToolContext) async throws -> (any Sendable)?) throws -> ToolDefinition {
    try ToolDefinition(manifest: manifest, execute: PlainToolValue.execute(execute))
}

/// Mechanical Swift value -> JSON for tool returns. Serialization only.
enum PlainToolValue {
    /// The value had no JSON form: the adapter reports `invalid_result`.
    struct Unconvertible: Error, CustomStringConvertible {
        let reason: String
        var description: String { "The tool's return value has no JSON form: \(reason)" }
    }

    /// The plain handler as a `ToolExecute`: a `ToolResult` passes through, nil is nothing to report.
    static func execute(_ plain: @escaping @Sendable (ToolCall, ToolContext) async throws -> (any Sendable)?) -> ToolExecute {
        { call, context in
            guard let value = try await plain(call, context) else { return nil }
            // A statement body returns `()`: it returned nothing, like nil (founder ruling
            // 2026-12-13 02:52Z), never invalid_result.
            if value is Void { return nil }
            if let result = value as? ToolResult { return result }
            let json = try json(value)
            return json == .null ? nil : .json(json)
        }
    }

    static func json(_ value: Any) throws -> JSON {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional { return try mirror.children.first.map { try json($0.value) } ?? .null }
        if value is NSNull { return .null }
        switch value {
        case let value as JSON: return value
        case let value as String: return .string(value)
        case let value as Bool: return .bool(value)
        case let value as Int: return try number(Double(exactly: value), "\(value)")
        case let value as Int8: return .number(Double(value))
        case let value as Int16: return .number(Double(value))
        case let value as Int32: return .number(Double(value))
        case let value as Int64: return try number(Double(exactly: value), "\(value)")
        case let value as UInt: return try number(Double(exactly: value), "\(value)")
        case let value as UInt8: return .number(Double(value))
        case let value as UInt16: return .number(Double(value))
        case let value as UInt32: return .number(Double(value))
        case let value as UInt64: return try number(Double(exactly: value), "\(value)")
        // A non-finite number has no JSON text: the adapter's encoding fallback sends invalid_result.
        case let value as Double: return .number(value)
        case let value as Float: return .number(Double(value))
        case let value as [String: Any]: return .object(try value.mapValues { try json($0) })
        case let value as [Any]: return .array(try value.map { try json($0) })
        case let value as any Encodable:
            do { return try JSON(data: JSONEncoder().encode(value)) }
            catch { throw Unconvertible(reason: "\(type(of: value)) did not encode: \(error)") }
        default: throw Unconvertible(reason: "\(type(of: value)) is not String, a number, Bool, nil, a Dictionary or Array of those, or Encodable")
        }
    }

    private static func number(_ value: Double?, _ text: String) throws -> JSON {
        guard let value else { throw Unconvertible(reason: "\(text) is not a number JSON can carry exactly") }
        return .number(value)
    }
}

/// `Croche.open` registration: a tool, or a tool with a bind for every agent. No commands or guide here.
public enum ToolRegistration: Sendable {
    /// The tool as defined, with no bind.
    case tool(ToolDefinition)
    /// The tool with argument values bound for every agent.
    ///
    /// `[:]` is an explicit empty bind and reaches Core as `{}`, distinct from `.tool`.
    case bound(ToolDefinition, bind: [String: JSON])

    /// The entry as the app wrote it, with only the opaque tool replaced by null (Atlas's S1
    /// ABI): a bare tool = null; a wrapper keeps every key. Core validates, never this layer.
    var json: JSON {
        switch self {
        case .tool: .null
        case .bound(_, let bind): .object(["tool": .null, "bind": .object(bind)])
        }
    }

    func core() throws -> CoreToolRegistration {
        switch self {
        case .tool(let tool): CoreToolRegistration(tool: try tool.core(), optionsJson: nil)
        case .bound(let tool, _): CoreToolRegistration(tool: try tool.core(), optionsJson: text(json))
        }
    }
}

/// Core-owned tools. Registered name `webSearch`.
public enum CrocheTools {
    /// Croche's paid web search tool.
    public static var webSearch: ToolDefinition { try! ToolDefinition(make: { coreWebSearch() }) }
    /// Croche's built-in image tool.
    public static var image: ToolDefinition { try! ToolDefinition(make: { coreImage() }) }
}

/// Core's execute callback, on a Core worker thread. Reports one tagged fact; Core applies policy
/// (tool_failed, cancelled, timeouts): empty | json | result | tool_error | handler_error | cancelled |
/// unavailable | invalid_result, discriminated by `type` (Atlas's pin, 10-30).
final class ToolExecuteAdapter: CoreToolExecute, @unchecked Sendable {
    private let execute: ToolExecute
    init(_ execute: @escaping ToolExecute) { self.execute = execute }

    func execute(callJson: String, contextJson: String, cancel: CancelToken, attachments: any CoreAttachmentReader) throws -> String {
        let call = try JSON(callJson), context = try JSON(contextJson)
        let toolCall = ToolCall(key: call["key"].string ?? "", args: call["args"].object ?? [:])
        let toolContext = ToolContext(callId: context["callId"].string ?? "", attachments: attachments, agentId: context["agentId"].string ?? "", instance: context["instance"].string,
                                         user: context["user"].string, causedBy: context["causedBy"].array?.compactMap(\.string) ?? [])
        let execute = self.execute
        let box = ResultBox<ToolResult?>()
        let done = DispatchSemaphore(value: 0)
        let task = appTask {
            do { box.set(.success(try await execute(toolCall, toolContext))) } catch { box.set(.failure(error)) }
            done.signal()
        }
        cancel.onCancel(callback: TaskCancel(task))
        done.wait()
        // A result JSON cannot carry (a non-finite number) is a transport fact; Core picks the code.
        return (strictText(Self.completion(box, cancelled: cancel.isCancelled()))) ?? #"{"type":"invalid_result"}"#
    }

    static func completion(_ box: ResultBox<ToolResult?>, cancelled: Bool) -> JSON {
        do {
            switch try box.get() {
            case nil: return .object(["type": .string("empty")])
            case .json(let value)?: return .object(["type": .string("json"), "value": value])
            case .content(let content)?: return .object(["type": .string("result"), "content": .array(content.map(\.json))])
            }
        } catch is PlainToolValue.Unconvertible {
            return .object(["type": .string("invalid_result")])
        } catch let error as ToolError {
            return .object(["type": .string("tool_error"), "message": .string(error.message)])
        } catch {
            if error is CancellationError || cancelled { return .object(["type": .string("cancelled")]) }
            // The throw passes unchanged; Core applies tool_failed and maps no code here.
            return .object(["type": .string("handler_error"),
                             "error": .object(["type": .string(String(reflecting: type(of: error))), "message": .string("\(error)")])])
        }
    }
}

private final class TaskCancel: CancelCallback, @unchecked Sendable {
    private let task: Task<Void, Never>
    init(_ task: Task<Void, Never>) { self.task = task }
    func cancelled() { task.cancel() }
}

extension ToolContent {
    var json: JSON {
        switch self {
        case .text(let text): .object(["type": .string("text"), "text": .string(text)])
        case .image(let mediaType, let data, let alt, let attach):
            Self.imageJSON(mediaType, "data", data, alt, attach)
        case .imageFile(let mediaType, let uri, let alt, let attach):
            Self.imageJSON(mediaType, "uri", uri, alt, attach)
        }
    }
}

extension ToolContent {
    private static func imageJSON(_ mediaType: String, _ key: String, _ source: String,
                                  _ alt: String?, _ attach: Bool?) -> JSON {
        var image: [String: JSON] = ["type": .string("image"), "mediaType": .string(mediaType), key: .string(source)]
        image["alt"] = alt.map(JSON.string)
        image["attach"] = attach.map(JSON.bool)
        return .object(image)
    }
}
