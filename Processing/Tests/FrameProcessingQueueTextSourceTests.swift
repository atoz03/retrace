import XCTest
import Foundation
import CoreGraphics
import CoreText
import Shared
import Database
import Storage
@testable import Processing

/// The search index is the Search module's, which this target does not link: record what the queue hands it.
private actor TextSourceRecordingSearch: SearchProtocol {
    private var indexedText: [Int64: String] = [:]

    func text(forFrame frameID: Int64) -> String? { indexedText[frameID] }
    func initialize(config: SearchConfig) async throws {}
    func search(query: SearchQuery) async throws -> SearchResults {
        SearchResults(query: query, results: [], searchTimeMs: 0)
    }
    func search(text: String, limit: Int) async throws -> SearchResults {
        SearchResults(query: SearchQuery(text: text, limit: limit), results: [], searchTimeMs: 0)
    }
    func getSuggestions(prefix: String, limit: Int) async throws -> [String] { [] }
    func index(text: ExtractedText, segmentId: Int64, frameId: Int64) async throws -> Int64 {
        indexedText[frameId] = text.fullText + " " + text.chromeText
        return frameId
    }
    func removeFromIndex(frameID: FrameID) async throws {}
    func rebuildIndex() async throws {}
    func getStatistics() async -> SearchStatistics {
        SearchStatistics(totalDocuments: indexedText.count, totalSearches: 0, averageSearchTimeMs: 0)
    }
}

