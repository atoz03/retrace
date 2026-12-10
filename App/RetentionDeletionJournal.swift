import Foundation
import Shared

/// Write intent before deleting the database row. A failed file removal can then
/// be retried after restart without losing track of the orphaned file.
///
/// Keys identify the file, not the row: the row is gone by the time a retry needs the file.
/// Age-based retention keys videos by their numeric segment file name; the storage cap keys
/// them by their path relative to the storage root. Pixel expiry, the storage cap and idle
/// compaction key still files by their path relative to the storage root as well.
///
/// The journal file is written durably (temporary file, `fsync`, `rename`, `fsync` of the folder),
/// so intent recorded before a file operation survives a crash that the operation itself survives.
struct RetentionJournal<Key: Codable & Hashable & Comparable & Sendable>: Sendable {
    let url: URL

    /// Records intent without processing it: the keys are handled by the next `process`.
    func record(_ keys: [Key]) throws {
        guard !keys.isEmpty else { return }
        try save(Set(try load()).union(keys))
    }

    /// The keys waiting to be processed.
    func pendingKeys() throws -> [Key] {
        try load().sorted()
    }

    /// Processes every pending key and `candidates`. `deleteDatabase` returns whether the file may go (false
    /// keeps the file and drops the key); `deleteFile` removes it and returns the bytes freed. A key that
    /// throws stays for the next run. Progress is saved every `saveEvery` keys and at the end: a crash
    /// in between repeats work for at most that many keys, which both closures must tolerate.
    func process(
        candidates: [Key],
        saveEvery: Int = 1,
        deleteDatabase: (Key) async throws -> Bool,
        deleteFile: (Key) async throws -> Int64
    ) async throws -> (deleted: Int, bytes: Int64) {
        var pending = Set(try load()).union(candidates)
        if pending.isEmpty { return (0, 0) }
        try save(pending)
        var deleted = 0
        var bytes: Int64 = 0
        var unsaved = 0
        for key in pending.sorted() {
            do {
                // A referenced or active file must not be deleted, even on retry.
                if try await deleteDatabase(key) {
                    bytes += try await deleteFile(key)
                    deleted += 1
                }
                pending.remove(key)
                unsaved += 1
                if unsaved >= max(1, saveEvery) {
                    try save(pending)
                    unsaved = 0
                }
            } catch {
                Log.warning("[Retention] Deferred file deletion for retry errorCode=\((error as NSError).code)", category: .app)
            }
        }
        if unsaved > 0 { try save(pending) }
        return (deleted, bytes)
    }

    private func load() throws -> [Key] {
        do { return try JSONDecoder().decode([Key].self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    private func save(_ pending: Set<Key>) throws {
        // A missing folder (an unmounted library) fails the save, so nothing is deleted without its record.
        try StillFrameCodec.writeAtomically(JSONEncoder().encode(pending.sorted()), to: url, createDirectory: false)
    }
}

/// The age-based retention journal, keyed by segment file name (`[Int64]` on disk).
typealias RetentionDeletionJournal = RetentionJournal<Int64>
