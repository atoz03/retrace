import Database
import Foundation
import ImageIO
import Shared
import UniformTypeIdentifiers

/// `retrace mcp`: a Model Context Protocol server over stdin/stdout (newline-delimited JSON-RPC 2.0). No network
/// listener. Tools reuse the CLI service (search, frames around, OCR text, usage), the read-only agent SQL engine,
/// and the app's own image export, which refuses frames whose OCR or redaction is not final. The library opens
/// once per session; requests write no metric rows of their own (counts are batched into `agent_mcp_request`).
public actor RetraceMCPServer {
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "retrace"
    static let defaultImageMaxPixels = 1_568
    static let maxSearchLimit = 100
    static let maxAroundCount = 50

    private let service: RetraceCLIService
    private let defaults: UserDefaults
    private let timeParser: CLITimeParser
    private let sqlEngineFactory: @Sendable () throws -> AgentSQLEngine
    private let metricsFlushInterval: TimeInterval
    private let now: @Sendable () -> Date
    private var sqlEngine: AgentSQLEngine?
    private var warmUp: Task<Void, Never>?
    private var pendingCounts: [AgentMetrics.Key: Int] = [:]
    private var lastMetricsFlush: Date

    public init(
        service: RetraceCLIService,
        defaults: UserDefaults,
        timeParser: CLITimeParser = CLITimeParser(),
        sqlEngineFactory: (@Sendable () throws -> AgentSQLEngine)? = nil,
        metricsFlushInterval: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.service = service
        self.defaults = defaults
        self.timeParser = timeParser
        self.sqlEngineFactory = sqlEngineFactory ?? { try RetraceAgentSQL.openEngine() }
        self.metricsFlushInterval = metricsFlushInterval
        self.now = now
        self.lastMetricsFlush = now()
    }

    // MARK: - Transport

    /// Serves until stdin closes. Only protocol messages are written to stdout.
    public func serveStandardIO() async {
        await service.enterAgentSessionMode()
        let lines = AsyncStream<String> { continuation in
            let reader = Thread {
                while let line = readLine(strippingNewline: true) {
                    continuation.yield(line)
                }
                continuation.finish()
            }
            reader.name = "retrace-mcp-stdin"
            reader.start()
        }
        for await line in lines {
            if let response = await handle(line: line) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
            }
        }
        await finish()
    }

    /// Flushes counts and releases the read-only connection.
    public func finish() async {
        warmUp?.cancel()
        await flushMetrics(force: true)
        sqlEngine?.close()
        sqlEngine = nil
    }

    /// Handles one line (a JSON-RPC message or batch). Returns the response line, or nil for notifications.
    public func handle(line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return Self.encode(Self.errorResponse(id: NSNull(), code: -32700, message: "Parse error"))
        }
        if let batch = message as? [Any] {
            guard !batch.isEmpty else {
                return Self.encode(Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid Request"))
            }
            var responses: [[String: Any]] = []
            for element in batch {
                if let response = await handleMessage(element) { responses.append(response) }
            }
            return responses.isEmpty ? nil : Self.encode(responses)
        }
        guard let response = await handleMessage(message) else { return nil }
        return Self.encode(response)
    }

    private func handleMessage(_ message: Any) async -> [String: Any]? {
        guard let object = message as? [String: Any], object["jsonrpc"] as? String == "2.0" else {
            return Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid Request")
        }
        guard let method = object["method"] as? String else {
            // Responses to server-initiated requests are not expected; ignore them.
            if object["result"] != nil || object["error"] != nil { return nil }
            return Self.errorResponse(id: object["id"] ?? NSNull(), code: -32600, message: "Invalid Request")
        }
        let params = object["params"] as? [String: Any] ?? [:]
        guard let id = object["id"] else {
            return nil // notifications/initialized, notifications/cancelled, …
        }
        guard id is String || (id is NSNumber && !Self.isBoolean(id)) else {
            return Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: id must be a string or number")
        }

        switch method {
        case "initialize":
            return Self.resultResponse(id: id, result: initializeResult(params))
        case "ping":
            return Self.resultResponse(id: id, result: [:])
        case "tools/list":
            return Self.resultResponse(id: id, result: ["tools": Self.toolDefinitions])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return Self.errorResponse(id: id, code: -32602, message: "Invalid params: `name` is required")
            }
            guard Self.toolNames.contains(name) else {
                return Self.errorResponse(id: id, code: -32602, message: "Unknown tool: \(name)")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let result = try await callTool(name: name, arguments: arguments)
                return Self.resultResponse(id: id, result: result)
            } catch let error as MCPInvalidParams {
                count(tool: name, outcome: "invalid_params")
                return Self.errorResponse(id: id, code: -32602, message: "Invalid params: \(error.message)")
            } catch {
                return Self.resultResponse(id: id, result: Self.toolError(code: "runtime_error", message: error.localizedDescription))
            }
        default:
            return Self.errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func initializeResult(_ params: [String: Any]) -> [String: Any] {
        let requested = params["protocolVersion"] as? String
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        if warmUp == nil, AgentAccess.isAllowed(defaults: defaults) {
            let service = self.service
            warmUp = Task { try? await service.prepareForAgentSession() }
        }
        return [
            "protocolVersion": version,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": [
                "name": Self.serverName,
                "title": "Retrace",
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            ],
            "instructions": Self.instructions
        ]
    }

    // MARK: - Tools

    private func callTool(name: String, arguments: [String: Any]) async throws -> [String: Any] {
        guard AgentAccess.isAllowed(defaults: defaults) else {
            count(tool: name, outcome: "disabled")
            return Self.toolError(CLIError.agentAccessDisabled)
        }
        _ = await warmUp?.value

        let result: [String: Any]
        do {
            switch name {
            case "search": result = try await search(arguments)
            case "frames_around": result = try await framesAround(arguments)
            case "frame_text": result = try await frameText(arguments)
            case "frame_image": result = try await frameImage(arguments)
            case "usage": result = try await usage(arguments)
            case "sql": result = try sql(arguments)
            default: throw MCPInvalidParams("unknown tool \(name)")
            }
            count(tool: name, outcome: "ok")
        } catch let error as MCPInvalidParams {
            throw error
        } catch let error as MCPRefusal {
            count(tool: name, outcome: error.outcome)
            result = Self.toolError(code: error.code, message: error.message)
        } catch let error as CLIError {
            count(tool: name, outcome: Self.outcome(for: error))
            result = Self.toolError(error)
        } catch {
            count(tool: name, outcome: "error")
            result = Self.toolError(code: "runtime_error", message: error.localizedDescription)
        }
        await flushMetrics(force: false)
        return result
    }

    private func search(_ arguments: [String: Any]) async throws -> [String: Any] {
        let query = try Self.requiredString(arguments, "query")
        let retrieval = try Self.optionalString(arguments, "retrieval").map { raw -> SearchRetrievalMode in
            guard let mode = SearchRetrievalMode(rawValue: raw) else {
                throw MCPInvalidParams("retrieval must be hybrid, fts or semantic")
            }
            return mode
        } ?? .hybrid
        let sort = try Self.optionalString(arguments, "sort").map { raw -> CLISearchSort in
            guard let sort = CLISearchSort(rawValue: raw) else {
                throw MCPInvalidParams("sort must be relevance, newest or oldest")
            }
            return sort
        } ?? .relevance
        let limit = try Self.optionalInt(arguments, "limit", range: 1...Self.maxSearchLimit) ?? 20
        let from = try Self.optionalString(arguments, "from").map { try timeParser.parseInstant($0, optionName: "from") }
        let to = try Self.optionalString(arguments, "to").map { try timeParser.parseInstant($0, optionName: "to") }
        let ranges = (from != nil || to != nil) ? [DateRangeCriterion(start: from, end: to)] : []
        let request = CLISearchRequest(
            queryText: query,
            retrievalMode: retrieval,
            exact: try Self.optionalBool(arguments, "exact") ?? false,
            includeApps: try Self.stringList(arguments, "app"),
            excludeApps: try Self.stringList(arguments, "exclude_app"),
            ranges: ranges,
            sort: sort,
            limit: limit
        )
        let output = try await service.search(request)
        // Search already leaves out hidden segments; frames being deleted are dropped here as in the views.
        let nativeIDs = output.results.filter { $0.source == .native }.map(\.frameID)
        let visible = try visibleNativeFrames(nativeIDs)
        let results = output.results.filter { $0.source != .native || visible[$0.frameID] != nil }
        guard results.count != output.results.count else { return try Self.toolJSON(output) }
        return try Self.toolJSON(CLISearchOutput(
            query: output.query,
            resultCount: results.count,
            searchTimeMs: output.searchTimeMs,
            storedResultsAvailable: output.storedResultsAvailable,
            nextCursor: output.nextCursor,
            results: results
        ))
    }

    private func framesAround(_ arguments: [String: Any]) async throws -> [String: Any] {
        let before = try Self.optionalInt(arguments, "before", range: 0...Self.maxAroundCount) ?? 5
        let after = try Self.optionalInt(arguments, "after", range: 0...Self.maxAroundCount) ?? 5
        let anchor: CLIAroundAnchor
        if let frameID = try Self.optionalInt64(arguments, "frame_id") {
            anchor = .frameID(frameID)
        } else if let timestamp = try Self.optionalString(arguments, "timestamp") {
            anchor = .at(CLITimeReference(rawValue: timestamp, date: try timeParser.parseInstant(timestamp, optionName: "timestamp")))
        } else {
            throw MCPInvalidParams("frame_id or timestamp is required")
        }
        let output = try await service.around(CLIAroundRequest(anchor: anchor, beforeCount: before, afterCount: after))
        let anchorFrame = output.anchor.matchedFrame
        let nativeIDs = (output.frames.map(\.frame) + [anchorFrame]).filter { $0.source == .native }.map(\.frameID)
        let visible = try visibleNativeFrames(nativeIDs)
        if anchorFrame.source == .native, visible[anchorFrame.frameID] == nil {
            if case .frameID(let frameID) = anchor { throw MCPRefusal.notVisible(frameID) }
            throw MCPRefusal.anchorNotVisible
        }
        let frames = output.frames.filter { $0.frame.source != .native || visible[$0.frame.frameID] != nil }
        return try Self.toolJSON(CLIAroundOutput(
            anchor: output.anchor,
            beforeCount: output.beforeCount,
            afterCount: output.afterCount,
            frames: frames
        ))
    }

    private func frameText(_ arguments: [String: Any]) async throws -> [String: Any] {
        guard let frameID = try Self.optionalInt64(arguments, "frame_id") else {
            throw MCPInvalidParams("frame_id is required")
        }
        let includeRegions = try Self.optionalBool(arguments, "include_regions") ?? true
        let state = try visibleNativeFrames([frameID])[frameID]
        let output = try await service.extractOCR(CLIExtractOCRRequest(selector: .frameID(frameID)))
        if output.target.matchedFrame.source == .native, state == nil {
            throw MCPRefusal.notVisible(frameID)
        }
        return try Self.toolJSON(MCPFrameTextOutput(
            frame: output.target.matchedFrame,
            textSource: state?.textSource,
            textStatus: state?.textStatus,
            text: output.text,
            regionCount: output.nodeCount,
            redactedRegionCount: output.nodes.filter(\.isRedacted).count,
            regions: includeRegions ? output.nodes.map(MCPTextRegionOutput.init) : nil
        ))
    }

    private func frameImage(_ arguments: [String: Any]) async throws -> [String: Any] {
        guard let frameID = try Self.optionalInt64(arguments, "frame_id") else {
            throw MCPInvalidParams("frame_id is required")
        }
        let maxPixels = try Self.optionalInt(arguments, "max_px", range: 64...4_096) ?? Self.defaultImageMaxPixels
        // Agents get pixels only once a frame's OCR and any redaction are final. The app's export repeats the
        // check for still frames (error 425) and is the only reader of the image files.
        if try await service.frameSource(frameID: frameID) == .native {
            guard let state = try visibleNativeFrames([frameID])[frameID] else { throw MCPRefusal.notVisible(frameID) }
            guard state.textStatus == "final" else { throw MCPRefusal.notFinal(frameID) }
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retrace-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputPath = directory.appendingPathComponent("frame-\(frameID).jpg").path

        let exported = try await service.extractImage(CLIExtractImageRequest(
            selector: .frameID(frameID),
            outputPath: outputPath,
            overwrite: false
        ))
        let original = try Data(contentsOf: URL(fileURLWithPath: exported.outputPath))
        let image = try Self.jpeg(original, maxPixels: maxPixels)
        let summary = MCPFrameImageOutput(
            frame: exported.target.matchedFrame,
            width: image.width,
            height: image.height,
            byteCount: image.data.count,
            mimeType: "image/jpeg"
        )
        return [
            "content": [
                ["type": "image", "data": image.data.base64EncodedString(), "mimeType": "image/jpeg"],
                ["type": "text", "text": try Self.jsonText(summary)]
            ],
            "isError": false
        ]
    }

    private func usage(_ arguments: [String: Any]) async throws -> [String: Any] {
        let end = try Self.optionalString(arguments, "to")
        let start = try Self.optionalString(arguments, "from")
        let toDate = try end.map { try timeParser.parseInstant($0, optionName: "to") } ?? now()
        let fromDate = try start.map { try timeParser.parseInstant($0, optionName: "from") }
            ?? toDate.addingTimeInterval(-24 * 3_600)
        guard fromDate < toDate else { throw MCPInvalidParams("from must be before to") }
        let range = CLIUsageTimeRange(
            from: CLITimeReference(rawValue: start ?? Self.iso(fromDate), date: fromDate),
            to: CLITimeReference(rawValue: end ?? Self.iso(toDate), date: toDate)
        )
        let limit = try Self.optionalInt(arguments, "limit", range: 1...100) ?? 20
        if let app = try Self.optionalString(arguments, "websites_for_app") {
            return try Self.toolJSON(try await service.usageWebsites(CLIUsageWebsitesRequest(app: app, timeRange: range, limit: limit)))
        }
        return try Self.toolJSON(try await service.usageApps(CLIUsageAppsRequest(timeRange: range, limit: limit)))
    }

    private func sql(_ arguments: [String: Any]) throws -> [String: Any] {
        let query = try Self.requiredString(arguments, "query")
        let result: Result<CLISQLOutput, Error>
        do {
            result = .success(try RetraceAgentSQL.execute(query, engine: try engine()))
        } catch {
            result = .failure(error)
        }
        let key = AgentMetrics.Key(metricType: .agentSQLQuery, surface: "mcp", outcome: RetraceAgentSQL.outcome(of: result))
        pendingCounts[key, default: 0] += 1
        return try Self.toolJSON(try result.get())
    }

    // MARK: - Agent visibility

    struct FrameState: Equatable {
        let textSource: String?
        let textStatus: String
    }

    private func engine() throws -> AgentSQLEngine {
        if let sqlEngine { return sqlEngine }
        let engine = try sqlEngineFactory()
        sqlEngine = engine
        return engine
    }

    /// Native frames agents may see (not hidden, not pending deletion), with their text state.
    private func visibleNativeFrames(_ frameIDs: [Int64]) throws -> [Int64: FrameState] {
        guard !frameIDs.isEmpty else { return [:] }
        let list = Set(frameIDs).map(String.init).joined(separator: ",")
        let result = try engine().execute(
            "SELECT frameId, textSource, textStatus FROM agent_frames WHERE frameId IN (\(list))"
        )
        var states: [Int64: FrameState] = [:]
        for row in result.rows {
            guard row.count == 3, case .integer(let id) = row[0] else { continue }
            let source: String? = { if case .text(let value) = row[1] { return value }; return nil }()
            let status: String = { if case .text(let value) = row[2] { return value }; return "pending" }()
            states[id] = FrameState(textSource: source, textStatus: status)
        }
        return states
    }

    // MARK: - Metrics

    private func count(tool: String, outcome: String) {
        let key = AgentMetrics.Key(metricType: .agentMCPRequest, surface: "mcp", tool: tool, outcome: outcome)
        pendingCounts[key, default: 0] += 1
    }

    private func flushMetrics(force: Bool) async {
        guard !pendingCounts.isEmpty else { return }
        guard force || now().timeIntervalSince(lastMetricsFlush) >= metricsFlushInterval else { return }
        AgentMetrics.addPending(pendingCounts, defaults: defaults)
        pendingCounts = [:]
        lastMetricsFlush = now()
        await service.flushAgentMetrics()
    }

    /// Pending counts not yet merged into the settings suite (tests).
    func pendingMetricCounts() -> [AgentMetrics.Key: Int] {
        pendingCounts
    }

    private static func outcome(for error: CLIError) -> String {
        switch error {
        case .agentAccessDisabled: return "disabled"
        case .storageUnavailable, .databaseUnavailable, .imageExportHostUnavailable: return "unavailable"
        case .sqlRejected: return "denied"
        case .frameNotFound, .noFramesAvailable: return "not_found"
        case .imageExportFailed(let message) where message.contains("still being processed"): return "not_final"
        default: return "error"
        }
    }
}

