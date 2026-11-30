import Foundation
import CrocheFFI
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

struct LegacyToolContext: Sendable {
    let data: JSON
    let cancellation: RuntimeCancellation
    var callId: String { data["callId"].string ?? "" }
    var messageId: String { data["messageId"].string ?? "" }
    /// The opaque user id Croche issued; "" until Cloud has issued it.
    var userId: String { data["userId"].string ?? "" }
    /// Present when the Runtime config has an agentId.
    var agentId: String? { data["agentId"].string }
    var user: String? { data["user"].string }
    var crocheUserId: String? { data["crocheUserId"].string }
    var causedBy: [String] { data["causedBy"].array?.compactMap(\.string) ?? [] }
    var origin: String { data["origin"].string ?? "" }
    /// Where a `withResult` handler leaves its images for this call.
    let images: ImageSink?
    init(data: JSON, cancellation: RuntimeCancellation, images: ImageSink? = nil) {
        self.data = data; self.cancellation = cancellation; self.images = images
    }
}
/// An app command's handler. An async handler must not block its thread: a blocked thread can
/// stall the Runtime's own requests. Await instead, or wrap blocking work in `blockingTool`.
typealias ToolHandler = @Sendable (_ invocation: JSON, _ context: LegacyToolContext) async throws -> JSON

/// A handler for work that blocks its thread (synchronous I/O, a lock, a sleep). It runs on a
/// thread of its own, never on Swift's cooperative pool, on every OS. The call keeps its slot
/// until `body` returns, however long after a cancel; observe `context.cancellation` to stop.
///
///     tools: ["save": blockingTool { invocation, context in try database.write(invocation) }]
func blockingTool(_ body: @escaping @Sendable (_ invocation: JSON, _ context: LegacyToolContext) throws -> JSON) -> ToolHandler {
    { invocation, context in
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try body(invocation, context) }) }
            thread.name = "dev.croche.tool"
            thread.start()
        }
    }
}

/// One wiki document: a path such as `menu/stew.md` and its markdown (at most 64 KB; 2,000
/// documents and 8 MB in all). The title is the first `#` heading; optional frontmatter may set
/// `summary`, `keywords` and `agents` (only those agents see the document); `agents` given here
/// overrides the frontmatter's. An agent's own path globs are config: `"wiki": {"include": [...],
/// "exclude": [...]}`.
struct WikiDocument: Sendable, Equatable {
    let path: String
    let markdown: String
    let agents: [String]?
    init(path: String, markdown: String, agents: [String]? = nil) {
        self.path = path; self.markdown = markdown; self.agents = agents
    }
}

extension WikiDocument {
    /// The `.md` files under `directory` as wiki documents, paths relative to it with `/`
    /// (`menu/stew.md`), in name order. Subfolders are read; symbolic links and other files are
    /// skipped, as the other SDKs' loaders do.
    static func fromDirectory(_ directory: URL) throws -> [WikiDocument] {
        let files = FileManager.default
        var out: [WikiDocument] = []
        func walk(_ dir: URL, _ prefix: String) throws {
            let names: [String]
            do { names = try files.contentsOfDirectory(atPath: dir.path).sorted() }
            catch { throw LegacyCrocheError("invalid_wiki", "\(dir.path): \(error.localizedDescription)") }
            for name in names {
                let url = dir.appendingPathComponent(name)
                let path = prefix.isEmpty ? name : prefix + "/" + name
                // attributesOfItem does not follow a link, so a link is neither a folder nor a file.
                let type = (try? files.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                if type == .typeDirectory {
                    try walk(url, path)
                } else if type == .typeRegular && name.hasSuffix(".md") {
                    out.append(WikiDocument(path: path, markdown: String(decoding: try Data(contentsOf: url), as: UTF8.self)))
                }
            }
        }
        try walk(directory, "")
        return out
    }
    /// The documents in a folder shipped with the app (added to the target as a folder
    /// reference, so its subfolders survive): `WikiDocument.fromBundle()` reads `wiki/`.
    static func fromBundle(_ bundle: Bundle = .main, folder: String = "wiki") throws -> [WikiDocument] {
        guard let url = bundle.url(forResource: folder, withExtension: nil) else {
            throw LegacyCrocheError("invalid_wiki", "No folder \(folder) in the bundle: add it to the target as a folder reference.")
        }
        return try fromDirectory(url)
    }
}

/// What a write (memory, this user's own documents, the allowance) answers: `.applied`, with what
/// it did, or `.deferred`: it was called while another operation ran, was accepted, and applies in
/// call order when that operation ends. A message sent after the write sees it; one sent before
/// does not. It is held in this process until then: closing first drops it, and a write that
/// cannot apply then is reported as a `write.failed` debug event.
enum WriteResult<Value: Sendable>: Sendable {
    case applied(Value)
    case deferred

    init(_ answer: JSON, _ applied: (JSON) -> Value) {
        self = answer["deferred"].bool == true ? .deferred : .applied(applied(answer))
    }
}
extension WriteResult: Equatable where Value: Equatable {}

/// A send `beginSend` admitted. Its result, once: `result()` blocks a thread of its own, and
/// cancelling the awaiting Task cancels this send only.


final class RuntimeMemoryCache: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    var closed: Bool { lock.withLock { ended } }
    func close() { lock.withLock { ended = true } }
    private var snapshot: JSON = .object(["enabled": .bool(true), "text": .string(""), "updatedAt": .null, "compactedTurns": .number(0), "items": .array([])])
    var value: JSON { lock.withLock { snapshot } }
    func set(_ value: JSON) { lock.withLock { snapshot = value } }
}
