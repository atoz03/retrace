import CoreGraphics
import Foundation
import Shared
import Vision
import XCTest
@testable import Storage

/// The HEIC hot tier against real files: durable writes, reads through every frame reader, redaction rewrites
/// (including the reversible scramble surviving HEIC and JPEG), and compaction output.
final class StillStorageTests: XCTestCase {
    private var root: URL!
    private var storage: StorageManager!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StillStorageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storage = StorageManager(storageRoot: root, crashReportDirectory: root.appendingPathComponent("crash").path)
        try await storage.initialize(config: StorageConfig(storageRootPath: root.path))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func frame(_ screen: TextScreenRenderer.Screen, at date: Date = Date()) -> CapturedFrame {
        CapturedFrame(timestamp: date, imageData: screen.bgra, width: screen.width, height: screen.height,
                      bytesPerRow: screen.bytesPerRow)
    }

    private func screen(seed: UInt64, width: Int = 900, height: Int = 560) -> TextScreenRenderer.Screen {
        TextScreenRenderer.render(
            lines: (0..<24).map { TextScreenRenderer.line(seed: seed, index: $0) },
            width: width,
            height: height,
            title: "Document \(seed)"
        )
    }

    func testStillIsWrittenDurablyPrivatelyAndReadsBackThroughEveryFrameReader() async throws {
        let original = screen(seed: 1)
        let relativePath = StillFrameCodec.relativePath(frameID: 42, capturedAt: Date())
        let bytes = try await storage.writeStillFrame(frame(original), relativePath: relativePath)

        let url = root.appendingPathComponent(relativePath)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.int64Value, bytes)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["42.heic"], "no temporary file is left next to the still")
        XCTAssertLessThan(bytes, Int64(original.bgra.count / 10), "HEIC at quality 0.5 compresses a text screen")

        // The still decodes at its size and keeps the text Vision reads from the capture.
        let decoded = try await storage.readStillFrameImage(relativePath: relativePath)
        XCTAssertEqual(decoded.width, original.width)
        XCTAssertEqual(decoded.height, original.height)
        let reference = try TextScreenRenderer.recognizeTokens(in: XCTUnwrap(TextScreenRenderer.image(original)))
        let afterHEIC = try TextScreenRenderer.recognizeTokens(in: decoded)
        XCTAssertGreaterThan(reference.count, 100)
        XCTAssertGreaterThanOrEqual(TextScreenRenderer.preservation(reference: reference, candidate: afterHEIC), 0.98)

        // Timeline, CLI and search readers dispatch on the .heic path.
        let jpeg = try await storage.readFrameFromPath(videoPath: url.path, frameIndex: 0)
        let jpegImage = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(jpegImage.width, original.width)
        let decodeAll = try await storage.readFrameFromPathDecodeAll(videoPath: url.path, frameIndex: 0)
        XCTAssertFalse(decodeAll.isEmpty)
        let extractor = HEVCStorageExtractor(storageRoot: root.path)
        let extracted = try await extractor.extractFrame(videoPath: relativePath, frameIndex: 0, frameRate: 30)
        XCTAssertFalse(extracted.isEmpty)

        let freed = try await storage.deleteStillFrame(relativePath: relativePath)
        XCTAssertEqual(freed, bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        do {
            _ = try await storage.readFrameFromPath(videoPath: url.path, frameIndex: 0)
            XCTFail("a missing still must not read")
        } catch StorageError.fileNotFound {}
    }

    func testStillPathsMustStayInsideTheStillsFolder() async throws {
        let capture = frame(screen(seed: 2, width: 200, height: 120))
        for path in ["chunks/202612/10/1.heic", "stills/../escape.heic", "stills/2026-12-10/1.mp4", "/tmp/1.heic"] {
            do {
                _ = try await storage.writeStillFrame(capture, relativePath: path)
                XCTFail("\(path) must be refused")
            } catch StillFrameCodecError.pathOutsideStills {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.heic").path))
    }

    func testStillWritesAreRefusedWhileTheLibraryVolumeIsNotMounted() async throws {
        let missing = URL(fileURLWithPath: "/Volumes/RetraceMissing-\(UUID().uuidString)/Library", isDirectory: true)
        let unmounted = StorageManager(storageRoot: missing, crashReportDirectory: root.appendingPathComponent("crash2").path)
        do {
            _ = try await unmounted.writeStillFrame(frame(screen(seed: 3, width: 200, height: 120)), relativePath: "stills/2026-12-10/1.heic")
            XCTFail("an unmounted library must refuse writes")
        } catch StorageError.fileWriteFailed(_, let detail) {
            XCTAssertEqual(detail, "Storage volume unavailable")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    /// The reversible scramble survives lossy HEIC (and the JPEG readers hand out): descrambling the region of
    /// the rewritten still gives back text Vision reads, while the stored still does not show it.
    func testScrambledRedactionSurvivesHEICAndDescramblesToReadableText() async throws {
        let secretLine = "invoice 48213 quarterly revenue forecast_17 contract 90517"
        var lines = (0..<20).map { TextScreenRenderer.line(seed: 9, index: $0) }
        lines[3] = secretLine
        let original = TextScreenRenderer.render(lines: lines, width: 900, height: 560, fontSize: 16)
        let originalImage = try XCTUnwrap(TextScreenRenderer.image(original))
        let relativePath = StillFrameCodec.relativePath(frameID: 77, capturedAt: Date())
        _ = try await storage.writeStillFrame(frame(original), relativePath: relativePath)

        // The secret line's box, as OCR stores it (normalized, top-left origin), padded a little.
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: originalImage, options: [:]).perform([request])
        let observation = try XCTUnwrap(request.results?.first { $0.topCandidates(1).first?.string.contains("48213") == true })
        let box = observation.boundingBox
        let normalized = CGRect(x: max(0, box.minX - 0.01), y: max(0, 1 - box.maxY - 0.01),
                                width: min(1, box.width + 0.02), height: min(1, box.height + 0.02))
        let target = SegmentRedactionTarget(frameID: 77, nodeID: 5, normalizedRect: normalized, mode: .scramble)

        try await storage.rewriteStillFrame(relativePath: relativePath, redactions: [target], secret: "phase3-test-secret")

        // What any reader now gets: the scrambled still, through the JPEG the timeline and CLI receive.
        let url = root.appendingPathComponent(relativePath)
        let jpeg = try await storage.readFrameFromPath(videoPath: url.path, frameIndex: 0)
        let stored = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let storedTokens = try TextScreenRenderer.recognizeTokens(in: stored)
        XCTAssertFalse(storedTokens.contains("48213"), "the scrambled region must not be readable")
        XCTAssertFalse(storedTokens.contains("90517"))

        // Reveal, the way the timeline does it: descramble the same pixel rectangle.
        var bgra = try BGRAImageUtilities.makeData(from: stored)
        let rect = BGRAImageUtilities.pixelRect(from: normalized, imageWidth: stored.width, imageHeight: stored.height)
        var patch = try XCTUnwrap(BGRAImageUtilities.extractPatch(from: bgra, frameBytesPerRow: stored.width * 4, rect: rect))
        ReversibleOCRScrambler.descramblePatchBGRA(&patch.data, width: patch.width, height: patch.height,
            bytesPerRow: patch.bytesPerRow, frameID: 77, nodeID: 5, secret: "phase3-test-secret")
        BGRAImageUtilities.writePatch(patch, into: &bgra, frameBytesPerRow: stored.width * 4, rect: rect)
        let revealed = try StillFrameCodec.makeImage(bgra: bgra, width: stored.width, height: stored.height, bytesPerRow: stored.width * 4)
        let revealedTokens = try TextScreenRenderer.recognizeTokens(in: revealed)
        let secretTokens = TextScreenRenderer.tokens(in: secretLine)
        let recovered = TextScreenRenderer.preservation(reference: secretTokens, candidate: revealedTokens)
        print("[StillStorageTests] descrambled after HEIC q0.5 + JPEG 0.8: \(Int(recovered * 100))% of the redacted line's tokens")
        XCTAssertGreaterThanOrEqual(recovered, 6.0 / 7.0)
        XCTAssertTrue(revealedTokens.contains("48213"))
    }

    func testPermanentRedactionNeedsNoSecretAndLeavesNoText() async throws {
        let original = screen(seed: 4)
        let relativePath = StillFrameCodec.relativePath(frameID: 78, capturedAt: Date())
        _ = try await storage.writeStillFrame(frame(original), relativePath: relativePath)
        let everything = SegmentRedactionTarget(frameID: 78, nodeID: 1, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), mode: .permanent)
        try await storage.rewriteStillFrame(relativePath: relativePath, redactions: [everything], secret: nil)
        let rewritten = try await storage.readStillFrameImage(relativePath: relativePath)
        XCTAssertEqual(try TextScreenRenderer.recognizeTokens(in: rewritten), [])

        do {
            let scramble = SegmentRedactionTarget(frameID: 78, nodeID: 2, normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
            try await storage.rewriteStillFrame(relativePath: relativePath, redactions: [scramble], secret: nil)
            XCTFail("scrambling needs the master key")
        } catch StorageError.fileWriteFailed {}
    }

    func testCompactionEncodesStillsInOrderIntoAVideoThatIsOnlyVisibleAfterInstall() async throws {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        var paths: [String] = []
        var references: [[String]] = []
        for index in 0..<4 {
            let rendered = screen(seed: 100 + UInt64(index))
            let path = StillFrameCodec.relativePath(frameID: Int64(500 + index), capturedAt: date)
            _ = try await storage.writeStillFrame(frame(rendered, at: date), relativePath: path)
            paths.append(path)
            references.append(try TextScreenRenderer.recognizeTokens(in: XCTUnwrap(TextScreenRenderer.image(rendered))))
        }

        let encoded = try await storage.encodeStillsToSegment(relativePaths: paths, firstCapturedAt: date, targetBitrate: 2_000_000)
        XCTAssertEqual(encoded.frameCount, 4)
        XCTAssertEqual(encoded.width, 900)
        XCTAssertTrue(FileManager.default.fileExists(atPath: encoded.temporaryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: encoded.finalURL.path), "nothing under chunks/ before install")
        XCTAssertTrue(encoded.relativePath.hasPrefix("chunks/"))

        try await storage.installEncodedStillSegment(encoded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: encoded.temporaryURL.path))
        XCTAssertEqual(root.appendingPathComponent(encoded.relativePath).standardizedFileURL.path, encoded.finalURL.standardizedFileURL.path)

        // Frame i of the video is still i.
        for index in 0..<4 {
            let jpeg = try await storage.readFrameFromPath(videoPath: encoded.finalURL.path, frameIndex: index, enforceTimestampMatch: false)
            let image = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            let tokens = try TextScreenRenderer.recognizeTokens(in: image)
            let own = TextScreenRenderer.preservation(reference: references[index], candidate: tokens)
            let other = TextScreenRenderer.preservation(reference: references[(index + 1) % 4], candidate: tokens)
            XCTAssertGreaterThan(own, other, "video frame \(index) shows still \(index)")
        }

        await storage.discardEncodedStillSegment(encoded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: encoded.finalURL.path))
    }

    func testCompactionRefusesMixedSizesAndLeavesNoOutput() async throws {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let first = StillFrameCodec.relativePath(frameID: 600, capturedAt: date)
        let second = StillFrameCodec.relativePath(frameID: 601, capturedAt: date)
        _ = try await storage.writeStillFrame(frame(screen(seed: 5, width: 640, height: 400)), relativePath: first)
        _ = try await storage.writeStillFrame(frame(screen(seed: 6, width: 800, height: 500)), relativePath: second)
        do {
            _ = try await storage.encodeStillsToSegment(relativePaths: [first, second], firstCapturedAt: date, targetBitrate: 2_000_000)
            XCTFail("one video holds one pixel size")
        } catch StorageError.fileWriteFailed {}
        let temp = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("temp").path)
        XCTAssertFalse(temp.contains { $0.hasPrefix("compaction-") })

        // A crash can still leave output behind: the next pass removes it.
        try Data(count: 10).write(to: root.appendingPathComponent("temp/compaction-1.mp4"))
        let removed = await storage.removeStaleCompactionTemporaryFiles()
        XCTAssertEqual(removed, 1)
    }

    func testStorageTotalsCountStills() async throws {
        let date = Date()
        let path = StillFrameCodec.relativePath(frameID: 700, capturedAt: date)
        let bytes = try await storage.writeStillFrame(frame(screen(seed: 7), at: date), relativePath: path)
        let total = try await storage.getTotalStorageUsed()
        XCTAssertGreaterThanOrEqual(total, bytes)
        let today = try await storage.getStorageUsedForDateRange(from: date, to: date)
        XCTAssertEqual(today, bytes)
    }
}
