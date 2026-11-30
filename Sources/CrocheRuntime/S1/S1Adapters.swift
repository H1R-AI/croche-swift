import Foundation

/// The adapter is the implementation of one capability.
public protocol Adapter: Sendable {
    /// The capability this adapter implements: `"image"` or `"state"`. `open` refuses any other kind, a second
    /// adapter of the same kind, and an adapter that does not conform to its kind's protocol.
    var kind: String { get }
}
/// Decodes and re-encodes images for Core. Without one, images that need preparation are refused as unsupported.
///
/// Core keeps the policy: it checks the declared media types and the pixel ceiling, reads the header itself, and checks
/// `info` against it before calling `resize`.
public protocol ImageAdapter: Adapter {
    /// What this adapter can read and write. Core re-validates it before each preparation.
    var support: ImageSupport { get }
    /// Find out whether a photo fits before preparing it for the selected model.
    func info(_ bytes: Data) async throws -> ImageInfo
    /// Fit a large photo within the model’s limits while keeping the user’s original.
    func resize(_ bytes: Data, limits: ImageResizeLimits) async throws -> Data
}
public extension ImageAdapter {
    /// Always `"image"`.
    var kind: String { "image" }
}

/// The formats an ``ImageAdapter`` handles.
///
/// Both lists must be non-empty, distinct, `image/` media types without whitespace; otherwise Core treats the adapter as
/// unsupported.
public struct ImageSupport: Sendable, Equatable {
    /// Media types the adapter can decode. A source in any other type is refused as unsupported.
    public var inputMediaTypes: [String]
    /// Media types the adapter can encode. Core asks only for `image/png` and `image/jpeg` from this list, and for JPEG only when the image has no alpha.
    public var outputMediaTypes: [String]
    /// Largest width × height the adapter accepts. Core caps it at 50,000,000 pixels, which is also the default; `0` is invalid.
    public var maxInputPixels: Int?
    /// Declares the adapter's formats and optional pixel limit.
    public init(inputMediaTypes: [String], outputMediaTypes: [String], maxInputPixels: Int? = nil) {
        self.inputMediaTypes = inputMediaTypes; self.outputMediaTypes = outputMediaTypes; self.maxInputPixels = maxInputPixels
    }
    var json: JSON {
        var value: [String: JSON] = ["inputMediaTypes": .array(inputMediaTypes.map(JSON.string)), "outputMediaTypes": .array(outputMediaTypes.map(JSON.string))]
        if let maxInputPixels { value["maxInputPixels"] = .number(Double(maxInputPixels)) }
        return .object(value)
    }
}
/// Dimensions of the upright, EXIF-applied first frame.
///
/// Core rejects the result unless `mediaType` matches the source and the size matches the header, in either orientation.
public struct ImageInfo: Sendable, Equatable {
    /// Media type of the encoded input.
    public var mediaType: String
    /// Upright width in pixels.
    public var width: Int
    /// Upright height in pixels.
    public var height: Int
    /// Whether the frame has an alpha channel. Core asks for JPEG output only when this is `false`.
    public var hasAlpha: Bool?
    /// Describes one decoded image.
    public init(mediaType: String, width: Int, height: Int, hasAlpha: Bool? = nil) {
        self.mediaType = mediaType; self.width = width; self.height = height; self.hasAlpha = hasAlpha
    }
    var json: JSON {
        var value: [String: JSON] = ["mediaType": .string(mediaType), "width": .number(Double(width)), "height": .number(Double(height))]
        if let hasAlpha { value["hasAlpha"] = .bool(hasAlpha) }
        return .object(value)
    }
}
/// The target Core gives ``ImageAdapter/resize(_:limits:)``.
public struct ImageResizeLimits: Sendable, Equatable {
    /// Longest side in pixels, or `nil` for no side limit.
    public var maxSide: Int?
    /// Largest encoded size in bytes.
    public var maxBytes: Int
    /// Allowed output media types (PNG listed before JPEG). Core refuses a result that is larger than `maxBytes` or
    /// in another type.
    public var outputMediaTypes: [String]
    /// Creates resize limits. Core builds these; apps normally only read them.
    public init(maxSide: Int? = nil, maxBytes: Int, outputMediaTypes: [String]) {
        self.maxSide = maxSide; self.maxBytes = maxBytes; self.outputMediaTypes = outputMediaTypes
    }
    init(_ value: JSON) throws {
        guard let bytes = value["maxBytes"].number, let formats = value["outputMediaTypes"].array,
              bytes.isFinite, bytes.rounded() == bytes, bytes >= 0, bytes < Double(Int.max),
              formats.allSatisfy({ $0.string != nil }) else { throw malformed("image resize limits") }
        let side = value["maxSide"].number
        if let side, !side.isFinite || side.rounded() != side || side < 0 || side >= Double(Int.max) { throw malformed("image resize limits") }
        self.init(maxSide: side.map(Int.init), maxBytes: Int(bytes), outputMediaTypes: formats.compactMap(\.string))
    }
}

struct SelectedAdapters {
    var state: (any StateStore)?
    var image: (any ImageAdapter)?
}
func adaptersFor(_ adapters: [any Adapter]?) throws -> SelectedAdapters {
    var selected = SelectedAdapters(), seen = Set<String>()
    for adapter in adapters ?? [] {
        guard ["image", "state"].contains(adapter.kind) else {
            throw CrocheError(code: "invalid_configuration", message: "Unknown adapter kind.", category: .setup)
        }
        guard seen.insert(adapter.kind).inserted else {
            throw CrocheError(code: "invalid_configuration", message: "Duplicate adapter kind: \(adapter.kind).", category: .setup)
        }
        if adapter.kind == "image", let image = adapter as? any ImageAdapter { selected.image = image }
        else if adapter.kind == "state", let state = adapter as? any StateStore { selected.state = state }
        else { throw CrocheError(code: "invalid_configuration", message: "Adapter does not implement its declared kind.", category: .setup) }
    }
    return selected
}