/// Where the queue gets a frame's text and pixels: the saved accessibility reference
/// without any image, the just-captured frame in memory, or the recording. Real
/// database, real HEVC segment from the storage writer, real Vision OCR.
final class FrameProcessingQueueTextSourceTests: XCTestCase {
    private var root: URL!
    private var database: DatabaseManager!
    private var queue: FrameProcessingQueue!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameProcessingQueueTextSourceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let queue { await queue.stopWorkers() }
        if let database { try await database.close() }
        queue = nil
        database = nil
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
    }

    private static let bundleID = "com.test.textsource"
    private static let lines = ["Pelican invoice approved on Tuesday morning", "Ledger totals reconciled for every region"]

    func testAccessibilityFramesNeedNoImageAndRecentFramesAreReadFromMemory() async throws {
        let storageRoot = root.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: storageRoot.path)
        try await database.initialize()
        let storage = StorageManager(storageRoot: storageRoot)
        try await storage.initialize(config: StorageConfig(
            storageRootPath: storageRoot.path, retentionDays: nil, maxStorageGB: nil, segmentDurationSeconds: 300))
        let registry = AccessibilityTextQualityRegistry()
        let processing = ProcessingManager(config: .default, accessibilityQuality: registry)
        let search = TextSourceRecordingSearch()
        let recentFrames = RecentCapturedFrameCache(reportsMemory: false)
        queue = FrameProcessingQueue(
            database: database, storage: storage, processing: processing, search: search,
            config: ProcessingQueueConfig(workerCount: 1, maxRetryAttempts: 1, maxQueueSize: 100),
            capturedFrameCache: recentFrames)
        await queue.startWorkers()

        let timestamp = Date(timeIntervalSince1970: 1_765_296_000)
        let metadata = FrameMetadata(appBundleID: Self.bundleID, appName: "Text Source", windowName: "Ledger",
                                     ocrRegions: [CGRect(x: 0, y: 0, width: 1, height: 1)])
        let appSegmentID = try await database.insertSegment(
            bundleID: Self.bundleID, startDate: timestamp, endDate: timestamp, windowName: "Ledger", browserUrl: nil, type: 0)
        let reference = AccessibilitySnapshot(capturedAt: timestamp, elements: [
            .init(text: Self.lines[0], bounds: CGRect(x: 120, y: 250, width: 1040, height: 64), precise: false),
            .init(text: Self.lines[1], bounds: CGRect(x: 120, y: 350, width: 1040, height: 64), precise: false)
        ])

        // 1. First frame of the app session: read from the recording with Vision and
        //    used to measure the app's accessibility text.
        let screen = try Self.screen(at: timestamp, metadata: metadata)
        let writer = try await storage.createSegmentWriter()
        try await writer.appendFrame(screen)
        let segment = try await writer.finalize()
        let videoID = try await database.insertVideoSegment(segment)
        try await database.markVideoFinalized(id: videoID, frameCount: 1, fileSize: segment.fileSizeBytes)
        let sampled = try await insertFrame(timestamp: timestamp, appSegmentID: appSegmentID, videoID: videoID,
                                            metadata: metadata, reference: reference)
        try await processToCompletion(sampled)
        let sampledText = await search.text(forFrame: sampled) ?? ""
        XCTAssertTrue(sampledText.localizedCaseInsensitiveContains("pelican"), sampledText)
        XCTAssertTrue(registry.prefersAccessibilityText(bundleID: Self.bundleID),
                      "\(String(describing: registry.entry(for: Self.bundleID))) OCR: \(sampledText)")

        // 2. A later frame whose recording does not exist: its saved reference alone
        //    supplies the text, so no image is read (reading one would fail the frame).
        let missingVideoA = try await insertMissingVideo(named: "9000000001", at: timestamp)
        let axReference = AccessibilitySnapshot(capturedAt: timestamp, elements: reference.elements + [
            .init(text: "Approved by zebracorn", bounds: CGRect(x: 120, y: 450, width: 600, height: 64), precise: false)
        ])
        let accessibilityFrame = try await insertFrame(timestamp: timestamp.addingTimeInterval(5), appSegmentID: appSegmentID,
                                                       videoID: missingVideoA, metadata: metadata, reference: axReference)
        try await processToCompletion(accessibilityFrame)
        let accessibilityText = await search.text(forFrame: accessibilityFrame) ?? ""
        XCTAssertTrue(accessibilityText.contains("zebracorn"), accessibilityText)

        // 3. A just-captured frame without a reference: Vision reads the pixels handed
        //    over in memory; the (missing) recording is never opened.
        let missingVideoB = try await insertMissingVideo(named: "9000000002", at: timestamp)
        let memoryFrame = try await insertFrame(timestamp: timestamp.addingTimeInterval(10), appSegmentID: appSegmentID,
                                                videoID: missingVideoB, metadata: metadata, reference: nil)
        recentFrames.insert(screen, frameID: memoryFrame)
        try await processToCompletion(memoryFrame)
        let memoryText = await search.text(forFrame: memoryFrame) ?? ""
        XCTAssertTrue(memoryText.localizedCaseInsensitiveContains("ledger totals"), memoryText)
        XCTAssertEqual(recentFrames.count, 0, "A frame is handed over once")

        // Count-only metric, flushed when the workers stop.
        await queue.stopWorkers()
        // Batches may also have been written while the frames were processed: add them up.
        let events = try await database.getRecentMetricEvents(limit: 50).filter { $0.metricType == .textSourceSplit }
        XCTAssertFalse(events.isEmpty)
        var payload: [String: Int] = [:]
        for event in events {
            let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((event.metadata ?? "").utf8)) as? [String: Int])
            payload.merge(values, uniquingKeysWith: +)
        }
        let split = events.compactMap(\.metadata).joined(separator: " ")
        XCTAssertEqual(payload["frames"], 3, split)
        XCTAssertEqual(payload["accessibilityOnlyFrames"], 1, split)
        XCTAssertEqual(payload["ocrFrames"], 2, split)
        XCTAssertEqual(payload["mixedFrames"], 0, split)
        XCTAssertEqual(payload["imageLoadsSkipped"], 1, split)
        XCTAssertEqual(payload["inMemoryImages"], 1, split)
        XCTAssertEqual(payload["qualitySamples"], 1, split)
        XCTAssertFalse(split.contains("zebracorn") || split.contains("Pelican"), "Metrics carry counts only")
    }

    // MARK: - Helpers

    private func insertFrame(timestamp: Date, appSegmentID: Int64, videoID: Int64, metadata: FrameMetadata,
                             reference: AccessibilitySnapshot?) async throws -> Int64 {
        let frameID = try await database.insertFrame(FrameReference(
            id: FrameID(value: 0), timestamp: timestamp, segmentID: AppSegmentID(value: appSegmentID),
            videoID: VideoSegmentID(value: videoID), frameIndexInSegment: 0, metadata: metadata),
            accessibilitySnapshot: reference)
        try await database.markFrameReadable(frameID: frameID)
        return frameID
    }

    private func insertMissingVideo(named name: String, at timestamp: Date) async throws -> Int64 {
        let videoID = try await database.insertVideoSegment(VideoSegment(
            id: VideoSegmentID(value: 0), startTime: timestamp, endTime: timestamp, frameCount: 1, fileSizeBytes: 1,
            relativePath: "chunks/missing/\(name)", width: 1_280, height: 720))
        try await database.markVideoFinalized(id: videoID, frameCount: 1, fileSize: 1)
        return videoID
    }

    private func processToCompletion(_ frameID: Int64, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await queue.enqueue(frameID: frameID)
        let started = ContinuousClock.now
        var status = FrameProcessingStatus.pending.rawValue
        while status != FrameProcessingStatus.completed.rawValue, status != FrameProcessingStatus.failed.rawValue,
              ContinuousClock.now - started < .seconds(90) {
            try await Task.sleep(for: .milliseconds(25))
            status = try await database.getFrameProcessingStatuses(frameIDs: [frameID])[frameID] ?? status
        }
        XCTAssertEqual(status, FrameProcessingStatus.completed.rawValue, "frame \(frameID)", file: file, line: line)
    }

    /// A 1280×720 BGRA screen with two lines of large black text on white.
    private static func screen(at timestamp: Date, metadata: FrameMetadata) throws -> CapturedFrame {
        let width = 1_280, height = 720, bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 48, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
            ]
            // Baselines at 300 and 400 px from the top.
            for (index, line) in lines.enumerated() {
                context.textPosition = CGPoint(x: 120, y: CGFloat(height - 300 - index * 100))
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes)), context)
            }
            return true
        }
        guard drawn else { throw XCTSkip("Could not create a bitmap context") }
        return CapturedFrame(timestamp: timestamp, imageData: pixels, width: width, height: height,
                             bytesPerRow: bytesPerRow, metadata: metadata)
    }
}

