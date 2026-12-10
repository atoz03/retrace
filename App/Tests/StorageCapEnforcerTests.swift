import Database
import Foundation
import SQLCipher
import XCTest
@testable import App

/// The storage cap against a real library: recording files on disk and their rows in a real database.
final class StorageCapEnforcerTests: XCTestCase {
    private static let fileSize = 1_000_000

    private var root: URL!
    private var database: DatabaseManager!
    /// The manager's own connection, for setting up rows and checking them.
    private var connection: OpaquePointer?

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StorageCapEnforcerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: root.path)
        try await database.initialize()
        connection = await database.getConnection()
        try exec("INSERT INTO segment(id,bundleID,startDate,endDate,type) VALUES (1,'com.example.editor',1,9,0);")
    }

    override func tearDown() async throws {
        try? await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    func testOverTheCapPurgesTheOldestPixelsDownToNinetyPercentAndKeepsTheText() async throws {
        let oldest = try addRecording(id: 1, age: 10 * 86_400)
        let older = try addRecording(id: 2, age: 9 * 86_400)
        let old = try addRecording(id: 3, age: 8 * 86_400)
        let recent = try addRecording(id: 4, age: 2 * 3_600)
        let enforcer = StorageCapEnforcer(storageRoot: root)
        let used = enforcer.usedBytes()
        XCTAssertGreaterThanOrEqual(used, 4 * Int64(Self.fileSize))
        XCTAssertLessThan(used, 15 * Int64(Self.fileSize), "the cap below is only under `used` for a small database")

        // Getting to 90% of this cap takes 1.5 recordings: two go.
        let cap = Int64((Double(used) - 1.5 * Double(Self.fileSize)) / StorageCapEnforcer.targetFraction)
        var deleted: [String] = []
        let outcome = try await enforce(enforcer, cap: cap) { deleted.append($0) }

        XCTAssertEqual(outcome.kind, .purged)
        XCTAssertEqual(outcome.purgedVideos, 2)
        XCTAssertEqual(outcome.reclaimedBytes, 2 * Int64(Self.fileSize))
        XCTAssertEqual(deleted, [relativePath(oldest), relativePath(older)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 2)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame;"), 4, "frames and their text stay")
        XCTAssertEqual(try integer("SELECT count(*) FROM frame WHERE videoId IS NULL;"), 2)
        XCTAssertEqual(try pendingJournal(), [])
    }

    func testRecentRecordingsAreNeverPurgedEvenOverTheCap() async throws {
        let old = try addRecording(id: 1, age: 10 * 86_400)
        let recent = try addRecording(id: 2, age: 2 * 3_600)

        let outcome = try await enforce(StorageCapEnforcer(storageRoot: root), cap: 1)

        XCTAssertEqual(outcome.kind, .insufficient)
        XCTAssertEqual(outcome.purgedVideos, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertEqual(try integer("SELECT count(*) FROM video WHERE id = 2;"), 1)
    }

    func testRecordingsStillNeedingPixelsAndPathsOutsideChunksAreLeftAlone() async throws {
        let waitingForOCR = try addRecording(id: 1, age: 10 * 86_400, frameStatus: 0)
        let outside = root.appendingPathComponent("outside.bin")
        try Data(count: Self.fileSize).write(to: outside)
        try setAge(10 * 86_400, of: outside)
        try exec("""
            INSERT INTO video(id,height,width,path,fileSize,frameRate,processingState) VALUES (2,100,100,'chunks/../outside.bin',1,30,0);
            INSERT INTO frame(createdAt,imageFileName,segmentId,videoId,videoFrameIndex,processingStatus) VALUES (2,'f',1,2,0,2);
            """)

        let outcome = try await enforce(StorageCapEnforcer(storageRoot: root), cap: 1)

        XCTAssertEqual(outcome.kind, .insufficient)
        XCTAssertEqual(outcome.purgedVideos, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: waitingForOCR.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 2)
    }

    func testAFileThatCouldNotBeDeletedIsRetriedOnTheNextRun() async throws {
        let recording = try addRecording(id: 1, age: 10 * 86_400)
        let folder = recording.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let enforcer = StorageCapEnforcer(storageRoot: root)

        let blocked = try await enforce(enforcer, cap: 1)
        guard FileManager.default.fileExists(atPath: recording.path) else {
            throw XCTSkip("a read-only folder does not stop deletion for this user")
        }
        XCTAssertEqual(blocked.purgedVideos, 0)
        XCTAssertEqual(try integer("SELECT count(*) FROM video;"), 0, "the row goes first")
        XCTAssertEqual(try pendingJournal(), [relativePath(recording)])

        // Once the file can go, the next run finishes the job even though the library is within its cap.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let retried = try await enforce(enforcer, cap: Int64.max)
        XCTAssertEqual(retried.kind, .withinCap)
        XCTAssertEqual(retried.purgedVideos, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
        XCTAssertEqual(try pendingJournal(), [])
    }

    // MARK: - Helpers

    private func enforce(
        _ enforcer: StorageCapEnforcer,
        cap: Int64,
        didDelete: (String) -> Void = { _ in }
    ) async throws -> StorageCapEnforcer.Outcome {
        let database = try XCTUnwrap(database)
        return try await enforcer.enforce(
            capBytes: cap,
            candidates: { afterVideoID, limit in
                try await database.pixelPurgeCandidates(afterVideoID: afterVideoID, limit: limit)
            },
            purgeDatabase: { relativePath in
                try await database.purgeVideoPixels(relativePath: relativePath)
            },
            didDeleteFile: { relativePath in didDelete(relativePath) }
        )
    }

    /// A finished recording: its file under `chunks/`, its video row and one frame whose OCR is `frameStatus`.
    private func addRecording(id: Int64, age: TimeInterval, frameStatus: Int = 2) throws -> URL {
        let path = "chunks/202601/01/\(1_767_225_600_000 + id)"
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: Self.fileSize).write(to: url)
        try setAge(age, of: url)
        try exec("""
            INSERT INTO video(id,height,width,path,fileSize,frameRate,processingState) VALUES (\(id),100,100,'\(path)',\(Self.fileSize),30,0);
            INSERT INTO frame(createdAt,imageFileName,segmentId,videoId,videoFrameIndex,processingStatus) VALUES (\(id),'f',1,\(id),0,\(frameStatus));
            """)
        return url
    }

    private func setAge(_ age: TimeInterval, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func relativePath(_ url: URL) -> String {
        String(url.path.dropFirst(root.path.count + 1))
    }

    private func pendingJournal() throws -> [String] {
        let url = root.appendingPathComponent(StorageCapEnforcer.journalFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([String].self, from: Data(contentsOf: url))
    }

    private func exec(_ sql: String) throws {
        let db = try XCTUnwrap(connection)
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "StorageCapEnforcerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "SQL failed"])
        }
    }

    private func integer(_ sql: String) throws -> Int {
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "StorageCapEnforcerTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return Int(sqlite3_column_int64(statement, 0))
    }
}
