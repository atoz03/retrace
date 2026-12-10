import Foundation
import SQLCipher
import Shared

/// A frame whose pixels are a HEIC still (`frame.mediaKind = 'still'`).
public struct StillFrameRecord: Sendable, Equatable {
    public let frameID: Int64
    public let createdAt: Date
    /// Relative to the storage root, for example `stills/2026-12-10/42.heic`.
    public let stillPath: String
    public let displayID: UInt32

    public init(frameID: Int64, createdAt: Date, stillPath: String, displayID: UInt32) {
        self.frameID = frameID
        self.createdAt = createdAt
        self.stillPath = stillPath
        self.displayID = displayID
    }
}

/// A video segment written by compaction, committed together with the frames it now holds.
public struct CompactedVideoRecord: Sendable, Equatable {
    public let relativePath: String
    public let width: Int
    public let height: Int
    public let fileSizeBytes: Int64
    public let displayID: UInt32
    /// Frames in video order: `frames[i]` is video frame index `i`, moved from the still at its `stillPath`.
    public let frames: [StillFrameRecord]

    public init(relativePath: String, width: Int, height: Int, fileSizeBytes: Int64, displayID: UInt32, frames: [StillFrameRecord]) {
        self.relativePath = relativePath
        self.width = width
        self.height = height
        self.fileSizeBytes = fileSizeBytes
        self.displayID = displayID
        self.frames = frames
    }
}

/// Still-frame bookkeeping: the hot HEIC tier, its compaction into video, and pixel expiry.
///
/// A frame is final when its OCR and any redaction rewrite are done: completed (2) without a pending rewrite,
/// failed (3) or rewrite completed (7). Only final frames lose or move their pixels; every change here is
/// conditional on the row still pointing at the file the caller saw, so concurrent work never loses pixels
/// that are still needed and never leaves a row pointing at a deleted file.
enum StillFrameQueries {
    static let finalFrame = """
        (f.processingStatus IN (2, 3, 7) AND NOT (f.processingStatus = 2 AND f.rewritePurpose IS NOT NULL))
        """

    // MARK: Capture

