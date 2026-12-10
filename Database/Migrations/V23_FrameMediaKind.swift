import Foundation
import SQLCipher
import Shared

/// V23 Migration: where a frame's pixels live.
///
/// - `mediaKind`: `'video'` (a frame of `videoId`), `'still'` (one HEIC file at `stillPath`) or `'none'` (no pixels:
///   text-only recording, or pixels expired or purged). Existing rows are video frames, the column default.
/// - `stillPath`: the HEIC file relative to the storage root (`stills/YYYY-MM-DD/<frameID>.heic`), set once the
///   file is durably written and cleared when the frame is compacted into video or its pixels expire.
///
/// Additive and idempotent, so it applies cleanly on top of V20-V22 in any of their released forms.
struct V23_FrameMediaKind: Migration {
    let version = 23

    func migrate(db: OpaquePointer) async throws {
        Log.info("🖼️ Verifying V23 frame media kind columns...", category: .database)

        if try !hasColumn(db: db, table: "frame", column: "mediaKind") {
            try execute(db: db, sql: "ALTER TABLE frame ADD COLUMN mediaKind TEXT NOT NULL DEFAULT 'video';")
        }
        if try !hasColumn(db: db, table: "frame", column: "stillPath") {
            try execute(db: db, sql: "ALTER TABLE frame ADD COLUMN stillPath TEXT;")
        }

        // Compaction, pixel expiry and the storage cap walk still frames oldest first.
        try execute(
            db: db,
            sql: """
                CREATE INDEX IF NOT EXISTS idx_frame_still_createdat
                ON frame(createdAt)
                WHERE mediaKind = 'still';
                """
        )
        // Orphan sweeps and journaled deletions ask whether any frame still points at a file.
        try execute(
            db: db,
            sql: """
                CREATE INDEX IF NOT EXISTS idx_frame_still_path
                ON frame(stillPath)
                WHERE stillPath IS NOT NULL;
                """
        )

        Log.info("✅ V23 migration completed: frame.mediaKind and frame.stillPath verified", category: .database)
    }

    private func hasColumn(db: OpaquePointer, table: String, column: String) throws -> Bool {
        let sql = "PRAGMA table_info(\(table));"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.migrationFailed(
                version: version,
                underlying: "Failed to inspect table info: \(String(cString: sqlite3_errmsg(db)))"
            )
        }

        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1).map({ String(cString: $0) }), name == column {
                return true
            }
        }
        return false
    }

    private func execute(db: OpaquePointer, sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        if result != SQLITE_OK {
            let errorMessage = errorPointer.flatMap { String(cString: $0) } ?? "Unknown error"
            sqlite3_free(errorPointer)
            throw DatabaseError.migrationFailed(version: version, underlying: "SQL execution failed: \(errorMessage)")
        }
    }
}