// MARK: - Tool definitions

extension RetraceMCPServer {
    static let toolNames: Set<String> = ["search", "frames_around", "frame_text", "frame_image", "usage", "sql"]

    static let instructions = """
        Retrace is the user's local, on-device screen history: text read from the screen (accessibility text or \
        OCR), app and window context, URLs and timestamps. Start with `search`, then use `frames_around` for what \
        happened before and after, `frame_text` for a frame's full text, and `frame_image` only when pixels are \
        needed. `usage` summarizes app time; `sql` runs read-only SELECTs over agent_frames, agent_text and \
        agent_apps. Redacted text stays redacted (blank), and hidden or deleted frames are not available.
        """

    static var toolDefinitions: [[String: Any]] {
        let readOnly: [String: Any] = ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
        let time = "ISO 8601 (2026-12-10T09:30:00Z) or natural language such as 'yesterday 3pm' or '2 hours ago'."
        let views = AgentSQLEngine.viewColumns
            .sorted { $0.key < $1.key }
            .map { "\($0.key)(\($0.value.joined(separator: ", ")))" }
            .joined(separator: "; ")
        return [
            [
                "name": "search",
                "title": "Search screen history",
                "description": "Full-text search over text Retrace captured from the screen (FTS5; Chinese, Japanese and Korean match without spaces). Returns frames with time, app, window title, URL and a snippet, best first. Words are ANDed; uppercase OR between words allows either; double quotes match a phrase.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Words or a phrase to find."],
                        "retrieval": ["type": "string", "enum": ["hybrid", "fts", "semantic"], "description": "hybrid (default) adds meaning matches when Smart Search is installed and on; fts is keywords only; semantic needs Smart Search."],
                        "app": ["type": "array", "items": ["type": "string"], "description": "Only these apps (bundle IDs or names)."],
                        "exclude_app": ["type": "array", "items": ["type": "string"], "description": "Leave out these apps."],
                        "from": ["type": "string", "description": "Earliest capture time. " + time],
                        "to": ["type": "string", "description": "Latest capture time. " + time],
                        "sort": ["type": "string", "enum": ["relevance", "newest", "oldest"], "description": "Default relevance."],
                        "exact": ["type": "boolean", "description": "Match the whole query as one phrase."],
                        "limit": ["type": "integer", "minimum": 1, "maximum": maxSearchLimit, "description": "Default 20."]
                    ],
                    "required": ["query"],
                    "additionalProperties": false
                ],
                "annotations": readOnly
            ],
            [
                "name": "frames_around",
                "title": "Frames around a moment",
                "description": "Frames captured before and after a frame or a time, with app, window title and URL, to see what the user was doing.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "frame_id": ["type": "integer", "description": "Anchor frame (from search)."],
                        "timestamp": ["type": "string", "description": "Anchor time when there is no frame ID. " + time],
                        "before": ["type": "integer", "minimum": 0, "maximum": maxAroundCount, "description": "Frames before (default 5)."],
                        "after": ["type": "integer", "minimum": 0, "maximum": maxAroundCount, "description": "Frames after (default 5)."]
                    ],
                    "additionalProperties": false
                ],
                "annotations": readOnly
            ],
            [
                "name": "frame_text",
                "title": "Text of a frame",
                "description": "All text Retrace stored for one frame, where it came from (textSource: accessibility, ocr or merged) and, by default, each text region with its normalized bounds (0-1, origin top-left). Redacted regions stay blank and are flagged.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "frame_id": ["type": "integer"],
                        "include_regions": ["type": "boolean", "description": "Include per-region text and bounds (default true)."]
                    ],
                    "required": ["frame_id"],
                    "additionalProperties": false
                ],
                "annotations": readOnly
            ],
            [
                "name": "frame_image",
                "title": "Screenshot of a frame",
                "description": "The frame as a JPEG, exported by the running Retrace app. Only frames whose OCR and redaction are final are exported. Use sparingly: images are large.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "frame_id": ["type": "integer"],
                        "max_px": ["type": "integer", "minimum": 64, "maximum": 4_096, "description": "Longest side in pixels (default \(defaultImageMaxPixels))."]
                    ],
                    "required": ["frame_id"],
                    "additionalProperties": false
                ],
                "annotations": readOnly
            ],
            [
                "name": "usage",
                "title": "App usage",
                "description": "Time spent per app in a period (default: the last 24 hours), or per website for one browser app.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "from": ["type": "string", "description": "Start. " + time],
                        "to": ["type": "string", "description": "End (default now). " + time],
                        "websites_for_app": ["type": "string", "description": "A browser (bundle ID or name) to break down by website instead."],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "Default 20."]
                    ],
                    "additionalProperties": false
                ],
                "annotations": readOnly
            ],
            [
                "name": "sql",
                "title": "Read-only SQL",
                "description": "One read-only SQLite SELECT (or WITH … SELECT) over these views only: \(views). Times are ISO 8601 UTC strings plus *Ms epoch milliseconds. At most \(AgentSQLLimits.standard.maxRows) rows and \(AgentSQLLimits.standard.maxBytes / 1_048_576) MiB; queries stop after \(Int(AgentSQLLimits.standard.timeout)) s. Writes, PRAGMA, ATTACH and other tables are refused.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "For example: SELECT appName, count(*) AS frames FROM agent_frames WHERE createdAt >= '2026-12-01' GROUP BY appName ORDER BY frames DESC LIMIT 10"]
                    ],
                    "required": ["query"],
                    "additionalProperties": false
                ],
                "annotations": readOnly
            ]
        ]
    }
}

