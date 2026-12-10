import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Database

/// Storage-cap support on a real SQLite database: incremental auto-vacuum, and purging a recording's pixels
/// while its text stays searchable.
final class StorageCapPurgeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StorageCapPurgeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testNewDatabaseUsesIncrementalAutoVacuumAndReturnsFreedPagesToTheFileSystem() async throws {
        let databaseURL = root.appendingPathComponent("retrace.db")
        let database = DatabaseManager(databasePath: databaseURL.path, storageRootPath: root.path)
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(try integer(db, "PRAGMA auto_vacuum;"), 2, "New libraries must be able to shrink without a full VACUUM")

        // About 4 MB of text in its own table, then deleted.
        exec(db, "CREATE TABLE filler(x BLOB);")
        exec(db, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) INSERT INTO filler SELECT randomblob(4096) FROM n;")
        exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        let fullSize = try fileSize(databaseURL)
        exec(db, "DELETE FROM filler;")
        exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        XCTAssertGreaterThan(try integer(db, "PRAGMA freelist_count;"), 900)

        let reclaimed = try await database.reclaimFreePages(convertWithVacuum: false)
        exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        XCTAssertGreaterThan(reclaimed, 900)
        XCTAssertEqual(try integer(db, "PRAGMA freelist_count;"), 0)
        XCTAssertLessThan(try fileSize(databaseURL), fullSize - 3_000_000)
        try await database.close()
    }

    func testExistingDatabaseWithoutAutoVacuumConvertsOnlyWhenAsked() async throws {
        let databaseURL = root.appendingPathComponent("retrace.db")
        // A library created before auto-vacuum was turned on: tables exist, so the pragma alone cannot change it.
        var legacy: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &legacy), SQLITE_OK)
        exec(try XCTUnwrap(legacy), "PRAGMA auto_vacuum=NONE; CREATE TABLE legacy_marker(x INTEGER); INSERT INTO legacy_marker VALUES (1);")
        sqlite3_close(legacy)

        let database = DatabaseManager(databasePath: databaseURL.path, storageRootPath: root.path)
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(try integer(db, "PRAGMA auto_vacuum;"), 0)

        let skipped = try await database.reclaimFreePages(convertWithVacuum: false)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(try integer(db, "PRAGMA auto_vacuum;"), 0, "Converting needs a full VACUUM, which only bulk deletions justify")

        _ = try await database.reclaimFreePages(convertWithVacuum: true)
        XCTAssertEqual(try integer(db, "PRAGMA auto_vacuum;"), 2)
        XCTAssertEqual(try integer(db, "SELECT count(*) FROM legacy_marker;"), 1)
        try await database.close()
    }

    func testPurgingPixelsKeepsTextAndSkipsRecordingsThatStillNeedTheirVideo() async throws {
        let database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: root.path)
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        exec(db, """
            INSERT INTO segment(id,bundleID,startDate,endDate,type) VALUES (1,'com.example.editor',1,9,0);
            INSERT INTO video(id,height,width,path,fileSize,frameRate,processingState) VALUES
              (1,100,100,'chunks/202601/01/1767225600000',1,30,0),
              (2,100,100,'chunks/202601/01/1767225900000',1,30,0),
              (3,100,100,'chunks/202601/01/1767226200000',1,30,1),
              (4,100,100,'chunks/202601/01/1767226500000',1,30,0),
              (5,100,100,'chunks/202601/01/1767226800000',1,30,0);
            -- 1: OCR done and failed frames: purgeable. 2: a frame still waiting for OCR. 3: still being written.
            -- 4: OCR done but a redaction rewrite is queued. 5: finished redaction rewrite: purgeable.
            INSERT INTO frame(id,createdAt,imageFileName,segmentId,videoId,videoFrameIndex,processingStatus,rewritePurpose) VALUES
              (11,1,'f',1,1,0,2,NULL),(12,2,'f',1,1,1,3,NULL),
              (21,3,'f',1,2,0,2,NULL),(22,4,'f',1,2,1,0,NULL),
              (31,5,'f',1,3,0,2,NULL),
              (41,6,'f',1,4,0,2,'redaction'),
              (51,7,'f',1,5,0,7,NULL);
            INSERT INTO node(frameId,nodeOrder,textOffset,textLength,leftX,topY,width,height) VALUES (11,0,0,9,0.1,0.1,0.5,0.1);
            INSERT INTO searchRanking(rowid,text,otherText,title) VALUES (101,'quarterly forecast spreadsheet','','Budget');
            INSERT INTO doc_segment(docid,segmentId,frameId) VALUES (101,1,11);
            """)

        let candidates = try await database.pixelPurgeCandidates(afterVideoID: .min, limit: 10)
        XCTAssertEqual(candidates.map(\.videoID), [1, 5])
        let afterFirst = try await database.pixelPurgeCandidates(afterVideoID: 1, limit: 10)
        XCTAssertEqual(afterFirst.map(\.videoID), [5])

        let purged = try await database.purgeVideoPixels(relativePath: "chunks/202601/01/1767225600000")
        XCTAssertTrue(purged)
        XCTAssertEqual(try integer(db, "SELECT count(*) FROM video WHERE id = 1;"), 0)
        XCTAssertEqual(try integer(db, "SELECT count(*) FROM frame WHERE id IN (11, 12) AND videoId IS NULL AND videoFrameIndex IS NULL;"), 2)
        let frameKeepsPixels = try await database.frameHasVideo(frameID: 11)
        XCTAssertFalse(frameKeepsPixels)
        // The text stays: OCR boxes, the search index and its link to the frame.
        XCTAssertEqual(try integer(db, "SELECT count(*) FROM node WHERE frameId = 11;"), 1)
        XCTAssertEqual(try integer(db, """
            SELECT count(*) FROM searchRanking JOIN doc_segment ON doc_segment.docid = searchRanking.rowid
            WHERE searchRanking MATCH 'forecast' AND doc_segment.frameId = 11;
            """), 1)

        for (path, videoID) in [("chunks/202601/01/1767225900000", 2), ("chunks/202601/01/1767226200000", 3), ("chunks/202601/01/1767226500000", 4)] {
            let refused = try await database.purgeVideoPixels(relativePath: path)
            XCTAssertFalse(refused, "video \(videoID) still needs its pixels")
            XCTAssertEqual(try integer(db, "SELECT count(*) FROM video WHERE id = \(videoID);"), 1)
            XCTAssertEqual(try integer(db, "SELECT count(*) FROM frame WHERE videoId = \(videoID);"), videoID == 2 ? 2 : 1)
        }
        let stillHasPixels = try await database.frameHasVideo(frameID: 21)
        XCTAssertTrue(stillHasPixels)

        // A row an interrupted purge already removed: nothing to do, and its file may go.
        let alreadyGone = try await database.purgeVideoPixels(relativePath: "chunks/202601/01/1767225600000")
        XCTAssertTrue(alreadyGone)
        try await database.close()
    }

    func testSegmentFileNamesResolveToTheirOwnVideoRowsOnly() async throws {
        let database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: root.path)
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        // Segment file names are capture timestamps; video.id is unrelated.
        exec(db, """
            INSERT INTO video(id,height,width,path,fileSize,frameRate,processingState) VALUES
              (7,100,100,'chunks/202601/01/1767225600000',1,30,0),
              (8,100,100,'chunks/202601/01/17672256000001',1,30,0),
              (9,100,100,'chunks/202601/02/1767312000000.mp4',1,30,0);
            """)

        let exact = try await database.videoIDs(forSegmentFileName: "1767225600000")
        XCTAssertEqual(exact, [7])
        let withExtension = try await database.videoIDs(forSegmentFileName: "1767312000000")
        XCTAssertEqual(withExtension, [9])
        let byRowID = try await database.videoIDs(forSegmentFileName: "7")
        XCTAssertEqual(byRowID, [])
        let wildcard = try await database.videoIDs(forSegmentFileName: "17672256000_0")
        XCTAssertEqual(wildcard, [])
        try await database.close()
    }

    // MARK: - Helpers

    private func exec(_ db: OpaquePointer, _ sql: String, file: StaticString = #filePath, line: UInt = #line) {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &message)
        if result != SQLITE_OK {
            XCTFail("SQL failed (\(result)): \(message.map { String(cString: $0) } ?? "")", file: file, line: line)
        }
        sqlite3_free(message)
    }

    private func integer(_ db: OpaquePointer, _ sql: String) throws -> Int {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: "StorageCapPurgeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Read from the file system each time (URL resource values are cached per URL).
    private func fileSize(_ url: URL) throws -> Int {
        try XCTUnwrap((FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue)
    }
}
