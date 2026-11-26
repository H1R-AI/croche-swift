import Foundation
import CrocheFFI

/// Shared app-transport adapter for S1 and the native bridge test host.
enum RuntimeHTTPAdapter {
    /// An app transport speaks whole effects (`RuntimeHTTP`): its answer goes to the Runtime as
    /// a response, and its stream deltas as server-sent events.
    static func adapt(_ transport: RuntimeHTTP, _ request: PalHttpRequest, _ sink: HttpSink,
                              _ signal: RuntimeCancellation) async throws {
        var headers: [String: JSON] = [:]
        for header in request.headers { headers[header.name] = .string(header.value) }
        let effect = JSON.object(["url": .string(request.url), "method": .string(request.method), "headers": .object(headers),
                                  "body": request.body.map { (try? JSON($0)) ?? .string($0) } ?? .null,
                                  "timeoutMs": .number(Double(request.timeoutMs))])
        let streaming = StreamStart()
        let reply = try await transport(effect, signal) { data in
            if streaming.begin() {
                sink.head(status: 200, headers: [PalHeader(name: "content-type", value: "text/event-stream")])
            }
            let frame = data.split(separator: "\n", omittingEmptySubsequences: false).map { "data: \($0)\n" }.joined() + "\n"
            _ = sink.chunk(bytes: Data(frame.utf8))
        }
        let status = UInt16(reply["status"].number ?? 0)
        var fields = (reply["headers"].object ?? [:]).compactMap { key, value in value.string.map { PalHeader(name: key, value: $0) } }
        if reply["streamed"] == .bool(true) {
            if streaming.begin() { sink.head(status: status, headers: [PalHeader(name: "content-type", value: "text/event-stream")]) }
            return
        }
        fields.removeAll { $0.name.lowercased() == "content-type" }
        fields.append(PalHeader(name: "content-type", value: "application/json"))
        sink.head(status: status, headers: fields)
        let body = reply["body"] != .null ? try reply["body"].encoded() : Data((reply["raw"].string ?? "").utf8)
        if !body.isEmpty { _ = sink.chunk(bytes: body) }
    }

}

private final class StreamStart: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    /// True once: the first caller starts the stream.
    func begin() -> Bool { lock.withLock { if started { return false }; started = true; return true } }
}
