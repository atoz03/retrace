import Foundation
import XCTest
import SQLCipher
import Shared
@testable import Database

/// Memory reclamation gives SQLite page caches back to the allocator without closing connections.
final class SQLiteMemoryReleaseTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("retrace-memory-release-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testReleasingIdleReadConnectionsEmptiesTheirPageCacheAndKeepsThemUsable() async throws {
        let path = root.appendingPathComponent("cache.sqlite").path
        try Self.writeTable(at: path, rows: 4_000)

        let pool = SQLiteReadConnectionPool(label: "memory-release-test", maxConnections: 1) {
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                sqlite3_close_v2(db)
                throw DatabaseConnectionError.connectionOpenFailed(path: path, error: "open failed")
            }
            return SQLiteConnection(db: db)
        }

        let warmed = try await pool.withConnection(operation: "warm") { connection -> Int32 in
            let db = try XCTUnwrap(connection.getConnection())
            XCTAssertEqual(sqlite3_exec(db, "SELECT sum(length(body)) FROM t;", nil, nil, nil), SQLITE_OK)
            return Self.pageCacheBytes(db)
        }
        XCTAssertGreaterThan(warmed, 500_000, "Scanning about 1.6 MB of rows fills the page cache")

        let released = await pool.releaseIdleConnectionMemory()
        XCTAssertEqual(released, 1)

        let afterRelease = try await pool.withConnection(operation: "measure") { connection -> Int32 in
            Self.pageCacheBytes(try XCTUnwrap(connection.getConnection()))
        }
        XCTAssertLessThan(afterRelease, warmed / 4)

        let rowCount = try await pool.withConnection(operation: "count") { connection -> Int64 in
            let db = try XCTUnwrap(connection.getConnection())
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM t;", -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return sqlite3_column_int64(statement, 0)
        }
        XCTAssertEqual(rowCount, 4_000, "Released connections keep working")

        await pool.close()
        let releasedAfterClose = await pool.releaseIdleConnectionMemory()
        XCTAssertEqual(releasedAfterClose, 0)
    }

    func testDatabaseManagerReleasesItsConnections() async throws {
        let database = DatabaseManager(
            databasePath: root.appendingPathComponent("retrace.sqlite").path,
            storageRootPath: root.path
        )
        try await database.initialize()
        let released = await database.releaseMemory()
        XCTAssertGreaterThanOrEqual(released, 1, "At least the main connection")
        try await database.close()
        let releasedAfterClose = await database.releaseMemory()
        XCTAssertEqual(releasedAfterClose, 0)
    }

    private static func writeTable(at path: String, rows: Int) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            sqlite3_close_v2(db)
            throw DatabaseConnectionError.connectionOpenFailed(path: path, error: "open failed")
        }
        defer { sqlite3_close_v2(db) }
        let sql = """
            CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT NOT NULL);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
            INSERT INTO t(body) SELECT printf('%0400d', i) FROM n;
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    /// Bytes held by the connection's page cache (`SQLITE_DBSTATUS_CACHE_USED`).
    private static func pageCacheBytes(_ db: OpaquePointer) -> Int32 {
        var current: Int32 = 0
        var highwater: Int32 = 0
        sqlite3_db_status(db, SQLITE_DBSTATUS_CACHE_USED, &current, &highwater, 0)
        return current
    }
}