// MARK: - JSON helpers

extension RetraceMCPServer {
    static func resultResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    static func encode(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#
        }
        return text
    }

    static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func jsonText<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        CLIDateCoding.configure(encoder)
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func toolJSON<T: Encodable>(_ value: T) throws -> [String: Any] {
        ["content": [["type": "text", "text": try jsonText(value)]], "isError": false]
    }

    static func toolError(code: String, message: String) -> [String: Any] {
        let payload = CLIErrorEnvelope(error: CLIErrorPayload(code: code, message: message))
        let text = (try? jsonText(payload)) ?? message
        return ["content": [["type": "text", "text": text]], "isError": true]
    }

    static func toolError(_ error: CLIError) -> [String: Any] {
        let payload = error.payload
        return toolError(code: payload.code, message: payload.message)
    }

    static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // Argument readers: type errors are JSON-RPC invalid params.

    static func requiredString(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = try optionalString(arguments, key), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPInvalidParams("\(key) is required")
        }
        return value
    }

    static func optionalString(_ arguments: [String: Any], _ key: String) throws -> String? {
        guard let raw = arguments[key], !(raw is NSNull) else { return nil }
        guard let value = raw as? String else { throw MCPInvalidParams("\(key) must be a string") }
        return value
    }

    static func optionalBool(_ arguments: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = arguments[key], !(raw is NSNull) else { return nil }
        guard isBoolean(raw), let value = raw as? Bool else { throw MCPInvalidParams("\(key) must be a boolean") }
        return value
    }

    static func optionalInt64(_ arguments: [String: Any], _ key: String) throws -> Int64? {
        guard let raw = arguments[key], !(raw is NSNull) else { return nil }
        if let text = raw as? String, let value = Int64(text) { return value }
        guard !isBoolean(raw), let number = raw as? NSNumber else { throw MCPInvalidParams("\(key) must be an integer") }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 9.0e15 else {
            throw MCPInvalidParams("\(key) must be an integer")
        }
        return number.int64Value
    }

    static func optionalInt(_ arguments: [String: Any], _ key: String, range: ClosedRange<Int>) throws -> Int? {
        guard let value = try optionalInt64(arguments, key) else { return nil }
        guard value >= Int64(range.lowerBound), value <= Int64(range.upperBound) else {
            throw MCPInvalidParams("\(key) must be between \(range.lowerBound) and \(range.upperBound)")
        }
        return Int(value)
    }

    static func stringList(_ arguments: [String: Any], _ key: String) throws -> [String] {
        guard let raw = arguments[key], !(raw is NSNull) else { return [] }
        if let value = raw as? String { return [value] }
        guard let values = raw as? [Any], values.allSatisfy({ $0 is String }) else {
            throw MCPInvalidParams("\(key) must be a string or an array of strings")
        }
        return values.compactMap { $0 as? String }
    }

    /// The exported image as a JPEG whose longest side is at most `maxPixels`; a JPEG already that small is
    /// returned unchanged.
    static func jpeg(_ data: Data, maxPixels: Int) throws -> (data: Data, width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            throw CLIError.imageExportFailed("The exported frame is not a readable image.")
        }
        let isJPEG = (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier
        guard max(width, height) > maxPixels || !isJPEG else { return (data, width, height) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels, max(width, height))
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CLIError.imageExportFailed("The exported frame could not be resized.")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CLIError.imageExportFailed("The resized frame could not be encoded.")
        }
        CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CLIError.imageExportFailed("The resized frame could not be encoded.")
        }
        return (output as Data, thumbnail.width, thumbnail.height)
    }
}

