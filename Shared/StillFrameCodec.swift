import CoreGraphics
import Darwin
import Foundation
import ImageIO

public enum StillFrameCodecError: Error, Sendable, Equatable {
    case invalidDimensions
    case encodingFailed
    case fileMissing(path: String)
    case decodingFailed(path: String)
    case writeFailed(path: String, errno: Int32)
    case pathOutsideStills(path: String)
}

/// HEIC files for still-backed frames (`frame.mediaKind = 'still'`).
///
/// Layout: `stills/YYYY-MM-DD/<frameID>.heic` under the storage root, where the day is the capture's local
/// calendar day. Files are written atomically and durably: a temporary file in the same folder, `fsync`,
/// `rename`, then `fsync` of the folder, so a crash leaves either no file or a complete one.
///
/// Pixels are 8-bit BGRA (premultiplied first, little endian) in device RGB, the format frames are captured
/// and encoded in elsewhere. HEIC is lossy: a still is decoded the way a video frame is, and the reversible
/// scrambler's blocks are sized to survive that (see `ReversibleOCRScrambler`).
public enum StillFrameCodec {
    public static let fileExtension = "heic"
    public static let typeIdentifier = "public.heic"
    public static let directoryName = "stills"

    private static let bitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )

    // MARK: Paths

    /// `stills/YYYY-MM-DD/<frameID>.heic`, relative to the storage root.
    public static func relativePath(frameID: Int64, capturedAt: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: capturedAt)
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
        return "\(directoryName)/\(day)/\(frameID).\(fileExtension)"
    }

    /// Whether a path names a still file rather than a video segment.
    public static func isStillPath(_ path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == fileExtension
    }

    /// The absolute path of a still from its path relative to the storage root.
    public static func absolutePath(relativePath: String, storageRoot: String) -> String {
        if relativePath.hasPrefix("/") { return relativePath }
        let root = storageRoot.hasSuffix("/") ? String(storageRoot.dropLast()) : storageRoot
        return "\(root)/\(relativePath)"
    }

    /// The file for a still's relative path, which must lie inside `<storageRoot>/stills/`.
    public static func fileURL(relativePath: String, storageRoot: URL) throws -> URL {
        let stills = storageRoot.appendingPathComponent(directoryName, isDirectory: true).standardizedFileURL
        let url = storageRoot.appendingPathComponent(relativePath).standardizedFileURL
        guard isStillPath(url.path),
              AppPaths.path(url.path, isWithin: stills.path),
              AppPaths.standardizedPath(url.path) != AppPaths.standardizedPath(stills.path) else {
            throw StillFrameCodecError.pathOutsideStills(path: relativePath)
        }
        return url
    }

    // MARK: Encoding

    /// A CGImage over BGRA pixels, without copying them.
    public static func makeImage(bgra: Data, width: Int, height: Int, bytesPerRow: Int) throws -> CGImage {
        guard width > 0, height > 0, bytesPerRow >= width * 4, bgra.count >= bytesPerRow * height,
              let provider = CGDataProvider(data: bgra as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw StillFrameCodecError.invalidDimensions
        }
        return image
    }

    /// HEIC data for BGRA pixels at `quality` (ImageIO lossy compression quality, 0...1).
    public static func encodeHEIC(bgra: Data, width: Int, height: Int, bytesPerRow: Int, quality: Double) throws -> Data {
        try encodeHEIC(image: makeImage(bgra: bgra, width: width, height: height, bytesPerRow: bytesPerRow), quality: quality)
    }

    public static func encodeHEIC(image: CGImage, quality: Double) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, typeIdentifier as CFString, 1, nil) else {
            throw StillFrameCodecError.encodingFailed
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0), 1)
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else {
            throw StillFrameCodecError.encodingFailed
        }
        return output as Data
    }

    // MARK: Decoding

    /// Decodes a still file now (not lazily on first draw).
    public static func decodeImage(at url: URL) throws -> CGImage {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StillFrameCodecError.fileMissing(path: url.path)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw StillFrameCodecError.decodingFailed(path: url.path)
        }
        return image
    }

    public static func decodeImage(data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw StillFrameCodecError.decodingFailed(path: "<data>")
        }
        return image
    }

    /// Pixel size from the file header, without decoding.
    public static func pixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    /// The still's pixels as BGRA (premultiplied first, little endian), `width * 4` bytes per row.
    public static func decodeBGRA(at url: URL) throws -> (data: Data, width: Int, height: Int, bytesPerRow: Int) {
        let image = try decodeImage(at: url)
        let data = try BGRAImageUtilities.makeData(from: image)
        return (data, image.width, image.height, image.width * 4)
    }

    /// JPEG data for an image (what frame readers return to the UI and CLI).
    public static func jpegData(from image: CGImage, quality: Double = 0.8) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            throw StillFrameCodecError.encodingFailed
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { throw StillFrameCodecError.encodingFailed }
        return output as Data
    }

    // MARK: Durable writes

    /// Writes `data` to `url` atomically and durably, creating the folder if needed (unless
    /// `createDirectory` is false, when a missing folder fails the write). Files are private (0600).
    public static func writeAtomically(_ data: Data, to url: URL, createDirectory: Bool = true) throws {
        let directory = url.deletingLastPathComponent()
        if createDirectory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")

        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw StillFrameCodecError.writeFailed(path: url.path, errno: errno) }
        var renamed = false
        defer { if !renamed { unlink(temporary.path) } }

        var failure: Int32 = 0
        data.withUnsafeBytes { buffer in
            guard var pointer = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = Darwin.write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
        }
        if failure == 0, fsync(descriptor) != 0 { failure = errno }
        close(descriptor)
        guard failure == 0 else { throw StillFrameCodecError.writeFailed(path: url.path, errno: failure) }

        guard rename(temporary.path, url.path) == 0 else {
            throw StillFrameCodecError.writeFailed(path: url.path, errno: errno)
        }
        renamed = true
        syncDirectory(directory)
    }

    /// Removes a still file; returns the bytes freed (0 when it was already gone).
    @discardableResult
    public static func removeFile(at url: URL) throws -> Int64 {
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return 0
        }
        return size
    }

    /// `fsync` of a folder, so a rename or unlink inside it survives a crash.
    public static func syncDirectory(_ directory: URL) {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }
}
