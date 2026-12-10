import CoreGraphics
import Foundation
import Shared
import Database
import Storage

/// What one compaction pass did (counts only; also the `still_compaction` daily metric).
public struct StillCompactionResult: Sendable, Equatable {
    public enum Outcome: String, Sendable {
        /// No final still older than the hot window.
        case nothingToDo = "nothing_to_do"
        case compacted
        /// Stopped early: the user came back, power changed, or the drive went away.
        case interrupted
        /// Every group failed.
        case failed
    }

    public var outcome: Outcome = .nothingToDo
    public var videos = 0
    public var frames = 0
    /// HEIC bytes deleted after their frames moved into video.
    public var stillBytes: Int64 = 0
    /// Bytes of the videos that replaced them.
    public var videoBytes: Int64 = 0
    /// Groups not compacted (encode failed, or a frame changed before the commit).
    public var skippedGroups = 0
    /// Stills whose file was missing; their frames keep only their text.
    public var missingStills = 0
}

/// Idle compaction for the hybrid storage mode. Final still frames (OCR and redaction done) older than the hot
/// window are re-encoded, up to 150 at a time per display and pixel size, into 1x HEVC videos at an explicit
/// bitrate; their HEIC files are then deleted. Frame `i` of a video is the `i`-th still, oldest first.
///
/// Crash safety, for each video:
/// 1. encode into `temp/compaction-<id>.mp4` (a crash leaves only that temp file; the next pass removes it);
/// 2. record the final `chunks/` path in the video journal, then move the file there durably;
/// 3. record the HEIC paths in the still journal;
/// 4. one SQLite transaction inserts the video row and moves the frames into it, only while every frame is
///    still a final still at the encoded path;
/// 5. settle the video journal: a path with a video row stays, one without (commit failed or never ran) goes;
/// 6. settle the still journal: a HEIC no frame points at any more goes.
/// Every pass settles both journals first, so a crash at any step ends with either the stills or the video
/// referenced and on disk, and no unreferenced file left behind.
public actor StillCompactor {
    public static let videoJournalFileName = "compaction-pending-videos.json"
    public static let stillJournalFileName = "compaction-pending-stills.json"
    public static let framesPerVideo = 150
    /// How often the scheduler checks whether the Mac is idle.
    static let checkInterval: Duration = .seconds(300)

    private let database: DatabaseManager
    private let storage: StorageManager
    private let modeProvider: @Sendable () -> StorageMode
    private var schedulerTask: Task<Void, Never>?
    private var passInFlight = false

    public init(
        database: DatabaseManager,
        storage: StorageManager,
        modeProvider: @escaping @Sendable () -> StorageMode = {
            StorageMode.resolved(
                storedMode: (UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard)
                    .string(forKey: StorageMode.preferenceKey)
            )
        }
    ) {
        self.database = database
        self.storage = storage
        self.modeProvider = modeProvider
    }

    // MARK: Scheduling

    /// Seconds since the last keyboard, mouse or trackpad input in this login session.
    public nonisolated static func secondsSinceLastInput() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Whether a pass may start (or continue): hybrid mode, idle long enough, on AC power, library mounted.
    public nonisolated static func shouldCompact(
        mode: StorageMode,
        idleSeconds: TimeInterval,
        onACPower: Bool,
        volumeAvailable: Bool,
        minimumIdleSeconds: TimeInterval = StorageMode.compactionIdleSeconds
    ) -> Bool {
        mode.compactsStills && onACPower && volumeAvailable && idleSeconds >= minimumIdleSeconds
    }

    private func isEligibleNow() async -> Bool {
        let root = await storage.getStorageDirectory()
        return Self.shouldCompact(
            mode: modeProvider(),
            idleSeconds: Self.secondsSinceLastInput(),
            onACPower: PowerStateMonitor.shared.isOnACPower,
            volumeAvailable: AppPaths.isStorageVolumeAvailable(path: root.path)
        )
    }

    /// Checks every few minutes and compacts while the Mac stays idle on AC power.
    public func start() {
        guard schedulerTask == nil else { return }
        schedulerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: StillCompactor.checkInterval)
                guard !Task.isCancelled, let self else { return }
                await self.runWhileEligible()
            }
        }
    }

    /// Stops scheduling and waits for a pass in flight (it stops between frames of the video it is encoding).
    public func stop() async {
        let task = schedulerTask
        schedulerTask = nil
        task?.cancel()
        await task?.value
    }

    private func runWhileEligible() async {
        while !Task.isCancelled, await isEligibleNow() {
            let result = await compactOnce(shouldContinue: { [weak self] in
                await self?.isEligibleNow() ?? false
            })
            await recordMetric(result)
            // Keep going while full passes find work; stop when caught up or interrupted.
            guard result.outcome == .compacted, result.frames >= Self.passFrameLimit / 2 else { return }
        }
    }

    // MARK: Compaction

    /// Frames looked at per pass.
    public static let passFrameLimit = 600

    /// One pass: settles interrupted work, then compacts final stills captured before `now - hotWindow`.
    /// `shouldContinue` is asked before each video (idle, power and drive checks in production).
    public func compactOnce(
        now: Date = Date(),
        hotWindow: TimeInterval = StorageMode.compactionHotWindow,
        maxFrames: Int = StillCompactor.passFrameLimit,
        framesPerVideo: Int = StillCompactor.framesPerVideo,
        targetBitrate: Int = StorageMode.compactionTargetBitrate,
        shouldContinue: @Sendable () async -> Bool = { true }
    ) async -> StillCompactionResult {
        var result = StillCompactionResult()
        guard !passInFlight else { return result }
        passInFlight = true
        defer { passInFlight = false }

        let root = await storage.getStorageDirectory()
        guard AppPaths.isStorageVolumeAvailable(path: root.path) else {
            result.outcome = .interrupted
            return result
        }
        await storage.removeStaleCompactionTemporaryFiles()
        do {
            let settled = try await settleJournals(root: root)
            result.stillBytes += settled.stillBytes
        } catch {
            // Journals unavailable (the drive went away mid-pass): nothing else may be moved or deleted.
            Log.warning("[StillCompaction] Could not settle journals errorCode=\((error as NSError).code)", category: .app)
            result.outcome = .interrupted
            return result
        }

        let candidates: [StillFrameRecord]
        do {
            candidates = try await database.stillCompactionCandidates(
                capturedBefore: now.addingTimeInterval(-hotWindow),
                limit: maxFrames
            )
        } catch {
            Log.error("[StillCompaction] Candidate query failed", category: .app, error: error)
            result.outcome = .failed
            return result
        }
        guard !candidates.isEmpty else { return result }

        let groups = await makeGroups(candidates, root: root, framesPerVideo: framesPerVideo, result: &result)
        var interrupted = false
        for group in groups {
            guard !Task.isCancelled, await shouldContinue() else {
                interrupted = true
                break
            }
            do {
                if let compacted = try await compact(group, root: root, targetBitrate: targetBitrate) {
                    result.videos += 1
                    result.frames += group.count
                    result.videoBytes += compacted.videoBytes
                    result.stillBytes += compacted.stillBytes
                } else {
                    result.skippedGroups += 1
                }
            } catch {
                result.skippedGroups += 1
                Log.warning("[StillCompaction] Group of \(group.count) stills not compacted errorCode=\((error as NSError).code)", category: .app)
            }
        }

        if result.videos > 0 {
            result.outcome = interrupted ? .interrupted : .compacted
            Log.info("[StillCompaction] Compacted \(result.frames) stills into \(result.videos) videos (\(result.stillBytes) -> \(result.videoBytes) bytes)", category: .app)
        } else if interrupted {
            result.outcome = .interrupted
        } else if result.skippedGroups > 0 {
            result.outcome = .failed
        }
        return result
    }

    /// Consecutive stills of one display and pixel size, at most `framesPerVideo` each. Stills whose file is
    /// gone lose their pixel reference; unreadable ones are left for retention.
    private func makeGroups(
        _ candidates: [StillFrameRecord],
        root: URL,
        framesPerVideo: Int,
        result: inout StillCompactionResult
    ) async -> [[StillFrameRecord]] {
        var groups: [[StillFrameRecord]] = []
        var open: [String: [StillFrameRecord]] = [:]
        for record in candidates {
            guard let url = try? StillFrameCodec.fileURL(relativePath: record.stillPath, storageRoot: root) else { continue }
            guard FileManager.default.fileExists(atPath: url.path) else {
                try? await database.markStillPixelsUnavailable(frameID: record.frameID)
                result.missingStills += 1
                continue
            }
            guard let size = StillFrameCodec.pixelSize(at: url) else { continue }
            let key = "\(record.displayID)_\(size.width)x\(size.height)"
            var group = open[key, default: []]
            group.append(record)
            if group.count >= framesPerVideo {
                groups.append(group)
                open[key] = nil
            } else {
                open[key] = group
            }
        }
        // Partial groups still go: the pass only sees stills past the hot window, which no longer grow.
        groups.append(contentsOf: open.values.filter { !$0.isEmpty })
        return groups.sorted { ($0.first?.createdAt ?? .distantPast) < ($1.first?.createdAt ?? .distantPast) }
    }

    /// Steps 1-6 for one group. Returns nil when a frame changed before the commit (nothing changed).
    private func compact(
        _ group: [StillFrameRecord],
        root: URL,
        targetBitrate: Int
    ) async throws -> (videoBytes: Int64, stillBytes: Int64)? {
        guard let first = group.first else { return nil }
        let encoded = try await storage.encodeStillsToSegment(
            relativePaths: group.map(\.stillPath),
            firstCapturedAt: first.createdAt,
            targetBitrate: targetBitrate
        )
        let videoJournal = RetentionJournal<String>(url: root.appendingPathComponent(Self.videoJournalFileName))
        let stillJournal = RetentionJournal<String>(url: root.appendingPathComponent(Self.stillJournalFileName))
        do {
            try videoJournal.record([encoded.relativePath])
            try await storage.installEncodedStillSegment(encoded)
            try stillJournal.record(group.map(\.stillPath))
        } catch {
            await storage.discardEncodedStillSegment(encoded)
            throw error
        }

        let committedVideoID = try? await database.commitStillCompaction(
            CompactedVideoRecord(
                relativePath: encoded.relativePath,
                width: encoded.width,
                height: encoded.height,
                fileSizeBytes: encoded.fileSizeBytes,
                displayID: first.displayID,
                frames: group
            )
        )
        // Deletes the video when the commit did not happen, and the stills when it did.
        let settled = try await settleJournals(root: root)
        guard committedVideoID != nil else { return nil }
        return (encoded.fileSizeBytes, settled.stillBytes)
    }

    /// Steps 5 and 6: removes compacted videos without a row and stills no frame points at.
    @discardableResult
    func settleJournals(root: URL) async throws -> (videosRemoved: Int, stillBytes: Int64) {
        let videoJournal = RetentionJournal<String>(url: root.appendingPathComponent(Self.videoJournalFileName))
        let stillJournal = RetentionJournal<String>(url: root.appendingPathComponent(Self.stillJournalFileName))
        let database = database
        let videos = try await videoJournal.process(
            candidates: [],
            deleteDatabase: { relativePath in try await !database.videoExists(relativePath: relativePath) },
            deleteFile: { relativePath in
                let url = try Self.chunkURL(relativePath: relativePath, root: root)
                return try StillFrameCodec.removeFile(at: url)
            }
        )
        let stills = try await stillJournal.process(
            candidates: [],
            saveEvery: Self.framesPerVideo,
            deleteDatabase: { relativePath in try await !database.isStillPathReferenced(relativePath) },
            deleteFile: { relativePath in
                let url = try StillFrameCodec.fileURL(relativePath: relativePath, storageRoot: root)
                return try StillFrameCodec.removeFile(at: url)
            }
        )
        return (videos.deleted, stills.bytes)
    }

    private static func chunkURL(relativePath: String, root: URL) throws -> URL {
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        let url = root.appendingPathComponent(relativePath).standardizedFileURL
        guard AppPaths.path(url.path, isWithin: chunks.path),
              AppPaths.standardizedPath(url.path) != AppPaths.standardizedPath(chunks.path) else {
            throw StorageCapEnforcer.EnforcerError.pathOutsideChunks
        }
        return url
    }

    private func recordMetric(_ result: StillCompactionResult) async {
        guard result.outcome != .nothingToDo || result.missingStills > 0 else { return }
        let payload: [String: Any] = [
            "outcome": result.outcome.rawValue,
            "frames": result.frames,
            "videos": result.videos,
            "stillBytes": result.stillBytes,
            "videoBytes": result.videoBytes,
            "skippedGroups": result.skippedGroups,
            "missingStills": result.missingStills,
            "targetBitrate": StorageMode.compactionTargetBitrate
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let metadata = String(data: data, encoding: .utf8) else { return }
        try? await database.recordMetricEvent(metricType: .stillCompaction, metadata: metadata)
    }
}
