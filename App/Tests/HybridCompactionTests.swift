import CoreGraphics
import Database
import Foundation
import ImageIO
import SQLCipher
import Shared
import Storage
import XCTest
@testable import App

/// Hybrid storage end to end, against real files and a real database. Capture writes each frame as a HEIC
/// still (no video writer, no capture WAL) and queues it for OCR. Idle compaction moves final stills into a
/// 1x HEVC video in one transaction and deletes the HEICs through its journals. A crash at any step leaves
/// either the stills or the video, never neither.
final class HybridCompactionTests: XCTestCase {
    private static let base = Date(timeIntervalSince1970: 1_780_000_000)
    /// Seven hours after `base`: with the six-hour hot window, frames captured before `base + 1 h` may move.
    private static let now = base.addingTimeInterval(7 * 3_600)

    private var root: URL!
    private var services: ServiceContainer!
    private var database: DatabaseManager!
    private var storage: StorageManager!
    private var connection: OpaquePointer?
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("HybridCompactionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = StorageConfig(storageRootPath: root.path, retentionDays: nil, maxStorageGB: nil)
        services = ServiceContainer(
            databasePath: root.appendingPathComponent("retrace.db").path,
            storageConfig: config,
            storageCrashReportDirectory: root.appendingPathComponent("crash").path
        )
        database = await services.database
        storage = await services.storage
        try await database.initialize()
        try await storage.initialize(config: config)
        await services.prepareProcessingQueueForTesting()
        connection = await database.getConnection()
        defaultsSuite = "example.retrace.hybrid-compaction.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
    }