/// The in-memory hand-over is bounded: count, bytes and age, oldest first.
final class RecentCapturedFrameCacheTests: XCTestCase {
    private func frame(bytes: Int, ocrBytes: Int? = nil) -> CapturedFrame {
        CapturedFrame(imageData: Data(count: bytes), width: 8, height: 8, bytesPerRow: 32,
                      ocrImage: ocrBytes.map { CapturedOCRImage(imageData: Data(count: $0), width: 16, height: 16, bytesPerRow: 64) })
    }

    func testFramesAreHandedOutOnceAndOldestGoFirst() {
        let cache = RecentCapturedFrameCache(byteBudget: 1_000, countLimit: 3, maximumAge: 60, reportsMemory: false)
        let start = Date()
        for id in 1...4 { cache.insert(frame(bytes: 100), frameID: Int64(id), now: start) }
        XCTAssertEqual(cache.count, 3)
        XCTAssertNil(cache.take(frameID: 1, now: start), "Over the count limit the oldest frame goes")
        XCTAssertNotNil(cache.take(frameID: 2, now: start))
        XCTAssertNil(cache.take(frameID: 2, now: start), "A frame is handed out once")
        XCTAssertEqual(cache.byteCount, 200)
    }

    func testByteBudgetCountsTheOCRCopyAndRefusesOversizedFrames() {
        let cache = RecentCapturedFrameCache(byteBudget: 1_000, countLimit: 10, maximumAge: 60, reportsMemory: false)
        let start = Date()
        cache.insert(frame(bytes: 300, ocrBytes: 400), frameID: 1, now: start)
        XCTAssertEqual(cache.byteCount, 700)
        cache.insert(frame(bytes: 400), frameID: 2, now: start)
        XCTAssertEqual(cache.count, 1, "1,100 bytes exceed the budget, so the oldest frame goes")
        XCTAssertEqual(cache.byteCount, 400)
        XCTAssertNotNil(cache.take(frameID: 2, now: start))
        cache.insert(frame(bytes: 2_000), frameID: 3, now: start)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.byteCount, 0)
    }

    func testTrimExpiredReleasesOnlyExpiredFrames() {
        let cache = RecentCapturedFrameCache(byteBudget: 1_000, countLimit: 10, maximumAge: 30, reportsMemory: false)
        let start = Date()
        cache.insert(frame(bytes: 100, ocrBytes: 50), frameID: 1, now: start)
        cache.insert(frame(bytes: 200), frameID: 2, now: start.addingTimeInterval(20))
        XCTAssertEqual(cache.trimExpired(now: start.addingTimeInterval(25)), 0, "Nothing has expired yet")
        XCTAssertEqual(cache.trimExpired(now: start.addingTimeInterval(31)), 150)
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.byteCount, 200)
        XCTAssertNotNil(cache.take(frameID: 2, now: start.addingTimeInterval(31)), "Unexpired frames stay for OCR")
    }

    func testSharedStyleCacheDropsExpiredFramesWithoutFurtherCalls() {
        let cache = RecentCapturedFrameCache(
            byteBudget: 1_000, countLimit: 10, maximumAge: 0.2, reportsMemory: false, expiresIdleFrames: true
        )
        cache.insert(frame(bytes: 100), frameID: 1)
        XCTAssertEqual(cache.count, 1)
        let deadline = Date().addingTimeInterval(5)
        while cache.count > 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(cache.count, 0, "The expiry timer releases the frame once it is older than the maximum age")
        XCTAssertEqual(cache.byteCount, 0)
    }

    func testFramesExpireAndCanBeCleared() {
        let cache = RecentCapturedFrameCache(byteBudget: 1_000, countLimit: 10, maximumAge: 30, reportsMemory: false)
        let start = Date()
        cache.insert(frame(bytes: 100), frameID: 1, now: start)
        cache.insert(frame(bytes: 100), frameID: 2, now: start.addingTimeInterval(20))
        XCTAssertNil(cache.take(frameID: 1, now: start.addingTimeInterval(31)))
        XCTAssertEqual(cache.count, 1)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertNil(cache.take(frameID: 2, now: start.addingTimeInterval(21)))
    }
}
