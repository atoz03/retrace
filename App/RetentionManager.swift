import Foundation
import Shared
import Database
import Storage
import Search

/// SQLITE_TRANSIENT constant - tells SQLite to make its own copy of the string
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Manages data retention policy enforcement
/// Periodically cleans up old frames, video segments, and related data based on user settings
/// Owner: APP integration
public actor RetentionManager {

    // MARK: - Properties

    private let database: DatabaseManager
    private let storage: StorageManager
    private let search: SearchManager

    private var cleanupInFlight: Task<RetentionCleanupResult, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var isRunning = false

    /// Interval between cleanup checks (default: 1 hour)
    private let cleanupInterval: TimeInterval = 3600

    /// Last cleanup timestamp for rate limiting
    private var lastCleanupTime: Date?

    /// Minimum interval between cleanups (10 minutes)
    private let minimumCleanupInterval: TimeInterval = 600

    // MARK: - Initialization

    public init(
        database: DatabaseManager,
        storage: StorageManager,
        search: SearchManager
    ) {
        self.database = database
        self.storage = storage
        self.search = search
    }

    // MARK: - Lifecycle

    /// Start the retention manager (runs cleanup periodically)
    public func start() async {
        guard !isRunning else {
            Log.warning("[RetentionManager] Already running", category: .app)
            return
        }

        isRunning = true
        Log.info("[RetentionManager] Started", category: .app)

        // Start periodic cleanup task (runs in background, doesn't block startup)
        cleanupTask = Task {
            // Run initial cleanup after a short delay to not block app startup
            try? await Task.sleep(for: .nanoseconds(Int64(5_000_000_000)), clock: .continuous) // 5 second delay

            if Task.isCancelled { return }
            await runCleanupIfNeeded()

            while !Task.isCancelled {
                // Wait for cleanup interval
                try? await Task.sleep(for: .seconds(cleanupInterval), clock: .continuous)

                if Task.isCancelled { break }

                await runCleanupIfNeeded()
            }
        }
    }

    /// Stop the retention manager
    public func stop() async {
        guard isRunning else { return }

        cleanupTask?.cancel()
        cleanupTask = nil
        isRunning = false

        Log.info("[RetentionManager] Stopped", category: .app)
    }

    // MARK: - Cleanup Logic

    /// Get the current retention policy from user settings
    /// Returns nil if retention is set to "Forever" (0 days)
    public nonisolated func getRetentionDays() -> Int? {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        let days = defaults.integer(forKey: "retentionDays")
        return days == 0 ? nil : days
    }

    /// Calculate the cutoff date based on retention settings
    /// Returns nil if retention is set to "Forever"
    public nonisolated func getCutoffDate() -> Date? {
        guard let retentionDays = getRetentionDays() else {
            return nil // Forever - no cleanup
        }

        let cutoffDate = Date().addingTimeInterval(-TimeInterval(retentionDays) * 86400)
        return cutoffDate
    }

    /// Get apps excluded from retention cleanup (data from these apps won't be deleted)
    /// NOTE: Exclusions are disabled - everything older than retention window gets deleted
    public nonisolated func getExcludedApps() -> Set<String> {
        // Exclusions disabled - always return empty set
        return []
        // Original code (commented out):
        // let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        // guard let appsString = defaults.string(forKey: "retentionExcludedApps"), !appsString.isEmpty else {
        //     return []
        // }
        // return Set(appsString.split(separator: ",").map { String($0) })
    }

    /// Get tag IDs excluded from retention cleanup (data with these tags won't be deleted)
    /// NOTE: Exclusions are disabled - everything older than retention window gets deleted
    public nonisolated func getExcludedTagIds() -> Set<Int64> {
        // Exclusions disabled - always return empty set
        return []
        // Original code (commented out):
        // let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        // guard let tagsString = defaults.string(forKey: "retentionExcludedTagIds"), !tagsString.isEmpty else {
        //     return []
        // }
        // return Set(tagsString.split(separator: ",").compactMap { Int64($0) })
    }

    /// Check if hidden items should be excluded from retention cleanup
    /// NOTE: Exclusions are disabled - everything older than retention window gets deleted (including hidden)
    public nonisolated func shouldExcludeHidden() -> Bool {
        // Exclusions disabled - never exclude hidden items
        return false
        // Original code (commented out):
        // let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        // return defaults.bool(forKey: "retentionExcludeHidden")
    }

    /// Run cleanup if enough time has passed since the last cleanup
    public func runCleanupIfNeeded() async {
        // Check if we've cleaned up recently
        if let lastCleanup = lastCleanupTime {
            let timeSinceLastCleanup = Date().timeIntervalSince(lastCleanup)
            if timeSinceLastCleanup < minimumCleanupInterval {
                Log.debug("[RetentionManager] Skipping cleanup - last cleanup was \(Int(timeSinceLastCleanup))s ago", category: .app)
                return
            }
        }

        await runCleanup()
    }

    /// Run the cleanup process
    @discardableResult
    public func runCleanup() async -> RetentionCleanupResult {
        if let cleanupInFlight { return await cleanupInFlight.value }
        let task = Task { await self.performCleanup() }
        cleanupInFlight = task
        let result = await task.value
        cleanupInFlight = nil
        return result
    }

    private func performCleanup() async -> RetentionCleanupResult {
        let root = await storage.getStorageDirectory()
        // A library on a drive that is not mounted is left alone: nothing may be written or deleted below a
        // missing mount point.
        guard AppPaths.isStorageVolumeAvailable(path: root.path) else {
            Log.warning("[RetentionManager] Storage volume unavailable - skipping cleanup", category: .app)
            return RetentionCleanupResult(
                deletedFrames: 0,
                deletedVideoSegments: 0,
                deletedAppSegments: 0,
                reclaimedBytes: 0,
                purgedPixelVideos: 0,
                purgedPixelBytes: 0,
                cutoffDate: getCutoffDate(),
                success: false,
                error: "storage volume unavailable"
            )
        }

        lastCleanupTime = Date()
        var result: RetentionCleanupResult
        if let cutoffDate = getCutoffDate() {
            result = await performAgeCleanup(cutoffDate: cutoffDate, root: root)
        } else {
            Log.debug("[RetentionManager] Retention set to Forever - no age-based cleanup", category: .app)
            result = RetentionCleanupResult(
                deletedFrames: 0,
                deletedVideoSegments: 0,
                deletedAppSegments: 0,
                reclaimedBytes: 0,
                purgedPixelVideos: 0,
                purgedPixelBytes: 0,
                cutoffDate: nil,
                success: true,
                error: nil
            )
        }

        // Pixel retention (default 30 days): older pixels go, text stays.
        if let expired = await expirePixels(root: root, days: getPixelRetentionDays(), textCutoff: getCutoffDate()) {
            result = result.addingPixelPurge(videos: expired.videos, bytes: expired.bytes, stills: expired.stills)
        }

        // The storage cap runs whatever the retention periods: it only removes pixels, never text.
        if let outcome = await enforceStorageCap(root: root) {
            result = result.addingPixelPurge(videos: outcome.purgedVideos, bytes: outcome.reclaimedBytes, stills: outcome.purgedStills)
        }

        // Still files no frame points at (text retention deleted their frames, or a crash interrupted a write).
        await sweepOrphanStills(root: root)

        // Return pages freed by deleted rows. A database still without incremental auto-vacuum is rebuilt once
        // (a full VACUUM, as before) only after a bulk delete.
        if result.deletedFrames > 0 || result.purgedPixelVideos > 0 || result.purgedPixelStills > 0 {
            let isBulk = result.deletedFrames > 1000 || result.deletedVideoSegments > 10
            do {
                try await database.reclaimFreePages(convertWithVacuum: isBulk)
            } catch {
                Log.warning("[RetentionManager] Could not reclaim free database pages: \(error.localizedDescription)", category: .app)
            }
        }
        return result
    }

    /// Deletes frames, sessions and videos older than the retention period.
    private func performAgeCleanup(cutoffDate: Date, root: URL) async -> RetentionCleanupResult {
        Log.info("[RetentionManager] Starting cleanup for data older than \(cutoffDate)", category: .app)

        // Get exclusions
        let excludedApps = getExcludedApps()
        let excludedTagIds = getExcludedTagIds()
        let excludeHidden = shouldExcludeHidden()

        if !excludedApps.isEmpty {
            Log.info("[RetentionManager] Excluding \(excludedApps.count) apps from cleanup", category: .app)
        }
        if !excludedTagIds.isEmpty {
            Log.info("[RetentionManager] Excluding \(excludedTagIds.count) tags from cleanup", category: .app)
        }
        if excludeHidden {
            Log.info("[RetentionManager] Excluding hidden items from cleanup", category: .app)
        }

        do {
            // Step 1: Get video segments that will be affected (for cleanup)
            let videoSegmentsToDelete = try await getVideoSegmentsOlderThan(cutoffDate, excludingApps: excludedApps, excludingTagIds: excludedTagIds, excludeHidden: excludeHidden)

            // Step 2: Delete frames from database (this cascades to FTS entries via triggers)
            let deletedFrameCount = try await deleteFrames(olderThan: cutoffDate, excludingApps: excludedApps, excludingTagIds: excludedTagIds, excludeHidden: excludeHidden)
            Log.info("[RetentionManager] Deleted \(deletedFrameCount) frames from database", category: .app)

            // Step 3: Delete old app segments (sessions)
            let deletedSegmentCount = try await deleteAppSegmentsOlderThan(cutoffDate, excludingApps: excludedApps, excludingTagIds: excludedTagIds, excludeHidden: excludeHidden)
            Log.info("[RetentionManager] Deleted \(deletedSegmentCount) app segments", category: .app)

            // Step 4: Delete orphaned video segments and their files. Candidates are segment file names, which
            // are not `video.id` values: the rows stored under each file name are looked up by path.
            let journal = RetentionDeletionJournal(url: root.appendingPathComponent("retention-pending-video-deletions.json"))
            let outcome = try await journal.process(
                candidates: videoSegmentsToDelete.map(\.value),
                deleteDatabase: { [database] fileID in
                    for videoID in try await database.videoIDs(forSegmentFileName: String(fileID)) {
                        guard try await database.deleteUnreferencedVideoSegment(id: VideoSegmentID(value: videoID)) else {
                            return false
                        }
                    }
                    return true
                },
                deleteFile: { [storage] id in
                    let videoID = VideoSegmentID(value: id)
                    let path: URL
                    do { path = try await storage.getSegmentPath(id: videoID) }
                    catch StorageError.fileNotFound { return 0 }
                    let values = try path.resourceValues(forKeys: [.fileSizeKey])
                    try await storage.deleteSegment(id: videoID)
                    return Int64(values.fileSize ?? 0)
                }
            )
            let reclaimedBytes = outcome.bytes
            let deletedVideoCount = outcome.deleted
            Log.info("[RetentionManager] Deleted \(deletedVideoCount) video segments, reclaimed \(formatBytes(reclaimedBytes))", category: .app)

            // Step 5: Clean up orphaned nodes (OCR data) for deleted frames
            let deletedNodesCount = deletedFrameCount > 0 ? try await cleanupOrphanedNodes() : 0
            if deletedNodesCount > 0 {
                Log.info("[RetentionManager] Cleaned up \(deletedNodesCount) orphaned OCR nodes", category: .app)
            }

            Log.info("[RetentionManager] Cleanup complete. Frames: \(deletedFrameCount), Videos: \(deletedVideoCount), Segments: \(deletedSegmentCount), Reclaimed: \(formatBytes(reclaimedBytes))", category: .app)

            return RetentionCleanupResult(
                deletedFrames: deletedFrameCount,
                deletedVideoSegments: deletedVideoCount,
                deletedAppSegments: deletedSegmentCount,
                reclaimedBytes: reclaimedBytes,
                purgedPixelVideos: 0,
                purgedPixelBytes: 0,
                cutoffDate: cutoffDate,
                success: true,
                error: nil
            )

        } catch {
            Log.error("[RetentionManager] Cleanup failed: \(error)", category: .app)
            return RetentionCleanupResult(
                deletedFrames: 0,
                deletedVideoSegments: 0,
                deletedAppSegments: 0,
                reclaimedBytes: 0,
                purgedPixelVideos: 0,
                purgedPixelBytes: 0,
                cutoffDate: cutoffDate,
                success: false,
                error: error.localizedDescription
            )
        }
    }

    // MARK: - Pixel Retention

    /// Days pixels are kept (`pixelRetentionDays`, default 30), or nil to keep them as long as text.
    public nonisolated func getPixelRetentionDays() -> Int? {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        return StorageMode.resolvedPixelRetentionDays(
            stored: defaults.object(forKey: StorageMode.pixelRetentionPreferenceKey) as? Int
        )
    }

    /// Database access for still frames, shared by pixel retention and the storage cap.
    private var stillOperations: StorageCapEnforcer.StillOperations {
        StorageCapEnforcer.StillOperations(
            candidates: { [database] cutoff, cursor, limit in
                try await database.stillPixelCandidates(capturedBefore: cutoff, after: cursor, limit: limit)
            },
            release: { [database] paths in
                try await database.releaseStillPixels(stillPaths: paths)
            },
            isReferenced: { [database] path in
                try await database.isStillPathReferenced(path)
            }
        )
    }

    private func clearVideoFrameCache(relativePath: String) async {
        let name = ((relativePath as NSString).lastPathComponent as NSString).deletingPathExtension
        if let segmentID = Int64(name) {
            await storage.clearFrameCache(for: VideoSegmentID(value: segmentID))
        }
    }

    /// Removes pixels captured before the pixel retention cutoff, video segments and still files alike, through
    /// the pixel purge journal. Frames keep their OCR, accessibility and search text. Only final frames lose
    /// pixels: one still waiting for OCR or a redaction keeps them until a later run. Nil when pixels are kept
    /// as long as text, or when expiry failed.
    func expirePixels(
        root: URL,
        days: Int?,
        textCutoff: Date?,
        now: Date = Date()
    ) async -> (videos: Int, stills: Int, bytes: Int64)? {
        guard let days else { return nil }
        var cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        // Text retention already deleted whole frames before its cutoff; pixels never outlive text.
        if let textCutoff, textCutoff > cutoff { cutoff = textCutoff }

        let enforcer = StorageCapEnforcer(storageRoot: root)
        let stills = stillOperations
        var expiredVideos = 0
        var expiredStills = 0
        var reclaimedBytes: Int64 = 0
        do {
            // Stills, oldest first, a batch at a time.
            var cursor: (createdAt: Date, frameID: Int64)?
            while true {
                let batch = try await database.stillPixelCandidates(capturedBefore: cutoff, after: cursor, limit: 500)
                guard let last = batch.last else { break }
                cursor = (last.createdAt, last.frameID)
                let purged = try await enforcer.purgePixels(
                    videoPaths: [],
                    stillPaths: batch.map(\.stillPath),
                    purgeDatabase: { [database] path in try await database.purgeVideoPixels(relativePath: path) },
                    stills: stills,
                    didDeleteFile: { [weak self] path in await self?.clearVideoFrameCache(relativePath: path) }
                )
                expiredVideos += purged.videos
                expiredStills += purged.stills
                reclaimedBytes += purged.bytes
                if batch.count < 500 { break }
            }

            // Videos whose every frame is older than the cutoff.
            var afterVideoID: Int64 = .min
            while true {
                let batch = try await database.expiredVideoCandidates(capturedBefore: cutoff, afterVideoID: afterVideoID, limit: 200)
                guard let last = batch.last else { break }
                afterVideoID = last.videoID
                let purged = try await enforcer.purgePixels(
                    videoPaths: batch.map(\.relativePath),
                    stillPaths: [],
                    purgeDatabase: { [database] path in try await database.purgeVideoPixels(relativePath: path) },
                    stills: stills,
                    didDeleteFile: { [weak self] path in await self?.clearVideoFrameCache(relativePath: path) }
                )
                expiredVideos += purged.videos
                expiredStills += purged.stills
                reclaimedBytes += purged.bytes
                if batch.count < 200 { break }
            }
        } catch {
            Log.error("[RetentionManager] Pixel retention failed: \(error)", category: .app)
            return nil
        }

        if expiredVideos + expiredStills > 0 {
            Log.info("[RetentionManager] Pixel retention (\(days) days): expired \(expiredStills) stills and \(expiredVideos) videos, reclaimed \(formatBytes(reclaimedBytes))", category: .app)
            let payload: [String: Any] = [
                "retentionDays": days,
                "expiredStills": expiredStills,
                "expiredVideos": expiredVideos,
                "reclaimedBytes": reclaimedBytes
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
               let metadata = String(data: data, encoding: .utf8) {
                try? await database.recordMetricEvent(metricType: .pixelRetentionExpired, metadata: metadata)
            }
        }
        return (expiredVideos, expiredStills, reclaimedBytes)
    }

    /// Grace period before an unreferenced still file is treated as an orphan: capture writes the file before it
    /// records the path, and recovery adopts files a crash left unrecorded.
    static let orphanStillGracePeriod: TimeInterval = 24 * 60 * 60

    /// Deletes still files no frame points at, older than the grace period. Files of frames still waiting for
    /// their path to be recorded are adopted by capture recovery instead and are left alone here.
    @discardableResult
    func sweepOrphanStills(root: URL, now: Date = Date()) async -> (files: Int, bytes: Int64) {
        let stillsURL = root.appendingPathComponent(StillFrameCodec.directoryName, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: stillsURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }

        var awaitingPath = Set<Int64>()
        do {
            awaitingPath = Set(try await database.unwrittenStillFrames(limit: 100_000).map(\.frameID))
        } catch {
            return (0, 0)
        }

        let newestOrphan = now.addingTimeInterval(-Self.orphanStillGracePeriod)
        var batch: [String] = []
        var removedFiles = 0
        var removedBytes: Int64 = 0

        func flush() async {
            guard !batch.isEmpty else { return }
            defer { batch.removeAll() }
            guard let referenced = try? await database.referencedStillPaths(among: batch) else { return }
            for relativePath in batch where !referenced.contains(relativePath) {
                guard let url = try? StillFrameCodec.fileURL(relativePath: relativePath, storageRoot: root),
                      let freed = try? StillFrameCodec.removeFile(at: url) else { continue }
                removedFiles += 1
                removedBytes += freed
            }
        }

        // `nextObject()`, not for-in: the enumerator's iterator is unavailable in async code.
        while let url = enumerator.nextObject() as? URL {
            guard StillFrameCodec.isStillPath(url.path),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < newestOrphan else { continue }
            if let frameID = Int64(url.deletingPathExtension().lastPathComponent), awaitingPath.contains(frameID) {
                continue
            }
            let relativePath = "\(StillFrameCodec.directoryName)/\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)"
            batch.append(relativePath)
            if batch.count >= 400 { await flush() }
        }
        await flush()
        if removedFiles > 0 {
            Log.info("[RetentionManager] Removed \(removedFiles) orphaned still files (\(formatBytes(removedBytes)))", category: .app)
        }
        return (removedFiles, removedBytes)
    }

    // MARK: - Storage Cap

    /// The storage cap in bytes (`maxStorageGB`, default 10 GB), or nil when it is turned off with 0.
    public nonisolated func getStorageCapBytes() -> Int64? {
        StorageCapEnforcer.capBytes(defaults: UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard)
    }

    /// Purges the oldest recordings' pixels while the library is over its cap. Nil when the cap is off or failed.
    private func enforceStorageCap(root: URL) async -> StorageCapEnforcer.Outcome? {
        guard let capBytes = getStorageCapBytes() else { return nil }
        let enforcer = StorageCapEnforcer(storageRoot: root)
        do {
            let outcome = try await enforcer.enforce(
                capBytes: capBytes,
                candidates: { [database] afterVideoID, limit in
                    try await database.pixelPurgeCandidates(afterVideoID: afterVideoID, limit: limit)
                },
                purgeDatabase: { [database] relativePath in
                    try await database.purgeVideoPixels(relativePath: relativePath)
                },
                didDeleteFile: { [weak self] relativePath in
                    await self?.clearVideoFrameCache(relativePath: relativePath)
                },
                stills: stillOperations
            )
            if outcome.kind != .withinCap {
                Log.info("[RetentionManager] Storage cap \(formatBytes(capBytes)) exceeded (\(formatBytes(outcome.usedBytes))): purged pixels of \(outcome.purgedVideos) videos and \(outcome.purgedStills) stills, reclaimed \(formatBytes(outcome.reclaimedBytes))", category: .app)
                if outcome.kind == .insufficient {
                    Log.warning("[RetentionManager] Still over the storage cap after purging every eligible video and still", category: .app)
                }
                await recordStorageCapMetric(outcome: outcome.kind.rawValue, capBytes: capBytes, usedBytes: outcome.usedBytes,
                                             purgedVideos: outcome.purgedVideos, reclaimedBytes: outcome.reclaimedBytes,
                                             purgedStills: outcome.purgedStills)
            }
            return outcome
        } catch {
            Log.error("[RetentionManager] Storage cap enforcement failed: \(error)", category: .app)
            await recordStorageCapMetric(outcome: "failed", capBytes: capBytes, usedBytes: nil, purgedVideos: 0, reclaimedBytes: 0)
            return nil
        }
    }

    private func recordStorageCapMetric(
        outcome: String,
        capBytes: Int64,
        usedBytes: Int64?,
        purgedVideos: Int,
        reclaimedBytes: Int64,
        purgedStills: Int = 0
    ) async {
        var payload: [String: Any] = [
            "outcome": outcome,
            "capGB": Double(capBytes) / 1_000_000_000,
            "purgedVideos": purgedVideos,
            "purgedStills": purgedStills,
            "reclaimedBytes": reclaimedBytes
        ]
        if let usedBytes { payload["usedBytes"] = usedBytes }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let metadata = String(data: data, encoding: .utf8) else { return }
        try? await database.recordMetricEvent(metricType: .storageCapEnforcement, metadata: metadata)
    }

    // MARK: - Private Helpers

    /// Get video segments that have no frames newer than the cutoff date, excluding protected segments
    private func getVideoSegmentsOlderThan(_ cutoffDate: Date, excludingApps: Set<String>, excludingTagIds: Set<Int64>, excludeHidden: Bool) async throws -> [VideoSegmentID] {
        // Video segments where all frames are older than cutoff
        // We use the storage cleanup method which checks file modification dates
        // Note: Storage-level cleanup doesn't know about app/tag exclusions, so we filter after
        let candidates = try await storage.cleanupOldSegments(olderThan: cutoffDate)

        // If no exclusions, return all candidates
        if excludingApps.isEmpty && excludingTagIds.isEmpty && !excludeHidden {
            return candidates
        }

        // Filter out segments that belong to excluded apps or have excluded tags
        var filtered: [VideoSegmentID] = []
        for videoSegmentId in candidates {
            let isExcluded = try await isVideoSegmentExcluded(videoSegmentId, excludingApps: excludingApps, excludingTagIds: excludingTagIds, excludeHidden: excludeHidden)
            if !isExcluded {
                filtered.append(videoSegmentId)
            }
        }

        return filtered
    }

    /// Check if a video segment should be excluded from cleanup
    private func isVideoSegmentExcluded(_ videoSegmentId: VideoSegmentID, excludingApps: Set<String>, excludingTagIds: Set<Int64>, excludeHidden: Bool) async throws -> Bool {
        guard let db = await database.getConnection() else {
            throw RetentionError.databaseNotConnected
        }

        // Check if any frame in this video segment belongs to an excluded app
        if !excludingApps.isEmpty {
            let placeholders = excludingApps.map { _ in "?" }.joined(separator: ", ")
            let appCheckSql = """
                SELECT 1 FROM frame f
                JOIN segment s ON f.segmentId = s.id
                WHERE f.videoId = ? AND s.bundleID IN (\(placeholders))
                LIMIT 1;
            """

            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }

            guard sqlite3_prepare_v2(db, appCheckSql, -1, &statement, nil) == SQLITE_OK else {
                throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }

            sqlite3_bind_int64(statement, 1, videoSegmentId.value)
            for (index, bundleID) in excludingApps.enumerated() {
                sqlite3_bind_text(statement, Int32(index + 2), bundleID, -1, SQLITE_TRANSIENT)
            }

            if sqlite3_step(statement) == SQLITE_ROW {
                return true // Found a frame from excluded app
            }
        }

        // Check if any segment associated with frames in this video segment has excluded tags
        if !excludingTagIds.isEmpty {
            let placeholders = excludingTagIds.map { _ in "?" }.joined(separator: ", ")
            let tagCheckSql = """
                SELECT 1 FROM frame f
                JOIN segment_tag st ON f.segmentId = st.segmentId
                WHERE f.videoId = ? AND st.tagId IN (\(placeholders))
                LIMIT 1;
            """

            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }

            guard sqlite3_prepare_v2(db, tagCheckSql, -1, &statement, nil) == SQLITE_OK else {
                throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }

            sqlite3_bind_int64(statement, 1, videoSegmentId.value)
            for (index, tagId) in excludingTagIds.enumerated() {
                sqlite3_bind_int64(statement, Int32(index + 2), tagId)
            }

            if sqlite3_step(statement) == SQLITE_ROW {
                return true // Found a frame with excluded tag
            }
        }

        // Check if any segment associated with frames in this video segment has the "hidden" tag
        if excludeHidden {
            let hiddenTagSql = """
                SELECT 1 FROM frame f
                JOIN segment_tag st ON f.segmentId = st.segmentId
                JOIN tag t ON st.tagId = t.id
                WHERE f.videoId = ? AND LOWER(t.name) = 'hidden'
                LIMIT 1;
            """

            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }

            guard sqlite3_prepare_v2(db, hiddenTagSql, -1, &statement, nil) == SQLITE_OK else {
                throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }

            sqlite3_bind_int64(statement, 1, videoSegmentId.value)

            if sqlite3_step(statement) == SQLITE_ROW {
                return true // Found a segment with hidden tag
            }
        }

        return false
    }

    /// Delete frames older than the cutoff date, excluding frames from protected apps/tags/hidden
    private func deleteFrames(olderThan cutoffDate: Date, excludingApps: Set<String>, excludingTagIds: Set<Int64>, excludeHidden: Bool) async throws -> Int {
        guard let db = await database.getConnection() else {
            throw RetentionError.databaseNotConnected
        }

        let cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000)

        // Build SQL with exclusions
        var conditions: [String] = ["f.createdAt < ?"]

        // Exclude frames from protected apps
        if !excludingApps.isEmpty {
            let placeholders = excludingApps.map { _ in "?" }.joined(separator: ", ")
            conditions.append("s.bundleID NOT IN (\(placeholders))")
        }

        // Exclude frames from segments with protected tags
        if !excludingTagIds.isEmpty {
            let placeholders = excludingTagIds.map { _ in "?" }.joined(separator: ", ")
            conditions.append("f.segmentId NOT IN (SELECT segmentId FROM segment_tag WHERE tagId IN (\(placeholders)))")
        }

        // Exclude segments tagged with the "hidden" tag (tag name = 'hidden')
        if excludeHidden {
            conditions.append("f.segmentId NOT IN (SELECT st.segmentId FROM segment_tag st JOIN tag t ON st.tagId = t.id WHERE LOWER(t.name) = 'hidden')")
        }

        let whereClause = conditions.joined(separator: " AND ")
        let sql = """
            DELETE FROM frame WHERE id IN (
                SELECT f.id FROM frame f
                JOIN segment s ON f.segmentId = s.id
                WHERE \(whereClause)
            );
        """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        // Bind all values
        var bindIndex: Int32 = 1
        sqlite3_bind_int64(statement, bindIndex, cutoffMs)
        bindIndex += 1

        for bundleID in excludingApps {
            sqlite3_bind_text(statement, bindIndex, bundleID, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        for tagId in excludingTagIds {
            sqlite3_bind_int64(statement, bindIndex, tagId)
            bindIndex += 1
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        return Int(sqlite3_changes(db))
    }

    /// Delete app segments (sessions) older than the cutoff date, excluding protected apps/tags/hidden
    private func deleteAppSegmentsOlderThan(_ cutoffDate: Date, excludingApps: Set<String>, excludingTagIds: Set<Int64>, excludeHidden: Bool) async throws -> Int {
        guard let db = await database.getConnection() else {
            throw RetentionError.databaseNotConnected
        }

        let cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000)

        // Build SQL with exclusions
        var conditions: [String] = ["endDate < ?"]

        // Exclude segments from protected apps
        if !excludingApps.isEmpty {
            let placeholders = excludingApps.map { _ in "?" }.joined(separator: ", ")
            conditions.append("bundleID NOT IN (\(placeholders))")
        }

        // Exclude segments with protected tags
        if !excludingTagIds.isEmpty {
            let placeholders = excludingTagIds.map { _ in "?" }.joined(separator: ", ")
            conditions.append("id NOT IN (SELECT segmentId FROM segment_tag WHERE tagId IN (\(placeholders)))")
        }

        // Exclude segments tagged with the "hidden" tag (tag name = 'hidden')
        if excludeHidden {
            conditions.append("id NOT IN (SELECT st.segmentId FROM segment_tag st JOIN tag t ON st.tagId = t.id WHERE LOWER(t.name) = 'hidden')")
        }

        let whereClause = conditions.joined(separator: " AND ")
        let sql = "DELETE FROM segment WHERE \(whereClause);"

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        // Bind all values
        var bindIndex: Int32 = 1
        sqlite3_bind_int64(statement, bindIndex, cutoffMs)
        bindIndex += 1

        for bundleID in excludingApps {
            sqlite3_bind_text(statement, bindIndex, bundleID, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        for tagId in excludingTagIds {
            sqlite3_bind_int64(statement, bindIndex, tagId)
            bindIndex += 1
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        return Int(sqlite3_changes(db))
    }

    /// Clean up OCR nodes that reference deleted frames
    private func cleanupOrphanedNodes() async throws -> Int {
        guard let db = await database.getConnection() else {
            throw RetentionError.databaseNotConnected
        }

        // Delete nodes where frameId doesn't exist in frame table
        let sql = """
            DELETE FROM node WHERE frameId NOT IN (SELECT id FROM frame);
        """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw RetentionError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        return Int(sqlite3_changes(db))
    }

    /// Format bytes into human-readable string
    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Supporting Types

/// Result of a retention cleanup operation
public struct RetentionCleanupResult: Sendable {
    public let deletedFrames: Int
    public let deletedVideoSegments: Int
    public let deletedAppSegments: Int
    public let reclaimedBytes: Int64
    /// Videos whose pixels pixel retention or the storage cap purged (their frames' text stays)
    public let purgedPixelVideos: Int
    public let purgedPixelBytes: Int64
    public let cutoffDate: Date?
    public let success: Bool
    public let error: String?
    /// Still files whose pixels pixel retention or the storage cap purged (their frames' text stays)
    public var purgedPixelStills: Int = 0

    func addingPixelPurge(videos: Int, bytes: Int64, stills: Int = 0) -> RetentionCleanupResult {
        RetentionCleanupResult(
            deletedFrames: deletedFrames,
            deletedVideoSegments: deletedVideoSegments,
            deletedAppSegments: deletedAppSegments,
            reclaimedBytes: reclaimedBytes,
            purgedPixelVideos: purgedPixelVideos + videos,
            purgedPixelBytes: purgedPixelBytes + bytes,
            cutoffDate: cutoffDate,
            success: success,
            error: error,
            purgedPixelStills: purgedPixelStills + stills
        )
    }
}

/// Retention manager errors
public enum RetentionError: Error {
    case databaseNotConnected
    case queryFailed(String)
}

// Need SQLite for direct queries
import SQLCipher
