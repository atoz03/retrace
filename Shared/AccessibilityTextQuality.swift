import Foundation

/// In-memory, per-app estimate of how much of the visible text the saved
/// accessibility (AX) reference already contains. Processing records samples
/// (token recall of OCR text within the AX window); Capture reads the result to
/// decide whether an app's text must come from OCR, which then gets a transient
/// 2x image. Nothing here is persisted or contains text.
public final class AccessibilityTextQualityRegistry: @unchecked Sendable {
    public static let shared = AccessibilityTextQualityRegistry()

    public struct Entry: Sendable, Equatable {
        /// Exponential moving average of sampled recall, 0...1.
        public var score: Double
        public var samples: Int
        public var lastSampleAt: Date
        /// Hysteresis state: whether AX currently replaces OCR for this app.
        public var accessibilityPreferred: Bool
    }

    /// AX replaces OCR once the score reaches this value...
    public static let enterAccessibilityScore = 0.8
    /// ...and keeps doing so until it drops below this one.
    public static let leaveAccessibilityScore = 0.7
    /// Below this score the app's text is treated as OCR-only (2x OCR image).
    public static let ocrOnlyScore = 0.4

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let capacity: Int

    public init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    public func entry(for bundleID: String?) -> Entry? {
        guard let key = Self.key(bundleID) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    /// Records one sample. `recall` is the share of OCR tokens also present in AX.
    public func record(bundleID: String?, recall: Double, at date: Date) {
        guard let key = Self.key(bundleID), recall.isFinite else { return }
        let value = min(1, max(0, recall))
        lock.lock(); defer { lock.unlock() }
        var entry = entries[key] ?? Entry(score: value, samples: 0, lastSampleAt: date, accessibilityPreferred: false)
        if entry.samples > 0 { entry.score = entry.score * 0.6 + value * 0.4 }
        entry.samples += 1
        entry.lastSampleAt = date
        if entry.accessibilityPreferred {
            entry.accessibilityPreferred = entry.score >= Self.leaveAccessibilityScore
        } else {
            entry.accessibilityPreferred = entry.score >= Self.enterAccessibilityScore
        }
        if entries[key] == nil {
            order.append(key)
            if order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
        }
        entries[key] = entry
    }

    /// Whether the app's saved AX text can stand in for OCR.
    public func prefersAccessibilityText(bundleID: String?) -> Bool {
        entry(for: bundleID)?.accessibilityPreferred ?? false
    }

    /// Whether sampled AX text misses most of what OCR reads, so the app's text
    /// has to come from OCR and benefits from a native-density OCR image.
    public func requiresOCRText(bundleID: String?) -> Bool {
        guard let entry = entry(for: bundleID) else { return false }
        return entry.score < Self.ocrOnlyScore
    }

    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        order.removeAll()
    }

    private static func key(_ bundleID: String?) -> String? {
        guard let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.lowercased()
    }
}

/// Word tokens used to compare AX text with OCR text: lowercased Latin words and
/// numbers of two or more characters, and CJK bigrams (single CJK characters when
/// a run has only one), matching how CJK text is indexed for search.
public enum AccessibilityTextTokens {
    public static func tokens(in text: String, limit: Int = 4000) -> Set<String> {
        var result = Set<String>()
        var latin = String.UnicodeScalarView()
        var cjkRun: [Unicode.Scalar] = []
        func flushLatin() {
            if latin.count >= 2 { result.insert(String(latin).lowercased()) }
            latin.removeAll()
        }
        func flushCJK() {
            if cjkRun.count == 1 {
                result.insert(String(cjkRun[0]))
            } else if cjkRun.count > 1 {
                for index in 0..<(cjkRun.count - 1) {
                    var pair = String.UnicodeScalarView()
                    pair.append(cjkRun[index]); pair.append(cjkRun[index + 1])
                    result.insert(String(pair))
                }
            }
            cjkRun.removeAll()
        }
        for scalar in text.unicodeScalars {
            if result.count >= limit { break }
            if CJKSearchText.isCJK(scalar) {
                flushLatin()
                cjkRun.append(scalar)
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                flushCJK()
                latin.append(scalar)
            } else {
                flushLatin()
                flushCJK()
            }
        }
        flushLatin()
        flushCJK()
        return result
    }

    /// Share of `reference` tokens (OCR) that also appear in `candidate` (AX).
    /// nil when the reference has fewer than `minimumTokens` tokens.
    public static func recall(of reference: Set<String>, in candidate: Set<String>, minimumTokens: Int = 10) -> Double? {
        guard reference.count >= minimumTokens else { return nil }
        return Double(reference.intersection(candidate).count) / Double(reference.count)
    }
}
