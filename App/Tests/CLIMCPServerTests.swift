import CoreGraphics
import Database
import Foundation
import ImageIO
import SQLCipher
import Shared
import Storage
import UniformTypeIdentifiers
import XCTest
@testable import App

/// `retrace mcp` end to end through its JSON-RPC handler, against a real library: a SQLite file, HEIC stills
/// written by the capture pipeline, the CLI service, the read-only agent SQL engine, and the app's own image
/// export run in process where the CLI would ask the running app over IPC. Agents get an image only once a
/// frame's OCR and redaction are final, and never see hidden frames.
final class CLIMCPServerTests: XCTestCase {
    private static let base = Date(timeIntervalSince1970: 1_780_000_000)

    private var root: URL!
    private var services: ServiceContainer!
    private var database: DatabaseManager!
    private var connection: OpaquePointer?
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var exportHost: InProcessImageExportHost!
    private var service: RetraceCLIService!
    private var server: RetraceMCPServer!
    private var nextRequestID = 0

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CLIMCPServerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databasePath = root.appendingPathComponent("retrace.db").path
        services = ServiceContainer(
            databasePath: databasePath,
            storageConfig: StorageConfig(storageRootPath: root.path, retentionDays: nil, maxStorageGB: nil),
            storageCrashReportDirectory: root.appendingPathComponent("crash").path
        )
        defaultsSuite = "example.retrace.mcp.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defaults.set(true, forKey: AgentAccess.cliEnabledKey)
        defaults.set(true, forKey: AgentAccess.agentAccessKey)

        let coordinator = AppCoordinator(services: services, recordingDefaults: defaults,
                                         timelineStillDirectory: root.appendingPathComponent("timeline-stills"))
        try await coordinator.initializeForCLI(includeRewind: false)
        await services.prepareProcessingQueueForTesting()
        database = await services.database
        connection = await database.getConnection()

