import XCTest
import AppKit
import CoreText
import Shared
@testable import Processing

/// Accessibility-first text: planner decisions, quality sampling, and the real
/// Vision pipeline choosing between saved accessibility text and OCR.
final class TextSourcePlannerTests: XCTestCase {
    private let fullWindow = [CGRect(x: 0, y: 0, width: 1280, height: 600)]
    private let twoWindows = [CGRect(x: 0, y: 0, width: 640, height: 600), CGRect(x: 640, y: 0, width: 640, height: 600)]

    private func snapshot(_ elements: [(String, CGRect)], truncated: Bool = false) -> AccessibilitySnapshot {
        AccessibilitySnapshot(capturedAt: Date(),
                              elements: elements.map { .init(text: $0.0, bounds: $0.1, precise: true) },
                              truncated: truncated)
    }

    // MARK: - Planner decisions

    func testGoodReferenceForTheOnlyWindowReplacesOCR() {
        let reference = snapshot([("Quarterly budget review", CGRect(x: 40, y: 100, width: 400, height: 30)),
                                  ("Marketing spend", CGRect(x: 40, y: 200, width: 300, height: 30))])
        let plan = TextSourcePlanner.plan(snapshot: reference, windowRegions: fullWindow,
                                          prefersAccessibility: true, samplesQuality: false)
        XCTAssertTrue(plan.isAccessibilityOnly)
        XCTAssertEqual(plan.textSource, .accessibility)
        XCTAssertEqual(plan.skippedOCRWindows, [0])
        XCTAssertEqual(plan.accessibilityRegions.map(\.text), ["Quarterly budget review", "Marketing spend"])
        XCTAssertEqual(plan.accessibilityRegions.map(\.bounds), reference.elements.map(\.bounds))
    }

    func testOtherVisibleWindowsStillNeedOCR() {
        let reference = snapshot([("Left pane notes", CGRect(x: 40, y: 100, width: 400, height: 30))])
        let plan = TextSourcePlanner.plan(snapshot: reference, windowRegions: twoWindows,
                                          prefersAccessibility: true, samplesQuality: false)
        XCTAssertFalse(plan.isAccessibilityOnly)
        XCTAssertEqual(plan.textSource, .merged)
        XCTAssertEqual(plan.ocrWindows, [1])
        XCTAssertEqual(plan.skippedOCRWindows, [0])
    }

    func testUntrustedIncompleteSampledOrUnplacedReferencesKeepOCR() {
        let element = ("Quarterly budget review", CGRect(x: 40, y: 100, width: 400, height: 30))
        func source(_ reference: AccessibilitySnapshot?, windows: [CGRect]?, prefers: Bool = true, sample: Bool = false) -> TextSource {
            TextSourcePlanner.plan(snapshot: reference, windowRegions: windows,
                                   prefersAccessibility: prefers, samplesQuality: sample).textSource
        }
        XCTAssertEqual(source(snapshot([element]), windows: fullWindow, prefers: false), .ocr)
        XCTAssertEqual(source(snapshot([element], truncated: true), windows: fullWindow), .ocr)
        XCTAssertEqual(source(snapshot([element]), windows: fullWindow, sample: true), .ocr)
        XCTAssertEqual(source(snapshot([element]), windows: nil), .ocr, "No window geometry: OCR as before")
        XCTAssertEqual(source(nil, windows: fullWindow), .ocr)
        XCTAssertEqual(source(snapshot([]), windows: fullWindow), .ocr)

        // Half of the reference in each window: no window owns 90% of it.
        let spread = snapshot([("Left pane notes", CGRect(x: 40, y: 100, width: 400, height: 30)),
                               ("Right pane notes", CGRect(x: 700, y: 100, width: 400, height: 30))])
        XCTAssertNil(TextSourcePlanner.accessibilityWindow(for: spread, in: twoWindows))
        XCTAssertEqual(source(spread, windows: twoWindows), .ocr)
    }

