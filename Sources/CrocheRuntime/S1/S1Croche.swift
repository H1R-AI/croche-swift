import Foundation
import CrocheFFI

/// One background-delivery outcome, passed to the ``BackgroundOptions`` sink.
public struct BackgroundEvent: Sendable, Equatable {
    /// `delivered`, `deadline`, `cancelled`, `skipped`, or a type this SDK does not know yet.
    public let type: String
    /// When Core recorded the event, as an ISO 8601 UTC timestamp. `nil` if Core sent none.
    public let at: String?
    /// `skipped`: `storage_unavailable`, or `os_registration_failed` (the OS refused the background
    /// task: on iOS, BGTaskScheduler rejected `ai.croche.background` or it was registered after launch).
    public let reason: String?
    /// The whole event, so an app can log or forward what it does not read.
    public let fields: JSON
    init(_ value: JSON) {
        type = value["type"].string ?? ""; at = value["at"].string; reason = value["reason"].string; fields = value
    }
}

/// When users of a project next have background work due, from ``Croche/wakeTimes(_:before:after:limit:)``.
public struct WakeTimes: Sendable, Equatable {
    /// One user's next due time.
    public struct Wake: Sendable, Equatable {
        /// nil for a Croche opened with no user (Core sends `user: null`).
        public let user: String?
        /// Epoch ms.
        public let at: Double
    }
    /// Due users within the query's bounds.
    public let wakes: [Wake]
    /// Epoch ms.
    public let next: Double?
}

/// The result of ``Croche/deliverDue()``.
public struct DueDelivery: Sendable, Equatable {
    /// An agent instance whose due work did not finish in this call; it stays due.
    public struct Deferred: Sendable, Equatable {
        /// nil for a Croche opened with no user (Core sends `user: null`).
        public let user: String?
        /// The agent id.
        public let agent: String
        /// The instance, or `nil` for the default instance.
        public let instance: String?
        /// `deadline` or `cancelled` today; open for codes Core adds.
        public let code: String, message: String
    }
    /// Whether a due instance's delivery ran. `false`, with nothing delivered, when another delivery on this Croche
    /// already owns the work or nothing was due.
    public let ran: Bool
    /// How many pending usage reports this call delivered.
    public let delivered: Int
    /// Work that was due but not finished, for example because the deadline passed.
    public let deferred: [Deferred]
}

// APP-API `debugger.attach({url, token})`.
/// Connection details for ``Croche/Debugger/attach(_:)``.
public struct DebugAttachOptions: Sendable, Equatable {
    /// The debugger's control origin.
    public var url: String
    /// The control origin's ingest credential. Keep it out of logs, URLs and committed files.
    public var token: String
    /// Creates attach options from the control origin and its credential.
    public init(url: String, token: String) { self.url = url; self.token = token }
    var json: JSON { .object(["url": .string(url), "token": .string(token)]) }
}

/// A successful ``Croche/Debugger/attach(_:)``.
public struct AttachedDebugger: Sendable, Equatable {
    /// The same value as the CLI/broker wire's `attachmentId`, so app logs match CLI logs.
    public let debuggerId: String
    /// `agents.list`, `status`, `history`, `send`, `cancel`, `tools`; open for more.
    public let capabilities: [String]
}

/// The shared-resource factory for one user's session.
public final class Croche: Sendable {
    let handle: S1HandleOwner<CoreCroche>
    var core: CoreCroche { get throws { try handle.value() } }
    init(core: CoreCroche) { self.handle = S1HandleOwner(core) }
    /// Load a shared attachment when the user opens its preview.
    public func attachment(_ id: String) async throws -> AttachmentData { let core = try self.core; return try decode(AttachmentData.self, await blocking { try core.attachment(id: id) }) }
    /// Let the user remove a shared attachment they no longer want to keep.
    public func deleteAttachment(_ id: String) async throws { let core = try self.core; try await blocking { try core.deleteAttachment(id: id) } }
    /// Populate a picker of attachments shared by this user’s agents, newest first, one page at a time.
    public func listAttachments(_ options: ListOptions? = nil) async throws -> Page<Attachment> {
        let core = try self.core, options = options?.optionsJson
        return try page(try await blocking { try core.listAttachments(optionsJson: options) }, "attachment list") { try decode(Attachment.self, text($0)) }
    }


