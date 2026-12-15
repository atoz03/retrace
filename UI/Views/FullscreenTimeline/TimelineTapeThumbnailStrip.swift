import AVFoundation
import AppKit
import Combine
import ImageIO
import Shared
import SwiftUI

// Filmstrip thumbnails drawn inside the app blocks of the fullscreen timeline tape.
//
// The tape re-renders on every scrub step, so everything here is built to stay off the main thread and out of
// the way of input:
// - the strip is display-only (`allowsHitTesting(false)`); clicks, drags and right-clicks still reach the
//   frame segments above it;
// - the strip is an `Equatable` view over a short list of tile specs, so a scrub step that leaves the visible
//   tiles unchanged skips its body;
// - a tile waits briefly before asking for pixels, so tiles that only flash past while scrubbing never decode;
// - at most two decodes run at once: HEIC stills on a utility queue through ImageIO's thumbnail API, video
//   frames through AVAssetImageGenerator's asynchronous API, never blocking Swift's cooperative pool;
// - decoded thumbnails live in a bounded NSCache that is cleared when a redaction or a deletion finishes.

/// One frame's pixels, identified well enough that a rewrite or a deletion never shows stale pixels.
struct TapeThumbnailRequest: Hashable, Sendable {
    let cacheKey: String
    let path: String
    let frameIndexInVideo: Int
    let frameRate: Double
    let isStill: Bool
    /// Longest side of the decoded image, in pixels.
    var maxPixelSize: Int = TapeThumbnailStore.maxPixelSize
    /// Tape tiles accept a video frame from within half a second, which decodes faster; a display thumbnail
    /// shows the exact frame.
    var requiresExactVideoFrame = false

    /// Thumbnails only for frames whose pixels are final: OCR (and any redaction) done, a still or a finalized
    /// video, and not hidden.
    init?(frame: TimelineFrame) {
        guard frame.processingStatus == 2, let info = frame.videoInfo, !info.videoPath.isEmpty else { return nil }
        if info.isStillBacked {
            isStill = true
        } else if info.isVideoBacked, info.isVideoFinalized {
            isStill = false
        } else {
            return nil
        }
        path = info.videoPath
        frameIndexInVideo = info.frameIndex
        frameRate = info.frameRate > 0 ? info.frameRate : 30
        let rewrite = info.videoReencodedAt.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        cacheKey = "\(frame.frame.source.rawValue)|\(frame.frame.id.value)|\(info.frameIndex)|\(rewrite)|\(info.videoPath)"
    }

    /// A thumbnail of another display in the timeline's display panel: a still, or a frame of a finalized video
    /// (a video still being written has no thumbnail here), decoded at `maxPixelSize`.
    init?(displayThumbnailOf info: FrameVideoInfo, maxPixelSize: Int) {
        guard !info.videoPath.isEmpty else { return nil }
        if info.isStillBacked {
            isStill = true
        } else if info.isVideoBacked, info.isVideoFinalized {
            isStill = false
        } else {
            return nil
        }
        path = info.videoPath
        frameIndexInVideo = info.frameIndex
        frameRate = info.frameRate > 0 ? info.frameRate : 30
        self.maxPixelSize = maxPixelSize
        requiresExactVideoFrame = true
        let rewrite = info.videoReencodedAt.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        cacheKey = "display|\(maxPixelSize)|\(info.frameIndex)|\(rewrite)|\(info.videoPath)"
    }
}

/// A tile slot within a block: its horizontal position and the frame it shows.
struct TapeThumbnailTileSpec: Hashable, Sendable {
    let slot: Int
    let x: CGFloat
    let width: CGFloat
    let request: TapeThumbnailRequest?
}

/// Bounded cache of decoded tape thumbnails (thread-safe).
final class TapeThumbnailStore: @unchecked Sendable {
    static let shared = TapeThumbnailStore()

    /// Longest side of a decoded thumbnail, in pixels (tiles are about 67×42 pt, drawn at 2×).
    static let maxPixelSize = 200

    private let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 360
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    func image(for key: String) -> CGImage? {
        cache.object(forKey: key as NSString)
    }