    func testTextUnderAWindowInFrontBelongsToTheFrontWindow() {
        // Front-to-back: window 0 covers the left part of window 1.
        let windows = [CGRect(x: 0, y: 0, width: 700, height: 600), CGRect(x: 0, y: 0, width: 1280, height: 600)]
        let covered = snapshot([("Behind the front window", CGRect(x: 40, y: 100, width: 400, height: 30))])
        XCTAssertEqual(TextSourcePlanner.accessibilityWindow(for: covered, in: windows), 0)
        let visible = snapshot([("Visible part of the back window", CGRect(x: 800, y: 100, width: 400, height: 30))])
        XCTAssertEqual(TextSourcePlanner.accessibilityWindow(for: visible, in: windows), 1)
    }

    // MARK: - Quality sampling

    func testSamplerMeasuresFirstFrameOfEachAppSessionThenEveryTwentieth() {
        var sampler = AccessibilityQualitySampler()
        XCTAssertTrue(sampler.wouldSample(bundleID: "com.apple.Notes"))
        XCTAssertTrue(sampler.shouldSample(bundleID: "com.apple.Notes"))
        var sampled: [Int] = []
        for frame in 1...40 {
            let peek = sampler.wouldSample(bundleID: "com.apple.Notes")
            let taken = sampler.shouldSample(bundleID: "com.apple.Notes")
            XCTAssertEqual(peek, taken, "wouldSample must predict shouldSample (frame \(frame))")
            if taken { sampled.append(frame) }
        }
        XCTAssertEqual(sampled, [20, 40])
        XCTAssertTrue(sampler.shouldSample(bundleID: "com.apple.Safari"), "A new app session is sampled")
        XCTAssertTrue(sampler.shouldSample(bundleID: "COM.APPLE.NOTES"), "Switching back starts another session")
        XCTAssertFalse(sampler.shouldSample(bundleID: "com.apple.Notes"))
        XCTAssertFalse(sampler.shouldSample(bundleID: nil))
        sampler.requestSample()
        XCTAssertTrue(sampler.shouldSample(bundleID: "com.apple.Notes"))
    }

    // MARK: - Real Vision pipeline

    private static let documentLines = [
        "Quarterly budget review meeting notes",
        "Marketing spend increased across every region",
        "Engineering hiring plan remains on schedule"
    ]

    /// Lines drawn at 30 pt from y = 170 (top-left pixels), 100 px apart.
    private func lineBounds(_ index: Int, x: CGFloat = 40, width: CGFloat = 760) -> CGRect {
        CGRect(x: x, y: 165 + CGFloat(index) * 100, width: width, height: 42)
    }

