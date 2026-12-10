import Database
import Foundation
import SQLCipher
import Shared
import Storage
import XCTest
@testable import App

/// Pixel retention, the storage cap over stills, and the orphan still sweep, against real files and a real
/// database. Frames that lose their pixels (video segments and HEIC stills alike) keep their text.
final class PixelRetentionTests: XCTestCase {
    private static let fileSize = 200_000
    private static let day: TimeInterval = 86_400

    private var root: URL!
    private var services: ServiceContainer!
    private var database: DatabaseManager!
    private var retention: RetentionManager!
    private var connection: OpaquePointer?
    private var nextVideoName: Int64 = 1_767_225_600_000

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PixelRetentionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = StorageConfig(storageRootPath: root.path, retentionDays: nil, maxStorageGB: nil)
        services = ServiceContainer(
            databasePath: root.appendingPathComponent("retrace.db").path,
            storageConfig: config,
            storageCrashReportDirectory: root.appendingPathComponent("crash").path
        )
        database = await services.database
        try await database.initialize()
        try await services.storage.initialize(config: config)
        retention = await services.retentionManager
        connection = await database.getConnection()
        try exec("INSERT INTO segment(id,bundleID,startDate,endDate,type) VALUES (1,'com.example.editor',1,9,0);")
    }

    override func tearDown() async throws {
        try? await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Pixel retention

    func testExpiredPixelsGoWhileTheirTextAndPixelsStillNeededStay() async throws {
        let now = Date()
        let expired = try addStill(capturedAt: now.addingTimeInterval(-40 * Self.day))
        let waitingForOCR = try addStill(capturedAt: now.addingTimeInterval(-40 * Self.day), status: 0)
        let waitingForRedaction = try addStill(capturedAt: now.addingTimeInterval(-40 * Self.day), rewritePurpose: "redaction")
        let young = try addStill(capturedAt: now.addingTimeInterval(-5 * Self.day))
        let expiredVideo = try addVideo(frames: [now.addingTimeInterval(-40 * Self.day), now.addingTimeInterval(-39 * Self.day)])
        let youngVideo = try addVideo(frames: [now.addingTimeInterval(-5 * Self.day)])
        let spanningVideo = try addVideo(frames: [now.addingTimeInterval(-40 * Self.day), now.addingTimeInterval(-5 * Self.day)])
        let nodesBefore = try integer("SELECT count(*) FROM node;")
        let framesBefore = try integer("SELECT count(*) FROM frame;")

        let result = try await XCTUnwrapAsync(await retention.expirePixels(root: root, days: 30, textCutoff: nil, now: now))

        XCTAssertEqual(result.stills, 1)
        XCTAssertEqual(result.videos, 1)
        XCTAssertEqual(result.bytes, 2 * Int64(Self.fileSize))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.url.path))
        XCTAssertEqual(try string("SELECT mediaKind FROM frame WHERE id = \(expired.frameID);"), "none")
        XCTAssertNil(try string("SELECT stillPath FROM frame WHERE id = \(expired.frameID);"))
        for kept in [waitingForOCR, waitingForRedaction, young] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.url.path))
            XCTAssertEqual(try string("SELECT stillPath FROM frame WHERE id = \(kept.frameID);"), kept.path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredVideo.path))
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE mediaKind = 'none' AND videoId IS NULL;"), 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: youngVideo.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: spanningVideo.path), "a video with a frame inside the window stays")
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 2)

        // Every frame keeps its row and its text.
        XCTAssertEqual(try integer("SELECT count(*) FROM frame;"), framesBefore)
        XCTAssertEqual(try integer("SELECT count(*) FROM node;"), nodesBefore)
        XCTAssertEqual(try pixelJournal(), [])

        let metadata = try XCTUnwrap(try string("SELECT metadata FROM daily_metrics WHERE metricType = 'pixel_retention_expired';"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Int])
        XCTAssertEqual(payload, ["retentionDays": 30, "expiredStills": 1, "expiredVideos": 1, "reclaimedBytes": 2 * Self.fileSize])

        let again = try await XCTUnwrapAsync(await retention.expirePixels(root: root, days: 30, textCutoff: nil, now: now))
        XCTAssertEqual(again.stills + again.videos, 0)
    }

    func testPixelsNeverOutliveTextAndUnlimitedRetentionKeepsThem() async throws {
        let now = Date()
        let still = try addStill(capturedAt: now.addingTimeInterval(-40 * Self.day))

        let kept = await retention.expirePixels(root: root, days: nil, textCutoff: now.addingTimeInterval(-35 * Self.day), now: now)
        XCTAssertNil(kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: still.url.path))

        // Pixels are kept 60 days, text only 35: the text cutoff wins.
        let result = try await XCTUnwrapAsync(
            await retention.expirePixels(root: root, days: 60, textCutoff: now.addingTimeInterval(-35 * Self.day), now: now)
        )
        XCTAssertEqual(result.stills, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: still.url.path))
    }

    // MARK: - Storage cap

    func testStorageCapCountsStillsAndTheCaptureJournalAndPurgesTheOldestPixelsFirst() async throws {
        let now = Date()
        let oldestStill = try addStill(capturedAt: now.addingTimeInterval(-10 * Self.day))
        let video = try addVideo(frames: [now.addingTimeInterval(-9 * Self.day)])
        let olderStill = try addStill(capturedAt: now.addingTimeInterval(-8 * Self.day))
        let recentStill = try addStill(capturedAt: now.addingTimeInterval(-2 * 3_600))
        let journalFile = root.appendingPathComponent("wal/session-1/frames.bin")
        try FileManager.default.createDirectory(at: journalFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: Self.fileSize).write(to: journalFile)

        let enforcer = StorageCapEnforcer(storageRoot: root)
        let used = enforcer.usedBytes()
        XCTAssertGreaterThanOrEqual(used, 5 * Int64(Self.fileSize), "chunks/, stills/ and wal/ all count")

        // Getting to 90% of this cap takes 1.5 files: the two oldest go, a still and then a video.
        let cap = Int64((Double(used) - 1.5 * Double(Self.fileSize)) / StorageCapEnforcer.targetFraction)
        let database = try XCTUnwrap(database)
        let outcome = try await enforcer.enforce(
            capBytes: cap,
            candidates: { afterVideoID, limit in try await database.pixelPurgeCandidates(afterVideoID: afterVideoID, limit: limit) },
            purgeDatabase: { relativePath in try await database.purgeVideoPixels(relativePath: relativePath) },
            didDeleteFile: { _ in },
            stills: StorageCapEnforcer.StillOperations(
                candidates: { cutoff, cursor, limit in
                    try await database.stillPixelCandidates(capturedBefore: cutoff, after: cursor, limit: limit)
                },
                release: { paths in try await database.releaseStillPixels(stillPaths: paths) },
                isReferenced: { path in try await database.isStillPathReferenced(path) }
            )
        )

        XCTAssertEqual(outcome.kind, .purged)
        XCTAssertEqual(outcome.purgedStills, 1)
        XCTAssertEqual(outcome.purgedVideos, 1)
        XCTAssertEqual(outcome.reclaimedBytes, 2 * Int64(Self.fileSize))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldestStill.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: olderStill.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentStill.url.path))
        XCTAssertEqual(try string("SELECT mediaKind FROM frame WHERE id = \(oldestStill.frameID);"), "none")
        XCTAssertEqual(try integer("SELECT count(*) FROM frame;"), 4, "frames and their text stay")
        XCTAssertEqual(try pixelJournal(), [])
    }

    // MARK: - Orphan stills

    func testOrphanSweepRemovesOnlyOldStillsThatNoFrameNeeds() async throws {
        let now = Date()
        let referenced = try addStill(capturedAt: now.addingTimeInterval(-3 * Self.day))
        let day = (referenced.path as NSString).deletingLastPathComponent
        let orphan = try addFile("\(day)/999999.heic", age: 2 * Self.day)
        let recentOrphan = try addFile("\(day)/999998.heic", age: 3_600)
        let notAStill = try addFile("\(day)/notes.txt", age: 2 * Self.day)
        // A frame whose file reached disk just before a crash, waiting for recovery to adopt it.
        try exec("""
            INSERT INTO frame(createdAt,imageFileName,segmentId,processingStatus,mediaKind)
            VALUES (\(milliseconds(now.addingTimeInterval(-2 * Self.day))),'f',1,4,'still');
            """)
        let awaitingID = try integer("SELECT max(id) FROM frame;")
        let awaiting = try addFile("\(day)/\(awaitingID).heic", age: 2 * Self.day)

        let swept = await retention.sweepOrphanStills(root: root, now: now)

        XCTAssertEqual(swept.files, 1)
        XCTAssertEqual(swept.bytes, Int64(Self.fileSize))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        for kept in [referenced.url, recentOrphan, notAStill, awaiting] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), kept.lastPathComponent)
        }
    }

    // MARK: - Helpers

    /// A final still (unless `status` or `rewritePurpose` say otherwise) with its file and one OCR node.
    private func addStill(
        capturedAt: Date,
        status: Int = 2,
        rewritePurpose: String? = nil
    ) throws -> (frameID: Int64, path: String, url: URL) {
        try exec("""
            INSERT INTO frame(createdAt,imageFileName,segmentId,processingStatus,rewritePurpose,mediaKind,displayID)
            VALUES (\(milliseconds(capturedAt)),'f',1,\(status),\(rewritePurpose.map { "'\($0)'" } ?? "NULL"),'still',7);
            """)
        let frameID = try integer("SELECT max(id) FROM frame;")
        let path = StillFrameCodec.relativePath(frameID: frameID, capturedAt: capturedAt)
        try exec("""
            UPDATE frame SET stillPath = '\(path)' WHERE id = \(frameID);
            INSERT INTO node(frameId,nodeOrder,textOffset,textLength,leftX,topY,width,height) VALUES (\(frameID),0,0,5,0,0,1,1);
            """)
        let url = try addFile(path, age: Date().timeIntervalSince(capturedAt))
        return (frameID, path, url)
    }

    /// A finalized video under `chunks/` with one final frame (and OCR node) per capture date.
    private func addVideo(frames: [Date]) throws -> URL {
        nextVideoName += 1
        let path = "chunks/202601/01/\(nextVideoName)"
        let url = try addFile(path, age: Date().timeIntervalSince(frames.min() ?? Date()))
        try exec("INSERT INTO video(height,width,path,fileSize,frameRate,processingState) VALUES (100,100,'\(path)',\(Self.fileSize),30,0);")
        let videoID = try integer("SELECT max(id) FROM video;")
        for (index, capturedAt) in frames.enumerated() {
            try exec("""
                INSERT INTO frame(createdAt,imageFileName,segmentId,videoId,videoFrameIndex,processingStatus,mediaKind)
                VALUES (\(milliseconds(capturedAt)),'f',1,\(videoID),\(index),2,'video');
                INSERT INTO node(frameId,nodeOrder,textOffset,textLength,leftX,topY,width,height)
                VALUES ((SELECT max(id) FROM frame),0,0,5,0,0,1,1);
                """)
        }
        return url
    }

    @discardableResult
    private func addFile(_ relativePath: String, age: TimeInterval) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: Self.fileSize).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    private func milliseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }

    private func pixelJournal() throws -> [String] {
        try RetentionJournal<String>(url: root.appendingPathComponent(StorageCapEnforcer.journalFileName)).pendingKeys()
    }

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }

    private func exec(_ sql: String) throws {
        let db = try XCTUnwrap(connection)
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "PixelRetentionTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "SQL failed"])
        }
    }

    private func integer(_ sql: String) throws -> Int64 {
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "PixelRetentionTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func string(_ sql: String) throws -> String? {
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: "PixelRetentionTests", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }
}
