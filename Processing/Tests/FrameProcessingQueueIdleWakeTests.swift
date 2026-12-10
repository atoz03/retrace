import XCTest
import Foundation
import CoreGraphics
import CoreText
import Shared
import Database
import Storage
@testable import Processing

/// The search index is the Search module's, which this target does not link: record what the queue hands it.
private actor IdleWakeRecordingSearch: SearchProtocol {
    private var indexedText: [Int64: String] = [:]

    func text(forFrame frameID: Int64) -> String? {
        indexedText[frameID]
    }

    func initialize(config: SearchConfig) async throws {}

    func search(query: SearchQuery) async throws -> SearchResults {
        SearchResults(query: query, results: [], searchTimeMs: 0)
    }

    func search(text: String, limit: Int) async throws -> SearchResults {
        SearchResults(query: SearchQuery(text: text, limit: limit), results: [], searchTimeMs: 0)
    }

    func getSuggestions(prefix: String, limit: Int) async throws -> [String] {
        []
    }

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

/// Idle workers park instead of polling the database, and only a fallback poll (30 s) wakes them without an
/// enqueue. A parked worker must still start on a new frame at once. Real database, real HEVC segment from the
/// storage writer, real Vision OCR.
final class FrameProcessingQueueIdleWakeTests: XCTestCase {
    private var root: URL!
    private var database: DatabaseManager!
    private var queue: FrameProcessingQueue!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameProcessingQueueIdleWakeTests-\(UUID().uuidString)", isDirectory: true)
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

    func testParkedWorkerStartsOnANewFrameWithoutWaitingForTheFallbackPoll() async throws {
        let storageRoot = root.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: storageRoot.path)
        try await database.initialize()
        let storage = StorageManager(storageRoot: storageRoot)
        try await storage.initialize(config: StorageConfig(
            storageRootPath: storageRoot.path, retentionDays: nil, maxStorageGB: nil, segmentDurationSeconds: 300))
        let processing = ProcessingManager(config: .default)
        try await processing.initialize(config: ProcessingConfig(
            accessibilityEnabled: false, ocrAccuracyLevel: .accurate, recognitionLanguages: ["en-US"], minimumConfidence: 0.3))
        let search = IdleWakeRecordingSearch()
        queue = FrameProcessingQueue(
            database: database, storage: storage, processing: processing, search: search,
            config: ProcessingQueueConfig(workerCount: 1, maxRetryAttempts: 1, maxQueueSize: 100))

        await queue.startWorkers()
        let parkDeadline = ContinuousClock.now + .seconds(10)
        while await queue.parkedWorkerCount < 1, ContinuousClock.now < parkDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let parked = await queue.parkedWorkerCount
        XCTAssertEqual(parked, 1, "the worker should find the queue empty and park")

        // A finalized one-frame recording, written by the real HEVC writer, of a screen with readable text.
        let timestamp = Date(timeIntervalSince1970: 1_765_296_000)
        let metadata = FrameMetadata(appBundleID: "com.test.idlewake", appName: "Idle Wake", windowName: "Notes")
        let writer = try await storage.createSegmentWriter()
        try await writer.appendFrame(try Self.screen(showing: "Pelican invoice approved on Tuesday", at: timestamp, metadata: metadata))
        let segment = try await writer.finalize()
        let videoID = try await database.insertVideoSegment(segment)
        try await database.markVideoFinalized(id: videoID, frameCount: 1, fileSize: segment.fileSizeBytes)
        let appSegmentID = try await database.insertSegment(
            bundleID: "com.test.idlewake", startDate: timestamp, endDate: timestamp, windowName: "Notes", browserUrl: nil, type: 0)
        let frameID = try await database.insertFrame(FrameReference(
            id: FrameID(value: 0), timestamp: timestamp, segmentID: AppSegmentID(value: appSegmentID),
            videoID: VideoSegmentID(value: videoID), frameIndexInSegment: 0, metadata: metadata))
        try await database.markFrameReadable(frameID: frameID)

        let enqueued = ContinuousClock.now
        try await queue.enqueue(frameID: frameID)
        var status = FrameProcessingStatus.pending.rawValue
        while status == FrameProcessingStatus.pending.rawValue, ContinuousClock.now - enqueued < .seconds(20) {
            try await Task.sleep(for: .milliseconds(10))
            status = try await database.getFrameProcessingStatuses(frameIDs: [frameID])[frameID] ?? status
        }
        let pickedUpAfter = ContinuousClock.now - enqueued
        XCTAssertNotEqual(status, FrameProcessingStatus.pending.rawValue, "the parked worker never took the frame")
        XCTAssertLessThan(pickedUpAfter, .seconds(3), "the parked worker waited \(pickedUpAfter) instead of waking on enqueue")

        while status != FrameProcessingStatus.completed.rawValue, status != FrameProcessingStatus.failed.rawValue,
              ContinuousClock.now - enqueued < .seconds(90) {
            try await Task.sleep(for: .milliseconds(50))
            status = try await database.getFrameProcessingStatuses(frameIDs: [frameID])[frameID] ?? status
        }
        XCTAssertEqual(status, FrameProcessingStatus.completed.rawValue)
        let indexed = await search.text(forFrame: frameID) ?? ""
        XCTAssertTrue(indexed.localizedCaseInsensitiveContains("pelican"), "indexed text: \(indexed)")
    }

    /// A 1280×720 BGRA screen with one line of large black text on white.
    private static func screen(showing text: String, at timestamp: Date, metadata: FrameMetadata) throws -> CapturedFrame {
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
            context.textPosition = CGPoint(x: 120, y: 340)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
            return true
        }
        guard drawn else { throw XCTSkip("Could not create a bitmap context") }
        return CapturedFrame(timestamp: timestamp, imageData: pixels, width: width, height: height,
                             bytesPerRow: bytesPerRow, metadata: metadata)
    }
}