    func insert(_ image: CGImage, for key: String) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, image.bytesPerRow * image.height))
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Bumps a generation (and clears the cache) when pixels may have changed under the same frame, so visible tiles
/// reload: a finished keyword redaction rewrites stills and videos in place; deletions can renumber video frames.
@MainActor
final class TapeThumbnailInvalidation: ObservableObject {
    static let shared = TapeThumbnailInvalidation()

    @Published private(set) var generation = 0
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        let center = NotificationCenter.default
        center.publisher(for: PhraseRedactionMode.didFinishNotification)
            .merge(with: center.publisher(for: FrameDeletionNotification.didDelete))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    TapeThumbnailStore.shared.removeAll()
                    self?.generation &+= 1
                }
            }
            .store(in: &cancellables)
    }
}

/// Limits concurrent decodes; waiting requests leave the queue as soon as their tile goes away.
actor TapeThumbnailGate {
    private var available: Int
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextID: UInt64 = 0

    init(limit: Int) {
        available = limit
    }

    /// True when the caller holds a slot and must `release()` it; false when it was cancelled while waiting.
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if available > 0 {
            available -= 1
            return true
        }
        nextID &+= 1
        let id = nextID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        // Newest first: after a scrub the tiles asked for last are the ones on screen.
        if let waiter = waiters.popLast() {
            waiter.continuation.resume(returning: true)
        } else {
            available += 1
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}

enum TapeThumbnailLoader {
    private static let gate = TapeThumbnailGate(limit: 2)
    private static let ioQueue = DispatchQueue(
        label: "io.retrace.timeline.tape-thumbnails",
        qos: .utility,
        attributes: .concurrent
    )

    static func thumbnail(for request: TapeThumbnailRequest) async -> CGImage? {
        if let cached = TapeThumbnailStore.shared.image(for: request.cacheKey) {
            return cached
        }
        guard await gate.acquire() else { return nil }
        var image: CGImage?
        if !Task.isCancelled {
            image = request.isStill ? await decodeStill(request) : await decodeVideoFrame(request)
        }
        await gate.release()
        if let image {
            TapeThumbnailStore.shared.insert(image, for: request.cacheKey)
        }
        return image
    }

    private static func decodeStill(_ request: TapeThumbnailRequest) async -> CGImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
            ioQueue.async {
                let url = URL(fileURLWithPath: request.path)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                    continuation.resume(returning: nil)
                    return
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: request.maxPixelSize
                ]
                continuation.resume(returning: CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
            }
        }
    }

    private static func decodeVideoFrame(_ request: TapeThumbnailRequest) async -> CGImage? {
        let resolvedURL = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            ioQueue.async {
                continuation.resume(returning: resolveVideoURL(request.path))
            }
        }
        guard let url = resolvedURL, !Task.isCancelled else { return nil }

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        let side = CGFloat(request.maxPixelSize)
        generator.maximumSize = CGSize(width: side, height: side)
        // A tile stands for many frames; any frame within half a second decodes faster and looks the same.
        // A display thumbnail must show the frame at the playhead.
        let tolerance = request.requiresExactVideoFrame ? CMTime.zero : CMTime(value: 300, timescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let time: CMTime
        if request.frameRate == 30 {
            time = CMTime(value: Int64(request.frameIndexInVideo) * 20, timescale: 600)
        } else {
            time = CMTime(seconds: Double(request.frameIndexInVideo) / request.frameRate, preferredTimescale: 600)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, _ in
                    continuation.resume(returning: result == .succeeded ? image : nil)
                }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }

    /// Retrace stores segments without an extension; AVFoundation needs one to pick the container.
    private static func resolveVideoURL(_ path: String) -> URL? {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: path) {
            return MP4SymlinkResolver.resolveURL(for: path)
        }
        let withExtension = path + ".mp4"
        if fileManager.fileExists(atPath: withExtension) {
            return URL(fileURLWithPath: withExtension)
        }
        return nil
    }
}

/// The thumbnail row of one app block. Only the slots near the visible part of the tape are built.
struct TimelineTapeThumbnailStrip: View, Equatable {
    let tiles: [TapeThumbnailTileSpec]
    let blockWidth: CGFloat
    let tapeHeight: CGFloat
    let emphasized: Bool

