import Database
import Foundation
import SQLCipher
import Shared
import XCTest
@testable import App

/// `retrace sql` and the MCP `sql` tool: a read-only connection to a real Retrace database (created by
/// `DatabaseManager`, kept open in WAL mode as the running app keeps it), three curated views, and an authorizer,
/// timeout and result caps that hold whatever SQL an agent sends.
final class CLISQLTests: XCTestCase {
    private static let base = Date(timeIntervalSince1970: 1_780_000_000)

    private var root: URL!
    private var database: DatabaseManager!
    private var connection: OpaquePointer?
    private var seeded: Seeded!

    private var databasePath: String { root.appendingPathComponent("retrace.db").path }

    private struct Seeded {
        let visible: Int64
        let pending: Int64
        let redacting: Int64
        let hidden: Int64
        let deleted: Int64
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CLISQLTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: databasePath, storageRootPath: root.path)
        try await database.initialize()
        connection = await database.getConnection()
        seeded = try await seed()
    }

    override func tearDown() async throws {
        try? await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Views

    func testAgentFramesListsVisibleFramesWithTextSourceAndStatus() throws {
        let engine = try makeEngine()
        let result = try engine.execute("""
            SELECT frameId, appBundleID, appName, windowTitle, url, textSource, textStatus, mediaKind, createdAt
            FROM agent_frames ORDER BY frameId
            """)
        XCTAssertEqual(result.columns, ["frameId", "appBundleID", "appName", "windowTitle", "url", "textSource", "textStatus", "mediaKind", "createdAt"])
        let ids = result.rows.compactMap { row -> Int64? in if case .integer(let id) = row[0] { return id }; return nil }
        XCTAssertEqual(ids, [seeded.visible, seeded.pending, seeded.redacting], "hidden segments and frames being deleted are left out")

        let visible = try XCTUnwrap(result.rows.first)
        XCTAssertEqual(visible[1], .text("com.apple.Safari"))
        XCTAssertEqual(visible[2], .text("Safari"), "app names come from the resolver")
        XCTAssertEqual(visible[3], .text("Agent Docs"))
        XCTAssertEqual(visible[4], .text("https://example.com/agent"))
        XCTAssertEqual(visible[5], .text("accessibility"))
        XCTAssertEqual(visible[6], .text("final"))
        XCTAssertEqual(visible[7], .text("video"))
        XCTAssertEqual(visible[8], .text("2026-05-28T20:26:40.000Z"))
        XCTAssertEqual(result.rows[1][6], .text("pending"))
        XCTAssertEqual(result.rows[2][6], .text("redacting"), "a completed frame with a queued redaction is not final")
    }

    func testAgentTextReturnsIndexedTextOfVisibleFramesOnly() throws {
        let engine = try makeEngine()
        let result = try engine.execute("SELECT frameId, text, textSource FROM agent_text WHERE text LIKE '%needle%' ORDER BY frameId")
        XCTAssertEqual(result.rows.count, 1)
        XCTAssertEqual(result.rows.first?[0], .integer(seeded.visible))
        XCTAssertEqual(result.rows.first?[1], .text("alpha needle visible"))

        // The search index holds redacted text as blanks: agents get what search has, never the protected text.
        let redacted = try engine.execute("SELECT text FROM agent_text WHERE frameId = \(seeded.redacting)")
        XCTAssertEqual(redacted.rows.first?[0], .text("salary          "))
        let hidden = try engine.execute("SELECT count(*) FROM agent_text WHERE text LIKE '%secret%'")
        XCTAssertEqual(hidden.rows.first?[0], .integer(0))
    }

    func testAgentAppsAggregatesVisibleSegments() throws {
        let engine = try makeEngine()
        let result = try engine.execute("SELECT appBundleID, segmentCount, frameCount, activeSeconds FROM agent_apps ORDER BY appBundleID")
        XCTAssertEqual(result.rows.map { $0[0] }, [.text("com.apple.Safari"), .text("com.example.notes")])
        XCTAssertEqual(result.rows.first?[1], .integer(1))
        XCTAssertEqual(result.rows.first?[3], .real(60))
    }

    // MARK: - Authorizer

    func testWritesSchemaAccessAndBaseTablesAreDenied() async throws {
        let engine = try makeEngine()
        let denied = [
            "DELETE FROM frame",
            "UPDATE frame SET isStarred = 1",
            "INSERT INTO tag(name) VALUES ('agent')",
            "DROP VIEW agent_frames",
            "DROP TABLE frame",
            "CREATE TABLE notes(x)",
            "CREATE TEMP TABLE notes(x)",
            "ATTACH DATABASE '\(root.appendingPathComponent("other.db").path)' AS other",
            "PRAGMA table_info(frame)",
            "PRAGMA query_only = OFF",
            "BEGIN",
            "VACUUM",
            "SELECT * FROM frame",
            "SELECT stillPath FROM frame",
            "SELECT * FROM video",
            "SELECT * FROM node",
            "SELECT * FROM segment",
            "SELECT * FROM searchRanking_content",
            "SELECT sql FROM sqlite_master",
            "SELECT sql FROM sqlite_temp_master",
            "SELECT * FROM pragma_table_info('frame')",
            "WITH x AS (SELECT * FROM frame) SELECT * FROM x",
            "WITH agent_frames AS (SELECT stillPath AS frameId FROM main.frame) SELECT * FROM agent_frames",
            "WITH \"_agent_frames_0123\" AS (SELECT stillPath FROM frame) SELECT * FROM \"_agent_frames_0123\"",
            "SELECT * FROM agent_frames WHERE frameId IN (SELECT id FROM frame)",
            // Column-less reads still name the table: no row counts or existence checks on the library.
            "SELECT count(*) FROM frame",
            "SELECT count(*) FROM main.frame",
            "SELECT count(*) FROM FRAME",
            "SELECT 1 FROM node LIMIT 1",
            "SELECT EXISTS (SELECT 1 FROM video)",
            "SELECT count(*) FROM agent_frames, main.segment",
            "SELECT count(*) FROM agent_frames AS a, segment AS s2 WHERE a.appBundleID IS NOT NULL",
            "WITH agent_frames AS (SELECT 1 FROM main.frame) SELECT count(*) FROM agent_frames",
            "WITH x AS (SELECT 1 FROM frame) SELECT count(*) FROM x",
            "SELECT count(*) FROM sqlite_master",
            "SELECT count(*) FROM pragma_table_info('frame')",
            "SELECT count(*) FROM temp.sqlite_temp_master",
            // A CTE named like a library table reads the same as that table when counted, so it is refused too.
            "WITH frame AS (SELECT 1 AS x) SELECT count(*) FROM frame",
            "SELECT load_extension('/tmp/x')",
            "SELECT readfile('/etc/hosts')",
            "SELECT * FROM agent_frames; DELETE FROM frame",
            "SELECT 1; SELECT 2",
            "EXPLAIN SELECT * FROM agent_frames",
            "EXPLAIN QUERY PLAN SELECT * FROM agent_frames",
            "",
        ]
        for sql in denied {
            XCTAssertThrowsError(try engine.execute(sql), sql) { error in
                guard let error = error as? AgentSQLError else { return XCTFail("\(sql): \(error)") }
                XCTAssertNotEqual(error.code, "sql_timeout", sql)
                XCTAssertFalse(error.localizedDescription.contains("_agent_"), "the inner view names never leak: \(sql)")
            }
        }

        // Nothing changed, and the connection still answers.
        XCTAssertEqual(try integer("SELECT count(*) FROM frame"), 5)
        XCTAssertEqual(try integer("SELECT count(*) FROM tag WHERE name = 'agent'"), 0)
        XCTAssertEqual(try engine.execute("SELECT count(*) FROM agent_frames").rows.first?[0], .integer(3))
        // Counting views, CTEs and subqueries is fine, whichever view columns are (not) used.
        for (sql, expected) in [
            ("SELECT count(*) FROM AGENT_FRAMES", 3),
            ("SELECT count(*) FROM temp.agent_frames", 3),
            ("SELECT count(frameId) FROM agent_frames WHERE frameId > 0", 3),
            ("SELECT count(*) FROM agent_text", 2),
            ("SELECT count(*) FROM agent_apps", 2),
            ("SELECT EXISTS (SELECT 1 FROM agent_frames)", 1),
            ("WITH recent AS (SELECT * FROM agent_frames) SELECT count(*) FROM recent", 3),
            ("SELECT count(*) FROM (SELECT frameId FROM agent_text)", 2),
            ("SELECT count(*) FROM json_each('[1,2]')", 2)
        ] as [(String, Int64)] {
            XCTAssertEqual(try engine.execute(sql).rows.first?[0], .integer(expected), sql)
        }
        XCTAssertEqual(try engine.execute("SELECT 1 -- trailing comment\n;").rows.first?[0], .integer(1))
    }

    func testRecursiveQueryIsStoppedAtTheTimeout() throws {
        let engine = try makeEngine()
        let start = Date()
        XCTAssertThrowsError(try engine.execute(
            "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT count(*) FROM n"
        )) { error in
            XCTAssertEqual((error as? AgentSQLError)?.code, "sql_timeout")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 1.9)
        XCTAssertLessThan(elapsed, 3.5, "stopped by the 2 s progress deadline")
        // The connection is usable afterwards.
        XCTAssertEqual(try engine.execute("SELECT count(*) FROM agent_apps").rows.first?[0], .integer(2))
    }

    func testResultsStopAtTheRowAndByteCaps() throws {
        let engine = try makeEngine()
        let rows = try engine.execute("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n LIMIT 5000) SELECT x FROM n")
        XCTAssertEqual(rows.rows.count, 1_000)
        XCTAssertEqual(rows.truncation, .rowLimit)

        // About 8 KB a row, 900 rows: past the 4 MiB cap.
        let bytes = try engine.execute("""
            WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n LIMIT 900)
            SELECT x, replace(hex(zeroblob(4000)), '0', 'a') AS filler FROM n
            """)
        XCTAssertEqual(bytes.truncation, .byteLimit)
        XCTAssertLessThanOrEqual(bytes.byteCount, 4 * 1024 * 1024)
        XCTAssertGreaterThan(bytes.rows.count, 400)
        XCTAssertLessThan(bytes.rows.count, 900)
    }

    func testCSVQuotesFieldsAndLeavesNullEmpty() throws {
        let engine = try makeEngine()
        let result = try engine.execute("SELECT 'a,b' AS x, 'say \"hi\"' AS y, NULL AS z, 3 AS n")
        XCTAssertEqual(result.csv(), "x,y,z,n\n\"a,b\",\"say \"\"hi\"\"\",,3\n")

        let output = CLISQLOutput(result: result, limits: engine.limits)
        XCTAssertEqual(RetraceCLI.csv(output), result.csv())
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(output), encoding: .utf8))
        XCTAssertTrue(json.contains("\"rows\":[[\"a,b\",\"say \\\"hi\\\"\",null,3]]"), json)
    }

    // MARK: - SQLCipher

    func testEncryptedLibraryOpensOnlyWithItsKey() throws {
        let key = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })
        let encryptedPath = root.appendingPathComponent("encrypted.db").path
        let hex = key.map { String(format: "%02hhx", $0) }.joined()
        try exec("ATTACH DATABASE '\(encryptedPath)' AS encrypted KEY \"x'\(hex)'\"")
        try exec("SELECT sqlcipher_export('encrypted')")
        try exec("DETACH DATABASE encrypted")

        let engine = try AgentSQLEngine(databasePath: encryptedPath, keySource: .explicit(key))
        XCTAssertEqual(try engine.execute("SELECT count(*) FROM agent_frames").rows.first?[0], .integer(3))
        XCTAssertEqual(try engine.execute("SELECT text FROM agent_text WHERE frameId = \(seeded.visible)").rows.first?[0],
                       .text("alpha needle visible"))
        XCTAssertThrowsError(try engine.execute("SELECT * FROM frame"))
        engine.close()

        for wrongKey: Data? in [nil, Data(repeating: 1, count: 32)] {
            XCTAssertThrowsError(try AgentSQLEngine(databasePath: encryptedPath, keySource: .explicit(wrongKey))) { error in
                XCTAssertEqual((error as? AgentSQLError)?.code, "database_unavailable")
            }
        }
    }

    // MARK: - Command gate and parsing

    func testSQLCommandRefusesWithoutAgentAccessAndOpensNothing() throws {
        let suite = "CLISQLTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        for (cli, agents) in [(false, false), (true, false), (false, true)] {
            defaults.set(cli, forKey: AgentAccess.cliEnabledKey)
            defaults.set(agents, forKey: AgentAccess.agentAccessKey)
            XCTAssertThrowsError(try RetraceAgentSQL.runCommand(CLISQLRequest(query: "SELECT 1"), defaults: defaults)) { error in
                guard case CLIError.agentAccessDisabled = error else { return XCTFail("\(error)") }
                XCTAssertEqual((error as? CLIError)?.exitCode, 77)
            }
        }
        XCTAssertNil(defaults.object(forKey: AgentMetrics.pendingKey), "a refused command records nothing")
        XCTAssertFalse(AgentAccess.isAllowed(defaults: defaults))
        defaults.set(true, forKey: AgentAccess.cliEnabledKey)
        XCTAssertTrue(AgentAccess.isAllowed(defaults: defaults))
    }

    func testParserJoinsTheQueryAndReadsTheFormat() throws {
        let parser = CLIArgumentParser()
        XCTAssertEqual(
            try parser.parse(arguments: ["sql", "SELECT", "*", "FROM", "agent_frames", "--csv"]),
            .sql(CLISQLRequest(query: "SELECT * FROM agent_frames", format: .csv))
        )
        XCTAssertEqual(
            try parser.parse(arguments: ["sql", "-- newest first\nSELECT frameId FROM agent_frames"]),
            .sql(CLISQLRequest(query: "-- newest first\nSELECT frameId FROM agent_frames", format: .json))
        )
        XCTAssertEqual(try parser.parse(arguments: ["mcp"]), .mcp)
        XCTAssertThrowsError(try parser.parse(arguments: ["sql"]))
        XCTAssertThrowsError(try parser.parse(arguments: ["sql", "--limit", "SELECT 1"]))
        XCTAssertThrowsError(try parser.parse(arguments: ["mcp", "--port", "80"]))
    }

    func testMCPSetupCommandQuotesTheExecutablePath() {
        XCTAssertEqual(
            AgentAccess.mcpSetupCommand(executablePath: "/Applications/Retrace Dev.app/Contents/MacOS/RetraceCLI", serverName: "retrace-dev"),
            "claude mcp add retrace-dev -- '/Applications/Retrace Dev.app/Contents/MacOS/RetraceCLI' mcp"
        )
        XCTAssertEqual(
            AgentAccess.mcpSetupCommand(executablePath: "/Applications/Retrace.app/Contents/MacOS/RetraceCLI"),
            "claude mcp add retrace -- /Applications/Retrace.app/Contents/MacOS/RetraceCLI mcp"
        )
    }

    // MARK: - Helpers

    private func makeEngine(limits: AgentSQLLimits = .standard) throws -> AgentSQLEngine {
        try AgentSQLEngine(
            databasePath: databasePath,
            keySource: .explicit(nil),
            limits: limits,
            appNameResolver: { bundleID in bundleID == "com.apple.Safari" ? "Safari" : AgentSQLEngine.defaultAppName(for: bundleID) }
        )
    }

    /// Five frames: visible and final (AX text), pending, final with a queued redaction (blanked text), in a hidden
    /// segment, and being deleted.
    private func seed() async throws -> Seeded {
        let safari = try await insertSegment(bundleID: "com.apple.Safari", window: "Agent Docs", url: "https://example.com/agent", offset: 0)
        let visible = try await insertFrame(segmentID: safari, offset: 0)
        _ = try await database.indexFrameText(mainText: "alpha needle visible", chromeText: "toolbar", windowTitle: "Agent Docs", segmentId: safari, frameId: visible)
        try await database.updateFrameProcessingStatus(frameID: visible, status: 2)
        try await database.setFrameTextSource(frameID: visible, textSource: "accessibility")

        let notes = try await insertSegment(bundleID: "com.example.notes", window: "Notes", url: nil, offset: 120)
        let pending = try await insertFrame(segmentID: notes, offset: 120)
        try await database.updateFrameProcessingStatus(frameID: pending, status: 0)
        let redacting = try await insertFrame(segmentID: notes, offset: 125)
        _ = try await database.indexFrameText(mainText: "salary          ", chromeText: nil, windowTitle: "Notes", segmentId: notes, frameId: redacting)
        try await database.updateFrameProcessingStatus(frameID: redacting, status: 2)
        try exec("UPDATE frame SET rewritePurpose = 'redaction' WHERE id = \(redacting)")

        let hiddenSegment = try await insertSegment(bundleID: "com.example.private", window: "Private", url: nil, offset: 300)
        let hidden = try await insertFrame(segmentID: hiddenSegment, offset: 300)
        _ = try await database.indexFrameText(mainText: "hidden secret needle", chromeText: nil, windowTitle: "Private", segmentId: hiddenSegment, frameId: hidden)
        try await database.updateFrameProcessingStatus(frameID: hidden, status: 2)
        let existing = try await database.getTag(name: Tag.hiddenTagName)
        let hiddenTag: Tag
        if let existing {
            hiddenTag = existing
        } else {
            hiddenTag = try await database.createTag(name: Tag.hiddenTagName)
        }
        try await database.addTagToSegment(segmentId: SegmentID(value: hiddenSegment), tagId: hiddenTag.id)

        let deleted = try await insertFrame(segmentID: safari, offset: 30)
        _ = try await database.indexFrameText(mainText: "deleted needle", chromeText: nil, windowTitle: "Agent Docs", segmentId: safari, frameId: deleted)
        try exec("UPDATE frame SET processingStatus = 5, rewritePurpose = 'deletion' WHERE id = \(deleted)")

        return Seeded(visible: visible, pending: pending, redacting: redacting, hidden: hidden, deleted: deleted)
    }

    private func insertSegment(bundleID: String, window: String, url: String?, offset: TimeInterval) async throws -> Int64 {
        try await database.insertSegment(
            bundleID: bundleID,
            startDate: Self.base.addingTimeInterval(offset),
            endDate: Self.base.addingTimeInterval(offset + 60),
            windowName: window,
            browserUrl: url,
            type: 0
        )
    }

    private func insertFrame(segmentID: Int64, offset: TimeInterval) async throws -> Int64 {
        let timestamp = Self.base.addingTimeInterval(offset)
        let videoID = try await database.insertVideoSegment(VideoSegment(
            id: VideoSegmentID(value: 0),
            startTime: timestamp,
            endTime: timestamp.addingTimeInterval(60),
            frameCount: 1,
            fileSizeBytes: 1,
            relativePath: "\(UUID().uuidString).mp4",
            width: 1440,
            height: 900,
            source: .native
        ))
        return try await database.insertFrame(FrameReference(
            id: FrameID(value: 0),
            timestamp: timestamp,
            segmentID: AppSegmentID(value: segmentID),
            videoID: VideoSegmentID(value: videoID),
            frameIndexInSegment: 0,
            metadata: FrameMetadata(appBundleID: "seeded", appName: "seeded"),
            source: .native
        ))
    }

    private func exec(_ sql: String) throws {
        let db = try XCTUnwrap(connection)
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "CLISQLTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "SQL failed"])
        }
    }

    private func integer(_ sql: String) throws -> Int64 {
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "CLISQLTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return sqlite3_column_int64(statement, 0)
    }
}
