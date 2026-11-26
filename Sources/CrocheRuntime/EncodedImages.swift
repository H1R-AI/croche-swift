import Foundation
import CrocheFFI

// Platform-private pixel handles; the Core ABI carries encoded files only.
struct DecodedImage { let handle: String; let width: UInt32; let height: UInt32; let hasAlpha: Bool? }
struct ImageDecodeOptions { let frame: UInt32; let applyOrientation: Bool }
enum ImageFormat { case png, jpeg }
struct ImageRenderRequest {
    let handle: String; let width: UInt32; let height: UInt32
    let format: ImageFormat; let quality: Double?
}

extension NativeImagePal {
    var support: ImageSupport? {
        guard codecAvailable else { return nil }
        return ImageSupport(inputMediaTypes: ["image/png", "image/jpeg", "image/gif", "image/webp"],
                            outputMediaTypes: ["image/png", "image/jpeg"], maxInputPixels: 50_000_000)
    }

    // Both metadata and resizing decode the upright first frame, including EXIF orientation.
    func operation(_ operation: String, _ bytes: Data, _ options: String, _ cancel: CancelToken) throws -> PalImageReply {
        guard operation == "info" || operation == "resize" else { throw imageOperationUnsupported() }
        let image = try decode(bytes, ImageDecodeOptions(frame: 0, applyOrientation: true), cancel)
        defer { releaseDecoded(image.handle) }
        if operation == "info" {
            guard let mediaType = Self.mime(bytes) else { throw imageOperationUnsupported() }
            let info = ImageInfo(mediaType: mediaType, width: Int(image.width), height: Int(image.height), hasAlpha: image.hasAlpha)
            return PalImageReply(metadataJson: text(info.json), bytes: Data())
        }
        let limits = try ImageResizeLimits(JSON(options))
        let scale = limits.maxSide.map { min(1, Double($0) / Double(max(image.width, image.height))) } ?? 1
        var width = max(1, Int((Double(image.width) * scale).rounded()))
        var height = max(1, Int((Double(image.height) * scale).rounded()))
        for attempt in 0..<8 {
            try Self.check(cancel)
            var candidates: [Data] = []
            if limits.outputMediaTypes.contains("image/png") {
                candidates.append(try render(ImageRenderRequest(handle: image.handle, width: UInt32(width), height: UInt32(height), format: .png, quality: nil), cancel))
            }
            if limits.outputMediaTypes.contains("image/jpeg"), image.hasAlpha == false {
                candidates.append(try render(ImageRenderRequest(handle: image.handle, width: UInt32(width), height: UInt32(height), format: .jpeg, quality: 0.7), cancel))
            }
            guard let best = candidates.min(by: { $0.count < $1.count }) else { throw imageOperationUnsupported() }
            if best.count <= limits.maxBytes { return PalImageReply(metadataJson: "{}", bytes: best) }
            if width == 1 && height == 1 { break }
            let shrink = min(0.8, max(0.1, sqrt(Double(limits.maxBytes) / Double(best.count)) * 0.9))
            width = attempt == 6 ? 1 : max(1, Int(Double(width) * shrink))
            height = attempt == 6 ? 1 : max(1, Int(Double(height) * shrink))
        }
        throw imageOperationUnsupported()
    }
}

private func imageOperationUnsupported() -> CorePalError {
    .Failure(code: "image_unsupported", detail: "The image operation is not supported.")
}

// Core's synchronous effect waits for the app's async adapter. Task cancellation is AbortSignal.
func runImageAdapterOperation(_ image: any ImageAdapter, _ operation: String, _ bytes: Data,
                              _ options: String, _ cancel: CancelToken) throws -> PalImageReply {
    try NativeImagePal.check(cancel)
    let done = DispatchSemaphore(value: 0), box = ResultBox<PalImageReply>()
    let task = appTask {
        do {
            try NativeImagePal.check(cancel)
            try Task.checkCancellation()
            let reply: PalImageReply
            switch operation {
            case "info": reply = PalImageReply(metadataJson: text(try await image.info(bytes).json), bytes: Data())
            case "resize": reply = PalImageReply(metadataJson: "{}", bytes: try await image.resize(bytes, limits: ImageResizeLimits(JSON(options))))
            default: throw imageOperationUnsupported()
            }
            box.set(.success(reply))
        } catch { box.set(.failure(error)) }
        done.signal()
    }
    cancel.onCancel(callback: ImageTaskCancel(task))
    if cancel.isCancelled() { task.cancel() }
    done.wait()
    return try box.get()
}
private final class ImageTaskCancel: CancelCallback, @unchecked Sendable {
    let task: Task<Void, Never>
    init(_ task: Task<Void, Never>) { self.task = task }
    func cancelled() { task.cancel() }
}
