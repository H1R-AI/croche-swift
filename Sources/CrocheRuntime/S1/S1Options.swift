import Foundation

/// One entry = one tool, by its registered name. `bind` REPLACES the registration bind as a
/// whole; nil keeps it. Core validates every field.
public struct ToolEntry: Sendable, ExpressibleByStringLiteral {
    /// The registered tool name.
    public var tool: String
    /// Bound argument values for this agent; replaces the registration's `bind` as a whole.
    public var bind: [String: JSON]?
    /// Narrows the tool to these stable command keys from its manifest. `nil` allows all of them.
    public var commands: [String]?
    /// App guidance for this tool on this agent, added after the manifest guide and the agent's `toolGuide`.
    public var guide: String?
    /// Creates a tool entry.
    public init(tool: String, bind: [String: JSON]? = nil, commands: [String]? = nil, guide: String? = nil) {
        self.tool = tool; self.bind = bind; self.commands = commands; self.guide = guide
    }
    /// The tool by name, with nothing narrowed or bound.
    public init(stringLiteral name: String) { self.init(tool: name) }
    var json: JSON {
        guard bind != nil || commands != nil || guide != nil else { return .string(tool) }
        var fields: [String: JSON] = ["tool": .string(tool)]
        if let bind { fields["bind"] = .object(bind) }
        if let commands { fields["commands"] = .array(commands.map(JSON.string)) }
        if let guide { fields["guide"] = .string(guide) }
        return .object(fields)
    }
}

/// One entry = one path or glob, e.g. `"faq/**"`.
public struct WikiEntry: Sendable, ExpressibleByStringLiteral {
    /// A registered document path or a glob over them.
    public var doc: String
    /// App guidance on when the agent should use these documents.
    public var guide: String?
    /// Creates a wiki entry.
    public init(doc: String, guide: String? = nil) { self.doc = doc; self.guide = guide }
    /// The path or glob, without a guide.
    public init(stringLiteral doc: String) { self.init(doc: doc) }
    var json: JSON {
        guard let guide else { return .string(doc) }
        return .object(["doc": .string(doc), "guide": .string(guide)])
    }
}

/// `.all` = every registered; `[]` = none. In `AgentOptions`, nil also means all.
public enum Scope<Entry: Sendable>: Sendable, ExpressibleByArrayLiteral {
    /// Every registered entry.
    case all
    /// Exactly these entries; an empty list means none.
    case list([Entry])
    /// A list scope from an array literal.
    public init(arrayLiteral entries: Entry...) { self = .list(entries) }
}
/// The tools an agent may use.
public typealias ToolScope = Scope<ToolEntry>
/// The wiki documents an agent may read.
public typealias WikiScope = Scope<WikiEntry>

/// `{path, description, markdown}` or `{path, description, file}`. iOS resolves `file` as a
/// main-bundle resource or a `file://` URL, when Core reads it.
public enum WikiDoc: Sendable, Equatable {
    /// A document given inline as Markdown text.
    case markdown(path: String, description: String, markdown: String)
    /// A document read from a file when Core needs it. A missing file fails the turn that reads it.
    case file(path: String, description: String, file: String)
    var json: JSON {
        switch self {
        case let .markdown(path, description, markdown):
            .object(["path": .string(path), "description": .string(description), "markdown": .string(markdown)])
        case let .file(path, description, file):
            .object(["path": .string(path), "description": .string(description), "file": .string(file)])
        }
    }
    init(_ value: JSON) throws {
        guard let path = value["path"].string, let description = value["description"].string else {
            throw CrocheError(code: "internal", message: "Core's wiki document has no path or description.", category: .internal)
        }
        if let markdown = value["markdown"].string { self = .markdown(path: path, description: description, markdown: markdown) }
        else if let file = value["file"].string { self = .file(path: path, description: description, file: file) }
        else { throw CrocheError(code: "internal", message: "Core's wiki document has no body.", category: .internal) }
    }
}

/// A named instance of an agent: its own conversation and memory.
public struct AgentInstance: Sendable {
    /// The instance id, chosen by the app.
    public var id: String
    /// A patch over the agent config. NOT saved: pass it on every open.
    public var config: JSON?
    /// Creates an instance reference.
    public init(id: String, config: JSON? = nil) { self.id = id; self.config = config }
}