    @ObservedObject private var invalidation = TapeThumbnailInvalidation.shared

    init(tiles: [TapeThumbnailTileSpec], blockWidth: CGFloat, tapeHeight: CGFloat, emphasized: Bool) {
        self.tiles = tiles
        self.blockWidth = blockWidth
        self.tapeHeight = tapeHeight
        self.emphasized = emphasized
    }

    nonisolated static func == (lhs: TimelineTapeThumbnailStrip, rhs: TimelineTapeThumbnailStrip) -> Bool {
        lhs.tiles == rhs.tiles
            && lhs.emphasized == rhs.emphasized
            && abs(lhs.blockWidth - rhs.blockWidth) < 0.001
            && abs(lhs.tapeHeight - rhs.tapeHeight) < 0.001
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(tiles, id: \.slot) { tile in
                if let request = tile.request {
                    TimelineTapeThumbnailTile(
                        request: request,
                        generation: invalidation.generation,
                        size: CGSize(width: max(1, tile.width - 1), height: tapeHeight)
                    )
                    .offset(x: tile.x)
                }
            }
        }
        .frame(width: blockWidth, height: tapeHeight, alignment: .topLeading)
        .opacity(emphasized ? 0.95 : 0.62)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Slots of `blockWidth / tileCount` points that intersect `visibleRange` (block-local x), each showing the
    /// frame under its center. Returns nothing when the block is narrower than about one tile.
    static func tiles(
        blockStartIndex: Int,
        frameCount: Int,
        blockWidth: CGFloat,
        framePixelWidth: CGFloat,
        tapeHeight: CGFloat,
        visibleRange: ClosedRange<CGFloat>,
        request: (Int) -> TapeThumbnailRequest?
    ) -> [TapeThumbnailTileSpec] {
        let nominalWidth = max(48, (tapeHeight * 1.6).rounded())
        guard frameCount > 0, framePixelWidth > 0, blockWidth >= nominalWidth * 0.8 else { return [] }
        let slotCount = max(1, Int((blockWidth / nominalWidth).rounded(.down)))
        let slotWidth = blockWidth / CGFloat(slotCount)
        let firstSlot = max(0, Int((visibleRange.lowerBound / slotWidth).rounded(.down)))
        let lastSlot = min(slotCount - 1, Int((visibleRange.upperBound / slotWidth).rounded(.down)))
        guard firstSlot <= lastSlot else { return [] }

        var tiles: [TapeThumbnailTileSpec] = []
        tiles.reserveCapacity(lastSlot - firstSlot + 1)
        for slot in firstSlot...lastSlot {
            let x = CGFloat(slot) * slotWidth
            let offsetInBlock = Int(((x + slotWidth / 2) / framePixelWidth).rounded(.down))
            let frameIndex = blockStartIndex + min(frameCount - 1, max(0, offsetInBlock))
            tiles.append(TapeThumbnailTileSpec(slot: slot, x: x, width: slotWidth, request: request(frameIndex)))
        }
        return tiles
    }
}

private struct TimelineTapeThumbnailTile: View {
    let request: TapeThumbnailRequest
    let generation: Int
    let size: CGSize

    @State private var image: CGImage?

    private struct LoadKey: Hashable {
        let request: TapeThumbnailRequest
        let generation: Int
    }

    init(request: TapeThumbnailRequest, generation: Int, size: CGSize) {
        self.request = request
        self.generation = generation
        self.size = size
        _image = State(initialValue: TapeThumbnailStore.shared.image(for: request.cacheKey))
    }

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .task(id: LoadKey(request: request, generation: generation)) {
            if let cached = TapeThumbnailStore.shared.image(for: request.cacheKey) {
                image = cached
                return
            }
            image = nil
            // Tiles that only flash past while scrubbing never start a decode.
            try? await Task.sleep(for: .milliseconds(160), clock: .continuous)
            guard !Task.isCancelled else { return }
            let loaded = await TapeThumbnailLoader.thumbnail(for: request)
            guard !Task.isCancelled, let loaded else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                image = loaded
            }
        }
    }
}
