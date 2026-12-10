import AVFoundation
import App
import AppKit
import ImageIO
import Shared
import SwiftUI

struct RecentCapturesStripView: View {
    let coordinator: AppCoordinator
    let isRecording: Bool

    @State private var items: [RecentCaptureItem] = []

    struct RecentCaptureItem: Identifiable {
        let id: Int64
        let timestamp: Date
        let appName: String
        let thumbnail: NSImage?
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Recent Captures")
                        .font(.retraceCaptionMedium)
                        .foregroundColor(.retraceSecondary)
                    Spacer()
                    Button(action: {
                        NotificationCenter.default.post(name: .openTimeline, object: nil)
                    }) {
                        HStack(spacing: 4) {
                            Text("Open Timeline")
                                .font(.retraceCaption2Medium)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundColor(.retraceSecondary)
                    }
                    .buttonStyle(.plain)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(items) { item in
                            Button(action: {
                                NotificationCenter.default.post(name: .openTimeline, object: nil)
                            }) {
                                ZStack(alignment: .bottomLeading) {
                                    if let image = item.thumbnail {
                                        Image(nsImage: image)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: 152, height: 95)
                                            .clipped()
                                    } else {
                                        Rectangle()
                                            .fill(Color.white.opacity(0.05))
                                            .frame(width: 152, height: 95)
                                            .overlay(
                                                Image(systemName: "photo")
                                                    .foregroundColor(.retraceSecondary.opacity(0.5))
                                            )
                                    }

                                    LinearGradient(
                                        colors: [.clear, .black.opacity(0.75)],
                                        startPoint: .center,
                                        endPoint: .bottom
                                    )
                                    .frame(width: 152, height: 95)

                                    HStack(spacing: 4) {
                                        Text(item.appName)
                                            .font(.system(size: 10, weight: .medium))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 4)
                                        Text(Self.timeFormatter.string(from: item.timestamp))
                                            .font(.system(size: 10, design: .monospaced))
                                            .opacity(0.85)
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.bottom, 6)
                                }
                                .frame(width: 152, height: 95)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.white.opacity(0.1), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .task(id: isRecording) {
                await reload()
            }
        } else {
            Color.clear
                .frame(height: 0)
                .task(id: isRecording) {
                    await reload()
                }
        }
    }

    private func reload() async {
        let frames = (try? await coordinator.getFramesWithVideoInfoBefore(timestamp: Date(), limit: 8)) ?? []
        guard !Task.isCancelled else { return }

        let loaded: [RecentCaptureItem] = await Task.detached(priority: .utility) {
            frames.map { entry in
                let thumb = Self.decodeThumbnail(for: entry.videoInfo)
                let appName = entry.frame.metadata.appName ?? entry.frame.metadata.appBundleID ?? "Mac"
                return RecentCaptureItem(
                    id: entry.frame.id.value,
                    timestamp: entry.frame.timestamp,
                    appName: appName,
                    thumbnail: thumb
                )
            }
        }.value

        guard !Task.isCancelled else { return }
        items = loaded
    }

    nonisolated private static func decodeThumbnail(for videoInfo: FrameVideoInfo?) -> NSImage? {
        guard let videoInfo, !videoInfo.videoPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: videoInfo.videoPath)

        if videoInfo.isStillBacked {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 360
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 225)
        let time = CMTime(value: Int64(videoInfo.frameIndex) * 20, timescale: 600)
        guard let cg = try? generator.copyCGImage(at: time, actualTime: nil) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
