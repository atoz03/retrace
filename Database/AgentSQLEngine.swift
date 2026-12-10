import Foundation
import SQLCipher
import Shared

// MARK: - Agent SQL (read-only, curated views)

/// Hard limits for one agent SQL query.
public struct AgentSQLLimits: Sendable, Equatable {
    /// Rows returned at most; further rows are dropped and the result is marked truncated.
    public var maxRows: Int
    /// Serialized cell bytes returned at most (text as UTF-8 with JSON escapes, blobs as base64).
    public var maxBytes: Int
    /// Wall-clock budget for preparing and stepping the statement.
    public var timeout: TimeInterval
    /// Longest accepted SQL text, in UTF-8 bytes.
    public var maxSQLLength: Int

    public init(maxRows: Int, maxBytes: Int, timeout: TimeInterval, maxSQLLength: Int) {
        self.maxRows = maxRows
        self.maxBytes = maxBytes
        self.timeout = timeout
        self.maxSQLLength = maxSQLLength
    }

    public static let standard = AgentSQLLimits(
        maxRows: 1_000,
        maxBytes: 4 * 1024 * 1024,
        timeout: 2,
        maxSQLLength: 64 * 1024
    )
}

public enum AgentSQLValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

extension AgentSQLValue: Encodable {
    private enum BlobKeys: String, CodingKey { case base64 }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .integer(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .real(let value):
            var container = encoder.singleValueContainer()
            if value.isFinite {
                try container.encode(value)
            } else {
                try container.encode(value.isNaN ? "NaN" : (value > 0 ? "Infinity" : "-Infinity"))
            }
        case .text(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .blob(let value):
            var container = encoder.container(keyedBy: BlobKeys.self)
            try container.encode(value.base64EncodedString(), forKey: .base64)
        }
    }

    /// Plain-text form used for CSV cells (NULL is empty, blobs are base64).
    public var csvText: String {
        switch self {
        case .null: return ""
        case .integer(let value): return String(value)
        case .real(let value): return String(value)
        case .text(let value): return value
        case .blob(let value): return value.base64EncodedString()
        }
    }
}

public enum AgentSQLTruncation: String, Sendable, Equatable, Encodable {
    case rowLimit = "row_limit"
    case byteLimit = "byte_limit"
}

public struct AgentSQLResult: Sendable, Equatable {
    public let columns: [String]
    public let rows: [[AgentSQLValue]]
    public let truncation: AgentSQLTruncation?
    public let byteCount: Int
    public let elapsedMilliseconds: Int

    public init(
        columns: [String],
        rows: [[AgentSQLValue]],
        truncation: AgentSQLTruncation?,
        byteCount: Int,
        elapsedMilliseconds: Int
    ) {
        self.columns = columns
        self.rows = rows
        self.truncation = truncation
        self.byteCount = byteCount
        self.elapsedMilliseconds = elapsedMilliseconds
    }

    public var truncated: Bool { truncation != nil }

