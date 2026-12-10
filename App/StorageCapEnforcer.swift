import Foundation
import Shared
import Database

/// Keeps the library under its storage cap (`maxStorageGB`) by purging the pixels of the oldest recordings.
/// Their text stays: frames keep their OCR nodes and search entries and lose only their video or still.
///
/// - Usage is what Retrace keeps in the storage root: encoded video under `chunks/`, still frames under
///   `stills/`, the capture journal under `wal/`, plus the database and its WAL.
/// - Purging goes down to 90% of the cap, so the next hourly check does not purge again straight away.
/// - Oldest pixels go first, stills and videos alike (a video's age is its oldest frame's).
/// - Recordings from the last 24 hours are never purged, and neither is a recording that is still being
///   written, waiting for OCR or waiting for a redaction rewrite.
/// - The database record goes first, through a journal, so a file whose deletion fails is retried later.
struct StorageCapEnforcer: Sendable {
    struct Outcome: Sendable, Equatable {
        enum Kind: String, Sendable {
            case withinCap = "within_cap"
            /// Over the cap; enough pixels were purged to get back under it.
            case purged
            /// Over the cap; everything that may be purged was, and usage is still over the target.
            case insufficient
        }

        let kind: Kind
        let capBytes: Int64
        let usedBytes: Int64
        let purgedVideos: Int
        let reclaimedBytes: Int64
        var purgedStills: Int = 0
    }

    /// Database access for still frames, the hot tier of the hybrid and eventStills storage modes.
    struct StillOperations: Sendable {
        /// Final still frames captured before a date, oldest first, after (`createdAt`, `id`) of the last one seen.
        var candidates: @Sendable (_ capturedBefore: Date, _ after: (createdAt: Date, frameID: Int64)?, _ limit: Int) async throws -> [StillFrameRecord]
        /// Drops final frames' references to these files (their text stays); returns the paths now unreferenced.
        var release: @Sendable (_ stillPaths: [String]) async throws -> Set<String>
        /// Whether any frame still points at the file.
        var isReferenced: @Sendable (_ stillPath: String) async throws -> Bool
    }

    enum EnforcerError: Error {
        case pathOutsideChunks
        case stillOperationsUnavailable
    }

    /// Default cap when `maxStorageGB` was never set.
    static let defaultCapGB: Double = 10
    static let capDefaultsKey = "maxStorageGB"
    static let targetFraction = 0.9
    static let minimumPixelAge: TimeInterval = 24 * 60 * 60
    static let journalFileName = "retention-pending-pixel-purges.json"
    private static let candidateBatchSize = 200

    let storageRoot: URL
    var minimumPixelAge: TimeInterval = StorageCapEnforcer.minimumPixelAge
    var now: @Sendable () -> Date = { Date() }

    init(storageRoot: URL) {
        self.storageRoot = storageRoot
    }

    /// The cap in bytes (decimal gigabytes, as Finder counts them), or nil when it is turned off with 0.
    static func capBytes(defaults: UserDefaults) -> Int64? {
        let gigabytes = (defaults.object(forKey: capDefaultsKey) as? NSNumber)?.doubleValue ?? defaultCapGB
        guard gigabytes.isFinite, gigabytes > 0 else { return nil }
        return Int64(gigabytes * 1_000_000_000)
    }

    private var chunksURL: URL { storageRoot.appendingPathComponent("chunks", isDirectory: true) }
    private var stillsURL: URL { storageRoot.appendingPathComponent(StillFrameCodec.directoryName, isDirectory: true) }
    private var walURL: URL { storageRoot.appendingPathComponent("wal", isDirectory: true) }