        exportHost = InProcessImageExportHost(coordinator: coordinator)
        service = RetraceCLIService(
            coordinator: coordinator,
            resultStore: CLIResultStore(fileURL: root.appendingPathComponent("results.json")),
            defaults: defaults,
            imageExportHost: exportHost
        )
        server = RetraceMCPServer(
            service: service,
            defaults: defaults,
            sqlEngineFactory: { try AgentSQLEngine(databasePath: databasePath, keySource: .explicit(nil)) }
        )
        await service.enterAgentSessionMode()
    }

    override func tearDown() async throws {
        await server?.finish()
        // Capture hands frames to OCR through the shared in-memory cache; drop what these tests left there.
        for frameID in Int64(1)...16 { _ = RecentCapturedFrameCache.shared.take(frameID: frameID) }
        await service?.shutdown()
        try? await database?.close()
        defaults?.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Protocol

    func testLifecycleToolListAndJSONRPCErrors() async throws {
        let initialize = try await request("initialize", [
            "protocolVersion": "2025-06-18",
            "capabilities": [:],
            "clientInfo": ["name": "tests", "version": "1"]
        ])
        let info = try XCTUnwrap(initialize["result"] as? [String: Any])
        XCTAssertEqual(info["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((info["serverInfo"] as? [String: Any])?["name"] as? String, "retrace")
        XCTAssertNotNil((info["capabilities"] as? [String: Any])?["tools"])
        XCTAssertFalse((info["instructions"] as? String ?? "").isEmpty)

        let unknownVersion = try await request("initialize", ["protocolVersion": "1999-01-01"])
        XCTAssertEqual((unknownVersion["result"] as? [String: Any])?["protocolVersion"] as? String,
                       RetraceMCPServer.supportedProtocolVersions[0], "the newest version the server speaks")

        let notification = await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(notification, "notifications get no response")

        let ping = try await request("ping", nil)
        XCTAssertNotNil(ping["result"] as? [String: Any])

        let list = try await request("tools/list", nil)
        let tools = try XCTUnwrap((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }),
                       ["search", "frames_around", "frame_text", "frame_image", "usage", "sql"])
        for tool in tools {
            XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true, "\(tool["name"] ?? "")")
            XCTAssertEqual((tool["inputSchema"] as? [String: Any])?["type"] as? String, "object")
        }
        let sqlTool = try XCTUnwrap(tools.first { $0["name"] as? String == "sql" })
        let sqlDescription = try XCTUnwrap(sqlTool["description"] as? String)
        for view in AgentSQLEngine.viewNames {
            XCTAssertTrue(sqlDescription.contains(view), view)
        }
        XCTAssertFalse(sqlDescription.contains("stillPath"))

        let unknownMethod = try await request("resources/list", nil)
        XCTAssertEqual(errorCode(unknownMethod), -32601)
        let parseError = try decode(await server.handle(line: "{not json"))
        XCTAssertEqual(errorCode(parseError), -32700)
        let notJSONRPC = try decode(await server.handle(line: #"{"id":1,"method":"ping"}"#))
        XCTAssertEqual(errorCode(notJSONRPC), -32600)
        for params in [
            ["arguments": [:]],
            ["name": "delete_everything"],
            ["name": "search", "arguments": ["query": 42]],
            ["name": "frame_text", "arguments": [:]],
            ["name": "frame_image", "arguments": ["frame_id": 1, "max_px": 8]]
        ] as [[String: Any]] {
            let response = try await request("tools/call", params)
            XCTAssertEqual(errorCode(response), -32602, "\(params)")
        }

        let batchLine = await server.handle(line: """
            [{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/cancelled"},\
            {"jsonrpc":"2.0","id":"b","method":"ping"}]
            """)
        let batch = try XCTUnwrap(batchLine)
        let responses = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(batch.utf8)) as? [[String: Any]])
        XCTAssertEqual(responses.map { "\($0["id"] ?? "")" }, ["1", "b"], "two requests answered, the notification not")
    }

    // MARK: - Tools

    func testSearchContextTextUsageAndSQLRoundTripsSkipHiddenFrames() async throws {
        let ids = try await record([
            try screenshot(0),
            try screenshot(1),
            try screenshot(2, bundleID: "com.example.private")
        ])
        XCTAssertEqual(ids.count, 3)
        try await finishOCR(ids[0], text: "standup agenda", regions: [("standup", CGRect(x: 10, y: 10, width: 80, height: 16))])
        try await finishOCR(ids[1], text: "quarterly budget with zebra notes", regions: [
            ("quarterly", CGRect(x: 10, y: 20, width: 100, height: 16)),
            ("zebra", CGRect(x: 10, y: 60, width: 60, height: 16))
        ])
        try await finishOCR(ids[2], text: "private zebra diary", regions: [("diary", CGRect(x: 10, y: 20, width: 60, height: 16))])
        try await hideSegment(ofFrame: ids[2])
        _ = try await request("initialize", ["protocolVersion": "2025-06-18"])

        let search = try await toolJSON("search", ["query": "zebra", "retrieval": "fts", "limit": 5])
        let results = try XCTUnwrap(search["results"] as? [[String: Any]])
        XCTAssertEqual(results.compactMap { int64($0["frameID"]) }, [ids[1]], "the hidden frame's zebra is not returned")
        XCTAssertEqual(results.first?["appBundleID"] as? String, "com.example.editor")
        XCTAssertEqual(search["storedResultsAvailable"] as? Bool, false)

        let around = try await toolJSON("frames_around", ["frame_id": ids[1], "before": 5, "after": 5])
        let aroundFrames = try XCTUnwrap(around["frames"] as? [[String: Any]])
        let aroundIDs = aroundFrames.compactMap { int64(($0["frame"] as? [String: Any])?["frameID"]) }
        XCTAssertTrue(aroundIDs.contains(ids[0]))
        XCTAssertTrue(aroundIDs.contains(ids[1]))
        XCTAssertFalse(aroundIDs.contains(ids[2]), "hidden frames are left out of the context")
        let hiddenAnchor = try await toolResult("frames_around", ["frame_id": ids[2]])
        XCTAssertEqual(try errorPayloadCode(hiddenAnchor), "frame_not_available")
        XCTAssertFalse(try contentText(hiddenAnchor).contains("com.example.private"))

        let text = try await toolJSON("frame_text", ["frame_id": ids[1]])
        XCTAssertEqual(text["text"] as? String, "quarterly zebra")
        XCTAssertEqual(text["textSource"] as? String, "ocr")
        XCTAssertEqual(text["textStatus"] as? String, "final")
        XCTAssertEqual(text["regionCount"] as? Int, 2)
        let regions = try XCTUnwrap(text["regions"] as? [[String: Any]])
        XCTAssertEqual(regions.first?["text"] as? String, "quarterly")
        XCTAssertEqual(try XCTUnwrap(regions.first?["x"] as? Double), 10.0 / 320.0, accuracy: 0.001)
        let withoutRegions = try await toolJSON("frame_text", ["frame_id": ids[1], "include_regions": false])
        XCTAssertNil(withoutRegions["regions"])

        let hiddenText = try await toolResult("frame_text", ["frame_id": ids[2]])
        XCTAssertEqual(try errorPayloadCode(hiddenText), "frame_not_available")
        XCTAssertFalse(try contentText(hiddenText).contains("diary"))
        let missingText = try await toolResult("frame_text", ["frame_id": 9_999])
        XCTAssertEqual(missingText["isError"] as? Bool, true)

        let usage = try await toolJSON("usage", ["from": "2026-05-28T20:00:00Z", "to": "2026-05-28T21:00:00Z"])
        XCTAssertNotNil(usage["results"] as? [[String: Any]])

        let sql = try await toolJSON("sql", ["query": "SELECT frameId, appBundleID, textStatus FROM agent_frames ORDER BY frameId"])
        let rows = try XCTUnwrap(sql["rows"] as? [[Any]])
        XCTAssertEqual(rows.compactMap { int64($0.first) }, [ids[0], ids[1]], "agent_frames leaves the hidden frame out")
        let denied = try await toolResult("sql", ["query": "DELETE FROM frame"])
        XCTAssertEqual(try errorPayloadCode(denied), "sql_not_select")
        let stillPath = try await toolResult("sql", ["query": "SELECT stillPath FROM frame"])
        XCTAssertEqual(stillPath["isError"] as? Bool, true)
        XCTAssertEqual(try integer("SELECT count(*) FROM frame;"), 3, "nothing was deleted")

        try exec("UPDATE frame SET processingStatus = 5, rewritePurpose = 'deletion' WHERE id = \(ids[0]);")
        let deleting = try await toolJSON("search", ["query": "standup", "retrieval": "fts"])
        XCTAssertEqual((deleting["results"] as? [[String: Any]])?.count, 0, "frames being deleted are not served")
        XCTAssertEqual(deleting["resultCount"] as? Int, 0)

        XCTAssertEqual(try integer("SELECT count(*) FROM daily_metrics WHERE metricType IN ('searches', 'filtered_search_query', 'cli_command_invoked');"), 0,
                       "agent requests write no per-request metric rows")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("results.json").path),
                       "agent searches leave the terminal's latest results alone")
    }

    func testFrameImageComesOnlyFromTheAppExportOnceOCRAndRedactionAreFinal() async throws {
        let ids = try await record([try screenshot(0), try screenshot(1, bundleID: "com.example.private")])
        let frameID = ids[0]
        _ = try await request("initialize", ["protocolVersion": "2025-06-18"])

        // OCR has not run: the capture is not yet redacted, so the agent is refused before the app is asked.
        let pending = try await toolResult("frame_image", ["frame_id": frameID])
        XCTAssertEqual(try errorPayloadCode(pending), "frame_not_final")
        XCTAssertNil(imageContent(pending))
        var exportCalls = await exportHost.calls
        XCTAssertEqual(exportCalls, 0)

        // The app's export refuses the same still on its own (its error 425), whoever asks.
        let direct = root.appendingPathComponent("direct.jpg")
        do {
            _ = try await service.extractImage(CLIExtractImageRequest(selector: .frameID(frameID), outputPath: direct.path, overwrite: false))
            XCTFail("an unredacted still must not be exported")
        } catch CLIError.imageExportFailed(let message) {
            XCTAssertTrue(message.contains("still being processed"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: direct.path))
        exportCalls = await exportHost.calls
        XCTAssertEqual(exportCalls, 1)

        // OCR finished but a redaction is still to be burned into the pixels: refused.
        try exec("UPDATE frame SET processingStatus = 2, rewritePurpose = 'redaction', textSource = 'ocr' WHERE id = \(frameID);")
        let redacting = try await toolResult("frame_image", ["frame_id": frameID])
        XCTAssertEqual(try errorPayloadCode(redacting), "frame_not_final")
        exportCalls = await exportHost.calls
        XCTAssertEqual(exportCalls, 1)

        // OCR failed: the app could export it, but agents only get frames whose text is final.
        try exec("UPDATE frame SET processingStatus = 3, rewritePurpose = NULL WHERE id = \(frameID);")
        let failed = try await toolResult("frame_image", ["frame_id": frameID])
        XCTAssertEqual(try errorPayloadCode(failed), "frame_not_final")

        // Final: exported by the app, re-encoded as a JPEG no larger than max_px.
        try exec("UPDATE frame SET processingStatus = 2 WHERE id = \(frameID);")
        let final = try await toolResult("frame_image", ["frame_id": frameID, "max_px": 160])
        let finalText = try contentText(final)
        XCTAssertEqual(final["isError"] as? Bool, false, finalText)
        let image = try XCTUnwrap(imageContent(final))
        XCTAssertEqual(image["mimeType"] as? String, "image/jpeg")
        let data = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(image["data"] as? String)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 160)
        XCTAssertEqual(decoded.height, 120)
        let summary = try jsonObject(finalText)
        XCTAssertEqual(summary["width"] as? Int, 160)
        XCTAssertEqual(summary["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(int64((summary["frame"] as? [String: Any])?["frameID"]), frameID)
        exportCalls = await exportHost.calls
        XCTAssertEqual(exportCalls, 2)

        // Full size when max_px allows it: still a JPEG, still the 320x240 capture.
        let full = try await toolResult("frame_image", ["frame_id": frameID, "max_px": 4_096])
        let fullData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(imageContent(full)?["data"] as? String)))
        let fullSource = try XCTUnwrap(CGImageSourceCreateWithData(fullData as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(fullSource) as String?, UTType.jpeg.identifier)
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(fullSource, 0, nil)?.width, 320)

        // Hidden: refused even when final, and the app is not asked.
        try exec("UPDATE frame SET processingStatus = 2, textSource = 'ocr' WHERE id = \(ids[1]);")
        try await hideSegment(ofFrame: ids[1])
        exportCalls = await exportHost.calls
        let hidden = try await toolResult("frame_image", ["frame_id": ids[1]])
        XCTAssertEqual(try errorPayloadCode(hidden), "frame_not_available")
        let callsAfterHidden = await exportHost.calls
        XCTAssertEqual(callsAfterHidden, exportCalls)
    }

    // MARK: - Gate and metrics

    func testToolsAreRefusedWhileAgentAccessIsOff() async throws {
        let ids = try await record([try screenshot(0)])
        try await finishOCR(ids[0], text: "gate check", regions: [("gate", CGRect(x: 10, y: 10, width: 40, height: 16))])
        defaults.set(false, forKey: AgentAccess.agentAccessKey)

        let initialize = try await request("initialize", ["protocolVersion": "2025-06-18"])
        XCTAssertNotNil(initialize["result"], "a client may connect and list tools")
        for (tool, arguments) in [
            ("search", ["query": "gate"]),
            ("frame_text", ["frame_id": ids[0]]),
            ("frame_image", ["frame_id": ids[0]]),
            ("sql", ["query": "SELECT count(*) FROM agent_frames"])
        ] as [(String, [String: Any])] {
            let result = try await toolResult(tool, arguments)
            XCTAssertEqual(try errorPayloadCode(result), "agent_access_disabled", tool)
            XCTAssertFalse(try contentText(result).contains("gate check"), tool)
        }
        let exportCalls = await exportHost.calls
        XCTAssertEqual(exportCalls, 0)

        defaults.set(true, forKey: AgentAccess.agentAccessKey)
        defaults.set(false, forKey: AgentAccess.cliEnabledKey)
        let cliOff = try await toolResult("search", ["query": "gate"])
        XCTAssertEqual(try errorPayloadCode(cliOff), "agent_access_disabled", "both switches are needed")
    }

    func testRequestsAreCountedInMemoryAndWrittenAsBatchedRows() async throws {
        let ids = try await record([try screenshot(0)])
        try await finishOCR(ids[0], text: "metric needle", regions: [("needle", CGRect(x: 10, y: 10, width: 60, height: 16))])
        _ = try await request("initialize", ["protocolVersion": "2025-06-18"])
        let rowsBefore = try strings("SELECT metricType || ' ' || COALESCE(metadata, '') FROM daily_metrics ORDER BY id;")

        for _ in 0..<3 {
            _ = try await toolJSON("sql", ["query": "SELECT count(*) AS frames FROM agent_frames"])
        }
        _ = try await toolResult("sql", ["query": "DELETE FROM frame"])
        _ = try await toolJSON("search", ["query": "needle", "retrieval": "fts"])
        _ = try await toolResult("frame_image", ["frame_id": 9_999])

        let rowsAfter = try strings("SELECT metricType || ' ' || COALESCE(metadata, '') FROM daily_metrics ORDER BY id;")
        XCTAssertEqual(rowsAfter, rowsBefore, "no row per request")
        let pending = await server.pendingMetricCounts()
        XCTAssertEqual(pending[AgentMetrics.Key(metricType: .agentMCPRequest, surface: "mcp", tool: "sql", outcome: "ok")], 3)
        XCTAssertEqual(pending[AgentMetrics.Key(metricType: .agentMCPRequest, surface: "mcp", tool: "sql", outcome: "denied")], 1)
        XCTAssertEqual(pending[AgentMetrics.Key(metricType: .agentMCPRequest, surface: "mcp", tool: "search", outcome: "ok")], 1)
        XCTAssertEqual(pending[AgentMetrics.Key(metricType: .agentSQLQuery, surface: "mcp", outcome: "ok")], 3)
        XCTAssertEqual(pending[AgentMetrics.Key(metricType: .agentSQLQuery, surface: "mcp", outcome: "denied")], 1)

        await server.finish()
        let rows = try strings("SELECT metadata FROM daily_metrics WHERE metricType = 'agent_mcp_request';").map(jsonObject)
        let sqlOK = rows.first { $0["tool"] as? String == "sql" && $0["outcome"] as? String == "ok" }
        XCTAssertEqual(sqlOK?["count"] as? Int, 3)
        XCTAssertEqual(sqlOK?["surface"] as? String, "mcp")
        for row in rows {
            XCTAssertEqual(Set(row.keys).subtracting(["surface", "tool", "outcome", "count"]), [], "counts only: \(row)")
        }
        let sqlRows = try strings("SELECT metadata FROM daily_metrics WHERE metricType = 'agent_sql_query';").map(jsonObject)
        XCTAssertEqual(sqlRows.first { $0["outcome"] as? String == "ok" }?["count"] as? Int, 3)
        XCTAssertEqual((defaults.dictionary(forKey: "agentPendingMetricCounts") ?? [:]).count, 0, "flushed counts are cleared")
        XCTAssertEqual(try integer("SELECT count(*) FROM daily_metrics WHERE metadata LIKE '%needle%' OR metadata LIKE '%agent_frames%';"), 0,
                       "no query text in metrics")
    }

    // MARK: - Opt-in latency

    /// Opt-in: `RETRACE_AGENT_LATENCY_FRAMES=<n>` seeds n frames of OCR-like text (400 words each, 12 apps, one
    /// video per 50-frame segment) and measures one MCP session: `search` (hybrid and FTS), `frames_around`,
    /// `frame_text` and `sql`, asserting a search p95 under 100 ms. `RETRACE_AGENT_LATENCY_LIBRARY=<dir>` also
    /// writes the library to `<dir>/retrace.db` for live `RetraceCLI mcp` and `RetraceCLI sql` runs.
    func testAgentLatencyOnASyntheticLibrary() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let frameCount = environment["RETRACE_AGENT_LATENCY_FRAMES"].flatMap(Int.init), frameCount > 0 else {
            throw XCTSkip("Set RETRACE_AGENT_LATENCY_FRAMES to measure agent latency on a synthetic library.")
        }
        let vocabulary = Self.syntheticVocabulary
        var random = SplitMix64(seed: 42)
        let apps = (0..<12).map { "com.example.app\($0)" }
        let framesPerSegment = 50
        let seedStart = Date()
        var segmentID: Int64 = 0
        var videoID: Int64 = 0
        var frameIDs: [Int64] = []
        frameIDs.reserveCapacity(frameCount)
        for index in 0..<frameCount {
            if index % 500 == 0 {
                if index > 0 { try exec("COMMIT;") }
                try exec("BEGIN;")
            }
            let timestamp = Self.base.addingTimeInterval(Double(index) * 4)
            let segmentNumber = index / framesPerSegment
            let bundleID = apps[segmentNumber % apps.count]
            if index % framesPerSegment == 0 {
                segmentID = try await database.insertSegment(
                    bundleID: bundleID, startDate: timestamp,
                    endDate: timestamp.addingTimeInterval(Double(framesPerSegment) * 4),
                    windowName: "Window \(segmentNumber)", browserUrl: nil, type: 0
                )
                videoID = try await database.insertVideoSegment(VideoSegment(
                    id: VideoSegmentID(value: 0), startTime: timestamp,
                    endTime: timestamp.addingTimeInterval(Double(framesPerSegment) * 4),
                    frameCount: framesPerSegment, fileSizeBytes: 1,
                    relativePath: "chunks/synthetic/\(segmentNumber).mp4", width: 1440, height: 900, source: .native
                ))
            }
            let frameID = try await database.insertFrame(FrameReference(
                id: FrameID(value: 0), timestamp: timestamp, segmentID: AppSegmentID(value: segmentID),
                videoID: VideoSegmentID(value: videoID), frameIndexInSegment: index % framesPerSegment,
                metadata: FrameMetadata(appBundleID: bundleID, windowName: "Window \(segmentNumber)"), source: .native
            ))
            let words = (0..<400).map { _ in vocabulary[Self.logUniformIndex(&random, count: vocabulary.count)] }
            _ = try await database.indexFrameText(
                mainText: words.joined(separator: " "), chromeText: nil, windowTitle: "Window \(segmentNumber)",
                segmentId: segmentID, frameId: frameID
            )
            frameIDs.append(frameID)
        }
        try exec("COMMIT;")
        try exec("UPDATE frame SET processingStatus = 2, textSource = 'ocr';")
        let seedSeconds = Date().timeIntervalSince(seedStart)

        _ = try await request("initialize", ["protocolVersion": "2025-06-18"])
        _ = try await toolJSON("search", ["query": vocabulary[100]])

        func milliseconds(_ body: () async throws -> Void) async rethrows -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            try await body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        let queries = [3, 10, 30, 100, 300, 1_000, 3_000, 7_000].map { vocabulary[$0] }
            + [(5, 50), (20, 900), (200, 4_000), (1_500, 6_000)].map { "\(vocabulary[$0.0]) \(vocabulary[$0.1])" }
        var hybrid: [Double] = [], fts: [Double] = [], filtered: [Double] = []
        for _ in 0..<3 {
            for query in queries {
                hybrid.append(try await milliseconds { _ = try await toolJSON("search", ["query": query]) })
                fts.append(try await milliseconds { _ = try await toolJSON("search", ["query": query, "retrieval": "fts"]) })
                filtered.append(try await milliseconds {
                    _ = try await toolJSON("search", ["query": query, "app": [apps[3]], "sort": "newest", "limit": 10])
                })
            }
        }
        var around: [Double] = [], text: [Double] = []
        for _ in 0..<20 {
            let frameID = frameIDs[Int(random.next() % UInt64(frameIDs.count))]
            around.append(try await milliseconds { _ = try await toolJSON("frames_around", ["frame_id": frameID]) })
            text.append(try await milliseconds { _ = try await toolJSON("frame_text", ["frame_id": frameID]) })
        }
        let sqlQueries = [
            "group": "SELECT appName, count(*) AS frames FROM agent_frames GROUP BY appName ORDER BY frames DESC",
            "recent": "SELECT frameId, createdAt, windowTitle FROM agent_frames ORDER BY createdAtMs DESC LIMIT 20",
            "apps": "SELECT * FROM agent_apps ORDER BY activeSeconds DESC",
            "like": "SELECT frameId FROM agent_text WHERE text LIKE '%\(vocabulary[7_500])%' LIMIT 20"
        ]
        var sqlTimes: [String: Double] = [:]
        for (name, query) in sqlQueries.sorted(by: { $0.key < $1.key }) {
            sqlTimes[name] = try await milliseconds { _ = try await toolResult("sql", ["query": query]) }
        }

        func summary(_ values: [Double]) -> String {
            let sorted = values.sorted()
            let p50 = sorted[sorted.count / 2]
            let p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
            return String(format: "p50 %.1f p95 %.1f max %.1f ms (n=%d)", p50, p95, sorted.last ?? 0, sorted.count)
        }
        let sqlSummary = sqlTimes.sorted { $0.key < $1.key }.map { String(format: "%@ %.1f ms", $0.key, $0.value) }
        print("""
            AGENT_LATENCY frames=\(frameCount) seed=\(String(format: "%.1f", seedSeconds)) s
            AGENT_LATENCY search hybrid: \(summary(hybrid))
            AGENT_LATENCY search fts: \(summary(fts))
            AGENT_LATENCY search app filter, newest: \(summary(filtered))
            AGENT_LATENCY frames_around: \(summary(around))
            AGENT_LATENCY frame_text: \(summary(text))
            AGENT_LATENCY sql: \(sqlSummary.joined(separator: ", "))
            """)
        let p95 = { (values: [Double]) -> Double in
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        }
        XCTAssertLessThan(p95(hybrid), 100, "search p95 (hybrid)")
        XCTAssertLessThan(p95(fts), 100, "search p95 (fts)")

        if let directory = environment["RETRACE_AGENT_LATENCY_LIBRARY"], !directory.isEmpty {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let destination = URL(fileURLWithPath: directory).appendingPathComponent("retrace.db").path
            try? FileManager.default.removeItem(atPath: destination)
            try exec("VACUUM INTO '\(destination.replacingOccurrences(of: "'", with: "''"))';")
            print("AGENT_LATENCY library written to \(destination)")
        }
    }

    /// 8,000 distinct six-letter words built from syllables.
    private static let syntheticVocabulary: [String] = {
        let syllables = ["ka", "lo", "mi", "nu", "pe", "ri", "so", "ta", "ve", "zu",
                         "ba", "do", "fi", "gu", "he", "ji", "ko", "la", "me", "no"]
        return (0..<8_000).map { syllables[$0 % 20] + syllables[($0 / 20) % 20] + syllables[($0 / 400) % 20] }
    }()

    /// A log-uniform index: word i is drawn about 1/i as often as word 1, as in natural text.
    private static func logUniformIndex(_ random: inout SplitMix64, count: Int) -> Int {
        let unit = Double(random.next() >> 11) / Double(1 << 53)
        return min(count - 1, max(0, Int(exp(unit * log(Double(count)))) - 1))
    }

    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    // MARK: - Fixture

    /// The app's export, called in process as the app's IPC handler calls it.
    private actor InProcessImageExportHost: CLIImageExportHosting {
        private let coordinator: AppCoordinator
        private(set) var calls = 0

        init(coordinator: AppCoordinator) {
            self.coordinator = coordinator
        }

        nonisolated func isAppRunning() -> Bool { true }

        func exportImage(frameID: Int64, source: FrameSource, outputPath: String, overwrite: Bool) async throws -> CLIImageExportResponse {
            calls += 1
            do {
                let byteCount = try await coordinator.exportFrameImage(
                    frameID: FrameID(value: frameID),
                    source: source,
                    outputPath: outputPath,
                    overwrite: overwrite
                )
                return CLIImageExportResponse(requestID: UUID().uuidString, outputPath: outputPath, byteCount: byteCount, errorMessage: nil)
            } catch {
                return CLIImageExportResponse(requestID: UUID().uuidString, outputPath: outputPath, byteCount: nil,
                                              errorMessage: error.localizedDescription)
            }
        }
    }

    /// Records frames through the real capture pipeline in hybrid mode: each frame is a HEIC still waiting for OCR.
    private func record(_ frames: [CapturedFrame]) async throws -> [Int64] {
        let stream = AsyncStream<CapturedFrame> { continuation in
            frames.forEach { continuation.yield($0) }
            continuation.finish()
        }
        let recorder = AppCoordinator(services: services, recordingDefaults: defaults,
                                      timelineStillDirectory: root.appendingPathComponent("timeline-stills"))
        await recorder.runPipeline(frameStream: stream, cacheCapturedStills: false, reportUnexpectedStops: false,
                                   storageModeSource: .fixed(.hybrid))
        return try integers("SELECT id FROM frame ORDER BY createdAt;")
    }

    /// What OCR leaves for a frame: indexed text, regions pointing into it, the text source and a final status.
    private func finishOCR(_ frameID: Int64, text: String, regions: [(word: String, bounds: CGRect)]) async throws {
        let segmentID = try integer("SELECT segmentId FROM frame WHERE id = \(frameID);")
        _ = try await database.indexFrameText(mainText: text, chromeText: nil, windowTitle: nil, segmentId: segmentID, frameId: frameID)
        let nodes = try regions.map { region -> (textOffset: Int, textLength: Int, bounds: CGRect, windowIndex: Int?) in
            let range = try XCTUnwrap(text.range(of: region.word))
            return (text.distance(from: text.startIndex, to: range.lowerBound), region.word.count, region.bounds, nil)
        }
        try await database.insertNodes(frameID: FrameID(value: frameID), nodes: nodes, frameWidth: 320, frameHeight: 240)
        try exec("UPDATE frame SET processingStatus = 2, textSource = 'ocr' WHERE id = \(frameID);")
    }

    private func hideSegment(ofFrame frameID: Int64) async throws {
        let segmentID = try integer("SELECT segmentId FROM frame WHERE id = \(frameID);")
        let existing = try await database.getTag(name: Tag.hiddenTagName)
        let hiddenTag: Tag
        if let existing {
            hiddenTag = existing
        } else {
            hiddenTag = try await database.createTag(name: Tag.hiddenTagName)
        }
        try await database.addTagToSegment(segmentId: SegmentID(value: segmentID), tagId: hiddenTag.id)
    }

    /// The real screenshot asset drawn into a 320x240 BGRA capture of `bundleID`.
    private func screenshot(_ sequence: Int, bundleID: String = "com.example.editor") throws -> CapturedFrame {
        let width = 320, height = 240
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
            // A mark per sequence number keeps consecutive captures from being deduplicated.
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 10 + 60 * (sequence % 5), y: height - 50, width: 40, height: 40))
        }
        return CapturedFrame(
            timestamp: Self.base.addingTimeInterval(Double(sequence)),
            imageData: pixels, width: width, height: height, bytesPerRow: width * 4,
            metadata: FrameMetadata(appBundleID: bundleID, displayID: 7, isFocused: true)
        )
    }

    // MARK: JSON-RPC helpers

    private func request(_ method: String, _ params: [String: Any]?) async throws -> [String: Any] {
        nextRequestID += 1
        var message: [String: Any] = ["jsonrpc": "2.0", "id": nextRequestID, "method": method]
        if let params { message["params"] = params }
        let line = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
        let response = try decode(await server.handle(line: line))
        XCTAssertEqual(int64(response["id"]), Int64(nextRequestID))
        return response
    }

    private func toolResult(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let response = try await request("tools/call", ["name": name, "arguments": arguments])
        return try XCTUnwrap(response["result"] as? [String: Any], "\(name): \(response)")
    }

    /// A successful tool call's JSON text content.
    private func toolJSON(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let result = try await toolResult(name, arguments)
        let text = try contentText(result)
        XCTAssertEqual(result["isError"] as? Bool, false, "\(name): \(text)")
        return try jsonObject(text)
    }

    private func decode(_ line: String?) throws -> [String: Any] {
        let line = try XCTUnwrap(line, "expected a response")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    private func errorCode(_ response: [String: Any]) -> Int? {
        (response["error"] as? [String: Any])?["code"] as? Int
    }

    private func contentText(_ result: [String: Any]) throws -> String {
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first { $0["type"] as? String == "text" }?["text"] as? String)
    }

    private func imageContent(_ result: [String: Any]) -> [String: Any]? {
        (result["content"] as? [[String: Any]])?.first { $0["type"] as? String == "image" }
    }

    /// The `error.code` of an `isError` tool result.
    private func errorPayloadCode(_ result: [String: Any]) throws -> String? {
        XCTAssertEqual(result["isError"] as? Bool, true)
        return (try jsonObject(try contentText(result))["error"] as? [String: Any])?["code"] as? String
    }

    private func jsonObject(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
    }

    private func int64(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    // MARK: SQL helpers

    private func exec(_ sql: String) throws {
        let db = try XCTUnwrap(connection)
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "CLIMCPServerTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "SQL failed"])
        }
    }

    private func rows<T>(_ sql: String, _ read: (OpaquePointer) -> T) throws -> [T] {
        let db = try XCTUnwrap(connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw NSError(domain: "CLIMCPServerTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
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
}
