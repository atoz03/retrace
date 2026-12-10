import Foundation

/// Frames that were just captured and saved, kept briefly in memory so OCR can
/// read their pixels (and any transient higher-density OCR copy) without reading
/// the capture journal or decoding the video. Frames here are already privacy
/// filtered. Nothing is written to disk.
///
/// Bounded by count, bytes and age; the oldest frames go first. A frame is handed
/// out once (`take`). Thread-safe; every operation is a short lock.
public final class RecentCapturedFrameCache: @unchecked Sendable {
    public static let shared = RecentCapturedFrameCache()

    public static let defaultByteBudget = 64 * 1024 * 1024
    public static let defaultCountLimit = 8
    public static let defaultMaximumAge: TimeInterval = 90
    static let memoryLedgerTag = "processing.ocr.recentCapturedFrames"

    private struct Entry {
        let frame: CapturedFrame
        let bytes: Int
        let insertedAt: Date
    }

    private let lock = NSLock()
    private var entries: [Int64: Entry] = [:]
    /// Frame IDs, oldest first.
    private var order: [Int64] = []
    private var totalBytes = 0
    private let byteBudget: Int
    private let countLimit: Int
    private let maximumAge: TimeInterval
    private let reportsMemory: Bool

    public init(
        byteBudget: Int = defaultByteBudget,
        countLimit: Int = defaultCountLimit,
        maximumAge: TimeInterval = defaultMaximumAge,
        reportsMemory: Bool = true
    ) {
        self.byteBudget = max(0, byteBudget)
        self.countLimit = max(0, countLimit)
        self.maximumAge = maximumAge
        self.reportsMemory = reportsMemory
    }

    public static func byteCost(of frame: CapturedFrame) -> Int {
        frame.imageData.count + (frame.ocrImage?.imageData.count ?? 0)
    }

    /// Keeps `frame` for `frameID`. A frame larger than the whole budget is not kept.
    public func insert(_ frame: CapturedFrame, frameID: Int64, now: Date = Date()) {
        let bytes = Self.byteCost(of: frame)
        let snapshot: (bytes: Int, count: Int)
        lock.lock()
        removeLocked(frameID)
        if bytes <= byteBudget, countLimit > 0 {
            entries[frameID] = Entry(frame: frame, bytes: bytes, insertedAt: now)
            order.append(frameID)
            totalBytes += bytes
        }
        evictLocked(now: now)
        snapshot = (totalBytes, entries.count)
        lock.unlock()
        report(snapshot)
    }

    /// Removes and returns the frame saved for `frameID`, if it is still here.
    public func take(frameID: Int64, now: Date = Date()) -> CapturedFrame? {
        let frame: CapturedFrame?
        let snapshot: (bytes: Int, count: Int)
        lock.lock()
        evictLocked(now: now)
        frame = entries[frameID]?.frame
        removeLocked(frameID)
        snapshot = (totalBytes, entries.count)
        lock.unlock()
        report(snapshot)
        return frame
    }

    /// The pixel size of the frame saved for `frameID`, without handing it out.
    public func pixelSize(frameID: Int64, now: Date = Date()) -> (width: Int, height: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[frameID], now.timeIntervalSince(entry.insertedAt) <= maximumAge else { return nil }
        return (entry.frame.width, entry.frame.height)
    }

    public func removeAll() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        totalBytes = 0
        lock.unlock()
        report((0, 0))
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    public var byteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return totalBytes
    }

    private func removeLocked(_ frameID: Int64) {
        guard let entry = entries.removeValue(forKey: frameID) else { return }
        totalBytes -= entry.bytes
        order.removeAll { $0 == frameID }
    }

    private func evictLocked(now: Date) {
        while let oldest = order.first, let entry = entries[oldest],
              entries.count > countLimit || totalBytes > byteBudget
                || now.timeIntervalSince(entry.insertedAt) > maximumAge {
            removeLocked(oldest)
        }
    }

    private func report(_ snapshot: (bytes: Int, count: Int)) {
        guard reportsMemory else { return }
        MemoryLedger.set(
            tag: Self.memoryLedgerTag,
            bytes: Int64(snapshot.bytes),
            count: snapshot.count,
            unit: "frames",
            function: "processing.ocr",
            kind: "recent-captured-frames",
            note: "estimated"
        )
    }
}