    /// Bytes the cap counts: `chunks/`, `stills/` and `wal/`, plus `retrace.db` and its WAL.
    func usedBytes() -> Int64 {
        var total: Int64 = 0
        for folder in [chunksURL, stillsURL, walURL] {
            guard let enumerator = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                total += Int64(values.fileSize ?? 0)
            }
        }
        for name in ["retrace.db", "retrace.db-wal"] {
            let url = storageRoot.appendingPathComponent(name)
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func enforce(
        capBytes: Int64,
        candidates: (_ afterVideoID: Int64, _ limit: Int) async throws -> [VideoPixelPurgeCandidate],
        purgeDatabase: (_ relativePath: String) async throws -> Bool,
        didDeleteFile: (_ relativePath: String) async -> Void,
        stills: StillOperations? = nil
    ) async throws -> Outcome {
        let used = usedBytes()
        guard used > capBytes else {
            // Finish any purge an earlier run left half done before reporting.
            let retried = try await purgePixels(videoPaths: [], stillPaths: [], purgeDatabase: purgeDatabase,
                                                stills: stills, didDeleteFile: didDeleteFile)
            return Outcome(kind: .withinCap, capBytes: capBytes, usedBytes: used,
                           purgedVideos: retried.videos, reclaimedBytes: retried.bytes, purgedStills: retried.stills)
        }

        let target = Int64(Double(capBytes) * Self.targetFraction)
        let needed = used - target
        let newestPurgeable = now().addingTimeInterval(-minimumPixelAge)
        var plannedVideos: [String] = []
        var plannedStills: [String] = []
        var plannedBytes: Int64 = 0

        // Two oldest-first streams, merged by age: videos (by their oldest frame) and stills.
        var videoQueue: [VideoPixelPurgeCandidate] = []
        var videosExhausted = false
        var afterVideoID: Int64 = .min
        var stillQueue: [StillFrameRecord] = []
        var stillsExhausted = stills == nil
        var stillCursor: (createdAt: Date, frameID: Int64)?

        while plannedBytes < needed {
            if videoQueue.isEmpty, !videosExhausted {
                videoQueue = try await candidates(afterVideoID, Self.candidateBatchSize)
                if let last = videoQueue.last { afterVideoID = last.videoID } else { videosExhausted = true }
            }
            if stillQueue.isEmpty, !stillsExhausted, let stills {
                stillQueue = try await stills.candidates(newestPurgeable, stillCursor, Self.candidateBatchSize)
                if let last = stillQueue.last { stillCursor = (last.createdAt, last.frameID) } else { stillsExhausted = true }
            }
            let nextVideo = videosExhausted ? nil : videoQueue.first
            let nextStill = stillsExhausted ? nil : stillQueue.first
            guard nextVideo != nil || nextStill != nil else { break }

            let takeStill: Bool
            if let nextStill, let nextVideo {
                takeStill = nextStill.createdAt < (nextVideo.capturedAt ?? .distantPast)
            } else {
                takeStill = nextStill != nil
            }

            if takeStill, let still = stillQueue.first {
                stillQueue.removeFirst()
                let size = (try? StillFrameCodec.fileURL(relativePath: still.stillPath, storageRoot: storageRoot))
                    .flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
                // A missing file is still planned: its frame must stop pointing at it.
                plannedStills.append(still.stillPath)
                plannedBytes += Int64(size)
            } else if let candidate = videoQueue.first {
                videoQueue.removeFirst()
                guard let url = try? fileURL(forRelativePath: candidate.relativePath),
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true else {
                    continue // Nothing on disk to free for this one.
                }
                // A recent file ends the video stream (compaction output is as recent as the compaction).
                if let modified = values.contentModificationDate, modified > newestPurgeable {
                    videosExhausted = true
                    videoQueue.removeAll()
                    continue
                }
                plannedVideos.append(candidate.relativePath)
                plannedBytes += Int64(values.fileSize ?? 0)
            }
        }

        let result = try await purgePixels(videoPaths: plannedVideos, stillPaths: plannedStills,
                                           purgeDatabase: purgeDatabase, stills: stills, didDeleteFile: didDeleteFile)
        return Outcome(
            kind: used - result.bytes > capBytes ? .insufficient : .purged,
            capBytes: capBytes,
            usedBytes: used,
            purgedVideos: result.videos,
            reclaimedBytes: result.bytes,
            purgedStills: result.stills
        )
    }

    /// Purges pixels through the pixel purge journal (intent first, then the database, then the file).
    /// Videos go through `purgeDatabase`; stills are released in batches and then deleted once no frame points
    /// at them. Keys an earlier run left in the journal are finished too. Pixel retention uses this as well.
    func purgePixels(
        videoPaths: [String],
        stillPaths: [String],
        purgeDatabase: (_ relativePath: String) async throws -> Bool,
        stills: StillOperations?,
        didDeleteFile: (_ relativePath: String) async -> Void
    ) async throws -> (videos: Int, stills: Int, bytes: Int64) {
        let journal = RetentionJournal<String>(url: storageRoot.appendingPathComponent(Self.journalFileName))
        if let stills, !stillPaths.isEmpty {
            try journal.record(stillPaths)
            var start = 0
            while start < stillPaths.count {
                let end = min(start + Self.candidateBatchSize, stillPaths.count)
                _ = try await stills.release(Array(stillPaths[start..<end]))
                start = end
            }
        }
        var purgedVideos = 0
        var purgedStills = 0
        let outcome = try await journal.process(
            candidates: videoPaths,
            saveEvery: Self.candidateBatchSize,
            deleteDatabase: { relativePath in
                guard StillFrameCodec.isStillPath(relativePath) else { return try await purgeDatabase(relativePath) }
                // Without still access (an older caller), a still key waits for a run that has it.
                guard let stills else { throw EnforcerError.stillOperationsUnavailable }
                return try await !stills.isReferenced(relativePath)
            },
            deleteFile: { relativePath in
                if StillFrameCodec.isStillPath(relativePath) {
                    let url = try StillFrameCodec.fileURL(relativePath: relativePath, storageRoot: storageRoot)
                    let freed = try StillFrameCodec.removeFile(at: url)
                    purgedStills += 1
                    return freed
                }
                let url = try fileURL(forRelativePath: relativePath)
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                do {
                    try FileManager.default.removeItem(at: url)
                } catch CocoaError.fileNoSuchFile {
                    purgedVideos += 1
                    return 0
                }
                purgedVideos += 1
                await didDeleteFile(relativePath)
                return size
            }
        )
        return (purgedVideos, purgedStills, outcome.bytes)
    }

    /// The file for a `video.path`, which must lie inside `chunks/`.
    private func fileURL(forRelativePath relativePath: String) throws -> URL {
        let url = storageRoot.appendingPathComponent(relativePath).standardizedFileURL
        guard AppPaths.path(url.path, isWithin: chunksURL.path),
              AppPaths.standardizedPath(url.path) != AppPaths.standardizedPath(chunksURL.path) else {
            throw EnforcerError.pathOutsideChunks
        }
        return url
    }
}