/// Options for ``Croche/agent(_:_:)``.
public struct AgentOptions: Sendable {
    /// nil = the agent's default instance.
    public var instance: AgentInstance?
    /// nil or `.all` = all registered; `[]` = none.
    public var tools: ToolScope?
    /// nil or `.all` = all registered documents; `[]` = none.
    public var wiki: WikiScope?
    /// Creates agent options.
    public init(instance: AgentInstance? = nil, tools: ToolScope? = nil, wiki: WikiScope? = nil) {
        self.instance = instance; self.tools = tools; self.wiki = wiki
    }
    var json: JSON {
        var fields: [String: JSON] = [:]
        if let instance {
            var value: [String: JSON] = ["id": .string(instance.id)]
            if let config = instance.config { value["config"] = config }
            fields["instance"] = .object(value)
        }
        if let tools { fields["tools"] = tools.json(\.json) }
        if let wiki { fields["wiki"] = wiki.json(\.json) }
        return .object(fields)
    }
}

/// Options for ``Croche/open(_:)``. The SDK passes every value to Core unchanged, and Core validates it.
public struct OpenOptions: Sendable {
    /// Identifies the Croche Cloud project.
    public var projectKey: String
    /// The app's stable id for the signed-in user. `nil` opens without a user.
    public var user: String?
    // ARCHITECTURE §2: the device locale is a PAL fact, never an SDK default.
    /// The user's language. `nil` omits it, and Core chooses from the device locale.
    public var language: String?
    /// The project config the app ships (schema 7), used until Croche Cloud delivers one.
    public var bundledConfig: JSON
    // APP-API gives an empty list its own meaning.
    /// The tools to register. `nil` omits the field and `[]` is sent as an empty list; this SDK passes either to
    /// Core unchanged.
    public var tools: [ToolRegistration]?
    /// nil = omitted; `[]` is sent as `[]`.
    public var wiki: [WikiDoc]?
    // ARCHITECTURE §2a.
    /// App-supplied adapters. A kind left out uses the platform default; `nil` uses the defaults for all kinds.
    public var adapters: [any Adapter]?
    /// A server key, for a trusted backend only. Never ship one in an app.
    public var serverKey: String?
    /// A development key, for development builds only.
    public var developmentKey: String?
    /// Per-instance History and notes budgets.
    public var archive: ArchiveOptions?
    // Every storage size has a default and an app setting (founder 2026-11-19).
    /// The byte budget of each instance's live stream log, the screen record used for replay.
    /// `nil` omits it, and Core uses its default of 4 MiB. Core validates the value (2 MiB to 1 GiB); this SDK
    /// passes it through unchanged.
    public var retentionBytes: Int?
    /// Total budget for the user's named instances, and each instance's budget for finished turns not yet sealed into
    /// History; a send past it fails with `store_full`. Default 32 MiB, at most 1 GiB. nil = omitted.
    public var instanceMaxBytes: Int?
    // Founder 2026-11-19, B27.
    /// The app wiki's limits: the largest document in markdown bytes
    /// (default 64 KiB; a larger one is refused, so split it) and the wiki's total (default
    /// 8 MiB). nil = omitted; Core validates and applies the defaults.
    public var wikiDocumentMaxBytes: Int?
    /// The wiki's total size limit (default 8 MiB). See `wikiDocumentMaxBytes`.
    public var wikiMaxBytes: Int?
    // B27.
    /// App-wide input and scheduling guards for every agent. Only app code sets them: a bundle cannot
    /// set them. nil = omitted; Core validates and applies the defaults.
    public var limits: LimitsOptions?
    /// Creates open options. Each `nil` is omitted, so Core applies its default.
    public init(projectKey: String, bundledConfig: JSON, user: String? = nil, language: String? = nil,
                tools: [ToolRegistration]? = nil, wiki: [WikiDoc]? = nil, adapters: [any Adapter]? = nil,
                serverKey: String? = nil, developmentKey: String? = nil, archive: ArchiveOptions? = nil,
                retentionBytes: Int? = nil, instanceMaxBytes: Int? = nil,
                wikiDocumentMaxBytes: Int? = nil, wikiMaxBytes: Int? = nil, limits: LimitsOptions? = nil) {
        self.projectKey = projectKey; self.bundledConfig = bundledConfig; self.user = user; self.language = language
        self.tools = tools; self.wiki = wiki; self.adapters = adapters; self.serverKey = serverKey; self.developmentKey = developmentKey; self.archive = archive
        self.retentionBytes = retentionBytes
        self.instanceMaxBytes = instanceMaxBytes
        self.wikiDocumentMaxBytes = wikiDocumentMaxBytes; self.wikiMaxBytes = wikiMaxBytes
        self.limits = limits
    }
    /// The WHOLE options as JSON (Atlas's S1 ABI): only the opaque tool and storage references
    /// become null; the tools themselves travel beside it as registrations, in this order.
    var json: JSON {
        var fields: [String: JSON] = ["projectKey": .string(projectKey), "bundledConfig": bundledConfig]
        if let user { fields["user"] = .string(user) }
        if let language { fields["language"] = .string(language) }
        if let tools { fields["tools"] = .array(tools.map(\.json)) }
        if let wiki { fields["wiki"] = .array(wiki.map(\.json)) }
        if let adapters { fields["adapters"] = .array(adapters.map { .object(["kind": .string($0.kind)]) }) }
        if let serverKey { fields["serverKey"] = .string(serverKey) }
        if let developmentKey { fields["developmentKey"] = .string(developmentKey) }
        if let archive { fields["archive"] = archive.json }
        if let retentionBytes { fields["retentionBytes"] = .number(Double(retentionBytes)) }
        if let instanceMaxBytes { fields["instanceMaxBytes"] = .number(Double(instanceMaxBytes)) }
        if let wikiDocumentMaxBytes { fields["wikiDocumentMaxBytes"] = .number(Double(wikiDocumentMaxBytes)) }
        if let wikiMaxBytes { fields["wikiMaxBytes"] = .number(Double(wikiMaxBytes)) }
        if let limits { fields["limits"] = limits.json }
        return .object(fields)
    }
}

