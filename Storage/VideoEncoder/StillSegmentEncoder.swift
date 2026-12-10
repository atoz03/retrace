import CoreMedia
import Foundation
import Shared

/// A video encoded from still files by idle compaction, waiting in `temp/` until it is moved under `chunks/`.
public struct EncodedStillSegment: Sendable, Equatable {
    /// The segment's timestamp ID, also its file name.
    public let segmentID: VideoSegmentID
    /// Where the encoder wrote it: `<storage root>/temp/compaction-<segmentID>.mp4`.
    public let temporaryURL: URL
    /// Where `StorageManager.installEncodedStillSegment` moves it: `<storage root>/chunks/YYYYMM/DD/<segmentID>`.
    public let finalURL: URL
    /// `finalURL` relative to the storage root: the `video.path` to record.
    public let relativePath: String
    public let width: Int
    public let height: Int
    /// One frame per still, in the order given: frame `i` is still `i`.
    public let frameCount: Int
    public let fileSizeBytes: Int64

    public init(
        segmentID: VideoSegmentID,
        temporaryURL: URL,
        finalURL: URL,
        relativePath: String,
        width: Int,
        height: Int,
        frameCount: Int,
        fileSizeBytes: Int64
    ) {
        self.segmentID = segmentID
        self.temporaryURL = temporaryURL
        self.finalURL = finalURL
        self.relativePath = relativePath
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.fileSizeBytes = fileSizeBytes
    }
}

/// Encodes HEIC stills, in order, into one HEVC video with the timing every Retrace segment uses (frame `i` at
/// `i * 20 / 600` s), so readers find frame `i` at video frame index `i`.
enum StillSegmentEncoder {
    /// Prefix of compaction output in `temp/`; anything left with it after a crash was never installed.
    static let temporaryFilePrefix = "compaction-"

    static func encode(
        stillURLs: [URL],
        outputURL: URL,
        targetBitrate: Int,
        quality: Float
    ) async throws -> (width: Int, height: Int, fileSizeBytes: Int64) {
        guard let first = stillURLs.first else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "No stills to encode")
        }
        guard targetBitrate > 0 else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "Compaction needs an explicit bitrate")
        }
        guard let size = StillFrameCodec.pixelSize(at: first) else {
            throw StorageError.fileReadFailed(path: first.path, underlying: "Unreadable still header")
        }

        let encoder = HEVCEncoder()
        do {
            try await encoder.initialize(
                width: size.width,
                height: size.height,
                config: VideoEncoderConfig(codec: .hevc, targetBitrate: targetBitrate, quality: quality),
                outputURL: outputURL,
                segmentStartTime: Date()
            )
            for (index, url) in stillURLs.enumerated() {
                try Task.checkCancellation()
                let decoded: (data: Data, width: Int, height: Int, bytesPerRow: Int)
                do {
                    decoded = try StillFrameCodec.decodeBGRA(at: url)
                } catch StillFrameCodecError.fileMissing {
                    throw StorageError.fileNotFound(path: url.path)
                }
                guard decoded.width == size.width, decoded.height == size.height else {
                    throw StorageError.fileWriteFailed(
                        path: url.path,
                        underlying: "Still is \(decoded.width)x\(decoded.height), video is \(size.width)x\(size.height)"
                    )
                }
                let frame = CapturedFrame(
                    timestamp: Date(),
                    imageData: decoded.data,
                    width: decoded.width,
                    height: decoded.height,
                    bytesPerRow: decoded.bytesPerRow
                )
                let pixelBuffer = try FrameConverter.createPixelBuffer(from: frame)
                try await encoder.encode(
                    pixelBuffer: pixelBuffer,
                    timestamp: CMTime(value: Int64(index) * 20, timescale: 600)
                )
            }
            try await encoder.finalize()
        } catch {
            await encoder.reset()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        let bytes = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard bytes > 0 else {
            try? FileManager.default.removeItem(at: outputURL)
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "Encoder produced no output")
        }
        return (size.width, size.height, bytes)
    }
}
