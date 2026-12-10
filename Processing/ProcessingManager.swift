import Foundation
import Shared

private struct BuildExtractedTextOutput {
    let extractedText: ExtractedText
    let attributedResidualBytes: Int64
    let outputPayloadBytes: Int64
}

private enum OCRExtractionMode: Equatable {
    case fullFrame
    case regionBased
}

private struct OCRExtractionOutput {
    let regions: [TextRegion]
    let mode: OCRExtractionMode
}

// MARK: - ProcessingManager

/// Main actor implementing ProcessingProtocol
/// Coordinates OCR, Accessibility API, and text merging
public actor ProcessingManager: ProcessingProtocol {
    private static let memoryLedgerPreviousFrameTag = "processing.ocr.previousFrame"
    private static let memoryLedgerRegionCacheTag = "processing.ocr.fullFrameRegionCache"
    private static let memoryLedgerTileGridTag = "processing.ocr.fullFrameTileGrid"
    private static let memoryLedgerSummaryIntervalSeconds: TimeInterval = 30

    // MARK: - Dependencies

    private let ocr: VisionOCR
    private let accessibility: AccessibilityService
    private let merger: TextMerger

    // MARK: - State

    private var config: ProcessingConfig

    // Region-based OCR state
    private var fullFrameCache: FullFrameOCRCache?
    private var previousFrame: CapturedFrame?
    private var extractingFrame = false
    private var extractionWaiters: [CheckedContinuation<Void, Never>] = []
    private var useRegionBasedOCR: Bool = true

    // Accessibility-first text: in-memory per-app quality, sampled against OCR.
    private let accessibilityQuality: AccessibilityTextQualityRegistry
    private var qualitySampler = AccessibilityQualitySampler()
    private var accessibilityQualitySamples = 0


    // Region OCR statistics
    private var totalEnergySavings: Double = 0
    private var regionOCRFrameCount = 0

    // Statistics
    private var framesProcessed = 0
    private var totalOCRTimeMs: Double = 0
    private var totalTextLength = 0
    private var errorCount = 0

    // MARK: - Initialization

    public init(
        config: ProcessingConfig = .default,
        accessibilityQuality: AccessibilityTextQualityRegistry = .shared
    ) {
        self.config = config
        self.ocr = VisionOCR(recognitionLanguages: config.recognitionLanguages)
        self.accessibility = AccessibilityService()
        self.merger = TextMerger()
        self.accessibilityQuality = accessibilityQuality
    }

    // MARK: - ProcessingProtocol

    public func initialize(config: ProcessingConfig) async throws {
        self.config = config
    }


    /// Text for a frame whose only visible window is fully covered by a good saved
    /// accessibility reference, built without pixels or Vision. nil means the frame
    /// needs OCR (and `extractText(from:)` with its image).
    public func extractTextWithoutPixels(from frame: CapturedFrame) async -> ExtractedText? {
        guard config.accessibilityEnabled, let snapshot = frame.accessibilitySnapshot,
              let normalized = frame.metadata.ocrRegions,
              let windows = WindowOCRPlanner.pixelRegions(normalized, width: frame.width, height: frame.height),
              TextSourcePlanner.accessibilityWindow(for: snapshot, in: windows) != nil else { return nil }
        let bundleID = frame.metadata.appBundleID
        // A frame due for a quality sample is read with OCR as well.
        guard !qualitySampler.wouldSample(bundleID: bundleID) else { return nil }
        let plan = TextSourcePlanner.plan(
            snapshot: snapshot, windowRegions: windows,
            prefersAccessibility: accessibilityQuality.prefersAccessibilityText(bundleID: bundleID),
            samplesQuality: false
        )
        guard plan.isAccessibilityOnly else { return nil }
        _ = qualitySampler.shouldSample(bundleID: bundleID)
        return accessibilityOnlyText(frame: frame, plan: plan, windows: windows, startTime: Date())
    }

    public func extractText(from frame: CapturedFrame) async throws -> ExtractedText {
        try await extractText(from: frame, allowingAccessibilityText: true)
    }

    public func extractTextWithOCRGeometry(from frame: CapturedFrame) async throws -> ExtractedText {
        try await extractText(from: frame, allowingAccessibilityText: false)
    }

    private func extractText(from frame: CapturedFrame, allowingAccessibilityText: Bool) async throws -> ExtractedText {
        // Actor methods reenter across OCR awaits. Keep the previous pixels and OCR cache
        // in one ordered frame transaction while requests within a frame can run concurrently.
        await beginFrameExtraction()
        defer { endFrameExtraction() }
        try Task.checkCancellation()
        let startTime = Date()
        let windowRegions = frame.metadata.ocrRegions.map {
            WindowOCRPlanner.pixelRegions($0, width: frame.width, height: frame.height) ?? []
        }
        let textPlan = allowingAccessibilityText
            ? planTextSources(for: frame, windowRegions: windowRegions)
            : TextSourceDecision(plan: .ocrOnly(windowCount: windowRegions?.count ?? 0), sampleWindow: nil)
        if textPlan.plan.isAccessibilityOnly, let windows = windowRegions {
            return accessibilityOnlyText(frame: frame, plan: textPlan.plan, windows: windows, startTime: startTime)
        }
        let instrumentation = await ProcessingExtractRequestInstrumentation.begin()
        do {
            let ocrExtraction = try await extractOCRRegions(
                from: frame,
                skippingWindows: textPlan.plan.skippedOCRWindows.compactMap { windowRegions?[$0] },
                instrumentation: instrumentation
            )
            let orderedOCRRegions = OCRReadingOrder.ordered(ocrExtraction.regions, windows: windowRegions)
            if let sampleWindow = textPlan.sampleWindow, let snapshot = frame.accessibilitySnapshot,
               let windows = windowRegions {
                // Uncorrected OCR: the corrector pulls OCR towards AX and would inflate recall.
                if let recall = TextSourcePlanner.accessibilityRecall(
                    ocrRegions: orderedOCRRegions, snapshot: snapshot, window: sampleWindow, in: windows) {
                    accessibilityQuality.record(bundleID: frame.metadata.appBundleID, recall: recall, at: Date())
                    accessibilityQualitySamples += 1
                }
            }
            var ocrRegions: [TextRegion]
            if config.accessibilityEnabled, let snapshot = frame.accessibilitySnapshot {
                ocrRegions = await AccessibilityOCRCorrector.correct(
                    orderedOCRRegions, snapshot: snapshot,
                    recognitionLanguages: config.recognitionLanguages,
                    windowRegions: windowRegions
                )
            } else {
                ocrRegions = orderedOCRRegions
            }
            if textPlan.plan.usesAccessibilityText {
                ocrRegions = OCRReadingOrder.ordered(ocrRegions + textPlan.plan.accessibilityRegions, windows: windowRegions)
            }
            let ocrStage = await instrumentation.recordOCRStage(
                ocrRegions: ocrRegions,
                schedulesReturnResidualProbes: ocrExtraction.mode == .fullFrame
            )

            let buildOutput = try await buildExtractedText(
                timestamp: frame.timestamp,
                frameHeight: frame.height,
                metadata: frame.metadata,
                ocrRegions: ocrRegions,
                startTime: startTime,
                instrumentation: instrumentation,
                textSource: textPlan.plan.textSource
            )
            await instrumentation.recordExtractCompletion(
                ocrStage: ocrStage,
                attributedResidualBytes: buildOutput.attributedResidualBytes,
                outputPayloadBytes: buildOutput.outputPayloadBytes
            )

            await instrumentation.finish()
            return buildOutput.extractedText
        } catch {
            await instrumentation.finish()
            throw error
        }
    }

    private func beginFrameExtraction() async {
        if !extractingFrame { extractingFrame = true; return }
        await withCheckedContinuation { extractionWaiters.append($0) }
    }

    private func endFrameExtraction() {
        if extractionWaiters.isEmpty { extractingFrame = false }
        else { extractionWaiters.removeFirst().resume() }
    }

    private struct TextSourceDecision {
        var plan: TextSourcePlanner.Plan
        /// Window whose AX quality this frame measures, if any.
        var sampleWindow: Int?
    }

    private func planTextSources(for frame: CapturedFrame, windowRegions: [CGRect]?) -> TextSourceDecision {
        let none = TextSourceDecision(plan: .ocrOnly(windowCount: windowRegions?.count ?? 0), sampleWindow: nil)
        guard config.accessibilityEnabled, let snapshot = frame.accessibilitySnapshot,
              let windows = windowRegions, !windows.isEmpty,
              let axWindow = TextSourcePlanner.accessibilityWindow(for: snapshot, in: windows) else { return none }
        let bundleID = frame.metadata.appBundleID
        let sample = qualitySampler.shouldSample(bundleID: bundleID)
        var plan = TextSourcePlanner.plan(
            snapshot: snapshot, windowRegions: windows,
            prefersAccessibility: accessibilityQuality.prefersAccessibilityText(bundleID: bundleID),
            samplesQuality: sample
        )
        // Full-frame OCR cannot leave a window out; only whole-frame AX text is safe then.
        if plan.usesAccessibilityText, !plan.isAccessibilityOnly, !useRegionBasedOCR {
            plan = .ocrOnly(windowCount: windows.count, accessibilityWindow: axWindow)
        }
        return TextSourceDecision(plan: plan, sampleWindow: sample ? axWindow : nil)
    }

    public func accessibilityQualitySampleCount() async -> Int { accessibilityQualitySamples }

    /// Splits regions into main content and UI chrome: the top 5% (menu bar) and
    /// bottom 5% (Dock) of the frame. Pixel coordinates, 0 = top.
    static func splitChrome(_ regions: [TextRegion], frameHeight: Int) -> (main: [TextRegion], chrome: [TextRegion]) {
        let height = max(CGFloat(frameHeight), 1)
        let top = height * 0.05, bottom = height * 0.95
        var main: [TextRegion] = [], chrome: [TextRegion] = []
        for region in regions {
            let isChrome = region.bounds.origin.y + region.bounds.height <= top || region.bounds.origin.y >= bottom
            if isChrome { chrome.append(region) } else { main.append(region) }
        }
        return (main, chrome)
    }

    private func accessibilityOnlyText(frame: CapturedFrame, plan: TextSourcePlanner.Plan,
                                       windows: [CGRect], startTime: Date) -> ExtractedText {
        let regions = OCRReadingOrder.ordered(plan.accessibilityRegions, windows: windows)
        let (main, chrome) = Self.splitChrome(regions, frameHeight: frame.height)
        let text = ExtractedText(frameID: FrameID(value: 0), timestamp: frame.timestamp, regions: main,
                                 chromeRegions: chrome, metadata: frame.metadata, textSource: .accessibility)
        framesProcessed += 1
        totalOCRTimeMs += Date().timeIntervalSince(startTime) * 1000
        totalTextLength += text.wordCount
        return text
    }

    private func extractOCRRegions(
        from frame: CapturedFrame,
        skippingWindows skippedWindows: [CGRect] = [],
        instrumentation: ProcessingExtractRequestInstrumentation
    ) async throws -> OCRExtractionOutput {
        // Apps whose text has to come from OCR may carry a transient native-density
        // copy. Read that, then map boxes back to the stored frame's pixels.
        if let image = frame.ocrImage, frame.width > 0, frame.height > 0,
           image.width > frame.width, image.height > frame.height {
            let scaleX = CGFloat(image.width) / CGFloat(frame.width)
            let scaleY = CGFloat(image.height) / CGFloat(frame.height)
            let nativeFrame = CapturedFrame(
                timestamp: frame.timestamp, imageData: image.imageData, width: image.width,
                height: image.height, bytesPerRow: image.bytesPerRow, metadata: frame.metadata
            )
            let native = try await extractOCRRegions(
                from: nativeFrame,
                skippingWindows: skippedWindows.map {
                    CGRect(x: $0.minX * scaleX, y: $0.minY * scaleY, width: $0.width * scaleX, height: $0.height * scaleY)
                },
                instrumentation: instrumentation
            )
            let mapped = native.regions.map { region in
                TextRegion(frameID: region.frameID, text: region.text,
                           bounds: CGRect(x: region.bounds.minX / scaleX, y: region.bounds.minY / scaleY,
                                          width: region.bounds.width / scaleX, height: region.bounds.height / scaleY),
                           confidence: region.confidence, createdAt: region.createdAt)
            }
            return OCRExtractionOutput(regions: mapped, mode: native.mode)
        }

        // Ensure full-frame cache is initialized for region-based OCR
        if fullFrameCache == nil {
            fullFrameCache = FullFrameOCRCache()
        }

        // Perform OCR (region-based or full-frame)
        let ocrOutput: OCRExtractionOutput

        if useRegionBasedOCR, let cache = fullFrameCache {
            // Use region-based OCR for energy efficiency
            // Tiles are used for CHANGE DETECTION only, not for OCR bounding boxes
            let result = try await ocr.recognizeTextRegionBased(
                frame: frame,
                previousFrame: previousFrame,
                cache: cache,
                config: config,
                extractInstrumentation: instrumentation,
                skippedWindows: skippedWindows
            )
            ocrOutput = OCRExtractionOutput(
                regions: result.regions,
                mode: .regionBased
            )

            // Track energy savings
            regionOCRFrameCount += 1
            totalEnergySavings += result.stats.energySavings

            // Log significant energy savings
            if result.stats.energySavings > 0.1 {
                Log.debug("[ProcessingManager] Region OCR: \(result.stats.tilesOCRed)/\(result.stats.totalTiles) tiles, \(Int(result.stats.energySavings * 100))% energy saved, \(String(format: "%.1f", result.stats.totalTimeMs))ms", category: .processing)
            }
        } else {
            // Fallback to full-frame OCR
            let regions = try await ocr.recognizeText(
                imageData: frame.imageData,
                width: frame.width,
                height: frame.height,
                bytesPerRow: frame.bytesPerRow,
                config: config,
                extractInstrumentation: instrumentation
            )
            ocrOutput = OCRExtractionOutput(
                regions: regions,
                mode: .fullFrame
            )
        }

        // Store frame for next comparison (region-based OCR)
        previousFrame = frame
        await updateMemoryLedger()
        return ocrOutput
    }

    private func buildExtractedText(
        timestamp: Date,
        frameHeight: Int,
        metadata frameMetadata: FrameMetadata,
        ocrRegions: [TextRegion],
        startTime: Date,
        instrumentation: ProcessingExtractRequestInstrumentation,
        textSource: TextSource = .ocr
    ) async throws -> BuildExtractedTextOutput {
        let buildStage = await instrumentation.beginBuildStage()

        // Separate UI chrome (top and bottom 5%) from main content.
        let (mainRegions, chromeRegions) = Self.splitChrome(ocrRegions, frameHeight: frameHeight)
        // AX corrections have already been applied to the OCR regions, and any AX
        // text comes from the frame's saved reference. Never query the current
        // foreground app for a historical frame.
        let fullText = mainRegions.map(\.text).joined(separator: " ")
        let chromeText = chromeRegions.map(\.text).joined(separator: " ")
        let metadata = frameMetadata

        // Create ExtractedText with separated main/chrome regions
        // Note: CapturedFrame doesn't have an ID yet (assigned by database on insert)
        let extractedText = ExtractedText(
            frameID: FrameID(value: 0), // Placeholder - will be updated by caller after DB insert
            timestamp: timestamp,
            regions: mainRegions,        // Main content regions (c0)
            chromeRegions: chromeRegions, // UI chrome regions (c1)
            fullText: fullText,          // Main content text
            chromeText: chromeText,      // UI chrome text
            metadata: metadata,
            textSource: textSource
        )
        let outputPayloadBytes = buildStage.recordOutputPayload(extractedText)

        // Update statistics
        let ocrTime = Date().timeIntervalSince(startTime) * 1000  // Convert to ms
        framesProcessed += 1
        totalOCRTimeMs += ocrTime
        totalTextLength += extractedText.wordCount

        let buildResidualBytes = await buildStage.recordBuildResidual(
            outputPayloadBytes: outputPayloadBytes
        )

        return BuildExtractedTextOutput(
            extractedText: extractedText,
            attributedResidualBytes: buildResidualBytes,
            outputPayloadBytes: outputPayloadBytes
        )
    }

    public func extractTextViaOCR(from frame: CapturedFrame) async throws -> [TextRegion] {
        return try await ocr.recognizeText(
            imageData: frame.imageData,
            width: frame.width,
            height: frame.height,
            bytesPerRow: frame.bytesPerRow,
            config: config
        )
    }

    public func extractTextViaAccessibility() async throws -> [TextRegion] {
        guard config.accessibilityEnabled else {
            return []
        }

        guard await accessibility.hasPermission() else {
            throw ProcessingError.accessibilityPermissionDenied
        }

        let result = try await accessibility.getFocusedAppText()

        // Convert accessibility text elements to TextRegions
        // Note: We use a dummy FrameID since AX text is not tied to a specific frame
        let dummyFrameID = FrameID(value: 0)
        return result.textElements.map { element in
            TextRegion(
                frameID: dummyFrameID,
                text: element.text,
                bounds: .zero,  // AX doesn't provide spatial info
                confidence: 1.0  // AX text is always accurate
            )
        }
    }

    // MARK: - Configuration

    public func updateConfig(_ config: ProcessingConfig) async {
        self.config = config
    }

    public func getConfig() async -> ProcessingConfig {
        return config
    }

    // MARK: - Statistics

    public func getStatistics() async -> ProcessingStatistics {
        return ProcessingStatistics(
            framesProcessed: framesProcessed,
            averageOCRTimeMs: framesProcessed > 0 ? totalOCRTimeMs / Double(framesProcessed) : 0,
            averageTextLength: framesProcessed > 0 ? totalTextLength / framesProcessed : 0,
            errorCount: errorCount
        )
    }

    /// Get region-based OCR statistics
    public func getRegionOCRStats() async -> (averageEnergySavings: Double, frameCount: Int, cacheStats: (hits: Int, misses: Int, size: Int, hitRate: Double)?) {
        let avgSavings = regionOCRFrameCount > 0 ? totalEnergySavings / Double(regionOCRFrameCount) : 0
        if let cache = fullFrameCache {
            let stats = await cache.getStats()
            return (avgSavings, regionOCRFrameCount, (stats.hits, stats.misses, stats.regionCount, stats.hitRate))
        }
        return (avgSavings, regionOCRFrameCount, nil)
    }

    // MARK: - Region-Based OCR Configuration

    /// Enable or disable region-based OCR
    /// When enabled, only changed regions are OCR'd for energy efficiency
    /// Tiles are used for change detection only - bounding boxes remain paragraph-level
    public func setRegionBasedOCR(enabled: Bool) async {
        await beginFrameExtraction()
        defer { endFrameExtraction() }
        useRegionBasedOCR = enabled
        if !enabled {
            await fullFrameCache?.invalidateAll()
            previousFrame = nil
            await updateMemoryLedger()
        }
    }

    /// Check if region-based OCR is enabled
    public func isRegionBasedOCREnabled() -> Bool {
        return useRegionBasedOCR
    }

    /// Invalidate the OCR cache (useful when significant UI changes occur)
    public func invalidateTileCache() async {
        await beginFrameExtraction()
        defer { endFrameExtraction() }
        await fullFrameCache?.invalidateAll()
        previousFrame = nil
        await updateMemoryLedger()
    }

    private func updateMemoryLedger() async {
        let previousFrameBytes = Int64(previousFrame?.imageData.count ?? 0)
        let cacheEstimate = await fullFrameCache?.memoryEstimate()

        MemoryLedger.set(
            tag: Self.memoryLedgerPreviousFrameTag,
            bytes: previousFrameBytes,
            count: previousFrame == nil ? 0 : 1,
            unit: "frames",
            function: "processing.ocr",
            kind: "previous-frame",
            note: "estimated"
        )
        MemoryLedger.set(
            tag: Self.memoryLedgerRegionCacheTag,
            bytes: cacheEstimate?.regionBytes ?? 0,
            count: cacheEstimate?.regionCount ?? 0,
            unit: "regions",
            function: "processing.ocr",
            kind: "region-cache",
            note: "estimated"
        )
        MemoryLedger.set(
            tag: Self.memoryLedgerTileGridTag,
            bytes: cacheEstimate?.tileGridBytes ?? 0,
            count: cacheEstimate?.tileCount ?? 0,
            unit: "tiles",
            function: "processing.ocr",
            kind: "tile-grid-cache",
            note: "estimated"
        )
        MemoryLedger.emitSummary(
            reason: "processing.ocr.functional_memory",
            category: .processing,
            minIntervalSeconds: Self.memoryLedgerSummaryIntervalSeconds
        )
    }
}

// MARK: - Accessibility Helpers

extension ProcessingManager {

    /// Check if Accessibility permission is granted
    public func hasAccessibilityPermission() async -> Bool {
        return await accessibility.hasPermission()
    }

    /// Request Accessibility permission (opens System Settings)
    public func requestAccessibilityPermission() async {
        await accessibility.requestPermission()
    }

    /// Get information about the frontmost application
    public func getFrontmostAppInfo() async throws -> AppInfo {
        return try await accessibility.getFrontmostAppInfo()
    }
}
