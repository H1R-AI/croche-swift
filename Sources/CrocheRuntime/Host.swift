import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CrocheFFI

// The Swift PAL: what only the platform can do. The Rust Runtime (crates/croche-ffi) decides
// everything else, including SSE framing, response bounds, timeouts' meaning, persistence
// order, upkeep and cancellation rules. Its calls into this host block a background thread.

extension LegacyCrocheError {
    init(_ error: Error) {
        if let e = error as? LegacyCrocheError { self = e }
        else if case let .Failure(code, message)? = error as? FfiError { self.init(code, message) }
        // Core's App API carrier (truncate since #830 2eb98fbc): its code and public detail, unchanged.
        else if case let .Failure(code, detail, _, _, _)? = error as? CoreApiError { self.init(code, detail) }
        else { self.init("host_error", "The host operation failed") }
    }
    var ffi: FfiError { .Failure(code: code, message: message) }
}

/// An effect failure is a platform FACT (Keel 18:44Z): a code from Core's closed per-effect list
/// and a detail. Core validates the code. An unexpected error with no fact code IS `internal`, sent
/// literally (Atlas's PAL error contract, Keel 21:00Z), with this detail kept for debugging.
/// Storage never comes through here: it reports no code.
func effectFailure(_ error: Error) -> CorePalError {
    if let error = error as? CorePalError { return error }
    if let error = error as? LegacyCrocheError { return .Failure(code: error.code, detail: error.message) }
    if case let .Failure(code, message)? = error as? FfiError { return .Failure(code: code, detail: message) }
    return .Failure(code: "internal", detail: "\(error)")
}
func effect<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw effectFailure(error) }
}

/// The binding's `identity`, named so the SDK's `storageIdentity` reads as its own. Unqualified:
/// the React Native pod compiles the SDK and its bindings into one module.
func ffiIdentity(_ config: String) throws -> String { try identity(config: config) }
/// The binding's `truncate`, named so `Croche.truncate` does not shadow it.
func ffiTruncate(_ text: String, _ max: Double) throws -> String { try truncate(text: text, max: max) }

/// Runs `body` on the Swift concurrency pool and blocks this (Rust-owned, background) thread
/// until it finishes, `cancel` fires or `milliseconds` pass.
func blockOn<T: Sendable>(milliseconds: Double?, cancel: CancelToken?,
                          _ body: @escaping @Sendable (RuntimeCancellation) async throws -> T) throws -> T {
    let cancellation = RuntimeCancellation()
    cancel?.onCancel(callback: CancelHook(cancellation))
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task {
        do { box.set(.success(try await bounded(milliseconds: milliseconds, cancellation: cancellation, body: body))) }
        catch { box.set(.failure(error)) }
        done.signal()
    }
    done.wait()
    do { return try box.get() } catch { throw LegacyCrocheError(error).ffi }
}

/// An app command (H1): runs `body` until it returns, however long after a cancel. The cancel
/// (the turn's, or the command's deadline: the Runtime is its only clock) reaches the handler
/// through its `RuntimeCancellation`, as before H1. The Task itself is not cancelled: a handler
/// polling with `try? await Task.sleep` would then spin on the cooperative pool. The Runtime has
/// already stopped waiting, so only this abandoned worker waits, and the command's slot stays
/// held until the handler is done.
func blockUntilSettled<T: Sendable>(cancel: CancelToken,
                                    _ body: @escaping @Sendable (RuntimeCancellation) async throws -> T) throws -> T {
    let cancellation = RuntimeCancellation()
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    let run: @Sendable () async -> Void = {
        do { try cancellation.check(); box.set(.success(try await body(cancellation))) }
        catch { box.set(.failure(error)) }
        done.signal()
    }
    // Handlers run on `ToolThreads` where the OS has task executors, apart from the cooperative
    // pool, and on that pool before. Neither path makes blocking safe: async handlers must not
    // block, and blocking work goes through `blockingTool`, a thread of its own on every OS.
    // Keep this branch (Keel, #342). `ToolExecution.forceFallback` lets the tests run the
    // earlier-OS path, and `AtlasH1ReviewTests` and `BlockingToolTests` cover both paths.
    if !ToolExecution.forceFallback, #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        Task(executorPreference: ToolThreads.shared) { await run() }
    } else {
        Task { await run() }
    }
    cancel.onCancel(callback: CancelHook(cancellation))
    done.wait()
    if cancellation.isCancelled { throw LegacyCrocheError("cancelled", "The operation was cancelled").ffi }
    do { return try box.get() } catch { throw handlerError(error).ffi }
}

/// For tests: run handlers as an OS without `TaskExecutor` does (on Swift's cooperative pool).
enum ToolExecution { nonisolated(unsafe) static var forceFallback = false }

/// Thrown by an SDK bridge's own handler (React Native, compiled into this module) when it has
/// no handler of its own to run, before anything ran. Internal: app code cannot claim it.
struct ToolNotDispatched: Error {}

/// An error from a tool handler. "Nothing ran" is the host's to say, never a handler's: a
/// handler that throws `tool_not_dispatched` or `host_unresponsive` (perhaps passing on another
/// Runtime's error) may already have had its effect, so the call fails as `tool_failed`.
func handlerError(_ error: Error) -> LegacyCrocheError {
    if error is ToolNotDispatched { return LegacyCrocheError("tool_not_dispatched", "No handler ran for this tool") }
    let e = LegacyCrocheError(error)
    return ["tool_not_dispatched", "host_unresponsive"].contains(e.code) ? LegacyCrocheError("tool_failed", e.message) : e
}

