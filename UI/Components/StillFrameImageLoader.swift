import AppKit
import Foundation
import Shared
import SwiftUI

/// Still-backed frames (`FrameVideoInfo.isStillBacked`) are single HEIC files. Views that would otherwise
/// decode a video with AVFoundation decode them with ImageIO instead, never on the main thread.
enum StillFrameImageLoader {
    /// The still's pixels, decoded on a background task; nil when the file is gone or unreadable.
    static func cgImage(for videoInfo: FrameVideoInfo) async -> CGImage? {
        guard videoInfo.isStillBacked else { return nil }
        let path = videoInfo.videoPath
        return await Task.detached(priority: .userInitiated) {
            try? StillFrameCodec.decodeImage(at: URL(fileURLWithPath: path))
        }.value
    }

    static func nsImage(for videoInfo: FrameVideoInfo) async -> NSImage? {
        guard let image = await cgImage(for: videoInfo) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// Completion-handler form; `completion` runs on the main actor.
    static func loadNSImage(for videoInfo: FrameVideoInfo, completion: @escaping @MainActor (NSImage?) -> Void) {
        Task { @MainActor in
            completion(await nsImage(for: videoInfo))
        }
    }
}

/// A still-backed frame, where a video-backed one would mount an AVPlayer view.
struct StillFrameImageView: View {
    let videoInfo: FrameVideoInfo
    var contentMode: ContentMode = .fit
    var onLoadFailed: (() -> Void)?
    var onLoadSuccess: (() -> Void)?

    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            }
        }
        .task(id: videoInfo.videoPath) {
            let loaded = await StillFrameImageLoader.nsImage(for: videoInfo)
            guard !Task.isCancelled else { return }
            image = loaded
            if loaded == nil { onLoadFailed?() } else { onLoadSuccess?() }
        }
    }
}
