import Foundation
import CoreGraphics
import Shared

/// Decides, per frame, whether the focused window's text comes from the saved
/// accessibility (AX) reference instead of Vision OCR.
///
/// AX text replaces OCR for one window only when all of these hold:
/// - the frame has window-aware OCR geometry (so other windows can still be read);
/// - the saved reference is complete (not truncated) and has text;
/// - almost all of the reference lies inside one visible, uncovered window;
/// - the app's measured AX quality is good enough (`AccessibilityTextQualityRegistry`);
/// - the frame is not a quality sample (samples read the window with OCR too).
/// Every other window is still read with OCR. Pure and synchronous.
enum TextSourcePlanner {
    struct Plan: Equatable, Sendable {
        /// Index (into the frame's window regions) of the window the AX reference covers.
        let accessibilityWindow: Int?
        /// Whether that window's text comes from AX rather than OCR.
        let usesAccessibilityText: Bool
        /// AX text of that window as regions in stored-frame pixels, reading order.
        let accessibilityRegions: [TextRegion]
        /// Windows that still need OCR.
        let ocrWindows: [Int]

        /// No pixels are needed: AX covers the only visible window.
        var isAccessibilityOnly: Bool { usesAccessibilityText && ocrWindows.isEmpty }

        var textSource: TextSource {
            guard usesAccessibilityText else { return .ocr }
            return ocrWindows.isEmpty ? .accessibility : .merged
        }

        /// OCR must skip these windows; their text comes from AX.
        var skippedOCRWindows: Set<Int> {
            usesAccessibilityText ? Set(accessibilityWindow.map { [$0] } ?? []) : []
        }

        static func ocrOnly(windowCount: Int, accessibilityWindow: Int? = nil) -> Plan {
            Plan(accessibilityWindow: accessibilityWindow, usesAccessibilityText: false,
                 accessibilityRegions: [], ocrWindows: Array(0..<max(0, windowCount)))
        }
    }

    /// Share of the reference's text area that must fall in one window.
    static let minimumWindowCoverage = 0.9

    static func plan(
        snapshot: AccessibilitySnapshot?,
        windowRegions: [CGRect]?,
        prefersAccessibility: Bool,
        samplesQuality: Bool
    ) -> Plan {
        guard let windows = windowRegions else { return .ocrOnly(windowCount: 0) }
        guard let snapshot, !snapshot.elements.isEmpty,
              let window = accessibilityWindow(for: snapshot, in: windows) else {
            return .ocrOnly(windowCount: windows.count)
        }
        guard prefersAccessibility, !samplesQuality, !snapshot.truncated else {
            return .ocrOnly(windowCount: windows.count, accessibilityWindow: window)
        }
        let regions = accessibilityRegions(from: snapshot, window: window, in: windows)
        guard !regions.isEmpty else { return .ocrOnly(windowCount: windows.count, accessibilityWindow: window) }
        return Plan(accessibilityWindow: window, usesAccessibilityText: true, accessibilityRegions: regions,
                    ocrWindows: windows.indices.filter { $0 != window })
    }

    /// The window that owns (contains, uncovered) at least `minimumWindowCoverage`
    /// of the reference's text area, if any.
    static func accessibilityWindow(for snapshot: AccessibilitySnapshot, in windows: [CGRect]) -> Int? {
        guard !windows.isEmpty, windows.count <= 16 else { return nil }
        let total = snapshot.elements.reduce(0.0) { $0 + area($1.bounds) }
        guard total > 0 else { return nil }
        var owned = [Double](repeating: 0, count: windows.count)
        for element in snapshot.elements {
            guard let index = windows.indices.first(where: { WindowOCRPlanner.owns(element.bounds, at: $0, in: windows) })
            else { continue }
            owned[index] += area(element.bounds)
        }
        guard let best = owned.indices.max(by: { owned[$0] < owned[$1] }),
              owned[best] / total >= minimumWindowCoverage else { return nil }
        return best
    }

    /// AX elements owned by `window` (inside it and not under a window in front),
    /// as text regions in reading order.
    static func accessibilityRegions(from snapshot: AccessibilitySnapshot, window: Int, in windows: [CGRect]) -> [TextRegion] {
        let regions = snapshot.elements.compactMap { element -> TextRegion? in
            let text = element.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, WindowOCRPlanner.owns(element.bounds, at: window, in: windows) else { return nil }
            return TextRegion(frameID: FrameID(value: 0), text: text, bounds: element.bounds, confidence: 1)
        }
        return OCRReadingOrder.ordered(regions)
    }

    /// Token recall of OCR text within AX text for one window; nil when the window
    /// has too little OCR text to judge.
    static func accessibilityRecall(ocrRegions: [TextRegion], snapshot: AccessibilitySnapshot,
                                    window: Int, in windows: [CGRect]) -> Double? {
        let ocrText = ocrRegions
            .filter { WindowOCRPlanner.owns($0.bounds, at: window, in: windows) }
            .map(\.text).joined(separator: " ")
        let axText = snapshot.elements
            .filter { WindowOCRPlanner.owns($0.bounds, at: window, in: windows) }
            .map(\.text).joined(separator: " ")
        return AccessibilityTextTokens.recall(
            of: AccessibilityTextTokens.tokens(in: ocrText),
            in: AccessibilityTextTokens.tokens(in: axText)
        )
    }

    private static func area(_ rect: CGRect) -> Double {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return 0 }
        return Double(rect.width * rect.height)
    }
}

/// Which frames re-measure AX quality: the first frame of each app session that
/// has an AX reference, then every 20th such frame. In memory only.
struct AccessibilityQualitySampler: Sendable {
    static let interval = 20
    private var sessionBundleID: String?
    private var framesSinceSample = 0
    private var samplePending = false

    /// Call once per frame that has an AX reference matched to a window.
    mutating func shouldSample(bundleID: String?) -> Bool {
        guard let bundleID = bundleID?.lowercased(), !bundleID.isEmpty else { return false }
        if bundleID != sessionBundleID {
            sessionBundleID = bundleID
            framesSinceSample = 0
            samplePending = true
        }
        if samplePending {
            samplePending = false
            framesSinceSample = 0
            return true
        }
        framesSinceSample += 1
        if framesSinceSample >= Self.interval {
            framesSinceSample = 0
            return true
        }
        return false
    }

    /// Whether `shouldSample(bundleID:)` would return true for this frame,
    /// without counting the frame.
    func wouldSample(bundleID: String?) -> Bool {
        guard let bundleID = bundleID?.lowercased(), !bundleID.isEmpty else { return false }
        return bundleID != sessionBundleID || samplePending || framesSinceSample + 1 >= Self.interval
    }

    /// The next frame of the current app with an AX reference is sampled.
    mutating func requestSample() { samplePending = true }
}
