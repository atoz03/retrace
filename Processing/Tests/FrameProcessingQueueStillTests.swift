import XCTest
import Foundation
import CoreGraphics
import CoreText
import Shared
import Database
import Storage
import SQLCipher
@testable import Processing

/// The search index is the Search module's, which this target does not link: record what the queue hands it.
private actor StillRecordingSearch: SearchProtocol {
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

/// OCR for frames saved without video (hybrid and still storage modes): a HEIC still is read from its file once
/// the capture has left memory; a text-only frame only has the capture in memory. Real database, real HEIC
/// files, real Vision OCR.
final class FrameProcessingQueueStillTests: XCTestCase {
    private static let bundleID = "com.test.stillocr"
    private static let lines = ["Pelican invoice approved on Tuesday morning", "Ledger totals reconciled for every region"]

    private var root: URL!
    private var database: DatabaseManager!
    private var storage: StorageManager!
    private var queue: FrameProcessingQueue!
    private var search: StillRecordingSearch!
    private var recentFrames: RecentCapturedFrameCache!
    private var appSegmentID: Int64 = 0
    private let timestamp = Date(timeIntervalSince1970: 1_765_296_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameProcessingQueueStillTests-\(UUID().uuidString)", isDirectory: true)
        let storageRoot = root.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: storageRoot.path)
        try await database.initialize()
        storage = StorageManager(storageRoot: storageRoot, crashReportDirectory: root.appendingPathComponent("crash").path)
        try await storage.initialize(config: StorageConfig(storageRootPath: storageRoot.path, retentionDays: nil, maxStorageGB: nil))
        search = StillRecordingSearch()
        recentFrames = RecentCapturedFrameCache(reportsMemory: false)
        queue = FrameProcessingQueue(
            database: database, storage: storage,
            processing: ProcessingManager(config: .default, accessibilityQuality: AccessibilityTextQualityRegistry()), search: search,
            config: ProcessingQueueConfig(workerCount: 1, maxRetryAttempts: 1, maxQueueSize: 100),
            capturedFrameCache: recentFrames)
        await queue.startWorkers()
        appSegmentID = try await database.insertSegment(
            bundleID: Self.bundleID, startDate: timestamp, endDate: timestamp, windowName: "Ledger", browserUrl: nil, type: 0)
    }

    override func tearDown() async throws {
        if let queue { await queue.stopWorkers() }
        if let database { try await database.close() }
        queue = nil
        database = nil
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
    }

    func testStillIsReadFromItsHEICOnceTheCaptureHasLeftMemory() async throws {
        let screen = try Self.screen(at: timestamp)
        let frameID = try await insertFrame(mediaKind: .still)
        let path = StillFrameCodec.relativePath(frameID: frameID, capturedAt: timestamp)
        _ = try await storage.writeStillFrame(screen, relativePath: path)
        let recorded = try await database.setStillLocation(frameID: frameID, stillPath: path)
        XCTAssertTrue(recorded)

        try await processToCompletion(frameID)

        let text = await search.text(forFrame: frameID) ?? ""
        XCTAssertTrue(text.localizedCaseInsensitiveContains("pelican invoice"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("ledger totals"), text)
        let frame = try await database.getFrame(id: FrameID(value: frameID))
        XCTAssertEqual(frame?.mediaKind, .still)
        XCTAssertEqual(frame?.stillPath, path, "the still stays for the timeline")
        let textSource = try await storedTextSource(frameID)
        XCTAssertEqual(textSource, "ocr", "agent SQL reports where a frame's text came from")
    }

    func testTextOnlyFrameIsReadFromTheCaptureInMemory() async throws {
        let frameID = try await insertFrame(mediaKind: .none)
        recentFrames.insert(try Self.screen(at: timestamp), frameID: frameID)
        try await database.markTextOnlyFrameReadable(frameID: frameID)

        try await processToCompletion(frameID)

        let text = await search.text(forFrame: frameID) ?? ""
        XCTAssertTrue(text.localizedCaseInsensitiveContains("pelican invoice"), text)
        XCTAssertEqual(recentFrames.count, 0, "the capture is handed over once")
    }

    func testFramesWithoutAnyPixelsLeftFailWithoutStallingTheQueue() async throws {
        // A text-only frame whose capture left memory before OCR got to it.
        let textOnly = try await insertFrame(mediaKind: .none)
        try await database.markTextOnlyFrameReadable(frameID: textOnly)
        try await processToCompletion(textOnly, expecting: .failed)

        // A still whose file is gone: the frame stops pointing at it.
        let still = try await insertFrame(mediaKind: .still)
        let path = StillFrameCodec.relativePath(frameID: still, capturedAt: timestamp)
        _ = try await database.setStillLocation(frameID: still, stillPath: path)
        try await processToCompletion(still, expecting: .failed)
        let frame = try await database.getFrame(id: FrameID(value: still))
        XCTAssertEqual(frame?.mediaKind, FrameMediaKind.none)
        XCTAssertNil(frame?.stillPath)

        // The queue still works afterwards.
        let next = try await insertFrame(mediaKind: .none)
        recentFrames.insert(try Self.screen(at: timestamp), frameID: next)
        try await database.markTextOnlyFrameReadable(frameID: next)
        try await processToCompletion(next)
    }

    // MARK: - Helpers

    private func insertFrame(mediaKind: FrameMediaKind) async throws -> Int64 {
        try await database.insertFrame(FrameReference(
            id: FrameID(value: 0), timestamp: timestamp, segmentID: AppSegmentID(value: appSegmentID),
            frameIndexInSegment: 0,
            metadata: FrameMetadata(appBundleID: Self.bundleID, appName: "Still OCR", windowName: "Ledger"),
            mediaKind: mediaKind))
    }

    private func processToCompletion(
        _ frameID: Int64,
        expecting expected: FrameProcessingStatus = .completed,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await queue.enqueue(frameID: frameID)
        let started = ContinuousClock.now
        var status = FrameProcessingStatus.pending.rawValue
        while status != FrameProcessingStatus.completed.rawValue, status != FrameProcessingStatus.failed.rawValue,
              ContinuousClock.now - started < .seconds(90) {
            try await Task.sleep(for: .milliseconds(25))
            status = try await database.getFrameProcessingStatuses(frameIDs: [frameID])[frameID] ?? status
        }
        XCTAssertEqual(status, expected.rawValue, "frame \(frameID)", file: file, line: line)
    }

    private func storedTextSource(_ frameID: Int64) async throws -> String? {
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT textSource FROM frame WHERE id = ?", -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: "FrameProcessingQueueStillTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        sqlite3_bind_int64(statement, 1, frameID)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    /// A 1280×720 BGRA screen with two lines of large black text on white.
    private static func screen(at timestamp: Date) throws -> CapturedFrame {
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
            for (index, line) in lines.enumerated() {
                context.textPosition = CGPoint(x: 120, y: CGFloat(height - 300 - index * 100))
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes)), context)
            }
            return true
        }
        XCTAssertTrue(drawn)
        return CapturedFrame(timestamp: timestamp, imageData: pixels, width: width, height: height, bytesPerRow: bytesPerRow,
                             metadata: FrameMetadata(appBundleID: bundleID, appName: "Still OCR", windowName: "Ledger"))
    }
}