    /// Open the app’s user session before letting that user talk to an agent or run a tool.
    ///
    /// Opening twice for the same (projectKey, user) is the SAME Core Croche, ref-counted in Core.
    public static func open(_ options: OpenOptions) async throws -> Croche { try await opening(options, nil) }

    // RECOVERY OPEN (R1).
    /// Give a user a way to erase local data even when the app can no longer open their session.
    ///
    /// Use it when `open(options)` fails because the project record is corrupt or
    /// too new (`corrupt_store`, `store_too_new`) or a store refuses writes (`store_full`,
    /// `store_refused`). Only `deleteData()` with an empty scope and `close()` work on the handle;
    /// Core rejects every other member, and any recovery mode it does not know, with `invalid_request`.
    public static func open(_ options: OpenOptions, recovery: RecoveryOptions) async throws -> Croche {
        try await opening(options, recovery)
    }

    private static func opening(_ options: OpenOptions, _ recovery: RecoveryOptions?) async throws -> Croche {
        let selected = try adaptersFor(options.adapters)
        let open = text(options.json), recoveryJson = recovery.map { text($0.json) }
        let registrations = try (options.tools ?? []).map { try $0.core() }
        #if CROCHE_TEST_HOOKS
        if let serve = FixtureCloud.serve { return try await fixtureOpen(open, registrations, selected, recoveryJson, serve) }
        #endif
        let host = try platformHost(image: selected.image), storage = PlatformStorageAdapter(host, state: selected.state)
        do {
            return Croche(core: try await owner({ try CoreCroche.open(openJson: open, registrations: registrations, storage: storage, host: host,
                                                                                  bindingFactsJson: BindingFacts.json(), recoveryJson: recoveryJson) },
                                                discard: { try? $0.shutdown() }))
        } catch let error as CrocheError {
            throw storage.openingError(error)
        }
    }

    /// Honor a user’s request to erase one workspace or all their local Croche data.
    ///
    /// Deletes this user's LOCAL data on the opened Croche. No scope (or an empty one): the declared
    /// stores, registered instances and tool runtime; `agent`: that agent's main and named instances;
    /// `agent` + `instance`: one instance. Core validates every scope. Other users, the install
    /// record, undeclared legacy main stores and Cloud records remain. The Croche stays open; agents
    /// in scope close, and a later `agent()` starts fresh stores. Core owns store locks and partial
    /// progress: retry a failure with the same scope.
    public func deleteData(_ scope: DataScope? = nil) async throws {
        let core = try self.core, scope = scope.map { text($0.json) }
        try await blocking { try core.deleteData(scopeJson: scope) }
    }

    /// Let the app keep up with due work when its UI is no longer in the foreground.
    ///
    /// Call once at launch (iOS: before didFinishLaunching returns). OS identifier `ai.croche.background`.
    public static func registerBackground(_ options: BackgroundOptions = BackgroundOptions()) throws {
        let selected = try adaptersFor(options.adapters)
        let host = try platformHost(image: selected.image), json = text(options.json)
        do {
            // With the app's store, Core also gets the platform store (its background markers);
            // the default registration hands only the one store (Core: never a second wrapper).
            try coreRegisterBackground(optionsJson: json, sink: options.sink.map(BackgroundSink.init),
                                       storage: PlatformStorageAdapter(host, state: selected.state),
                                       platformStorage: selected.state.map { _ in PlatformStorageAdapter(host) }, host: host,
                                       bindingFactsJson: BindingFacts.json())
        } catch { throw CrocheError(error) }
    }