final class CancelHook: CancelCallback, @unchecked Sendable {
    private let cancellation: RuntimeCancellation
    init(_ cancellation: RuntimeCancellation) { self.cancellation = cancellation }
    func cancelled() { cancellation.cancel() }
}

final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, Error>?
    func set(_ result: Result<T, Error>) { lock.withLock { value = result } }
    func get() throws -> T { try lock.withLock { value! }.get() }
}

/// An ISO time as epoch ms.
private func epochMs(_ text: String) -> Double? {
    let parse = ISO8601DateFormatter()
    parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = parse.date(from: text) { return date.timeIntervalSince1970 * 1000 }
    parse.formatOptions = [.withInternetDateTime]
    return parse.date(from: text).map { $0.timeIntervalSince1970 * 1000 }
}
/// The `at`s (epoch ms) of a schedule set `[{id, at}]`.
func times(_ entries: JSON) -> [Double] { (entries.array ?? []).compactMap { $0["at"].string.flatMap(epochMs) } }
/// A delivery's `retryAt` (epoch ms, or an ISO time), or nil.
func retryAt(_ value: JSON) -> Double? { value.number ?? value.string.flatMap(epochMs) }

/// The default transport's connections: one ephemeral URLSession per Runtime, so consecutive
/// calls (a first launch's challenge, register and sync; a turn's gateway calls) reuse a
/// connection instead of paying DNS, TCP and TLS again. As before: no cookies, cache, stored
/// credentials or redirects, and each request keeps its own timeout. Closing the Runtime
/// invalidates it; a request after that is refused.
final class RuntimeSession: @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private let router = HTTPStreamDelegate()
    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false; config.urlCache = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config, delegate: router, delegateQueue: nil)
    }
    deinit { session?.invalidateAndCancel() }
    var isClosed: Bool { lock.withLock { session == nil } }
    /// Cancels what is in flight and refuses every later request.
    func close() {
        let closing = lock.withLock { () -> URLSession? in defer { session = nil }; return session }
        closing?.invalidateAndCancel()
    }
    /// A task on this session whose parts arrive on the returned stream. Never on a closed one.
    private func start(_ request: URLRequest) throws -> (URLSessionDataTask, AsyncThrowingStream<HTTPPart, Error>) {
        let (parts, continuation) = AsyncThrowingStream<HTTPPart, Error>.makeStream()
        return try lock.withLock {
            guard let session else { throw LegacyCrocheError("network_error", "The Runtime is closed") }
            let task = session.dataTask(with: request)
            router.register(task, continuation)
            return (task, parts)
        }
    }
    /// The response goes to the Runtime as it arrives. The Runtime frames and bounds it.
    func stream(_ request: PalHttpRequest, into sink: any HttpSinkProtocol, cancellation: RuntimeCancellation) async throws {
        try cancellation.check()
        guard let url = URL(string: request.url) else { throw LegacyCrocheError("network_error", "Invalid HTTP effect URL") }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        if !["GET", "HEAD"].contains(request.method), let body = request.body { urlRequest.httpBody = Data(body.utf8) }
        urlRequest.timeoutInterval = Double(request.timeoutMs) / 1000
        urlRequest.httpShouldHandleCookies = false
        for header in request.headers { urlRequest.setValue(header.value, forHTTPHeaderField: header.name) }
        let (task, parts) = try start(urlRequest)
        let listener = cancellation.observe { task.cancel() }
        // Only this request ends here: a finished task ignores the cancel, an unfinished one
        // (cancelled, or refused by the sink) gives up its connection, never another's.
        defer { cancellation.remove(listener); task.cancel() }
        task.resume()
        for try await part in parts {
            switch part {
            case .head(let status, let fields, _):
                sink.head(status: UInt16(clamping: status),
                          headers: fields.compactMap { key, value in value.string.map { PalHeader(name: key, value: $0) } })
            case .body(let data):
                // The Runtime wants no more (a bound was exceeded): stop reading.
                if !sink.chunk(bytes: data) { return }
            }
        }
        try cancellation.check()
    }
}

/// The session's delegate: hands each task's callbacks to that task's stream.
private final class HTTPStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [Int: AsyncThrowingStream<HTTPPart, Error>.Continuation] = [:]
    func register(_ task: URLSessionTask, _ sink: AsyncThrowingStream<HTTPPart, Error>.Continuation) {
        lock.withLock { sinks[task.taskIdentifier] = sink }
    }
    private func sink(_ task: URLSessionTask) -> AsyncThrowingStream<HTTPPart, Error>.Continuation? {
        lock.withLock { sinks[task.taskIdentifier] }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let sink = sink(dataTask) else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            sink.finish(throwing: LegacyCrocheError("network_error", "No HTTP response")); completionHandler(.cancel); return
        }
        var headers: [String: JSON] = [:]
        for (key, value) in http.allHeaderFields { headers[String(describing: key)] = .string(String(describing: value)) }
        sink.yield(.head(status: http.statusCode, headers: headers, expectedLength: response.expectedContentLength))
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) { sink(dataTask)?.yield(.body(chunk)) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let sink = lock.withLock { sinks.removeValue(forKey: task.taskIdentifier) }
        if error != nil { sink?.finish(throwing: LegacyCrocheError("network_error", "HTTP transport failed")) } else { sink?.finish() }
    }
}