    private func render(width: Int, height: Int, scale: CGFloat = 1,
                        lines: [(text: String, x: CGFloat, top: CGFloat)]) throws -> (Data, Int) {
        let stride = width * 4
        var pixels = Data(count: stride * height)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for line in lines {
                let attributed = NSAttributedString(string: line.text, attributes: [
                    .font: NSFont.systemFont(ofSize: 30 * scale), .foregroundColor: NSColor.black])
                // `top` is in top-left pixels at 1x; CoreGraphics draws from the baseline, bottom-left.
                context.textPosition = CGPoint(x: line.x * scale, y: CGFloat(height) - (line.top + 30) * scale)
                CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            }
        }
        return (pixels, stride)
    }

    private func documentFrame(snapshot reference: AccessibilitySnapshot?, bundleID: String) throws -> CapturedFrame {
        let lines = Self.documentLines.enumerated().map { (text: $0.element, x: CGFloat(40), top: CGFloat(170 + $0.offset * 100)) }
        let (pixels, stride) = try render(width: 1280, height: 600, lines: lines)
        return CapturedFrame(imageData: pixels, width: 1280, height: 600, bytesPerRow: stride,
                             metadata: FrameMetadata(appBundleID: bundleID, appName: "Notes", windowName: "Budget",
                                                     ocrRegions: [CGRect(x: 0, y: 0, width: 1, height: 1)]),
                             accessibilitySnapshot: reference)
    }

    private func pixelFree(_ frame: CapturedFrame) -> CapturedFrame {
        CapturedFrame(timestamp: frame.timestamp, imageData: Data(), width: frame.width, height: frame.height,
                      bytesPerRow: 0, metadata: frame.metadata, accessibilitySnapshot: frame.accessibilitySnapshot)
    }

    func testAppWhoseAccessibilityTextMatchesOCRIsReadWithoutVisionAfterOneSample() async throws {
        let bundleID = "com.example.accurate-ax"
        // The reference also holds text that is not drawn: it can only reach the
        // output when accessibility text replaces OCR.
        let reference = snapshot(Self.documentLines.enumerated().map { ($0.element, lineBounds($0.offset)) }
                                 + [("Owner zebracorn", CGRect(x: 900, y: 500, width: 300, height: 40))])
        let frame = try documentFrame(snapshot: reference, bundleID: bundleID)
        let registry = AccessibilityTextQualityRegistry()
        let manager = ProcessingManager(accessibilityQuality: registry)

        // Nothing is known about the app yet: the frame needs its pixels.
        let unknown = await manager.extractTextWithoutPixels(from: pixelFree(frame))
        XCTAssertNil(unknown)

        // First frame of the app session: Vision reads it and measures the reference.
        let sampled = try await manager.extractText(from: frame)
        XCTAssertEqual(sampled.textSource, .ocr)
        XCTAssertTrue(sampled.fullText.contains("Quarterly budget review"), sampled.fullText)
        XCTAssertFalse(sampled.fullText.contains("zebracorn"))
        let entry = try XCTUnwrap(registry.entry(for: bundleID))
        XCTAssertEqual(entry.samples, 1)
        XCTAssertGreaterThanOrEqual(entry.score, AccessibilityTextQualityRegistry.enterAccessibilityScore)
        XCTAssertTrue(registry.prefersAccessibilityText(bundleID: bundleID))
        let samples = await manager.accessibilityQualitySampleCount()
        XCTAssertEqual(samples, 1)
        let afterSample = await manager.getRegionOCRStats().frameCount

        // Later frames: saved accessibility text, without pixels or Vision.
        let accessibilityResult = await manager.extractTextWithoutPixels(from: pixelFree(frame))
        let withoutPixels = try XCTUnwrap(accessibilityResult)
        XCTAssertEqual(withoutPixels.textSource, .accessibility)
        XCTAssertTrue(withoutPixels.fullText.contains("Owner zebracorn"), withoutPixels.fullText)
        XCTAssertEqual(Set((withoutPixels.regions + withoutPixels.chromeRegions).map(\.bounds)),
                       Set(reference.elements.map(\.bounds)))
        let withPixels = try await manager.extractText(from: frame)
        XCTAssertEqual(withPixels.textSource, .accessibility)
        XCTAssertEqual(withPixels.fullText, withoutPixels.fullText)
        let afterAccessibilityFrames = await manager.getRegionOCRStats().frameCount
        XCTAssertEqual(afterAccessibilityFrames, afterSample, "Accessibility-only frames must not run Vision")

        // Keyword redaction needs pixel geometry: OCR is still available on request.
        let ocrGeometry = try await manager.extractTextWithOCRGeometry(from: frame)
        XCTAssertEqual(ocrGeometry.textSource, .ocr)
        XCTAssertFalse(ocrGeometry.fullText.contains("zebracorn"))
    }

    func testAppWhoseAccessibilityTextMissesThePixelsKeepsOCR() async throws {
        let bundleID = "com.example.poor-ax"
        let unrelated = snapshot([
            ("Lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod", lineBounds(0)),
            ("tempor incididunt ut labore et dolore magna aliqua", lineBounds(1))
        ])
        let frame = try documentFrame(snapshot: unrelated, bundleID: bundleID)
        let registry = AccessibilityTextQualityRegistry()
        let manager = ProcessingManager(accessibilityQuality: registry)

        let sampled = try await manager.extractText(from: frame)
        XCTAssertEqual(sampled.textSource, .ocr)
        XCTAssertFalse(registry.prefersAccessibilityText(bundleID: bundleID))
        XCTAssertTrue(registry.requiresOCRText(bundleID: bundleID), "Such apps get a native-density OCR image")

        let withoutPixels = await manager.extractTextWithoutPixels(from: pixelFree(frame))
        XCTAssertNil(withoutPixels)
        let next = try await manager.extractText(from: frame)
        XCTAssertEqual(next.textSource, .ocr)
        XCTAssertTrue(next.fullText.contains("Marketing spend increased"), next.fullText)
        XCTAssertFalse(next.fullText.contains("Lorem"))
    }

    func testMixedFrameReadsOnlyTheOtherWindowWithOCRAndRereadsTheSkippedWindowLater() async throws {
        let bundleID = "com.example.split"
        let (pixels, stride) = try render(width: 1280, height: 600, lines: [
            (text: "Left alpha document", x: 40, top: 170),
            (text: "Right gamma document", x: 680, top: 170)
        ])
        let metadata = FrameMetadata(appBundleID: bundleID, appName: "Split", windowName: "Split",
                                     ocrRegions: [CGRect(x: 0, y: 0, width: 0.5, height: 1),
                                                  CGRect(x: 0.5, y: 0, width: 0.5, height: 1)])
        let reference = snapshot([("Left alpha document AXLEFTMARKER", CGRect(x: 40, y: 165, width: 560, height: 42))])
        let frame = CapturedFrame(imageData: pixels, width: 1280, height: 600, bytesPerRow: stride,
                                  metadata: metadata, accessibilitySnapshot: reference)
        let registry = AccessibilityTextQualityRegistry()
        registry.record(bundleID: bundleID, recall: 1, at: Date())
        let manager = ProcessingManager(accessibilityQuality: registry)

        // The first frame of the session is a quality sample: every window with OCR.
        let first = try await manager.extractText(from: frame)
        XCTAssertEqual(first.textSource, .ocr)
        XCTAssertTrue(first.fullText.contains("Left alpha document"), first.fullText)

        let mixed = try await manager.extractText(from: frame)
        XCTAssertEqual(mixed.textSource, .merged)
        XCTAssertTrue(mixed.fullText.contains("AXLEFTMARKER"), mixed.fullText)
        XCTAssertTrue(mixed.fullText.contains("Right gamma document"), mixed.fullText)
        let leftRegions = (mixed.regions + mixed.chromeRegions).filter { $0.bounds.maxX <= 640 }
        XCTAssertEqual(leftRegions.map(\.text), ["Left alpha document AXLEFTMARKER"],
                       "The accessibility window must not also be read with OCR")

        // Without a reference the skipped window is read with OCR again, not left empty.
        let ocrOnly = CapturedFrame(imageData: pixels, width: 1280, height: 600, bytesPerRow: stride, metadata: metadata)
        let reread = try await manager.extractText(from: ocrOnly)
        XCTAssertEqual(reread.textSource, .ocr)
        XCTAssertTrue(reread.fullText.contains("Left alpha document"), reread.fullText)
        XCTAssertTrue(reread.fullText.contains("Right gamma document"), reread.fullText)
        XCTAssertFalse(reread.fullText.contains("AXLEFTMARKER"))
    }

    func testNativeDensityOCRImageIsReadAndMappedBackToStoredPixels() async throws {
        // Different words in the two images prove which one Vision read.
        let (stored, storedStride) = try render(width: 640, height: 300, scale: 0.5,
                                                lines: [(text: "Stored pixels only", x: 40, top: 170)])
        let (dense, denseStride) = try render(width: 1280, height: 600,
                                              lines: [(text: "Native density copy", x: 40, top: 170)])
        let frame = CapturedFrame(imageData: stored, width: 640, height: 300, bytesPerRow: storedStride,
                                  metadata: FrameMetadata(appBundleID: "com.example.ocr-only",
                                                          ocrRegions: [CGRect(x: 0, y: 0, width: 1, height: 1)]),
                                  ocrImage: CapturedOCRImage(imageData: dense, width: 1280, height: 600,
                                                             bytesPerRow: denseStride))
        let result = try await ProcessingManager().extractText(from: frame)
        let region = try XCTUnwrap((result.regions + result.chromeRegions).first { $0.text.contains("Native density") },
                                   result.fullText)
        XCTAssertFalse(result.fullText.contains("Stored pixels"))
        // Drawn at x = 40, top = 170 in 2x pixels: 20, 85 in the stored frame.
        XCTAssertEqual(region.bounds.minX, 20, accuracy: 6)
        XCTAssertEqual(region.bounds.minY, 85, accuracy: 8)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 640, height: 300).contains(region.bounds), "\(region.bounds)")
    }

    func testDefaultLanguagesReadEnglishExactlyLikeEnglishAlone() async throws {
        // With a fixed Chinese-first order Vision read "Leager totais reconcilea" here and
        // widened the code's punctuation; per-block language detection must not.
        let lines: [(String, String, CGFloat)] = [
            ("Pelican invoice approved on Tuesday morning", "Helvetica", 48),
            ("Ledger totals reconciled for every region", "Helvetica", 48),
            ("func reconcileLedger(_ totals: [Double]) -> Bool { false }", "Menlo", 18),
            ("Settings > General > Storage: 12.4 GB available of 494 GB", "Helvetica Neue", 15)
        ]
        let width = 1400, height = 420, stride = width * 4
        var pixels = Data(count: stride * height)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for (index, line) in lines.enumerated() {
                let font = CTFontCreateWithName(line.1 as CFString, line.2, nil)
                context.textPosition = CGPoint(x: 40, y: CGFloat(height - 70 - index * 95))
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line.0, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)])), context)
            }
        }
        let defaults = try await VisionOCR().recognizeText(imageData: pixels, width: width, height: height,
                                                           bytesPerRow: stride, config: .default)
        let english = try await VisionOCR(recognitionLanguages: ["en-US"]).recognizeText(
            imageData: pixels, width: width, height: height, bytesPerRow: stride,
            config: ProcessingConfig(recognitionLanguages: ["en-US"]))
        XCTAssertEqual(defaults.map(\.text), english.map(\.text))
        let text = defaults.map(\.text).joined(separator: " ")
        // Menlo's "->" reads as ">" with English alone too; the rest must be exact.
        for expected in ["Pelican invoice approved on Tuesday morning", "Ledger totals reconciled for every region",
                         "func reconcileLedger(_ totals: [Double])", "Settings > General > Storage: 12.4 GB available of 494 GB"] {
            XCTAssertTrue(text.contains(expected), "Missing \(expected) in \(text)")
        }
    }

    func testDefaultLanguagesReadSimplifiedChineseAndEnglishOnOneScreen() async throws {
        let width = 1400, height = 420, stride = width * 4
        var pixels = Data(count: stride * height)
        let font = NSFont(name: "PingFang SC", size: 34) ?? NSFont.systemFont(ofSize: 34)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for (index, line) in ["打开微信查看新消息", "外接硬盘空间不足", "数据库性能优化方案", "Retrace keeps everything local"].enumerated() {
                context.textPosition = CGPoint(x: 40, y: CGFloat(height - 80 - index * 90))
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: [
                    .font: font, .foregroundColor: NSColor.black])), context)
            }
        }
        XCTAssertEqual(ProcessingConfig.default.recognitionLanguages, ["zh-Hans", "en-US"])
        XCTAssertEqual(ProcessingConfig.default.ocrAccuracyLevel, .accurate)
        let regions = try await VisionOCR().recognizeText(imageData: pixels, width: width, height: height,
                                                          bytesPerRow: stride, config: .default)
        let text = regions.map(\.text).joined(separator: " ")
        for word in ["微信", "硬盘", "性能优化", "Retrace keeps everything local"] {
            XCTAssertTrue(text.contains(word), "Missing \(word) in \(text)")
        }
    }
}