    /// Let a server schedule just the users whose background work is due.
    ///
    /// When `deliverDue` is next needed (servers, serverless cron). Opens no project.
    public static func wakeTimes(_ options: OpenOptions, before: Double? = nil, after: Double? = nil, limit: Int? = nil) async throws -> WakeTimes {
        var query: [String: JSON] = [:]
        if let before { query["before"] = .number(before) }
        if let after { query["after"] = .number(after) }
        if let limit { query["limit"] = .number(Double(limit)) }
        let selected = try adaptersFor(options.adapters)
        let open = text(options.json), queryText = query.isEmpty ? nil : text(.object(query))
        let host = try platformHost(image: selected.image), storage = PlatformStorageAdapter(host, state: selected.state)
        let value = try reply(try await blocking { try coreWakeTimes(openJson: open, queryJson: queryText, storage: storage, host: host) })
        return try decodeWakeTimes(value)
    }

    /// Let a host deliver scheduled work when its timer or alarm fires.
    ///
    /// Delivery and config sync only. Cancel the Task to stop it.
    public func deliverDue() async throws -> DueDelivery {
        let core = try self.core
        return try decodeDueDelivery(try reply(try await cancellable { try core.deliverDue(optionsJson: nil, cancel: $0) }))
    }

    /// Give each chat, case, or workspace its own conversation while reusing the app’s agent definition.
    ///
    /// The same instance with the same or no config returns a handle to it; a different config
    /// is Core's `invalid_configuration`.
    public func agent(_ id: String, _ options: AgentOptions? = nil) async throws -> CrocheAgent {
        let core = try self.core, scope = options.map { text($0.json) }
        let agent = CrocheAgent(core: try await owner({ try core.agent(id: id, scopeJson: scope) }, discard: { try? $0.shutdown() }))
        try handle.adopt(agent.handle)
        return agent
    }

    /// The project's documents for this Croche.
    public var wiki: Wiki { Wiki(handle: handle) }
    /// Attach the local Croche debugger to this Croche.
    public var debugger: Debugger { Debugger(handle: handle) }

    /// Release the user’s session when they sign out or the app switches accounts.
    ///
    /// Returns once new work has stopped; the bounded final delivery continues.
    public func close() async throws {
        let handle = self.handle
        try await blocking { try handle.shutdown { try $0.shutdown() } }
    }

    /// The project's original documents, in memory for this Croche; put/remove last until close().
    public struct Wiki: Sendable {
        let handle: S1HandleOwner<CoreCroche>
        var core: CoreCroche { get throws { try handle.value() } }
        /// Make an updated help article available to agents in the current app session.
        public func put(_ doc: WikiDoc) async throws {
            let core = try self.core, doc = text(doc.json)
            try await blocking { try core.wikiPut(docJson: doc) }
        }
        /// Stop agents from using a help article the app has withdrawn.
        public func remove(_ path: String) async throws {
            let core = try self.core
            try await blocking { try core.wikiRemove(path: path) }
        }
        /// Show which help articles the app has made available to its agents.
        public func list(_ options: ListOptions? = nil) async throws -> Page<WikiDoc> {
            let core = try self.core, options = options?.optionsJson
            return try page(try await blocking { try core.wikiList(optionsJson: options) }, "wiki list", WikiDoc.init)
        }
    }

    /// The local debugger: loopback (iproxy), or LAN with the development key.
    public struct Debugger: Sendable {
        let handle: S1HandleOwner<CoreCroche>
        var core: CoreCroche { get throws { try handle.value() } }
        /// Inspect a running session when a development build behaves unexpectedly.
        public func attach(_ options: DebugAttachOptions) async throws -> AttachedDebugger {
            let core = try self.core, options = text(options.json)
            let value = try reply(try await blocking { try core.debugAttach(optionsJson: options) })
            guard let id = value["debuggerId"].string, let capabilities = value["capabilities"].array else { throw malformed("attached debugger") }
            return AttachedDebugger(debuggerId: id, capabilities: capabilities.compactMap(\.string))
        }
        /// End diagnostic access after the developer is done or the user withdraws permission.
        ///
        /// The last Croche alias close detaches the runtime.
        public func detach() async throws {
            let core = try self.core
            try await blocking { try core.debugDetach() }
        }
    }
}

