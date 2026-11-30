import Foundation

/// A value-semantic JSON tree. Core state and machine stay opaque to the host.
public enum JSON: Codable, Sendable, Hashable {
    /// JSON `null`.
    case null
    /// A JSON `true` or `false`.
    case bool(Bool)
    /// A JSON number. Every number is held as a `Double`, so integers above 2^53 lose precision.
    case number(Double)
    /// A JSON string.
    case string(String)
    /// A JSON array, in order.
    case array([JSON])
    /// A JSON object. Key order is not preserved.
    case object([String: JSON])
    /// Decodes any JSON value. It tries `null`, then `Bool`, `Double`, `String` and an array, and otherwise decodes an object.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSON].self)) }
    }
    /// Encodes the value as the matching JSON value.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    /// Parses UTF-8 JSON bytes with `JSONDecoder`. Throws if the bytes are not valid JSON.
    public init(data: Data) throws { self = try JSONDecoder().decode(JSON.self, from: data) }
    /// Parses JSON text. Throws if the text is not valid JSON.
    public init(_ text: String) throws { try self.init(data: Data(text.utf8)) }
    /// Serializes the value to JSON bytes with a default `JSONEncoder`. Object key order is not fixed.
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    /// Reads or writes an object member.
    ///
    /// Reading returns `.null` when the key is missing or the value is not an object. Writing to a value that
    /// is not an object replaces it with a one-member object.
    public subscript(_ key: String) -> JSON {
        get { if case .object(let v) = self { return v[key] ?? .null }; return .null }
        set { var v = object ?? [:]; v[key] = newValue; self = .object(v) }
    }
    /// The members when the value is an object, otherwise `nil`.
    public var object: [String: JSON]? { if case .object(let v) = self { return v }; return nil }
    /// The elements when the value is an array, otherwise `nil`.
    public var array: [JSON]? { if case .array(let v) = self { return v }; return nil }
    /// The text when the value is a string, otherwise `nil`.
    public var string: String? { if case .string(let v) = self { return v }; return nil }
    /// The number when the value is a number, otherwise `nil`.
    public var number: Double? { if case .number(let v) = self { return v }; return nil }
    /// The flag when the value is a Boolean, otherwise `nil`.
    public var bool: Bool? { if case .bool(let v) = self { return v }; return nil }
}

struct LegacyCrocheError: Error, Sendable, CustomStringConvertible {
    public let code: String
    public let message: String
    public let receipt: LegacyReceipt?
    public init(_ code: String, _ message: String, receipt: LegacyReceipt? = nil) { self.code = code; self.message = message; self.receipt = receipt }
    public var description: String { "\(code): \(message)" }
}

// Bridge the existing Core identity key until S1 renames it. No store identity is minted here.
func publicStorageIdentity(_ value: JSON) -> JSON {
    guard var fields = value.object else { return value }
    if fields["storageKey"] == nil { fields["storageKey"] = fields["defaultStorageKey"] }
    fields.removeValue(forKey: "defaultStorageKey")
    return .object(fields)
}