// MARK: - Tool outputs and errors

struct MCPInvalidParams: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct MCPRefusal: Error {
    let code: String
    let message: String
    let outcome: String

    static func notFinal(_ frameID: Int64) -> MCPRefusal {
        MCPRefusal(
            code: "frame_not_final",
            message: "Frame \(frameID) is still being processed (OCR or redaction is not final); its image is not available yet.",
            outcome: "not_final"
        )
    }

    /// The frame nearest a requested time is hidden or being deleted.
    static let anchorNotVisible = MCPRefusal(
        code: "frame_not_available",
        message: "The frame nearest that time is hidden or being deleted; try another time.",
        outcome: "not_found"
    )

    static func notVisible(_ frameID: Int64) -> MCPRefusal {
        MCPRefusal(
            code: "frame_not_available",
            message: "Frame \(frameID) is hidden, being deleted, or does not exist.",
            outcome: "not_found"
        )
    }
}

struct MCPTextRegionOutput: Encodable, Equatable {
    let order: Int
    let text: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let isRedacted: Bool

    init(_ node: CLIExtractOCRNodeOutput) {
        order = node.nodeOrder
        text = node.text
        x = node.x
        y = node.y
        width = node.width
        height = node.height
        isRedacted = node.isRedacted
    }
}

struct MCPFrameTextOutput: Encodable {
    let frame: CLIFrameOutput
    let textSource: String?
    let textStatus: String?
    let text: String
    let regionCount: Int
    let redactedRegionCount: Int
    let regions: [MCPTextRegionOutput]?
}

struct MCPFrameImageOutput: Encodable {
    let frame: CLIFrameOutput
    let width: Int
    let height: Int
    let byteCount: Int
    let mimeType: String
}
