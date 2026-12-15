import Foundation

/// Frames that were just captured and saved, kept briefly in memory so OCR can
/// read their pixels (and any transient higher-density OCR copy) without reading
/// the capture journal or decoding the video. Frames here are already privacy
/// filtered. Nothing is written to disk.
///
/// Bounded by count, bytes and age; the oldest frames go first. A frame is handed
/// out once (`take`). Thread-safe; every operation is a short lock.
///
/// The shared cache also drops frames when they expire, so frames left over when
/// capture goes quiet do not stay in memory until the next capture.
public final class RecentCapturedFrameCache: @unchecked Sendable {
    public static let shared = RecentCapturedFrameCache(expiresIdleFrames: true)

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
    /// Present when frames expire on their own (`expiresIdleFrames`).
    private let expiryQueue: DispatchQueue?
    private var expiryWorkItem: DispatchWorkItem?
    private var expiryDeadline: Date?

    /// - Parameter expiresIdleFrames: arm a one-shot timer at the oldest frame's expiry, so expired frames go
    ///   even when nothing is inserted or taken. Off by default: callers that pass their own clock to `insert`
    ///   and `take` keep full control over expiry.
    public init(
        byteBudget: Int = defaultByteBudget,
        countLimit: Int = defaultCountLimit,
        maximumAge: TimeInterval = defaultMaximumAge,
        reportsMemory: Bool = true,
        expiresIdleFrames: Bool = false
    ) {
        self.byteBudget = max(0, byteBudget)
        self.countLimit = max(0, countLimit)
        self.maximumAge = maximumAge
        self.reportsMemory = reportsMemory
        self.expiryQueue = expiresIdleFrames
            ? DispatchQueue(label: "io.retrace.recent-captured-frames.expiry", qos: .utility)
            : nil
    }

    deinit {
        expiryWorkItem?.cancel()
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
        scheduleExpiryLocked()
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
        scheduleExpiryLocked()
        snapshot = (totalBytes, entries.count)
        lock.unlock()
        report(snapshot)
        return frame
    }

    /// Drops the frames that have expired now rather than at the next insert or take, and returns the bytes
    /// released. Frames that have not expired stay: in text-only storage they are the only copy of their pixels
    /// until OCR reads them, so memory reclamation never drops them early.
    @discardableResult
    public func trimExpired(now: Date = Date()) -> Int {
        let released: Int
        let snapshot: (bytes: Int, count: Int)
        lock.lock()
        let before = totalBytes
        evictLocked(now: now)
        released = before - totalBytes
        scheduleExpiryLocked()
        snapshot = (totalBytes, entries.count)
        lock.unlock()
        if released > 0 {
            report(snapshot)
        }
        return released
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
        scheduleExpiryLocked()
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

    /// Arms (or disarms) the one-shot expiry for the oldest frame. Called with the lock held; the timer takes
    /// the lock only when it fires, on its own queue.
    private func scheduleExpiryLocked() {
        guard let expiryQueue else { return }
        guard let oldest = order.first, let entry = entries[oldest] else {
            expiryWorkItem?.cancel()
            expiryWorkItem = nil
            expiryDeadline = nil
            return
        }
        // A little after the frame passes the maximum age, so the check sees it expired.
        let deadline = entry.insertedAt.addingTimeInterval(maximumAge + 0.25)
        if expiryWorkItem != nil, let armed = expiryDeadline, armed <= deadline {
            return
        }
        expiryWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.expireFrames()
        }
        expiryWorkItem = workItem
        expiryDeadline = deadline
        expiryQueue.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: workItem)
    }

    private func expireFrames() {
        let snapshot: (bytes: Int, count: Int)
        let released: Bool
        lock.lock()
        expiryWorkItem = nil
        expiryDeadline = nil
        let before = totalBytes
        evictLocked(now: Date())
        released = totalBytes != before
        scheduleExpiryLocked()
        snapshot = (totalBytes, entries.count)
        lock.unlock()
        if released {
            report(snapshot)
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
