import Foundation
import CoreGraphics
import Shared

/// Privacy-filtered native image, materialized only after an exact-duplicate check.
/// Perceptual comparisons still use the established BGRA renderer and threshold.
struct CaptureFrameCandidate: Sendable {
    let image: CGImage?
    let timestamp: Date
    let metadata: FrameMetadata
    let accessibilitySnapshot: AccessibilitySnapshot?
    /// Same privacy-filtered frame at native density, for OCR only (apps whose
    /// accessibility text cannot replace OCR). Never stored.
    let ocrImage: CGImage?
    /// Window the metadata and accessibility reference describe.
    let windowID: CGWindowID?
    /// Order-sensitive hash of the saved accessibility text (in memory only).
    let accessibilityFingerprint: Int?
    private let existingFrame: CapturedFrame?

    init(image: CGImage, timestamp: Date, metadata: FrameMetadata, accessibilitySnapshot: AccessibilitySnapshot? = nil,
         ocrImage: CGImage? = nil, windowID: CGWindowID? = nil) {
        self.accessibilitySnapshot = accessibilitySnapshot
        self.image = image
        self.timestamp = timestamp
        self.metadata = metadata
        self.ocrImage = ocrImage
        self.windowID = windowID
        self.accessibilityFingerprint = Self.fingerprint(accessibilitySnapshot)
        self.existingFrame = nil
    }

    init(frame: CapturedFrame) {
        accessibilitySnapshot = frame.accessibilitySnapshot
        image = nil
        timestamp = frame.timestamp
        metadata = frame.metadata
        ocrImage = nil
        windowID = nil
        accessibilityFingerprint = Self.fingerprint(frame.accessibilitySnapshot)
        existingFrame = frame
    }

    private init(copying other: CaptureFrameCandidate, ocrImage: CGImage?) {
        image = other.image
        timestamp = other.timestamp
        metadata = other.metadata
        accessibilitySnapshot = other.accessibilitySnapshot
        self.ocrImage = ocrImage
        windowID = other.windowID
        accessibilityFingerprint = other.accessibilityFingerprint
        existingFrame = other.existingFrame
    }

    var retainedImageBytes: Int64 { image.map { Int64($0.bytesPerRow) * Int64($0.height) } ?? 0 }

    /// The reference kept for the next exact-duplicate check needs no OCR copy.
    func droppingOCRImage() -> CaptureFrameCandidate {
        ocrImage == nil ? self : CaptureFrameCandidate(copying: self, ocrImage: nil)
    }

    /// Same window identity, title, saved accessibility text and exact pixels.
    func isUnchanged(from reference: CaptureFrameCandidate) -> Bool {
        windowID == reference.windowID
            && metadata.appBundleID == reference.metadata.appBundleID
            && metadata.windowName == reference.metadata.windowName
            && metadata.redactionReason == reference.metadata.redactionReason
            && metadata.displayID == reference.metadata.displayID
            && accessibilityFingerprint == reference.accessibilityFingerprint
            && hasIdenticalPixels(to: reference)
    }

    /// BGRA copy of the OCR image, when there is one.
    func materializeOCRImage() -> CapturedOCRImage? {
        guard let ocrImage, let data = Self.convertCGImageToBGRAData(ocrImage) else { return nil }
        return CapturedOCRImage(imageData: data, width: ocrImage.width, height: ocrImage.height,
                                bytesPerRow: ocrImage.width * 4)
    }

    private static func fingerprint(_ snapshot: AccessibilitySnapshot?) -> Int? {
        guard let snapshot else { return nil }
        var hasher = Hasher()
        hasher.combine(snapshot.elements.count)
        hasher.combine(snapshot.truncated)
        for element in snapshot.elements {
            hasher.combine(element.text)
            hasher.combine(element.bounds.minX)
            hasher.combine(element.bounds.minY)
            hasher.combine(element.bounds.width)
            hasher.combine(element.bounds.height)
        }
        return hasher.finalize()
    }

    func hasIdenticalPixels(to reference: CaptureFrameCandidate) -> Bool {
        guard let image, let other = reference.image,
              image.width == other.width, image.height == other.height,
              image.bytesPerRow == other.bytesPerRow,
              image.bitsPerPixel == other.bitsPerPixel,
              image.bitsPerComponent == other.bitsPerComponent,
              image.bitmapInfo == other.bitmapInfo,
              image.renderingIntent == other.renderingIntent,
              image.shouldInterpolate == other.shouldInterpolate,
              !image.isMask, !other.isMask,
              image.alphaInfo == other.alphaInfo,
              image.colorSpace == other.colorSpace,
              image.decode == nil, other.decode == nil,
              let bytes = image.dataProvider?.data,
              let previousBytes = other.dataProvider?.data else { return false }
        return CFEqual(bytes, previousBytes)
    }

    func materialize(reusingPixels pixels: Data? = nil) -> CapturedFrame? {
        if let existingFrame { return existingFrame }
        guard let image, let data = pixels ?? Self.convertCGImageToBGRAData(image) else { return nil }
        return CapturedFrame(timestamp: timestamp, imageData: data, width: image.width,
                             height: image.height, bytesPerRow: image.width * 4, metadata: metadata, accessibilitySnapshot: accessibilitySnapshot)
    }

    private static func convertCGImageToBGRAData(_ cgImage: CGImage) -> Data? {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4 // BGRA = 4 bytes per pixel
        let dataSize = bytesPerRow * height

        // Allocate buffer
        var pixelData = Data(count: dataSize)

        // Create bitmap context and draw within the same closure to ensure pointer validity
        let success = pixelData.withUnsafeMutableBytes { rawBufferPointer -> Bool in
            guard let baseAddress = rawBufferPointer.baseAddress else { return false }

            guard let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else {
                return false
            }

            // Draw the image into the context (converts to BGRA)
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        return success ? pixelData : nil
    }

}