    override func tearDown() async throws {
        // Capture hands frames to OCR through the shared in-memory cache; drop what these tests left there.
        for frameID in Int64(1)...32 { _ = RecentCapturedFrameCache.shared.take(frameID: frameID) }
        try? await database.close()
        defaults?.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Capture

    func testHybridCaptureWritesPrivateHEICStillsAndQueuesOCRWithoutVideoOrJournal() async throws {
        try await record((0..<3).map { try screenshot($0) })

        XCTAssertEqual(try integer("SELECT count(*) FROM frame;"), 3)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'still' AND stillPath IS NOT NULL AND videoId IS NULL;"), 3)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE processingStatus = 0;"), 3, "readable at once")
        XCTAssertEqual(try integer("SELECT count(*) FROM processing_queue;"), 3, "queued for OCR at once")
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 0)
        let sessions = try await storage.getWALManager().listActiveSessions()
        XCTAssertTrue(sessions.isEmpty, "no capture WAL")
        XCTAssertFalse(try hasFiles(under: "chunks"), "no video file")

        for path in try stillPaths() {
            let url = root.appendingPathComponent(path)
            XCTAssertTrue(path.hasPrefix("stills/2026-"), path)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let image = try StillFrameCodec.decodeImage(at: url)
            XCTAssertEqual(image.width, 320)
            XCTAssertEqual(image.height, 240)
        }
    }

    func testTextOnlyModeKeepsNoPixelsAndHandsTheCaptureToOCRInMemory() async throws {
        try await record((0..<2).map { try screenshot($0) }, mode: .textOnly)

        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'none' AND stillPath IS NULL AND videoId IS NULL;"), 2)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE processingStatus = 0;"), 2)
        XCTAssertEqual(try integer("SELECT count(*) FROM processing_queue;"), 2)
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 0)
        XCTAssertFalse(try hasFiles(under: "stills"))
        XCTAssertFalse(try hasFiles(under: "chunks"))
        for frameID in try integers("SELECT id FROM frame;") {
            XCTAssertNotNil(RecentCapturedFrameCache.shared.pixelSize(frameID: frameID), "OCR reads frame \(frameID) from memory")
        }
    }

    func testStillsExportOnlyOnceOCRAndRedactionAreFinal() async throws {
        try await record([try screenshot(0)])
        let frameID = try XCTUnwrap(try integers("SELECT id FROM frame;").first)
        let coordinator = AppCoordinator(services: services, recordingDefaults: defaults,
                                         timelineStillDirectory: root.appendingPathComponent("timeline-stills"))
        let output = root.appendingPathComponent("export/frame.jpg")

        do {
            _ = try await coordinator.exportFrameImage(frameID: FrameID(value: frameID), outputPath: output.path, overwrite: false)
            XCTFail("a still waiting for OCR must not be exported")
        } catch let error as NSError {
            XCTAssertEqual(error.code, 425)
        }
        try exec("UPDATE frame SET processingStatus = 2, rewritePurpose = 'redaction' WHERE id = \(frameID);")
        do {
            _ = try await coordinator.exportFrameImage(frameID: FrameID(value: frameID), outputPath: output.path, overwrite: false)
            XCTFail("a still waiting for its redaction must not be exported")
        } catch let error as NSError {
            XCTAssertEqual(error.code, 425)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))

        try exec("UPDATE frame SET rewritePurpose = NULL WHERE id = \(frameID);")
        let bytes = try await coordinator.exportFrameImage(frameID: FrameID(value: frameID), outputPath: output.path, overwrite: false)
        XCTAssertGreaterThan(bytes, 0)
        let exported = try StillFrameCodec.decodeImage(at: output)
        XCTAssertEqual(exported.width, 320)
    }

    func testRecordingStartFinishesStillDeletionsAndStillWritesACrashInterrupted() async throws {
        try await record((0..<2).map { try screenshot($0) })
        let paths = try stillPaths()
        let ids = try integers("SELECT id FROM frame ORDER BY createdAt;")
        // Frame 1 was deleted, but the app died before its file went; frame 2's row was saved, but not its path.
        let deletionJournal = RetentionJournal<String>(url: root.appendingPathComponent(AppCoordinator.deletedFrameStillJournalFileName))
        try deletionJournal.record([paths[0]])
        try exec("""
            DELETE FROM processing_queue;
            DELETE FROM frame WHERE id = \(ids[0]);
            UPDATE frame SET stillPath = NULL, processingStatus = 4 WHERE id = \(ids[1]);
            """)

        let coordinator = AppCoordinator(services: services, recordingDefaults: defaults,
                                         timelineStillDirectory: root.appendingPathComponent("timeline-stills"))
        await coordinator.recoverUnwrittenStillFrames()

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(paths[0]).path))
        XCTAssertEqual(try deletionJournal.pendingKeys(), [])
        XCTAssertEqual(try string("SELECT stillPath FROM frame WHERE id = \(ids[1]);"), paths[1], "the written file is adopted")
        XCTAssertEqual(try integer("SELECT processingStatus FROM frame WHERE id = \(ids[1]);"), 0)
        XCTAssertEqual(try integer("SELECT count(*) FROM processing_queue;"), 1, "and queued for OCR")
    }

    // MARK: - Compaction

    func testIdleCompactionMovesFinalStillsIntoOneVideoInCaptureOrderAndDeletesTheirFiles() async throws {
        // Four frames past the hot window, one inside it.
        var frames = try (0..<4).map { try screenshot($0) }
        frames.append(try screenshot(4, at: Self.base.addingTimeInterval(2 * 3_600)))
        try await record(frames)
        let paths = try stillPaths()
        XCTAssertEqual(paths.count, 5)
        try exec("UPDATE frame SET processingStatus = 2;")

        let compactor = StillCompactor(database: database, storage: storage, modeProvider: { .hybrid })
        let result = await compactor.compactOnce(now: Self.now)

        XCTAssertEqual(result.outcome, .compacted)
        XCTAssertEqual(result.videos, 1)
        XCTAssertEqual(result.frames, 4)
        XCTAssertGreaterThan(result.stillBytes, 0)
        XCTAssertGreaterThan(result.videoBytes, 0)
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 1)
        XCTAssertEqual(try integers("SELECT videoFrameIndex FROM frame WHERE mediaKind = 'video' AND stillPath IS NULL ORDER BY createdAt;"), [0, 1, 2, 3])
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'still';"), 1, "the frame inside the hot window stays a still")
        for path in paths.prefix(4) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(paths[4]).path))
        XCTAssertEqual(try journal(StillCompactor.videoJournalFileName), [])
        XCTAssertEqual(try journal(StillCompactor.stillJournalFileName), [])
        XCTAssertFalse(try hasFiles(under: "temp"), "no compaction output left behind")

        // Frame i of the video is capture i: each screenshot carries a red mark at its own position.
        let videoPath = try XCTUnwrap(try string("SELECT path FROM video;"))
        XCTAssertTrue(videoPath.hasPrefix("chunks/"))
        for index in 0..<4 {
            let jpeg = try await storage.readFrameFromPath(
                videoPath: root.appendingPathComponent(videoPath).path, frameIndex: index, enforceTimestampMatch: false
            )
            let image = try StillFrameCodec.decodeImage(data: jpeg)
            XCTAssertEqual(markedPosition(in: image), index, "video frame \(index)")
        }
        let readable = try await database.getFrameWithVideoInfoByID(id: FrameID(value: try XCTUnwrap(try integers("SELECT id FROM frame ORDER BY createdAt;").first)))
        XCTAssertEqual(readable?.videoInfo?.isVideoBacked, true)

        let again = await compactor.compactOnce(now: Self.now)
        XCTAssertEqual(again.outcome, .nothingToDo)
    }

    func testStillsWaitingForOCROrARedactionAreNotCompacted() async throws {
        try await record((0..<3).map { try screenshot($0) })
        let ids = try integers("SELECT id FROM frame ORDER BY createdAt;")
        try exec("""
            UPDATE frame SET processingStatus = 2 WHERE id = \(ids[0]);
            UPDATE frame SET processingStatus = 0 WHERE id = \(ids[1]);
            UPDATE frame SET processingStatus = 2, rewritePurpose = 'redaction' WHERE id = \(ids[2]);
            """)

        let result = await StillCompactor(database: database, storage: storage).compactOnce(now: Self.now)

        XCTAssertEqual(result.frames, 1)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'still' AND stillPath IS NOT NULL;"), 2)
        XCTAssertEqual(try stillPaths().filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }.count, 2)
    }

    func testCrashAfterTheCommitAndBeforeTheStillsAreDeletedIsSettledByTheNextPass() async throws {
        try await record((0..<3).map { try screenshot($0) })
        try exec("UPDATE frame SET processingStatus = 2;")
        let paths = try stillPaths()

        // Steps 1-4 of a pass, then the process dies before settling its journals.
        let (encoded, committed) = try await compactManually(commit: true)
        XCTAssertNotNil(committed)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'video';"), 3)
        XCTAssertTrue(paths.allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
        XCTAssertEqual(try journal(StillCompactor.stillJournalFileName), paths.sorted())

        // After a restart, the next pass finishes the job before looking for work.
        let result = await StillCompactor(database: database, storage: storage).compactOnce(now: Self.now)
        XCTAssertEqual(result.outcome, .nothingToDo)
        XCTAssertGreaterThan(result.stillBytes, 0)
        XCTAssertTrue(paths.allSatisfy { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: encoded.finalURL.path), "the committed video stays")
        XCTAssertEqual(try journal(StillCompactor.videoJournalFileName), [])
        XCTAssertEqual(try journal(StillCompactor.stillJournalFileName), [])
        let jpeg = try await storage.readFrameFromPath(videoPath: encoded.finalURL.path, frameIndex: 2, enforceTimestampMatch: false)
        XCTAssertEqual(markedPosition(in: try StillFrameCodec.decodeImage(data: jpeg)), 2)
    }

    func testCrashBeforeTheCommitRemovesTheOrphanVideoAndCompactsTheStillsAgain() async throws {
        try await record((0..<3).map { try screenshot($0) })
        try exec("UPDATE frame SET processingStatus = 2;")
        let paths = try stillPaths()

        let (orphan, _) = try await compactManually(commit: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.finalURL.path))
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 0)

        let result = await StillCompactor(database: database, storage: storage).compactOnce(now: Self.now)
        XCTAssertEqual(result.outcome, .compacted)
        XCTAssertEqual(result.frames, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.finalURL.path), "the uncommitted video is removed")
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 1)
        XCTAssertNotEqual(try string("SELECT path FROM video;"), orphan.relativePath)
        XCTAssertTrue(paths.allSatisfy { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
    }

    func testAFrameThatChangesBeforeTheCommitKeepsEveryStillOfItsGroup() async throws {
        try await record((0..<2).map { try screenshot($0) })
        try exec("UPDATE frame SET processingStatus = 2;")
        let paths = try stillPaths()
        let ids = try integers("SELECT id FROM frame ORDER BY createdAt;")

        // A redaction rule arrives for the second frame between the encode and the commit.
        let (encoded, committed) = try await compactManually(commit: true) {
            try self.exec("UPDATE frame SET processingStatus = 5, rewritePurpose = 'redaction' WHERE id = \(ids[1]);")
        }
        XCTAssertNil(committed)
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 0)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'still' AND stillPath IS NOT NULL;"), 2)

        try await StillCompactor(database: database, storage: storage).settleJournals(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: encoded.finalURL.path))
        XCTAssertTrue(paths.allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
    }

    func testStillsOfDifferentDisplaysAndSizesGoToSeparateVideos() async throws {
        try await record([
            try screenshot(0, displayID: 7),
            try screenshot(1, displayID: 8),
            try screenshot(2, displayID: 7, width: 400, height: 300),
            try screenshot(3, displayID: 7),
        ])
        try exec("UPDATE frame SET processingStatus = 2;")

        let result = await StillCompactor(database: database, storage: storage).compactOnce(now: Self.now)

        XCTAssertEqual(result.videos, 3)
        XCTAssertEqual(result.frames, 4)
        XCTAssertEqual(try integers("SELECT frameCount FROM video ORDER BY frameCount;"), [1, 1, 2])
        XCTAssertEqual(try integer("SELECT count(DISTINCT videoId) FROM frame WHERE displayID = 7;"), 2)
    }

    func testCompactionRunsOnlyInHybridModeWhileIdleOnPowerWithTheLibraryMounted() {
        let idle = StorageMode.compactionIdleSeconds
        XCTAssertTrue(StillCompactor.shouldCompact(mode: .hybrid, idleSeconds: idle, onACPower: true, volumeAvailable: true))
        XCTAssertFalse(StillCompactor.shouldCompact(mode: .hybrid, idleSeconds: idle - 1, onACPower: true, volumeAvailable: true))
        XCTAssertFalse(StillCompactor.shouldCompact(mode: .hybrid, idleSeconds: idle, onACPower: false, volumeAvailable: true))
        XCTAssertFalse(StillCompactor.shouldCompact(mode: .hybrid, idleSeconds: idle, onACPower: true, volumeAvailable: false))
        for mode in [StorageMode.eventStills, .leanVideo, .textOnly] {
            XCTAssertFalse(StillCompactor.shouldCompact(mode: mode, idleSeconds: idle, onACPower: true, volumeAvailable: true))
        }
    }

    // MARK: - Helpers

    private func record(_ frames: [CapturedFrame], mode: StorageMode = .hybrid) async throws {
        let stream = AsyncStream<CapturedFrame> { continuation in
            frames.forEach { continuation.yield($0) }
            continuation.finish()
        }
        let coordinator = AppCoordinator(services: services, recordingDefaults: defaults,
                                         timelineStillDirectory: root.appendingPathComponent("timeline-stills"))
        await coordinator.runPipeline(frameStream: stream, cacheCapturedStills: false, reportUnexpectedStops: false,
                                      storageModeSource: .fixed(mode))
    }

    /// Steps 1-4 of a compaction pass over every final still, as a pass that is then interrupted does them.
    private func compactManually(
        commit: Bool,
        beforeCommit: () throws -> Void = {}
    ) async throws -> (EncodedStillSegment, Int64?) {
        let candidates = try await database.stillCompactionCandidates(capturedBefore: Self.now, limit: 100)
        let first = try XCTUnwrap(candidates.first)
        let encoded = try await storage.encodeStillsToSegment(
            relativePaths: candidates.map(\.stillPath),
            firstCapturedAt: first.createdAt,
            targetBitrate: StorageMode.compactionTargetBitrate
        )
        try RetentionJournal<String>(url: root.appendingPathComponent(StillCompactor.videoJournalFileName)).record([encoded.relativePath])
        try await storage.installEncodedStillSegment(encoded)
        try RetentionJournal<String>(url: root.appendingPathComponent(StillCompactor.stillJournalFileName)).record(candidates.map(\.stillPath))
        try beforeCommit()
        guard commit else { return (encoded, nil) }
        let videoID = try await database.commitStillCompaction(CompactedVideoRecord(
            relativePath: encoded.relativePath,
            width: encoded.width,
            height: encoded.height,
            fileSizeBytes: encoded.fileSizeBytes,
            displayID: first.displayID,
            frames: candidates
        ))
        return (encoded, videoID)
    }

    /// The real screenshot asset, with a red mark whose position encodes `sequence`.
    private func screenshot(
        _ sequence: Int,
        displayID: UInt32 = 7,
        width: Int = 320,
        height: Int = 240,
        at timestamp: Date? = nil
    ) throws -> CapturedFrame {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let asset = repository.appendingPathComponent("UI/Assets.xcassets/InPageURLInstructions.imageset/safari_instructions.png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(asset as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = Data(count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(Self.markRect(sequence, imageHeight: height))
        }
        return CapturedFrame(
            timestamp: timestamp ?? Self.base.addingTimeInterval(Double(sequence)),
            imageData: pixels, width: width, height: height, bytesPerRow: width * 4,
            metadata: FrameMetadata(appBundleID: "com.example.editor", displayID: displayID, isFocused: true)
        )
    }

    /// Mark `sequence` (0-4): a 40x40 square along the top edge (CoreGraphics coordinates, origin bottom-left).
    private static func markRect(_ sequence: Int, imageHeight: Int) -> CGRect {
        CGRect(x: 10 + 60 * (sequence % 5), y: imageHeight - 50, width: 40, height: 40)
    }

    /// Which mark a decoded frame shows: the position whose square is clearly red.
    private func markedPosition(in image: CGImage) -> Int? {
        guard let bgra = try? BGRAImageUtilities.makeData(from: image) else { return nil }
        let marked = (0..<5).filter { position in
            let rect = Self.markRect(position, imageHeight: image.height)
            // Memory row 0 is the top: the square's centre row from the top.
            let row = image.height - Int(rect.midY)
            let offset = row * image.width * 4 + Int(rect.midX) * 4
            let blue = Int(bgra[offset]), green = Int(bgra[offset + 1]), red = Int(bgra[offset + 2])
            return red > 180 && green < 90 && blue < 90
        }
        return marked.count == 1 ? marked[0] : nil
    }

    private func stillPaths() throws -> [String] {
        try strings("SELECT stillPath FROM frame WHERE stillPath IS NOT NULL ORDER BY createdAt;")
    }

    private func journal(_ name: String) throws -> [String] {
        try RetentionJournal<String>(url: root.appendingPathComponent(name)).pendingKeys()
    }

    private func hasFiles(under folder: String) throws -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: root.appendingPathComponent(folder), includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return false }
        for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            return true
        }
        return false
    }

    private func exec(_ sql: String) throws {
        let db = try XCTUnwrap(connection)
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "HybridCompactionTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "SQL failed"])
        }
    }

    private func rows<T>(_ sql: String, _ read: (OpaquePointer) -> T) throws -> [T] {
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw NSError(domain: "HybridCompactionTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        var values: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW { values.append(read(statement)) }
        return values
    }

    private func integers(_ sql: String) throws -> [Int64] {
        try rows(sql) { sqlite3_column_int64($0, 0) }
    }

    private func integer(_ sql: String) throws -> Int64 {
        try XCTUnwrap(try integers(sql).first)
    }

    private func strings(_ sql: String) throws -> [String] {
        try rows(sql) { statement in sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "" }
    }

    private func string(_ sql: String) throws -> String? {
        try strings(sql).first
    }
}