/// `OpenOptions.limits`: each nil field is omitted and Core applies its default.
public struct LimitsOptions: Sendable, Equatable {
    /// Total user and app-event text of one send, 1_000...200_000 UTF-16 units (default 32_000).
    public var userTextChars: Int?
    /// Total app-state text of one send, 1_000...200_000 (default 32_000).
    public var appStateChars: Int?
    /// One tool result's value as compact JSON, 1_000...1_000_000 (default 200_000).
    public var toolResultChars: Int?
    /// Images per message or tool result, 1...16 (default 4). Image byte limits stay fixed.
    public var turnImages: Int?
    /// Schedule notes pending at once, 1...20 (default 20).
    public var pendingSchedules: Int?
    /// Creates limits; each `nil` keeps Core's default.
    public init(userTextChars: Int? = nil, appStateChars: Int? = nil, toolResultChars: Int? = nil,
                turnImages: Int? = nil, pendingSchedules: Int? = nil) {
        self.userTextChars = userTextChars; self.appStateChars = appStateChars
        self.toolResultChars = toolResultChars; self.turnImages = turnImages
        self.pendingSchedules = pendingSchedules
    }
    var json: JSON {
        var value: [String: JSON] = [:]
        if let userTextChars { value["userTextChars"] = .number(Double(userTextChars)) }
        if let appStateChars { value["appStateChars"] = .number(Double(appStateChars)) }
        if let toolResultChars { value["toolResultChars"] = .number(Double(toolResultChars)) }
        if let turnImages { value["turnImages"] = .number(Double(turnImages)) }
        if let pendingSchedules { value["pendingSchedules"] = .number(Double(pendingSchedules)) }
        return .object(value)
    }
}

/// `Croche.registerBackground`. `storage` = the one `open()` uses.
public struct BackgroundOptions: Sendable {
    /// Let the app react when scheduled work was delivered or could not run.
    public var sink: (@Sendable (BackgroundEvent) -> Void)?
    /// The same adapters as `open`, so background work uses the same stores.
    public var adapters: [any Adapter]?
    /// Creates background options.
    public init(sink: (@Sendable (BackgroundEvent) -> Void)? = nil, adapters: [any Adapter]? = nil) {
        self.sink = sink; self.adapters = adapters
    }
    /// The opaque sink and selected StateStore become null transport markers.
    var json: JSON {
        var fields: [String: JSON] = [:]
        if sink != nil { fields["sink"] = .null }
        if adapters?.contains(where: { $0.kind == "state" }) == true { fields["storage"] = .null }
        return .object(fields)
    }
}