    /// RFC 4180 CSV with a header row; NULL is an empty field.
    public func csv() -> String {
        var lines: [String] = [columns.map(Self.csvField).joined(separator: ",")]
        lines.reserveCapacity(rows.count + 1)
        for row in rows {
            lines.append(row.map { Self.csvField($0.csvText) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func csvField(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else {
            return value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

public enum AgentSQLError: Error, Sendable, Equatable, LocalizedError {
    case emptyQuery
    case queryTooLong(maxLength: Int)
    case multipleStatements
    case notReadOnlySelect
    case explainNotAllowed
    case notAuthorized(message: String)
    case timedOut(seconds: Double)
    case invalidQuery(message: String)
    case databaseUnavailable(message: String)

    public var code: String {
        switch self {
        case .emptyQuery: return "sql_empty"
        case .queryTooLong: return "sql_too_long"
        case .multipleStatements: return "sql_multiple_statements"
        case .notReadOnlySelect: return "sql_not_select"
        case .explainNotAllowed: return "sql_explain_not_allowed"
        case .notAuthorized: return "sql_not_authorized"
        case .timedOut: return "sql_timeout"
        case .invalidQuery: return "sql_error"
        case .databaseUnavailable: return "database_unavailable"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "Expected one SELECT statement."
        case .queryTooLong(let maxLength):
            return "The query is longer than \(maxLength) bytes."
        case .multipleStatements:
            return "Only one statement is allowed."
        case .notReadOnlySelect:
            return "Only read-only SELECT (or WITH ... SELECT) queries over \(AgentSQLEngine.viewNames.joined(separator: ", ")) are allowed."
        case .explainNotAllowed:
            return "EXPLAIN is not allowed."
        case .notAuthorized(let message):
            return "Not authorized: \(message). Query only \(AgentSQLEngine.viewNames.joined(separator: ", "))."
        case .timedOut(let seconds):
            return "The query ran longer than \(Self.format(seconds)) seconds and was stopped."
        case .invalidQuery(let message):
            return message
        case .databaseUnavailable(let message):
            return "The Retrace database could not be opened read-only: \(message)"
        }
    }

    private static func format(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
    }
}

/// Runs agent-supplied SQL against curated TEMP views of the Retrace database on a read-only connection.
///
/// The public views are `agent_frames`, `agent_text` and `agent_apps`. Each one reads base tables only through
/// an inner TEMP view whose name carries a random per-connection suffix. The authorizer allows base-table column
/// reads only when SQLite reports one of those inner views as the reading context, and only for an allowlist of
/// columns; a common table expression cannot borrow that context without knowing the suffix, which never leaves
/// the connection (schema tables, PRAGMA and EXPLAIN are denied and error messages are scrubbed of it).
/// Writes, ATTACH, PRAGMA, transactions and every table other than the three views are denied, a progress
/// handler stops statements after `limits.timeout`, and results stop at `limits.maxRows` / `limits.maxBytes`.
/// Image paths (`frame.stillPath`, `video.path`) are not exposed; images go through the app's export path.
public final class AgentSQLEngine: @unchecked Sendable {
    public enum KeySource: Sendable {
        /// The app's Keychain key when `encryptionEnabled` is set in Retrace's settings suite.
        case retraceSettings
        /// An explicit SQLCipher key (nil for an unencrypted database).
        case explicit(Data?)
    }

    public static let viewNames = ["agent_frames", "agent_text", "agent_apps"]

    /// Column documentation for the public views (used by help, MCP tool descriptions and tests).
    public static let viewColumns: [String: [String]] = [
        "agent_frames": [
            "frameId", "createdAt", "createdAtMs", "segmentId", "appBundleID", "appName", "windowTitle", "url",
            "captureTrigger", "mediaKind", "textSource", "textStatus", "displayID", "isFocused", "isStarred"
        ],
        "agent_text": [
            "frameId", "createdAt", "createdAtMs", "appBundleID", "appName", "windowTitle", "url", "textSource",
            "text", "otherText"
        ],
        "agent_apps": [
            "appBundleID", "appName", "segmentCount", "frameCount", "activeSeconds", "firstSeen", "firstSeenMs",
            "lastSeen", "lastSeenMs"
        ]
    ]

    public static func defaultAppName(for bundleID: String) -> String {
        let suffix = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        let name = suffix.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        return name.isEmpty ? bundleID : name
    }

    public let limits: AgentSQLLimits

    private let lock = NSLock()
    private var db: OpaquePointer?
    private let authorizer: AgentSQLAuthorizer
    private let appNames: AgentSQLAppNameFunction
    private let deadline = AgentSQLDeadline()

    public init(
        databasePath: String,
        keySource: KeySource = .retraceSettings,
        limits: AgentSQLLimits = .standard,
        appNameResolver: @escaping @Sendable (String) -> String = AgentSQLEngine.defaultAppName(for:)
    ) throws {
        self.limits = limits
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let inner = AgentSQLInnerViews(suffix: suffix)
        self.authorizer = AgentSQLAuthorizer(innerViews: inner)
        self.appNames = AgentSQLAppNameFunction(resolver: appNameResolver)

        let keyData: Data?
        switch keySource {
        case .retraceSettings:
            do {
                keyData = try SQLiteReadOnlyConnectionFactory.retraceDatabaseKeyIfEnabled()
            } catch {
                throw AgentSQLError.databaseUnavailable(message: "the encryption key is unavailable")
            }
        case .explicit(let data):
            keyData = data
        }

        guard databasePath.hasPrefix("file:") || FileManager.default.fileExists(
            atPath: NSString(string: databasePath).expandingTildeInPath
        ) else {
            throw AgentSQLError.databaseUnavailable(message: "no database at the library location")
        }

        let appNames = self.appNames
        let connection: DatabaseConnection
        do {
            connection = try SQLiteReadOnlyConnectionFactory.makeAgentConnection(
                databasePath: databasePath,
                keyData: keyData
            ) { db in
                try appNames.register(on: db)
                try Self.createViews(db: db, inner: inner)
            }
        } catch let error as AgentSQLError {
            throw error
        } catch {
            throw AgentSQLError.databaseUnavailable(message: Self.connectionFailureMessage(error))
        }

        guard let handle = connection.getConnection() else {
            throw AgentSQLError.databaseUnavailable(message: "the connection could not be created")
        }
        db = handle

        sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 0)
        sqlite3_limit(handle, SQLITE_LIMIT_SQL_LENGTH, Int32(clamping: limits.maxSQLLength))
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, Int32(clamping: max(limits.maxBytes, 1_000_000) * 2))
        sqlite3_progress_handler(
            handle,
            1_000,
            agentSQLProgressCallback,
            Unmanaged.passUnretained(deadline).toOpaque()
        )
        sqlite3_set_authorizer(
            handle,
            agentSQLAuthorizerCallback,
            Unmanaged.passUnretained(authorizer).toOpaque()
        )
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return }
        sqlite3_set_authorizer(handle, nil, nil)
        sqlite3_progress_handler(handle, 0, nil, nil)
        sqlite3_close_v2(handle)
        db = nil
    }

    /// Runs one read-only statement and returns at most `limits.maxRows` rows and `limits.maxBytes` cell bytes.
    public func execute(_ sql: String) throws -> AgentSQLResult {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AgentSQLError.emptyQuery }
        guard trimmed.utf8.count <= limits.maxSQLLength else {
            throw AgentSQLError.queryTooLong(maxLength: limits.maxSQLLength)
        }
        switch AgentSQLText.leadingKeyword(trimmed) {
        case "SELECT", "WITH", "VALUES":
            break
        case "EXPLAIN":
            throw AgentSQLError.explainNotAllowed
        case "":
            throw AgentSQLError.emptyQuery
        default:
            throw AgentSQLError.notReadOnlySelect
        }

        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else {
            throw AgentSQLError.databaseUnavailable(message: "the connection is closed")
        }
        try refreshSchemaNames(handle)

        let start = DispatchTime.now().uptimeNanoseconds
        deadline.nanoseconds = start &+ UInt64(max(0, limits.timeout) * 1_000_000_000)
        defer { deadline.nanoseconds = UInt64.max }

        let bytes = Array(trimmed.utf8CString)
        var statement: OpaquePointer?
        var tailOffset = 0
        let prepareCode: Int32 = bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return SQLITE_MISUSE }
            var tail: UnsafePointer<CChar>?
            let code = sqlite3_prepare_v2(handle, base, Int32(buffer.count - 1), &statement, &tail)
            if let tail {
                tailOffset = base.distance(to: tail)
            }
            return code
        }
        defer { sqlite3_finalize(statement) }

        guard prepareCode == SQLITE_OK else {
            throw mapError(code: prepareCode, handle: handle)
        }
        guard let statement else { throw AgentSQLError.emptyQuery }

        if tailOffset < bytes.count - 1 {
            let tail = String(decoding: bytes[tailOffset..<(bytes.count - 1)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard AgentSQLText.isOnlyTerminators(tail) else { throw AgentSQLError.multipleStatements }
        }
        guard sqlite3_stmt_isexplain(statement) == 0 else { throw AgentSQLError.explainNotAllowed }
        guard sqlite3_stmt_readonly(statement) != 0 else { throw AgentSQLError.notReadOnlySelect }

        let columnCount = Int(sqlite3_column_count(statement))
        var columns: [String] = []
        columns.reserveCapacity(columnCount)
        for index in 0..<columnCount {
            columns.append(sqlite3_column_name(statement, Int32(index)).map { String(cString: $0) } ?? "column\(index + 1)")
        }

        var rows: [[AgentSQLValue]] = []
        var byteCount = 0
        var truncation: AgentSQLTruncation?

        stepping: while true {
            let code = sqlite3_step(statement)
            switch code {
            case SQLITE_ROW:
                if rows.count >= limits.maxRows {
                    truncation = .rowLimit
                    break stepping
                }
                var row: [AgentSQLValue] = []
                row.reserveCapacity(columnCount)
                var rowBytes = columnCount + 2
                for index in 0..<columnCount {
                    let value = Self.value(statement: statement, column: Int32(index))
                    rowBytes += Self.serializedSize(value)
                    row.append(value)
                }
                if byteCount + rowBytes > limits.maxBytes {
                    truncation = .byteLimit
                    break stepping
                }
                byteCount += rowBytes
                rows.append(row)
            case SQLITE_DONE:
                break stepping
            default:
                throw mapError(code: code, handle: handle)
            }
        }

        let elapsed = Int((DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000)
        return AgentSQLResult(
            columns: columns,
            rows: rows,
            truncation: truncation,
            byteCount: byteCount,
            elapsedMilliseconds: elapsed
        )
    }

    /// Reads the main and temp schema names for the authorizer, with the authorizer off for this fixed query.
    private func refreshSchemaNames(_ handle: OpaquePointer) throws {
        sqlite3_set_authorizer(handle, nil, nil)
        defer {
            sqlite3_set_authorizer(handle, agentSQLAuthorizerCallback, Unmanaged.passUnretained(authorizer).toOpaque())
        }
        let sql = """
            SELECT lower(name) FROM main.sqlite_master WHERE type IN ('table', 'view')
            UNION SELECT lower(name) FROM temp.sqlite_temp_master WHERE type IN ('table', 'view')
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw AgentSQLError.databaseUnavailable(message: "the library schema could not be read")
        }
        var names = Set<String>()
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 0) {
                names.insert(String(cString: name))
            }
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE, !names.isEmpty else {
            throw AgentSQLError.databaseUnavailable(message: "the library schema could not be read")
        }
        authorizer.schemaNames = names
    }

    // MARK: - Errors

    private func mapError(code: Int32, handle: OpaquePointer) -> AgentSQLError {
        let primary = code & 0xFF
        let message = authorizer.scrub(String(cString: sqlite3_errmsg(handle)))
        if primary == SQLITE_INTERRUPT || deadline.nanoseconds <= DispatchTime.now().uptimeNanoseconds {
            return .timedOut(seconds: limits.timeout)
        }
        if primary == SQLITE_AUTH || message.contains("prohibited") || message.contains("not authorized") {
            return .notAuthorized(message: message)
        }
        if primary == SQLITE_READONLY {
            return .notReadOnlySelect
        }
        return .invalidQuery(message: message)
    }

    private static func connectionFailureMessage(_ error: Error) -> String {
        let text = String(describing: error)
        if text.contains("file is not a database") || text.contains("not a database") {
            return "the database is encrypted or not a Retrace database"
        }
        if text.contains("unable to open") {
            return "the database file could not be opened"
        }
        if text.contains("no such table") || text.contains("no such column") {
            return "the database schema is older than this Retrace version; open Retrace once to upgrade it"
        }
        return "the database could not be read"
    }

    // MARK: - Values

    private static func value(statement: OpaquePointer, column: Int32) -> AgentSQLValue {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            guard let text = sqlite3_column_text(statement, column) else { return .text("") }
            let length = Int(sqlite3_column_bytes(statement, column))
            return .text(String(decoding: UnsafeBufferPointer(start: text, count: length), as: UTF8.self))
        case SQLITE_BLOB:
            let length = Int(sqlite3_column_bytes(statement, column))
            guard length > 0, let blob = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
            return .blob(Data(bytes: blob, count: length))
        default:
            return .null
        }
    }

    /// Upper bound of a value's serialized size (JSON escapes, base64 for blobs), plus a separator.
    static func serializedSize(_ value: AgentSQLValue) -> Int {
        switch value {
        case .null:
            return 5
        case .integer(let number):
            return String(number).utf8.count + 1
        case .real:
            return 25
        case .text(let text):
            var size = 3
            for scalar in text.unicodeScalars {
                switch scalar.value {
                case 0x22, 0x5C: size += 2
                case 0x00..<0x20: size += 6
                default: size += String(scalar).utf8.count
                }
            }
            return size
        case .blob(let data):
            return ((data.count + 2) / 3) * 4 + 14
        }
    }

    // MARK: - Views

    private static func createViews(db: OpaquePointer, inner: AgentSQLInnerViews) throws {
        let frameColumns = try columnNames(db: db, table: "frame")
        let segmentColumns = try columnNames(db: db, table: "segment")
        guard frameColumns.contains("id"), frameColumns.contains("createdAt"), frameColumns.contains("segmentId"),
              segmentColumns.contains("bundleID") else {
            throw AgentSQLError.databaseUnavailable(message: "no such table: frame")
        }

        func frameColumn(_ name: String, fallback: String = "NULL") -> String {
            frameColumns.contains(name) ? "f.\"\(name)\"" : fallback
        }

        let hasTags = try !columnNames(db: db, table: "segment_tag").isEmpty && !columnNames(db: db, table: "tag").isEmpty
        let hiddenFilter = hasTags
            ? """
              AND NOT EXISTS (
                  SELECT 1 FROM main.segment_tag AS st JOIN main.tag AS t ON t.id = st.tagId
                  WHERE st.segmentId = f.segmentId AND t.name = 'hidden'
              )
              """
            : ""
        let deletionFilter = frameColumns.contains("rewritePurpose")
            ? "AND COALESCE(f.rewritePurpose, '') <> 'deletion'"
            : ""
        let segmentHiddenFilter = hasTags
            ? """
              WHERE NOT EXISTS (
                  SELECT 1 FROM main.segment_tag AS st JOIN main.tag AS t ON t.id = st.tagId
                  WHERE st.segmentId = s.id AND t.name = 'hidden'
              )
              """
            : ""

        let iso = "'%Y-%m-%dT%H:%M:%fZ'"
        // `s.bundleID IS s.bundleID` and `c.c0 IS c.c0` are always true. They keep a real column of each joined
        // table in use once SQLite flattens a view into the agent's query: a table joined only through its rowid
        // would otherwise be reported to the authorizer as a column-less read outside any view, which is denied.
        let statements = [
            """
            CREATE TEMP VIEW "\(inner.frames)" AS
            SELECT
                f.id AS frameId,
                strftime(\(iso), f.createdAt / 1000.0, 'unixepoch') AS createdAt,
                f.createdAt AS createdAtMs,
                f.segmentId AS segmentId,
                s.bundleID AS appBundleID,
                \(AgentSQLAppNameFunction.name)(s.bundleID) AS appName,
                s.windowName AS windowTitle,
                s.browserUrl AS url,
                \(frameColumn("capture_trigger")) AS captureTrigger,
                \(frameColumns.contains("mediaKind") ? "COALESCE(f.mediaKind, 'video')" : "'video'") AS mediaKind,
                \(frameColumn("textSource")) AS textSource,
                CASE
                    WHEN \(frameColumn("processingStatus", fallback: "2")) = 2
                        AND \(frameColumn("rewritePurpose")) IS NOT NULL THEN 'redacting'
                    WHEN \(frameColumn("processingStatus", fallback: "2")) IN (2, 7) THEN 'final'
                    WHEN \(frameColumn("processingStatus", fallback: "2")) IN (3, 8) THEN 'failed'
                    WHEN \(frameColumn("processingStatus", fallback: "2")) IN (5, 6) THEN 'redacting'
                    ELSE 'pending'
                END AS textStatus,
                \(frameColumn("displayID")) AS displayID,
                \(frameColumn("isFocused")) AS isFocused,
                \(frameColumn("isStarred", fallback: "0")) AS isStarred
            FROM main.frame AS f
            JOIN main.segment AS s ON s.id = f.segmentId AND s.bundleID IS s.bundleID
            WHERE 1 \(deletionFilter) \(hiddenFilter)
            """,
            """
            CREATE TEMP VIEW "\(inner.text)" AS
            SELECT ds.frameId AS frameId, c.c0 AS text, c.c1 AS otherText
            FROM main.doc_segment AS ds
            JOIN main.searchRanking_content AS c ON c.id = ds.docid AND c.c0 IS c.c0
            WHERE ds.frameId IS NOT NULL
            """,
            """
            CREATE TEMP VIEW "\(inner.apps)" AS
            SELECT
                s.bundleID AS appBundleID,
                \(AgentSQLAppNameFunction.name)(s.bundleID) AS appName,
                count(*) AS segmentCount,
                sum((SELECT count(*) FROM main.frame AS f WHERE f.segmentId = s.id)) AS frameCount,
                round(sum(max(s.endDate - s.startDate, 0)) / 1000.0, 1) AS activeSeconds,
                strftime(\(iso), min(s.startDate) / 1000.0, 'unixepoch') AS firstSeen,
                min(s.startDate) AS firstSeenMs,
                strftime(\(iso), max(s.endDate) / 1000.0, 'unixepoch') AS lastSeen,
                max(s.endDate) AS lastSeenMs
            FROM main.segment AS s
            \(segmentHiddenFilter)
            GROUP BY s.bundleID
            """,
            """
            CREATE TEMP VIEW agent_frames AS
            SELECT * FROM temp."\(inner.frames)"
            """,
            """
            CREATE TEMP VIEW agent_text AS
            SELECT
                fr.frameId AS frameId, fr.createdAt AS createdAt, fr.createdAtMs AS createdAtMs,
                fr.appBundleID AS appBundleID, fr.appName AS appName, fr.windowTitle AS windowTitle,
                fr.url AS url, fr.textSource AS textSource, tx.text AS text, tx.otherText AS otherText
            FROM temp."\(inner.frames)" AS fr
            JOIN temp."\(inner.text)" AS tx ON tx.frameId = fr.frameId
            """,
            """
            CREATE TEMP VIEW agent_apps AS
            SELECT * FROM temp."\(inner.apps)"
            """
        ]

        for sql in statements {
            var error: UnsafeMutablePointer<CChar>?
            defer { sqlite3_free(error) }
            guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
                let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                throw AgentSQLError.databaseUnavailable(message: inner.scrub(message))
            }
        }
    }

    private static func columnNames(db: OpaquePointer, table: String) throws -> Set<String> {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT name FROM pragma_table_info(?1, 'main')", -1, &statement, nil) == SQLITE_OK else {
            throw AgentSQLError.databaseUnavailable(message: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(statement, 1, table, -1, SQLITE_TRANSIENT)
        var names = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 0) {
                names.insert(String(cString: name))
            }
        }
        return names
    }
}

// MARK: - Inner views and authorizer

struct AgentSQLInnerViews: Sendable {
    let suffix: String
    var frames: String { "_agent_frames_\(suffix)" }
    var text: String { "_agent_text_\(suffix)" }
    var apps: String { "_agent_apps_\(suffix)" }
    var all: Set<String> { [frames, text, apps] }

    func scrub(_ message: String) -> String {
        message
            .replacingOccurrences(of: frames, with: "agent_frames")
            .replacingOccurrences(of: text, with: "agent_text")
            .replacingOccurrences(of: apps, with: "agent_apps")
            .replacingOccurrences(of: suffix, with: "")
    }
}

final class AgentSQLAuthorizer: @unchecked Sendable {
    /// Base-table columns the inner views read. "" is SQLite's marker for a table read without named columns.
    static let baseColumns: [String: Set<String>] = [
        "frame": [
            "", "id", "createdAt", "segmentId", "capture_trigger", "mediaKind", "textSource", "processingStatus",
            "displayID", "isFocused", "isStarred", "rewritePurpose"
        ],
        "segment": ["", "id", "bundleID", "startDate", "endDate", "windowName", "browserUrl"],
        "segment_tag": ["", "segmentId", "tagId"],
        "tag": ["", "id", "name"],
        "doc_segment": ["", "docid", "frameId"],
        "searchRanking_content": ["", "id", "c0", "c1"]
    ]

    /// SQL functions agents may not call even though the build may provide them.
    static let deniedFunctions: Set<String> = [
        "load_extension", "fts3_tokenizer", "fts5", "readfile", "writefile", "edit", "sqlite_dbpage",
        "sqlite_dbdata", "sqlite_dbptr", "sqlcipher_export"
    ]

    let innerViews: AgentSQLInnerViews
    private let innerNames: Set<String>
    private let publicNames = Set(AgentSQLEngine.viewNames)
    private let viewNamesLowercased: Set<String>
    /// Lowercased names of every table and view in the main and temp schemas, refreshed before each statement
    /// (under the engine lock, with the authorizer off). A FROM item by one of these names is a real table.
    var schemaNames: Set<String> = []

    init(innerViews: AgentSQLInnerViews) {
        self.innerViews = innerViews
        self.innerNames = innerViews.all
        self.viewNamesLowercased = Set((innerViews.all.union(AgentSQLEngine.viewNames)).map { $0.lowercased() })
    }

    /// Eponymous virtual tables whose size alone describes the library or its schema.
    private static func isDeniedTableFunction(_ name: String) -> Bool {
        name.hasPrefix("sqlite_") || name.hasPrefix("pragma_") || name == "dbstat"
    }

    func scrub(_ message: String) -> String {
        innerViews.scrub(message)
    }

    func authorize(
        action: Int32,
        first: String?,
        second: String?,
        database: String?,
        context: String?
    ) -> Int32 {
        switch action {
        case SQLITE_SELECT, SQLITE_RECURSIVE:
            return SQLITE_OK
        case SQLITE_FUNCTION:
            guard let name = second?.lowercased() else { return SQLITE_DENY }
            return Self.deniedFunctions.contains(name) || name.hasPrefix("sqlcipher") ? SQLITE_DENY : SQLITE_OK
        case SQLITE_READ:
            guard let table = first else { return SQLITE_DENY }
            let column = second ?? ""
            if column.isEmpty {
                // A FROM item no column is taken from, as in count(*) or EXISTS. SQLite reports it with the
                // name and schema as written: the views, a CTE or a table-valued function may be read this way,
                // a table or view of the library never (outside the inner views).
                let name = table.lowercased()
                if (database == nil || database == "temp"), viewNamesLowercased.contains(name) {
                    return SQLITE_OK
                }
                if database == "main", let context, innerNames.contains(context),
                   Self.baseColumns[table]?.contains("") == true {
                    return SQLITE_OK
                }
                guard database == nil, !schemaNames.contains(name), !Self.isDeniedTableFunction(name) else {
                    return SQLITE_DENY
                }
                return SQLITE_OK
            }
            guard let database else { return SQLITE_DENY }
            if database == "temp" {
                return publicNames.contains(table) || innerNames.contains(table) ? SQLITE_OK : SQLITE_DENY
            }
            guard database == "main",
                  let context, innerNames.contains(context),
                  let allowed = Self.baseColumns[table],
                  allowed.contains(column) else {
                return SQLITE_DENY
            }
            return SQLITE_OK
        default:
            return SQLITE_DENY
        }
    }
}

private let agentSQLAuthorizerCallback: @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    UnsafePointer<CChar>?, UnsafePointer<CChar>?
) -> Int32 = { context, action, first, second, database, trigger in
    guard let context else { return SQLITE_DENY }
    let authorizer = Unmanaged<AgentSQLAuthorizer>.fromOpaque(context).takeUnretainedValue()
    return authorizer.authorize(
        action: action,
        first: first.map { String(cString: $0) },
        second: second.map { String(cString: $0) },
        database: database.map { String(cString: $0) },
        context: trigger.map { String(cString: $0) }
    )
}

/// Monotonic deadline read by the progress handler; written only under the engine lock.
final class AgentSQLDeadline: @unchecked Sendable {
    var nanoseconds: UInt64 = .max
}

private let agentSQLProgressCallback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
    guard let context else { return 0 }
    let deadline = Unmanaged<AgentSQLDeadline>.fromOpaque(context).takeUnretainedValue().nanoseconds
    return DispatchTime.now().uptimeNanoseconds > deadline ? 1 : 0
}

// MARK: - App name function

/// `retrace_app_name(bundleID)`: display names for bundle IDs, resolved by the caller and memoized per connection.
final class AgentSQLAppNameFunction: @unchecked Sendable {
    static let name = "retrace_app_name"

    private let resolver: @Sendable (String) -> String
    private let lock = NSLock()
    private var cache: [String: String] = [:]

    init(resolver: @escaping @Sendable (String) -> String) {
        self.resolver = resolver
    }

    func resolve(_ bundleID: String) -> String {
        lock.lock()
        if let cached = cache[bundleID] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let resolved = resolver(bundleID)
        lock.lock()
        cache[bundleID] = resolved
        lock.unlock()
        return resolved
    }

    func register(on db: OpaquePointer) throws {
        let flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS
        let code = sqlite3_create_function_v2(
            db,
            Self.name,
            1,
            flags,
            Unmanaged.passUnretained(self).toOpaque(),
            { context, argc, argv in
                guard let context, argc == 1, let argv,
                      let userData = sqlite3_user_data(context) else { return }
                guard let raw = sqlite3_value_text(argv[0]) else {
                    sqlite3_result_null(context)
                    return
                }
                let function = Unmanaged<AgentSQLAppNameFunction>.fromOpaque(userData).takeUnretainedValue()
                let name = function.resolve(String(cString: raw))
                sqlite3_result_text(context, name, -1, SQLITE_TRANSIENT)
            },
            nil,
            nil,
            nil
        )
        guard code == SQLITE_OK else {
            throw AgentSQLError.databaseUnavailable(message: String(cString: sqlite3_errmsg(db)))
        }
    }
}

// MARK: - SQL text helpers

enum AgentSQLText {
    /// The first keyword after whitespace and comments, uppercased ("" when there is none).
    static func leadingKeyword(_ sql: String) -> String {
        let scalars = Array(sql.unicodeScalars)
        var index = skipTrivia(scalars, from: 0)
        var keyword = ""
        while index < scalars.count, CharacterSet.letters.contains(scalars[index]) {
            keyword.unicodeScalars.append(scalars[index])
            index += 1
        }
        return keyword.uppercased()
    }

    /// True when the text holds only whitespace, semicolons and comments.
    static func isOnlyTerminators(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            index = skipTrivia(scalars, from: index)
            guard index < scalars.count else { return true }
            guard scalars[index] == ";" else { return false }
            index += 1
        }
        return true
    }

    private static func skipTrivia(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
        var index = start
        while index < scalars.count {
            let scalar = scalars[index]
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                index += 1
            } else if scalar == "-", index + 1 < scalars.count, scalars[index + 1] == "-" {
                index += 2
                while index < scalars.count, scalars[index] != "\n" { index += 1 }
            } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                index += 2
                while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") { index += 1 }
                index = min(scalars.count, index + 2)
            } else {
                break
            }
        }
        return index
    }
}