    /// Records the durably written still of a just-inserted frame and makes the frame readable (status 4 -> 0).
    static func setStillLocation(db: OpaquePointer, frameID: Int64, stillPath: String, encodedAt: Date) throws -> Bool {
        let sql = """
            UPDATE frame
            SET stillPath = ?, encodedAt = ?,
                processingStatus = CASE WHEN processingStatus = 4 THEN 0 ELSE processingStatus END
            WHERE id = ? AND mediaKind = 'still';
            """
        return try change(db: db, sql: sql) { statement in
            sqlite3_bind_text(statement, 1, stillPath, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(statement, 2, Schema.dateToTimestamp(encodedAt))
            sqlite3_bind_int64(statement, 3, frameID)
        } > 0
    }

    /// Makes a just-inserted frame without pixels (text-only recording) readable for OCR (status 4 -> 0).
    static func markTextOnlyFrameReadable(db: OpaquePointer, frameID: Int64, at date: Date) throws {
        let sql = """
            UPDATE frame SET encodedAt = ?, processingStatus = 0
            WHERE id = ? AND mediaKind = 'none' AND processingStatus = 4;
            """
        _ = try change(db: db, sql: sql) { statement in
            sqlite3_bind_int64(statement, 1, Schema.dateToTimestamp(date))
            sqlite3_bind_int64(statement, 2, frameID)
        }
    }

    /// The frame has no pixels (a still that could not be written, or whose file is gone). Its text stays.
    static func markPixelsUnavailable(db: OpaquePointer, frameID: Int64) throws {
        let sql = "UPDATE frame SET mediaKind = 'none', stillPath = NULL WHERE id = ? AND mediaKind = 'still';"
        _ = try change(db: db, sql: sql) { sqlite3_bind_int64($0, 1, frameID) }
    }

    // MARK: Recovery

    /// Still frames whose file was never recorded (a crash between inserting the row and writing the file).
    static func unwrittenStillFrames(db: OpaquePointer, limit: Int) throws -> [(frameID: Int64, createdAt: Date, processingStatus: Int)] {
        let sql = """
            SELECT id, createdAt, processingStatus FROM frame
            WHERE mediaKind = 'still' AND stillPath IS NULL
            ORDER BY id ASC LIMIT ?;
            """
        var rows: [(Int64, Date, Int)] = []
        try query(db: db, sql: sql, bind: { sqlite3_bind_int($0, 1, Int32(clamping: limit)) }) { statement in
            rows.append((sqlite3_column_int64(statement, 0),
                         Schema.timestampToDate(sqlite3_column_int64(statement, 1)),
                         Int(sqlite3_column_int(statement, 2))))
        }
        return rows.map { (frameID: $0.0, createdAt: $0.1, processingStatus: $0.2) }
    }

    /// Frames without pixels still waiting to become readable (status 4): text-only captures, or stills whose
    /// file never reached disk, interrupted before OCR was queued.
    static func textOnlyFramesLeftUnreadable(db: OpaquePointer, limit: Int) throws -> [Int64] {
        let sql = """
            SELECT id FROM frame
            WHERE mediaKind = 'none' AND processingStatus = 4
            ORDER BY id ASC LIMIT ?;
            """
        var ids: [Int64] = []
        try query(db: db, sql: sql, bind: { sqlite3_bind_int($0, 1, Int32(clamping: limit)) }) { statement in
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// Whether the frame's OCR and any redaction rewrite are done.
    static func isFrameFinal(db: OpaquePointer, frameID: Int64) throws -> Bool {
        var final = false
        try query(db: db, sql: "SELECT 1 FROM frame f WHERE f.id = ? AND \(finalFrame);", bind: {
            sqlite3_bind_int64($0, 1, frameID)
        }) { _ in final = true }
        return final
    }

    /// Whether any frame still points at a still file.
    static func isStillPathReferenced(db: OpaquePointer, stillPath: String) throws -> Bool {
        var found = false
        try query(db: db, sql: "SELECT 1 FROM frame WHERE stillPath = ? LIMIT 1;", bind: {
            sqlite3_bind_text($0, 1, stillPath, -1, SQLITE_TRANSIENT)
        }) { _ in found = true }
        return found
    }

    /// Which of `stillPaths` some frame still points at.
    static func referencedStillPaths(db: OpaquePointer, among stillPaths: [String]) throws -> Set<String> {
        var referenced: Set<String> = []
        for chunk in stride(from: 0, to: stillPaths.count, by: 400).map({ Array(stillPaths[$0..<min($0 + 400, stillPaths.count)]) }) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            try query(db: db, sql: "SELECT stillPath FROM frame WHERE stillPath IN (\(placeholders));", bind: { statement in
                for (index, path) in chunk.enumerated() {
                    sqlite3_bind_text(statement, Int32(index + 1), path, -1, SQLITE_TRANSIENT)
                }
            }) { statement in
                if let text = sqlite3_column_text(statement, 0) { referenced.insert(String(cString: text)) }
            }
        }
        return referenced
    }

    /// Still files of the given frames (for deleting them with the frames).
    static func stillPaths(db: OpaquePointer, frameIDs: [Int64]) throws -> [String] {
        var paths: [String] = []
        for chunk in stride(from: 0, to: frameIDs.count, by: 400).map({ Array(frameIDs[$0..<min($0 + 400, frameIDs.count)]) }) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            try query(db: db, sql: "SELECT stillPath FROM frame WHERE stillPath IS NOT NULL AND id IN (\(placeholders));", bind: { statement in
                for (index, frameID) in chunk.enumerated() {
                    sqlite3_bind_int64(statement, Int32(index + 1), frameID)
                }
            }) { statement in
                if let text = sqlite3_column_text(statement, 0) { paths.append(String(cString: text)) }
            }
        }
        return paths
    }

    /// Still files of frames captured after `date`.
    static func stillPaths(db: OpaquePointer, capturedAfter date: Date) throws -> [String] {
        var paths: [String] = []
        try query(db: db, sql: "SELECT stillPath FROM frame WHERE stillPath IS NOT NULL AND createdAt > ?;", bind: {
            sqlite3_bind_int64($0, 1, Schema.dateToTimestamp(date))
        }) { statement in
            if let text = sqlite3_column_text(statement, 0) { paths.append(String(cString: text)) }
        }
        return paths
    }

    /// Whether a `video` row is stored at a path relative to the storage root.
    static func videoExists(db: OpaquePointer, relativePath: String) throws -> Bool {
        var found = false
        try query(db: db, sql: "SELECT 1 FROM video WHERE path = ? LIMIT 1;", bind: {
            sqlite3_bind_text($0, 1, relativePath, -1, SQLITE_TRANSIENT)
        }) { _ in found = true }
        return found
    }

    // MARK: Compaction

    /// Final still frames captured before `cutoff`, oldest first.
    static func compactionCandidates(db: OpaquePointer, capturedBefore cutoff: Date, limit: Int) throws -> [StillFrameRecord] {
        let sql = """
            SELECT f.id, f.createdAt, f.stillPath, f.displayID FROM frame f
            WHERE f.mediaKind = 'still' AND f.stillPath IS NOT NULL AND f.createdAt < ? AND \(finalFrame)
            ORDER BY f.createdAt ASC, f.id ASC
            LIMIT ?;
            """
        return try records(db: db, sql: sql) { statement in
            sqlite3_bind_int64(statement, 1, Schema.dateToTimestamp(cutoff))
            sqlite3_bind_int(statement, 2, Int32(clamping: limit))
        }
    }

    /// Inserts the compacted video and moves its frames from their stills into it, in one transaction.
    /// Every frame must still be a final still at the path that was encoded; otherwise nothing changes and
    /// nil is returned (the new video file must then be discarded and the stills stay).
    static func commitCompaction(db: OpaquePointer, video: CompactedVideoRecord) throws -> Int64? {
        try execute(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let insert = """
                INSERT INTO video (height, width, path, fileSize, frameRate, processingState, displayID, frameCount)
                VALUES (?, ?, ?, ?, 30.0, 0, ?, ?);
                """
            _ = try change(db: db, sql: insert) { statement in
                sqlite3_bind_int(statement, 1, Int32(video.height))
                sqlite3_bind_int(statement, 2, Int32(video.width))
                sqlite3_bind_text(statement, 3, video.relativePath, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(statement, 4, video.fileSizeBytes)
                sqlite3_bind_int(statement, 5, Int32(bitPattern: video.displayID))
                sqlite3_bind_int(statement, 6, Int32(video.frames.count))
            }
            let videoID = sqlite3_last_insert_rowid(db)

            let move = """
                UPDATE frame
                SET mediaKind = 'video', videoId = ?, videoFrameIndex = ?, stillPath = NULL
                WHERE id = ? AND mediaKind = 'still' AND stillPath = ?
                  AND id IN (SELECT f.id FROM frame f WHERE f.id = ? AND \(finalFrame));
                """
            for (index, frame) in video.frames.enumerated() {
                let changed = try change(db: db, sql: move) { statement in
                    sqlite3_bind_int64(statement, 1, videoID)
                    sqlite3_bind_int(statement, 2, Int32(index))
                    sqlite3_bind_int64(statement, 3, frame.frameID)
                    sqlite3_bind_text(statement, 4, frame.stillPath, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(statement, 5, frame.frameID)
                }
                guard changed == 1 else {
                    try execute(db: db, sql: "ROLLBACK;")
                    return nil
                }
            }
            try execute(db: db, sql: "COMMIT;")
            return videoID
        } catch {
            try? execute(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    // MARK: Pixel expiry and the storage cap

    /// Final still frames captured before `cutoff`, oldest first, after (`createdAt`, `id`) of the last one seen.
    static func stillPixelCandidates(
        db: OpaquePointer,
        capturedBefore cutoff: Date,
        after cursor: (createdAt: Date, frameID: Int64)?,
        limit: Int
    ) throws -> [StillFrameRecord] {
        let sql = """
            SELECT f.id, f.createdAt, f.stillPath, f.displayID FROM frame f
            WHERE f.mediaKind = 'still' AND f.stillPath IS NOT NULL AND f.createdAt < ? AND \(finalFrame)
              AND (f.createdAt > ? OR (f.createdAt = ? AND f.id > ?))
            ORDER BY f.createdAt ASC, f.id ASC
            LIMIT ?;
            """
        let afterMs = cursor.map { Schema.dateToTimestamp($0.createdAt) } ?? Int64.min
        return try records(db: db, sql: sql) { statement in
            sqlite3_bind_int64(statement, 1, Schema.dateToTimestamp(cutoff))
            sqlite3_bind_int64(statement, 2, afterMs)
            sqlite3_bind_int64(statement, 3, afterMs)
            sqlite3_bind_int64(statement, 4, cursor?.frameID ?? Int64.min)
            sqlite3_bind_int(statement, 5, Int32(clamping: limit))
        }
    }

    /// Drops the frames' references to still files (their text stays) for every final frame still pointing at
    /// one of `stillPaths`. Returns the paths that may be deleted: no frame points at them any more. A path a
    /// frame still needs (OCR or a redaction not final) is not returned and its file must stay.
    static func releaseStillPixels(db: OpaquePointer, stillPaths: [String]) throws -> Set<String> {
        guard !stillPaths.isEmpty else { return [] }
        try execute(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let sql = """
                UPDATE frame SET mediaKind = 'none', stillPath = NULL
                WHERE stillPath = ? AND id IN (SELECT f.id FROM frame f WHERE f.stillPath = ? AND \(finalFrame));
                """
            for path in stillPaths {
                _ = try change(db: db, sql: sql) { statement in
                    sqlite3_bind_text(statement, 1, path, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 2, path, -1, SQLITE_TRANSIENT)
                }
            }
            let stillReferenced = try referencedStillPaths(db: db, among: stillPaths)
            try execute(db: db, sql: "COMMIT;")
            return Set(stillPaths).subtracting(stillReferenced)
        } catch {
            try? execute(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Finalized videos after `afterVideoID` whose frames were all captured before `cutoff` and are all final.
    static func expiredVideoCandidates(
        db: OpaquePointer,
        capturedBefore cutoff: Date,
        afterVideoID: Int64,
        limit: Int
    ) throws -> [VideoPixelPurgeCandidate] {
        let sql = """
            SELECT v.id, v.path FROM video v
            WHERE v.id > ?1 AND v.processingState = 0
              AND EXISTS (SELECT 1 FROM frame f WHERE f.videoId = v.id AND f.createdAt < ?2)
              AND NOT EXISTS (
                  SELECT 1 FROM frame f WHERE f.videoId = v.id AND (f.createdAt >= ?2 OR NOT \(finalFrame))
              )
            ORDER BY v.id ASC
            LIMIT ?3;
            """
        var candidates: [VideoPixelPurgeCandidate] = []
        try query(db: db, sql: sql, bind: { statement in
            sqlite3_bind_int64(statement, 1, afterVideoID)
            sqlite3_bind_int64(statement, 2, Schema.dateToTimestamp(cutoff))
            sqlite3_bind_int(statement, 3, Int32(clamping: limit))
        }) { statement in
            guard let path = sqlite3_column_text(statement, 1).map({ String(cString: $0) }) else { return }
            candidates.append(VideoPixelPurgeCandidate(videoID: sqlite3_column_int64(statement, 0), relativePath: path))
        }
        return candidates
    }

    // MARK: Helpers

    private static func records(db: OpaquePointer, sql: String, bind: (OpaquePointer) -> Void) throws -> [StillFrameRecord] {
        var rows: [StillFrameRecord] = []
        try query(db: db, sql: sql, bind: bind) { statement in
            guard let path = sqlite3_column_text(statement, 2).map({ String(cString: $0) }) else { return }
            rows.append(StillFrameRecord(
                frameID: sqlite3_column_int64(statement, 0),
                createdAt: Schema.timestampToDate(sqlite3_column_int64(statement, 1)),
                stillPath: path,
                displayID: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 3))
            ))
        }
        return rows
    }

    private static func query(
        db: OpaquePointer,
        sql: String,
        bind: (OpaquePointer) -> Void,
        row: (OpaquePointer) -> Void
    ) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let prepared = statement else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        bind(prepared)
        while try SQLiteReadStep.next(prepared) == SQLITE_ROW {
            row(prepared)
        }
    }

    @discardableResult
    private static func change(db: OpaquePointer, sql: String, bind: (OpaquePointer) -> Void) throws -> Int {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let prepared = statement else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        bind(prepared)
        guard sqlite3_step(prepared) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    private static func execute(db: OpaquePointer, sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }
}