/// Core's `user` on a wake or deferral: a string, or null (absent) for a Croche with no user.
/// Any other type is malformed.
private func optionalUser(_ value: JSON, _ what: String) throws -> String? {
    switch value["user"] {
    case .null: return nil
    case .string(let user): return user
    default: throw malformed(what)
    }
}

/// `wakeTimes`' reply. Unknown fields are ignored.
func decodeWakeTimes(_ value: JSON) throws -> WakeTimes {
    let wakes = try (value["wakes"].array ?? []).map { wake -> WakeTimes.Wake in
        let user = try optionalUser(wake, "wake")
        guard let at = wake["at"].number else { throw malformed("wake") }
        return WakeTimes.Wake(user: user, at: at)
    }
    return WakeTimes(wakes: wakes, next: value["next"].number)
}

/// `deliverDue`'s reply. Unknown fields are ignored.
func decodeDueDelivery(_ value: JSON) throws -> DueDelivery {
    guard let ran = value["ran"].bool, let delivered = value["delivered"].number else { throw malformed("delivery") }
    let deferred = try (value["deferred"].array ?? []).map { item -> DueDelivery.Deferred in
        let user = try optionalUser(item, "deferral")
        guard let agent = item["agent"].string, let code = item["code"].string,
              let message = item["message"].string else { throw malformed("deferral") }
        return DueDelivery.Deferred(user: user, agent: agent, instance: item["instance"].string, code: code, message: message)
    }
    return DueDelivery(ran: ran, delivered: Int(delivered), deferred: deferred)
}

func malformed(_ what: String) -> CrocheError {
    CrocheError(code: "internal", message: "Core's \(what) is malformed.", category: .internal)
}

/// Test-only: the OS launch handler table a host gate gives the platform PAL (macOS has none).
enum PlatformBackgroundTesting {
    nonisolated(unsafe) static var launches: (any BackgroundLaunches)?
}

/// The platform PAL (#820 seam): its storage is the default when the app gives none.
func platformHost(image: (any ImageAdapter)? = nil) throws -> PlatformPal {
    let directory = try NativeProjectFiles.directory(projectDirectory: nil)
    return PlatformPal(directory: directory, secrets: PlatformPal.testingSecrets(directory),
                       backgroundLaunches: PlatformBackgroundTesting.launches ?? PlatformPal.osBackgroundLaunches(), imageAdapter: image)
}

/// Background events, at least once, at the next registration in a live runtime. The same
/// delivery protocol as `subscribe` (#830 70a5ca8e): the app's sink runs only after `tryEnter`
/// succeeds, on the main actor, and every entered delivery is completed. The sink cannot throw, so
/// its outcome is always `returned`. An event that is not JSON is an untyped exception Core
/// classifies (no SDK-invented code).
final class BackgroundSink: CoreEventSink, @unchecked Sendable {
    private let sink: @Sendable (BackgroundEvent) -> Void
    init(_ sink: @escaping @Sendable (BackgroundEvent) -> Void) { self.sink = sink }

    func deliver(deliveryId: String, eventJson: String, delivery: CoreDelivery) throws {
        try deliver(eventJson, delivery)
    }

    /// The seam tests drive with a fake gate. Returns the main-actor task.
    @discardableResult
    func deliver(_ eventJson: String, _ delivery: any DeliveryGate) throws -> Task<Void, Never> {
        guard let value = try? JSON(eventJson), value.object != nil else {
            throw MalformedEvent(reason: "a background event must be a JSON object")
        }
        let event = BackgroundEvent(value), sink = self.sink
        return Task { @MainActor in
            guard delivery.tryEnter() else { return }
            sink(event)
            delivery.complete(outcomeJson: EventSinkAdapter.returned)
        }
    }
}
