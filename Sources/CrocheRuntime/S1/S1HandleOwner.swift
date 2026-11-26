import Foundation

/// Export ownership only. A borrowed strong reference protects an already-entered FFI call.
/// Views retain this holder, never a generated pointer. ARC drops the export after shutdown.
protocol S1OwnedHandle: AnyObject, Sendable { func release() }
final class S1HandleOwner<T: AnyObject & Sendable>: S1OwnedHandle, @unchecked Sendable {
    private let condition = NSCondition()
    private var raw: T?
    private var closing = false
    private var children: [any S1OwnedHandle] = []
    init(_ raw: T) { self.raw = raw }
    func value() throws -> T {
        condition.lock(); defer { condition.unlock() }
        guard !closing, let raw else { throw Self.closed() }
        return raw
    }
    var ended: Bool {
        condition.lock(); defer { condition.unlock() }; return raw == nil || closing
    }
    func adopt(_ child: any S1OwnedHandle) throws {
        condition.lock()
        guard raw != nil, !closing else {
            condition.unlock(); child.release(); throw Self.closed()
        }
        children.append(child); condition.unlock()
    }
    func shutdown(_ stop: (T) throws -> Void) throws {
        condition.lock()
        while closing { condition.wait() }
        guard let value = raw else { condition.unlock(); return }
        closing = true; condition.unlock()
        do { try stop(value) }
        catch {
            condition.lock(); closing = false; condition.broadcast(); condition.unlock()
            throw error // Failed shutdown keeps the owner available for retry.
        }
        condition.lock()
        raw = nil
        let nested = children; children = []
        closing = false; condition.broadcast(); condition.unlock()
        withExtendedLifetime(value) {}
        // Parent shutdown already fenced its children. Never shut down another shared alias.
        nested.forEach { $0.release() }
    }
    func release() {
        condition.lock()
        // A pending explicit shutdown owns its eventual release.
        guard !closing else { condition.unlock(); return }
        let previous = raw, nested = children
        raw = nil; children = []; condition.unlock()
        nested.forEach { $0.release() }
        // Generated deinit can call native code: never run it under the holder lock.
        withExtendedLifetime(previous) {}
    }
    private static func closed() -> CrocheError {
        CrocheError(code: "closed", message: "This handle is closed.", category: .closed)
    }
}
