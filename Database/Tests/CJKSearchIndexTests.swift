import XCTest
import Foundation
import AppKit
import CoreText
import SQLCipher
import Shared
import Processing
@testable import Search
@testable import Database

/// Chinese words are found without spaces between them, through the real index
/// (SQLite FTS5 with the stock unicode61 tokenizer and the `cjk` bigram column)
/// and the real query builder, while Latin search keeps its behaviour and ranks.
final class CJKSearchIndexTests: XCTestCase {
    private var databasePath: String!
    private var database: DatabaseManager!
    private var ftsManager: FTSManager!
    private var search: SearchManager!
    private var videoID: Int64 = 0

    override func setUp() async throws {
        databasePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("cjk_search_\(UUID().uuidString).sqlite").path
        try await open()
        videoID = try await database.insertVideoSegment(VideoSegment(
            id: VideoSegmentID(value: 0), startTime: Date(), endTime: Date(), frameCount: 1, fileSizeBytes: 1,
            relativePath: "segments/cjk.mp4", width: 1_400, height: 420, source: .native))
    }

    override func tearDown() async throws {
        try await closeAll()
        if let databasePath {
            for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: databasePath + suffix) }
        }
        databasePath = nil
    }

    private func open() async throws {
        database = DatabaseManager(databasePath: databasePath)
        ftsManager = FTSManager(databasePath: databasePath)
        try await database.initialize()
        try await ftsManager.initialize()
        search = SearchManager(database: database, ftsEngine: ftsManager)
        // Match sets, not bm25 magnitudes, are under test here; ranks are compared directly below.
        try await search.initialize(config: SearchConfig(minimumRelevanceScore: 0))
    }

    /// Unrelated screens, so that a word on one screen is rare, as in a real library.
    private func seedBackground() async throws {
        for (index, text) in ["Calendar invites for the design review", "Weather forecast shows light rain",
                              "Shopping list with apples and coffee", "Release notes mention bug fixes"].enumerated() {
            try await seed(text, window: "Background", at: Double(100 + index))
        }
    }

    private func closeAll() async throws {
        if let ftsManager { try await ftsManager.close() }
        if let database { try await database.close() }
        ftsManager = nil
        database = nil
        search = nil
    }

    @discardableResult
    private func seed(_ text: ExtractedText, bundleID: String = "com.example.app") async throws -> Int64 {
        let segmentID = try await database.insertSegment(bundleID: bundleID, startDate: text.timestamp,
            endDate: text.timestamp.addingTimeInterval(5), windowName: text.metadata.windowName, browserUrl: nil, type: 0)
        let frameID = try await database.insertFrame(FrameReference(
            id: FrameID(value: 0), timestamp: text.timestamp, segmentID: AppSegmentID(value: segmentID),
            videoID: VideoSegmentID(value: videoID), frameIndexInSegment: 0, metadata: text.metadata))
        let docid = try await search.index(text: text, segmentId: segmentID, frameId: frameID)
        XCTAssertGreaterThan(docid, 0)
        return frameID
    }

    @discardableResult
    private func seed(_ text: String, window: String = "Notes", at offset: TimeInterval = 0) async throws -> Int64 {
        try await seed(ExtractedText(frameID: FrameID(value: 0), timestamp: Date().addingTimeInterval(-600 + offset),
                                     regions: [], fullText: text, metadata: FrameMetadata(windowName: window)))
    }

    private func frames(_ query: String) async throws -> Set<Int64> {
        Set(try await search.search(text: query, limit: 50).results.map(\.id.value))
    }

    // MARK: - Tests

    func testChineseReadByVisionIsFoundByWordsWithoutSpaces() async throws {
        let width = 1_400, height = 420, stride = width * 4
        var pixels = Data(count: stride * height)
        let font = NSFont(name: "PingFang SC", size: 34) ?? NSFont.systemFont(ofSize: 34)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for (index, line) in ["打开微信查看新消息", "外接硬盘空间不足", "数据库性能优化方案", "Retrace keeps everything local"].enumerated() {
                context.textPosition = CGPoint(x: 40, y: CGFloat(height - 80 - index * 90))
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: [
                    .font: font, .foregroundColor: NSColor.black])), context)
            }
        }
        // Default languages: Simplified Chinese and English, accurate recognition.
        let regions = try await VisionOCR().recognizeText(imageData: pixels, width: width, height: height,
                                                          bytesPerRow: stride, config: .default)
        try await seedBackground()
        let screen = try await seed(ExtractedText(frameID: FrameID(value: 0), timestamp: Date().addingTimeInterval(-300),
                                                  regions: regions, metadata: FrameMetadata(windowName: "微信")))
        try await seed("Plain English notes about disks and performance tuning")
        let ocrText = regions.map(\.text).joined(separator: " ")

        for query in ["微信", "硬盘", "性能优化", "性能", "优化方案", "微", "retrace", "Retrace local"] {
            let found = try await frames(query)
            XCTAssertEqual(found, [screen], "\(query) in \(ocrText)")
        }
        let reversed = try await frames("优化性能")
        XCTAssertEqual(reversed, [], "Characters must be adjacent and in order")
        let unrelated = try await frames("微博")
        XCTAssertEqual(unrelated, [])
    }

    func testChineseQueriesCombineWithLatinWordsPhrasesAndExclusions() async throws {
        try await seedBackground()
        let script = try await seed("使用Python编写数据同步脚本", at: 1)
        let chat = try await seed("微信 文件传输助手 已发送", at: 2)
        let mixed = try await seed("微信群聊 Retrace demo", at: 3)

        var found = try await frames("python")
        XCTAssertEqual(found, [script], "Latin letters inside a CJK word are searchable")
        found = try await frames("Python编写")
        XCTAssertEqual(found, [script])
        found = try await frames("微信")
        XCTAssertEqual(found, [chat, mixed])
        found = try await frames("微信 demo")
        XCTAssertEqual(found, [mixed])
        found = try await frames("微信 -demo")
        XCTAssertEqual(found, [chat])
        found = try await frames("\"文件传输\"")
        XCTAssertEqual(found, [chat])
        found = try await frames("微信 OR python")
        XCTAssertEqual(found, [script, chat, mixed])
    }

    func testLatinSearchMatchesAndRanksExactlyAsBefore() async throws {
        try await seedBackground()
        let fox = try await seed("The quick brown fox jumps over the lazy dog", at: 1)
        let tests = try await seed("Quick tests run nightly", at: 2)
        let dense = try await seed("retrace retrace retrace keeps screens searchable", at: 3)
        let sparse = try await seed("retrace once among many other unrelated words in this longer sentence", at: 4)

        var found = try await frames("quick")
        XCTAssertEqual(found, [fox, tests])
        found = try await frames("qui")
        XCTAssertEqual(found, [fox, tests], "Prefix matching")
        found = try await frames("\"quick brown\"")
        XCTAssertEqual(found, [fox])
        found = try await frames("\"brown quick\"")
        XCTAssertEqual(found, [])
        found = try await frames("quick -fox")
        XCTAssertEqual(found, [tests])

        // bm25 over the new query shape equals bm25 over the query used before the
        // CJK column existed, document by document.
        let parsed = try QueryParser().parse(rawQuery: "retrace")
        let scoped = SearchManager.buildScopedFTSQuery(for: parsed)
        XCTAssertTrue(scoped.contains("cjk:"), scoped)
        let current = try await ftsManager.search(query: scoped, limit: 10, offset: 0)
        let legacy = try await ftsManager.search(query: "((text:(\"retrace\"*)) OR (otherText:(\"retrace\"*)))", limit: 10, offset: 0)
        XCTAssertEqual(current.map(\.frameID.value), [dense, sparse])
        XCTAssertEqual(current.map(\.frameID.value), legacy.map(\.frameID.value))
        for (new, old) in zip(current, legacy) {
            XCTAssertEqual(new.rank, old.rank, accuracy: 1e-9)
        }
    }

    func testLibraryWrittenBeforeTheCJKColumnIsRebuiltInPlace() async throws {
        let chat = try await seed("打开微信查看新消息", at: 1)
        let budget = try await seed("Quarterly budget review", at: 2)
        try await closeAll()

        // Turn the index back into the three-column table of earlier versions, same rows and rowids.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databasePath, &db), SQLITE_OK)
        let legacySQL = """
            CREATE VIRTUAL TABLE legacy_index USING fts5(text, otherText, title, tokenize = 'unicode61');
            INSERT INTO legacy_index(rowid, text, otherText, title) SELECT rowid, text, otherText, title FROM searchRanking;
            DROP TABLE searchRanking;
            ALTER TABLE legacy_index RENAME TO searchRanking;
            """
        XCTAssertEqual(sqlite3_exec(db, legacySQL, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        XCTAssertEqual(try columns(db), ["text", "otherText", "title"])
        sqlite3_close(db)

        try await open()
        let found = try await frames("微信")
        XCTAssertEqual(found, [chat])
        let latin = try await frames("budget")
        XCTAssertEqual(latin, [budget])

        var reopened: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databasePath, &reopened), SQLITE_OK)
        defer { sqlite3_close(reopened) }
        XCTAssertEqual(try columns(reopened), ["text", "otherText", "title", "cjk"])
    }

    private func columns(_ db: OpaquePointer?) throws -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(searchRanking);", -1, &statement, nil) == SQLITE_OK else {
            throw XCTSkip("PRAGMA table_info failed")
        }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1) { names.append(String(cString: name)) }
        }
        return names
    }
}