/// `croche.deleteData(_:)` on an opened Croche: `{agent}`, `{agent, instance}` or `{}`. Core rejects
/// `{instance}` alone. A recovery handle accepts only `{}` or no scope.
public struct DataScope: Sendable {
    /// The agent whose data to delete: its default and named instances.
    public var agent: String?
    /// One named instance of `agent`. Requires `agent`.
    public var instance: String?
    /// Creates a deletion scope.
    public init(agent: String? = nil, instance: String? = nil) { self.agent = agent; self.instance = instance }
    var json: JSON {
        var fields: [String: JSON] = [:]
        if let agent { fields["agent"] = .string(agent) }
        if let instance { fields["instance"] = .string(instance) }
        return .object(fields)
    }
}

extension Scope {
    func json(_ entry: (Entry) -> JSON) -> JSON {
        switch self {
        case .all: .string("all")
        case .list(let entries): .array(entries.map(entry))
        }
    }
}

/// The second argument of `Croche.open(_:recovery:)`. Swift serializes `{"recover": recover}`;
/// Core alone validates it (`"delete"` today; anything else is `invalid_request`).
public struct RecoveryOptions: Sendable, Equatable {
    /// The recovery mode: `"delete"`.
    public let recover: String
    /// Creates recovery options.
    public init(recover: String) { self.recover = recover }
    var json: JSON { .object(["recover": .string(recover)]) }
}


/// The options of every paged public list: `listAttachments`, `memory.list` and `wiki.list`.
/// `limit` is a positive integer; a page holds at most 128 items, which is also the
/// default. `cursor` is the cursor of the previous page of the same list.
public struct ListOptions: Sendable, Equatable {
    /// Items per page, at most 128 (also the default).
    public var limit: Int?
    /// The previous page's ``Page/cursor``; `nil` starts from the beginning.
    public var cursor: String?
    /// Creates list options.
    public init(limit: Int? = nil, cursor: String? = nil) {
        self.limit = limit
        self.cursor = cursor
    }
    /// The `{limit?, cursor?}` text Core reads. The limit is written as an integer.
    var optionsJson: String {
        var fields: [String] = []
        if let limit { fields.append("\"limit\":\(limit)") }
        if let cursor { fields.append("\"cursor\":" + text(.string(cursor))) }
        return "{" + fields.joined(separator: ",") + "}"
    }
}

/// One page of a public list, in the list's stable order. `cursor` is present only when more
/// items follow: pass it back to the same list to continue strictly past this page.
public struct Page<Item: Sendable>: Sendable {
    /// This page's items.
    public var items: [Item]
    /// Pass back as ``ListOptions/cursor`` for the next page; `nil` when no items follow.
    public var cursor: String?
    /// Creates a page.
    public init(items: [Item], cursor: String? = nil) {
        self.items = items
        self.cursor = cursor
    }
}

/// Reads Core's `{items, cursor?}` reply, turning each item with `item`.
func page<Item: Sendable>(_ replyText: String, _ what: String, _ item: (JSON) throws -> Item) throws -> Page<Item> {
    let value = try reply(replyText)
    guard let items = value["items"].array else { throw malformed(what) }
    return Page(items: try items.map(item), cursor: value["cursor"].string)
}


/// App-wide host policy; the byte budget applies separately to every instance.
public struct ArchiveOptions: Sendable {
    /// History budget per instance in bytes: 64 KiB to 1 GiB, default 8 MiB. Older records can be evicted to stay within it.
    public var maxBytes: Double?
    /// Budget for retired summary pieces and saved memory facts per instance: 64 KiB to 1 GiB, default 4 MiB.
    public var notesMaxBytes: Double?
    /// Creates archive options; each `nil` keeps the default.
    public init(maxBytes: Double? = nil, notesMaxBytes: Double? = nil) {
        self.maxBytes = maxBytes
        self.notesMaxBytes = notesMaxBytes
    }
    var json: JSON {
        var fields: [String: JSON] = [:]
        if let maxBytes { fields["maxBytes"] = .number(maxBytes) }
        if let notesMaxBytes { fields["notesMaxBytes"] = .number(notesMaxBytes) }
        return .object(fields)
    }
}
