import Foundation
import SQLCipher
import Shared

/// A finalized recording whose pixels the storage cap may purge.
public struct VideoPixelPurgeCandidate: Sendable, Equatable {
    /// `video.id`
    public let videoID: Int64
    /// `video.path`, relative to the storage root (for example `chunks/202612/09/1765296000000`)
    public let relativePath: String
    /// When its oldest frame was captured (nil when unknown), to purge videos and stills oldest first.
    public let capturedAt: Date?

    public init(videoID: Int64, relativePath: String, capturedAt: Date? = nil) {
        self.videoID = videoID
        self.relativePath = relativePath
        self.capturedAt = capturedAt
    }
}

/// Storage-cap queries: which recordings' pixels may go, and removing them while their text stays.
///
/// Purging a recording's pixels deletes its `video` row and unlinks its frames (`videoId` and `videoFrameIndex`
/// become NULL). Frames keep their OCR nodes, search entries, tags and comments. A frame without a video is a
/// state the app already handles: user deletion removes such frames directly instead of rewriting a video.
enum StorageCapQueries {
    /// A frame that may still need its video: OCR not finished (anything but completed 2, failed 3 or
    /// redaction rewrite completed 7), or completed but with a rewrite still waiting.
    private static let frameStillNeedsVideo = """
        (COALESCE(f.processingStatus, 0) NOT IN (2, 3, 7)
         OR (f.processingStatus = 2 AND f.rewritePurpose IS NOT NULL))
        """

    /// Finalized videos after `afterVideoID`, oldest first, whose frames are all final.
    static func purgeCandidates(db: OpaquePointer, afterVideoID: Int64, limit: Int) throws -> [VideoPixelPurgeCandidate] {
        let sql = """
            SELECT v.id, v.path, (SELECT MIN(f.createdAt) FROM frame f WHERE f.videoId = v.id)
            FROM video v
            WHERE v.id > ?
              AND v.processingState = 0
              AND NOT EXISTS (
                  SELECT 1 FROM frame f
                  WHERE f.videoId = v.id AND \(frameStillNeedsVideo)
              )
            ORDER BY v.id ASC
            LIMIT ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, afterVideoID)
        sqlite3_bind_int(statement, 2, Int32(clamping: max(1, limit)))

        var candidates: [VideoPixelPurgeCandidate] = []
        while try SQLiteReadStep.next(statement) == SQLITE_ROW {
            guard let path = sqlite3_column_text(statement, 1).map({ String(cString: $0) }) else { continue }
            let capturedAt = sqlite3_column_type(statement, 2) == SQLITE_NULL
                ? nil
                : Schema.timestampToDate(sqlite3_column_int64(statement, 2))
            candidates.append(VideoPixelPurgeCandidate(
                videoID: sqlite3_column_int64(statement, 0),
                relativePath: path,
                capturedAt: capturedAt
            ))
        }
        return candidates
    }

    /// Unlinks the frames of the video stored at `relativePath` and deletes its row, in one transaction, but only
    /// while the video is still finalized and every frame in it is final. Returns false, changing nothing, when
    /// it is not (the file must then stay). A path with no video row returns true: an interrupted purge already
    /// removed the row, and its file can still go.
    static func purge(db: OpaquePointer, relativePath: String) throws -> Bool {
        try execute(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            var videoIDs: [Int64] = []
            var eligible = true
            do {
                let sql = """
                    SELECT v.id,
                           v.processingState = 0 AND NOT EXISTS (
                               SELECT 1 FROM frame f WHERE f.videoId = v.id AND \(frameStillNeedsVideo)
                           )
                    FROM video v
                    WHERE v.path = ?;
                    """
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
                }
                sqlite3_bind_text(statement, 1, relativePath, -1, SQLITE_TRANSIENT)
                while try SQLiteReadStep.next(statement) == SQLITE_ROW {
                    videoIDs.append(sqlite3_column_int64(statement, 0))
                    if sqlite3_column_int(statement, 1) == 0 { eligible = false }
                }
            }

            guard eligible else {
                try execute(db: db, sql: "ROLLBACK;")
                return false
            }

            for videoID in videoIDs {
                // Unlinked explicitly rather than through the foreign key, which needs foreign_keys=ON.
                try run(db: db, sql: "UPDATE frame SET videoId = NULL, videoFrameIndex = NULL, mediaKind = 'none' WHERE videoId = ?;", videoID: videoID)
                try run(db: db, sql: "DELETE FROM video WHERE id = ?;", videoID: videoID)
            }
            try execute(db: db, sql: "COMMIT;")
            return true
        } catch {
            try? execute(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// `video.id`s of the rows stored under a segment file name (with or without an `.mp4` extension). Segment
    /// file names are timestamp IDs, unrelated to the autoincrement `video.id`.
    static func videoIDs(db: OpaquePointer, segmentFileName name: String) throws -> [Int64] {
        let sql = """
            SELECT id FROM video
            WHERE path = ?1 OR path = ?1 || '.mp4'
               OR path LIKE '%/' || ?1 OR path LIKE '%/' || ?1 || '.mp4';
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(statement, 1, name, -1, SQLITE_TRANSIENT)
        var ids: [Int64] = []
        while try SQLiteReadStep.next(statement) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    private static func run(db: OpaquePointer, sql: String, videoID: Int64) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, videoID)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func execute(db: OpaquePointer, sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }
}
