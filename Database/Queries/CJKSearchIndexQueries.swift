import Foundation
import SQLCipher
import Shared

/// Auxiliary, idempotent schema for the `cjk` bigram column of `searchRanking`
/// (see `CJKSearchText`). Independent of numbered migrations, like the other
/// `ensureSchema` steps, so upstream migration numbers stay free.
///
/// FTS5 cannot add a column, so a library from an earlier version is rebuilt once:
/// a four-column table is filled from the old one (same rowids, same tokenizer,
/// shadow text computed in SQLite through a temporary function) and swapped in
/// within one savepoint. A failure rolls back and leaves the old table in place.
enum CJKSearchIndexQueries {
    static let functionName = "retrace_cjk_index"

    static func ensureSchema(db: OpaquePointer) throws {
        let columns = try ftsColumns(db: db)
        guard !columns.isEmpty, !columns.contains(CJKSearchText.columnName) else { return }
        guard columns == ["text", "otherText", "title"] else {
            throw DatabaseError.queryFailed(query: "searchRanking columns",
                underlying: "Unexpected searchRanking columns \(columns.count); CJK column not added")
        }
        let tokenize = try tokenizeClause(db: db) ?? "tokenize = 'unicode61'"
        let start = Date()
        try execute(db, "SAVEPOINT retrace_cjk_index;")
        do {
            try registerIndexFunction(db: db)
            defer { unregisterIndexFunction(db: db) }
            try execute(db, "DROP TABLE IF EXISTS searchRanking_cjk_new;")
            try execute(db, """
                CREATE VIRTUAL TABLE searchRanking_cjk_new USING fts5(
                    text,
                    otherText,
                    title,
                    cjk,
                    \(tokenize)
                );
                """)
            try execute(db, """
                INSERT INTO searchRanking_cjk_new(rowid, text, otherText, title, cjk)
                SELECT rowid, text, otherText, title, \(functionName)(text, otherText) FROM searchRanking;
                """)
            try execute(db, "DROP TABLE searchRanking;")
            try execute(db, "ALTER TABLE searchRanking_cjk_new RENAME TO searchRanking;")
            try execute(db, "RELEASE retrace_cjk_index;")
        } catch {
            sqlite3_exec(db, "ROLLBACK TO retrace_cjk_index; RELEASE retrace_cjk_index;", nil, nil, nil)
            Log.error("[CJKSearchIndex] Adding the CJK search column failed; keeping the existing index",
                category: .database, error: error)
            throw error
        }
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        Log.info("[CJKSearchIndex] Added CJK bigram search column in \(elapsedMs) ms", category: .database)
    }

    /// Shadow text for an insert or update; nil when the text has no CJK.
    static func shadowText(mainText: String?, otherText: String?) -> String? {
        let text = CJKSearchText.indexText(for: [mainText, otherText])
        return text.isEmpty ? nil : text
    }

    static func hasCJKColumn(db: OpaquePointer) -> Bool {
        (try? ftsColumns(db: db).contains(CJKSearchText.columnName)) ?? false
    }

    // MARK: - Helpers

    private static func ftsColumns(db: OpaquePointer) throws -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(searchRanking);", -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: "PRAGMA table_info(searchRanking)",
                underlying: String(cString: sqlite3_errmsg(db)))
        }
        var columns: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1) { columns.append(String(cString: name)) }
        }
        return columns
    }

    /// Reuses the existing table's tokenizer so Latin tokenization is unchanged.
    private static func tokenizeClause(db: OpaquePointer) throws -> String? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'searchRanking';"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else { return nil }
        let create = String(cString: raw)
        guard let range = create.range(of: #"tokenize\s*=\s*('(?:[^']|'')*'|"[^"]*"|[A-Za-z0-9_]+)"#,
                                       options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(create[range])
    }

    private static func registerIndexFunction(db: OpaquePointer) throws {
        let function: @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void = {
            context, count, values in
            var texts: [String?] = []
            var mayContainCJK = false
            if let values {
                for index in 0..<Int(count) {
                    guard let pointer = sqlite3_value_text(values[index]) else { texts.append(nil); continue }
                    let bytes = UnsafeBufferPointer(start: pointer, count: Int(sqlite3_value_bytes(values[index])))
                    guard CJKSearchText.mayContainCJK(utf8: bytes) else { texts.append(nil); continue }
                    mayContainCJK = true
                    texts.append(String(decoding: bytes, as: UTF8.self))
                }
            }
            let shadow = mayContainCJK ? CJKSearchText.indexText(for: texts) : ""
            if shadow.isEmpty {
                sqlite3_result_null(context)
            } else {
                sqlite3_result_text(context, shadow, -1, SQLITE_TRANSIENT)
            }
        }
        let rc = sqlite3_create_function_v2(db, functionName, 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                                            nil, function, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: functionName, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func unregisterIndexFunction(db: OpaquePointer) {
        sqlite3_create_function_v2(db, functionName, 2, SQLITE_UTF8, nil, nil, nil, nil, nil)
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(error) }
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: error.map { String(cString: $0) } ?? "unknown")
        }
    }
}
