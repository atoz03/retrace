import CoreGraphics
import Foundation
import Shared
import XCTest
@testable import Storage

/// How much screen text survives each pixel tier at one pixel per point, measured with real Vision OCR against
/// the uncompressed screens: HEIC stills at quality 0.5 (the hybrid hot tier) and HEVC at explicit bitrates
/// (idle compaction and the lean video mode).
///
/// Every Retrace segment uses 30 fps timing whatever the capture rate (frame `i` at `i/30` s), so a bitrate is a
/// budget per 30 frames: 2 Mbps is about 8.3 KB a frame on average.
final class HEVCLegibilityTests: XCTestCase {
    private static let width = 1440
    private static let height = 900
    private static let fontSize: CGFloat = 13
    /// The range first proposed for the lean video mode and compaction, recorded for comparison.
    private static let proposedBitrates = [1_500_000, 2_000_000, 2_500_000]
    /// What compaction and the lean video mode use.
    private static let productionBitrate = StorageMode.compactionTargetBitrate
    private static let requiredPreservation = 0.98

    private var root: URL!
    private var storage: StorageManager!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("HEVCLegibilityTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storage = StorageManager(storageRoot: root, crashReportDirectory: root.appendingPathComponent("crash").path)
        try await storage.initialize(config: StorageConfig(storageRootPath: root.path))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    struct Result {
        let label: String
        let kept: Int
        let total: Int
        let worstFrame: Double
        let bytesPerFrame: Int

        var preservation: Double { total == 0 ? 1 : Double(kept) / Double(total) }
    }

    // MARK: - Screens

    private struct Document {
        let title: String
        var lines: [String]
        var offset = 0
    }

    private func render(_ document: Document) -> TextScreenRenderer.Screen {
        TextScreenRenderer.render(
            lines: Array(document.lines[document.offset...]),
            width: Self.width,
            height: Self.height,
            fontSize: Self.fontSize,
            title: document.title
        )
    }

    /// What event-driven capture keeps while someone works: typing pauses in a document (one changed line),
    /// scrolls, and switches between three windows (about a third of the frames).
    private func realisticSession(frames: Int) -> [TextScreenRenderer.Screen] {
        enum Step { case edit, scroll(Int), switchTo(Int) }
        var documents = [11, 12, 13].map { seed in
            Document(
                title: "Window \(seed)",
                lines: (0..<400).map { TextScreenRenderer.line(seed: UInt64(seed), index: $0) }
            )
        }
        let script: [Step] = [
            .edit, .edit, .scroll(4), .edit, .switchTo(1), .scroll(14), .scroll(14), .switchTo(2), .edit, .edit,
            .switchTo(0), .scroll(6), .edit, .switchTo(1), .edit, .switchTo(2), .scroll(5), .edit, .switchTo(0),
        ]
        var current = 0
        var edits = 0
        var screens = [render(documents[current])]
        var step = 0
        while screens.count < frames {
            switch script[step % script.count] {
            case .edit:
                edits += 1
                let line = documents[current].offset + 5 + (edits * 7) % 30
                documents[current].lines[line] = TextScreenRenderer.line(seed: 999, index: edits)
            case .scroll(let lines):
                documents[current].offset = (documents[current].offset + lines) % (documents[current].lines.count - 60)
            case .switchTo(let index):
                current = index
            }
            step += 1
            screens.append(render(documents[current]))
        }
        return screens
    }

    /// The hardest case for a video codec: every kept frame is a different screen.
    private func unrelatedScreens(frames: Int) -> [TextScreenRenderer.Screen] {
        (0..<frames).map { index in
            render(Document(
                title: "Unrelated \(index)",
                lines: (0..<60).map { TextScreenRenderer.line(seed: 300 + UInt64(index), index: $0) }
            ))
        }
    }

    // MARK: - Measurement

    private func measure(_ screens: [TextScreenRenderer.Screen], mix: String, bitrates: [Int]) async throws -> [Result] {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let references = try screens.map { try TextScreenRenderer.recognizeTokens(in: XCTUnwrap(TextScreenRenderer.image($0))) }
        let total = references.reduce(0) { $0 + $1.count }
        XCTAssertGreaterThan(total, screens.count * 150, "the reference screens must carry plenty of readable text")

        func score(_ label: String, bytes: Int64, decode: (Int) async throws -> CGImage) async throws -> Result {
            var kept = 0
            var worst = 1.0
            for index in screens.indices {
                let tokens = try TextScreenRenderer.recognizeTokens(in: try await decode(index))
                let frameKept = TextScreenRenderer.keptCount(reference: references[index], candidate: tokens)
                kept += frameKept
                worst = min(worst, Double(frameKept) / Double(max(1, references[index].count)))
            }
            return Result(label: label, kept: kept, total: total, worstFrame: worst, bytesPerFrame: Int(bytes) / screens.count)
        }

        var paths: [String] = []
        var heicBytes: Int64 = 0
        for (index, screen) in screens.enumerated() {
            let path = StillFrameCodec.relativePath(frameID: Int64(1_000 + index), capturedAt: date)
            let frame = CapturedFrame(timestamp: date, imageData: screen.bgra, width: screen.width, height: screen.height,
                                      bytesPerRow: screen.bytesPerRow)
            heicBytes += try await storage.writeStillFrame(frame, relativePath: path)
            paths.append(path)
        }
        var results = [try await score("heic q\(StorageMode.stillHEICQuality)", bytes: heicBytes) { index in
            try await storage.readStillFrameImage(relativePath: paths[index])
        }]

        let extractor = HEVCStorageExtractor(storageRoot: root.path)
        for bitrate in bitrates {
            let encoded = try await storage.encodeStillsToSegment(relativePaths: paths, firstCapturedAt: date, targetBitrate: bitrate)
            let label = String(format: "hevc %.1f Mbps", Double(bitrate) / 1_000_000)
            results.append(try await score(label, bytes: encoded.fileSizeBytes) { index in
                try await extractor.extractFrameCGImage(videoPath: encoded.temporaryURL.path, frameIndex: index, frameRate: 30)
            })
            await storage.discardEncodedStillSegment(encoded)
        }

        for result in results {
            print(String(
                format: "[HEVCLegibility] mix=%@ size=%dx%d font=%.0fpx frames=%d tier=\"%@\" tokens=%.2f%% worstFrame=%.2f%% bytesPerFrame=%d",
                mix, Self.width, Self.height, Double(Self.fontSize), screens.count, result.label,
                result.preservation * 100, result.worstFrame * 100, result.bytesPerFrame
            ))
        }
        return results
    }

    func testTextSurvivesHEICAndCompactionBitrateInARealisticSession() async throws {
        let results = try await measure(
            realisticSession(frames: 40), mix: "realistic", bitrates: Self.proposedBitrates + [Self.productionBitrate]
        )
        let heic = try XCTUnwrap(results.first)
        XCTAssertGreaterThanOrEqual(heic.preservation, Self.requiredPreservation, "HEIC hot tier")

        let compacted = try XCTUnwrap(results.last)
        XCTAssertGreaterThanOrEqual(compacted.preservation, Self.requiredPreservation, "compaction at the production bitrate")
        XCTAssertLessThan(compacted.bytesPerFrame * 2, heic.bytesPerFrame, "compaction must at least halve the hot tier")
    }

    func testTextSurvivesTheProductionBitrateWhenEveryFrameIsADifferentScreen() async throws {
        let results = try await measure(unrelatedScreens(frames: 10), mix: "unrelated", bitrates: [Self.productionBitrate])
        let heic = try XCTUnwrap(results.first)
        XCTAssertGreaterThanOrEqual(heic.preservation, Self.requiredPreservation, "HEIC does not depend on the previous frame")
        let compacted = try XCTUnwrap(results.last)
        XCTAssertGreaterThanOrEqual(compacted.preservation, Self.requiredPreservation, "the codec's worst case")
    }

    /// A full compaction group (150 frames) and 30 unrelated screens across a wide range of bitrates. Takes a few
    /// minutes; runs only with `RETRACE_LEGIBILITY_SWEEP=1`.
    func testBitrateSweep() async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_LEGIBILITY_SWEEP"] == "1" else {
            throw XCTSkip("set RETRACE_LEGIBILITY_SWEEP=1 to sweep bitrates")
        }
        let bitrates = [1_500_000, 2_000_000, 2_500_000, 3_000_000, 4_000_000, 5_000_000, 6_000_000, 8_000_000]
        _ = try await measure(realisticSession(frames: 150), mix: "realistic", bitrates: bitrates)
        _ = try await measure(unrelatedScreens(frames: 30), mix: "unrelated", bitrates: bitrates)
    }
}
