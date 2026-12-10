import SwiftUI
import Shared
import AppKit
import App
import Database
import Carbon.HIToolbox
import ScreenCaptureKit
import SQLCipher
import ServiceManagement
import Darwin
import Carbon
import UniformTypeIdentifiers

extension SettingsView {
    static func defaultShortcut(for kind: ManagedShortcutKind) -> SettingsShortcutKey {
        switch kind {
        case .timeline:
            return SettingsShortcutKey(from: .defaultTimeline)
        case .dashboard:
            return SettingsShortcutKey(from: .defaultDashboard)
        case .recording:
            return SettingsShortcutKey(from: .defaultRecording)
        case .systemMonitor:
            return SettingsShortcutKey(from: .defaultSystemMonitor)
        case .comment:
            return SettingsShortcutKey(from: .defaultCommentCapture)
        }
    }

    static func usesDefaultShortcut(_ shortcut: SettingsShortcutKey, for kind: ManagedShortcutKind) -> Bool {
        shortcut == defaultShortcut(for: kind)
    }

    static func canClearShortcut(_ shortcut: SettingsShortcutKey) -> Bool {
        !shortcut.isEmpty
    }

    func currentShortcut(for kind: ManagedShortcutKind) -> SettingsShortcutKey {
        switch kind {
        case .timeline:
            return timelineShortcut
        case .dashboard:
            return dashboardShortcut
        case .recording:
            return recordingShortcut
        case .systemMonitor:
            return systemMonitorShortcut
        case .comment:
            return commentShortcut
        }
    }

    func recordShortcutDefaultStateMetric(for kind: ManagedShortcutKind) {
        let settingKey: String
        switch kind {
        case .timeline:
            settingKey = "timelineShortcutUsesDefault"
        case .dashboard:
            settingKey = "dashboardShortcutUsesDefault"
        case .recording:
            settingKey = "recordingShortcutUsesDefault"
        case .systemMonitor:
            settingKey = "systemMonitorShortcutUsesDefault"
        case .comment:
            settingKey = "commentShortcutUsesDefault"
        }

        DashboardViewModel.recordDeveloperSettingToggle(
            coordinator: coordinatorWrapper.coordinator,
            source: "settings.shortcuts",
            settingKey: settingKey,
            isEnabled: Self.usesDefaultShortcut(currentShortcut(for: kind), for: kind)
        )
    }

    var dashboardAppUsageViewModeSelection: DashboardAppUsageViewModeSetting {
        DashboardAppUsageViewModeSetting(rawValue: dashboardAppUsageViewMode) ?? .list
    }

    var dashboardAppUsageViewModeBinding: Binding<DashboardAppUsageViewModeSetting> {
        Binding(
            get: {
                dashboardAppUsageViewModeSelection
            },
            set: { newValue in
                dashboardAppUsageViewMode = newValue.rawValue
                DashboardViewModel.recordDeveloperSettingToggle(
                    coordinator: coordinatorWrapper.coordinator,
                    source: "settings.appearance",
                    settingKey: "dashboardAppUsageViewMode",
                    isEnabled: newValue == .hardDrive
                )
            }
        )
    }

    var pauseReminderDisplayText: String {
        if pauseReminderDelayMinutes == 0 {
            return L10n("Never")
        } else if pauseReminderDelayMinutes < 60 {
            return L10nFormat("%lld min", Int(pauseReminderDelayMinutes))
        } else {
            let hours = Int(pauseReminderDelayMinutes / 60)
            return L10nFormat("%lld hr", hours)
        }
    }

    var captureIntervalDisplayText: String {
        Self.captureIntervalDisplayText(for: captureIntervalSeconds)
    }

    /// `captureIntervalDisplayText` in the interface language; the static English form stays for tests and logs.
    var localizedCaptureIntervalDisplayText: String {
        let seconds = captureIntervalSeconds
        if seconds <= 0 {
            return L10n("None")
        } else if seconds >= 60 {
            return L10nFormat("Every %lld min", Int(seconds / 60))
        } else {
            return L10nFormat("Every %lld s", Int(seconds))
        }
    }

    static func captureIntervalDisplayText(for captureIntervalSeconds: Double) -> String {
        if captureIntervalSeconds <= 0 {
            return "None"
        } else if captureIntervalSeconds >= 60 {
            let minutes = Int(captureIntervalSeconds / 60)
            return "Every \(minutes) min"
        } else {
            return "Every \(Int(captureIntervalSeconds))s"
        }
    }

    static func hasAutomaticCaptureTrigger(
        captureIntervalSeconds: Double,
        captureOnWindowChange: Bool,
        captureOnMouseClick: Bool
    ) -> Bool {
        captureIntervalSeconds > 0 || captureOnWindowChange || captureOnMouseClick
    }

    static func shouldRejectCaptureIntervalSelection(
        _ captureIntervalSeconds: Double,
        captureOnWindowChange: Bool,
        captureOnMouseClick: Bool
    ) -> Bool {
        !hasAutomaticCaptureTrigger(
            captureIntervalSeconds: captureIntervalSeconds,
            captureOnWindowChange: captureOnWindowChange,
            captureOnMouseClick: captureOnMouseClick
        )
    }

    static func shouldRejectEventDrivenTriggerDisable(
        captureIntervalSeconds: Double,
        otherEventDrivenTriggerEnabled: Bool
    ) -> Bool {
        captureIntervalSeconds <= 0 && !otherEventDrivenTriggerEnabled
    }

    var videoQualityDisplayText: String {
        let percentage = Int(Self.normalizedVideoQuality(videoQuality) * 100)
        return "\(percentage)%"
    }

    var scrubbingAnimationDisplayText: String {
        if scrubbingAnimationDuration == 0 {
            return "None"
        } else {
            let ms = Int(scrubbingAnimationDuration * 1000)
            return "\(ms)ms"
        }
    }

    var scrubbingAnimationDescriptionText: String {
        if scrubbingAnimationDuration == 0 {
            return "Instant scrubbing with no animation"
        } else if scrubbingAnimationDuration <= 0.05 {
            return "Minimal animation for quick scrubbing"
        } else if scrubbingAnimationDuration <= 0.10 {
            return "Smooth animation for comfortable navigation"
        } else if scrubbingAnimationDuration <= 0.15 {
            return "Moderate animation for visual feedback"
        } else {
            return "Maximum animation for cinematic feel"
        }
    }

    var scrollSensitivityDisplayText: String {
        return "\(Int(scrollSensitivity * 100))%"
    }

    var scrollSensitivityDescriptionText: String {
        if scrollSensitivity <= 0.25 {
            return "Slow, precise frame-by-frame navigation"
        } else if scrollSensitivity <= 0.50 {
            return "Moderate scroll speed for careful browsing"
        } else if scrollSensitivity <= 0.75 {
            return "Balanced scroll speed for general use"
        } else {
            return "Fast scrolling for quick navigation"
        }
    }

    private static func normalizedVideoQuality(_ videoQuality: Double) -> Double {
        min(max(videoQuality, 0.0), 1.0)
    }

    // MARK: - Storage estimate

    static let deduplicationThresholdSliderStep = 0.0005
    private static let keepFramesOnMouseMovementStorageMultiplier = 1.15

    // Empirical frame-keep curve for the similarity threshold slider, normalized so the
    // default 99.85% threshold remains the 1.0x storage baseline for the 2s timer-only
    // estimate. Values through 99.80% come from the observed log sweep; 99.95% and 100%
    // use the anchored keep-count examples selected for the settings estimate.
    private static let deduplicationStorageMultiplierBaselineFrameCount = 18_016.0
    private static let deduplicationStorageMultiplierPoints: [(threshold: Double, multiplier: Double)] = [
        (threshold: 0.9800, multiplier: 16_295.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9805, multiplier: 16_306.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9810, multiplier: 16_317.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9815, multiplier: 16_328.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9820, multiplier: 16_337.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9825, multiplier: 16_353.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9830, multiplier: 16_362.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9835, multiplier: 16_382.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9840, multiplier: 16_391.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9845, multiplier: 16_401.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9850, multiplier: 16_411.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9855, multiplier: 16_424.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9860, multiplier: 16_436.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9865, multiplier: 16_458.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9870, multiplier: 16_469.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9875, multiplier: 16_479.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9880, multiplier: 16_500.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9885, multiplier: 16_510.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9890, multiplier: 16_546.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9895, multiplier: 16_573.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9900, multiplier: 16_588.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9905, multiplier: 16_599.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9910, multiplier: 16_617.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9915, multiplier: 16_637.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9920, multiplier: 16_655.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9925, multiplier: 16_667.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9930, multiplier: 16_688.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9935, multiplier: 16_707.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9940, multiplier: 16_726.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9945, multiplier: 16_739.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9950, multiplier: 16_757.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9955, multiplier: 16_776.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9960, multiplier: 16_804.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9965, multiplier: 16_837.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9970, multiplier: 16_872.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9975, multiplier: 16_915.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9980, multiplier: 17_002.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 0.9985, multiplier: 1.0),
        (threshold: 0.9995, multiplier: 23_610.0 / deduplicationStorageMultiplierBaselineFrameCount),
        (threshold: 1.0000, multiplier: 25_916.0 / deduplicationStorageMultiplierBaselineFrameCount),
    ]

    private static func deduplicationStorageMultiplier(for deduplicationThreshold: Double) -> Double {
        let normalizedThreshold = min(max(deduplicationThreshold, 0.98), 1.0)
        guard let firstPoint = deduplicationStorageMultiplierPoints.first else { return 1.0 }
        guard let lastPoint = deduplicationStorageMultiplierPoints.last else { return firstPoint.multiplier }

        if normalizedThreshold <= firstPoint.threshold {
            return firstPoint.multiplier
        }

        for index in 0..<(deduplicationStorageMultiplierPoints.count - 1) {
            let lower = deduplicationStorageMultiplierPoints[index]
            let upper = deduplicationStorageMultiplierPoints[index + 1]
            guard normalizedThreshold <= upper.threshold else { continue }

            let span = upper.threshold - lower.threshold
            guard span > 0 else { return upper.multiplier }
            let t = (normalizedThreshold - lower.threshold) / span
            return lower.multiplier + t * (upper.multiplier - lower.multiplier)
        }

        return lastPoint.multiplier
    }

    /// Inputs of the Settings storage estimate; defaults are the app's defaults.
    struct CaptureStorageEstimateInput: Equatable {
        var storageMode: StorageMode = .hybrid
        var schedulingMode: CaptureSchedulingMode = .eventDriven
        var captureIntervalSeconds: Double = 2
        var captureOnWindowChange = true
        var captureOnMouseClick = true
        var captureOnTypingPause = true
        var captureOnScrollSettle = true
        var captureOnClipboardChange = true
        var heartbeatSeconds: Double = CaptureTriggerPreferences.defaultHeartbeatSeconds
        var pixelDensity: CapturePixelDensity = .nominal
        var deduplicationThreshold: Double = CaptureConfig.defaultDeduplicationThreshold
        var keepFramesOnMouseMovement = false
        /// Days pixels are kept; 0 keeps them as long as the text.
        var pixelRetentionDays: Int = StorageMode.defaultPixelRetentionDays
        /// Days text is kept; 0 keeps it forever.
        var textRetentionDays: Int = 0
        /// Storage cap in GB; 0 turns it off.
        var maxStorageGB: Double = 10
    }

    // Planning assumptions, not measurements: active hours a day, and kept frames per active hour for each
    // trigger after deduplication at the default threshold. The scheduler bounds them (typing pauses at most
    // every 2 s, one clipboard check per click or key press, the heartbeat only while input is recent).
    // Bytes per frame are measured: `StorageMode.estimatedPixelBytesPerFrame` (HEVCLegibilityTests).
    static let estimateActiveHoursPerDay = 8.0
    static let estimateHorizonDays = 30.0
    /// Stored text per kept frame: OCR or accessibility text, its full-text index entry and region rows.
    static let estimateTextBytesPerFrame = 4_000.0
    /// Retina frames hold four times the pixels; compressed they take about three times the bytes.
    static let estimateNativeDensityMultiplier = 3.0
    static let estimateWindowChangeFramesPerHour: (low: Double, high: Double) = (30, 90)
    static let estimateClickFramesPerHour: (low: Double, high: Double) = (40, 150)
    static let estimateTypingPauseFramesPerHour: (low: Double, high: Double) = (20, 90)
    static let estimateScrollSettleFramesPerHour: (low: Double, high: Double) = (15, 60)
    static let estimateClipboardFramesPerHour: (low: Double, high: Double) = (2, 15)
    /// Shares of heartbeat and fixed-interval captures that survive deduplication.
    static let estimateHeartbeatKeptShare: (low: Double, high: Double) = (0.05, 0.25)
    static let estimateTimerKeptShare: (low: Double, high: Double) = (0.2, 0.4)

    /// Kept frames per active hour: event-trigger rates (or the fixed interval) times the deduplication curve.
    static func keptFramesPerActiveHour(_ input: CaptureStorageEstimateInput) -> (low: Double, high: Double) {
        var low = 0.0
        var high = 0.0
        func add(_ rate: (low: Double, high: Double)) {
            low += rate.low
            high += rate.high
        }
        if input.captureOnWindowChange { add(estimateWindowChangeFramesPerHour) }
        if input.captureOnMouseClick { add(estimateClickFramesPerHour) }
        switch input.schedulingMode {
        case .eventDriven:
            if input.captureOnTypingPause { add(estimateTypingPauseFramesPerHour) }
            if input.captureOnScrollSettle { add(estimateScrollSettleFramesPerHour) }
            if input.captureOnClipboardChange { add(estimateClipboardFramesPerHour) }
            let heartbeat = CaptureTriggerPreferences.clampedHeartbeat(input.heartbeatSeconds)
                ?? CaptureTriggerPreferences.defaultHeartbeatSeconds
            let beats = 3_600 / heartbeat
            add((beats * estimateHeartbeatKeptShare.low, beats * estimateHeartbeatKeptShare.high))
        case .timer:
            if input.captureIntervalSeconds > 0 {
                let captures = 3_600 / input.captureIntervalSeconds
                add((captures * estimateTimerKeptShare.low, captures * estimateTimerKeptShare.high))
            }
        }
        let multiplier = deduplicationStorageMultiplier(for: input.deduplicationThreshold)
            * (input.keepFramesOnMouseMovement ? keepFramesOnMouseMovementStorageMultiplier : 1)
        return (low * multiplier, high * multiplier)
    }

    /// Library size after 30 days: pixels for the days they are kept (hybrid keeps the last six hours as HEIC
    /// stills), plus the text, no more than the storage cap.
    static func captureStorageEstimateRange(_ input: CaptureStorageEstimateInput) -> StorageEstimateRange {
        let rate = keptFramesPerActiveHour(input)
        let horizon = estimateHorizonDays
        let textDays = input.textRetentionDays > 0 ? min(Double(input.textRetentionDays), horizon) : horizon
        let pixelDays = min(input.pixelRetentionDays > 0 ? min(Double(input.pixelRetentionDays), horizon) : horizon, textDays)
        let density = input.pixelDensity == .native ? estimateNativeDensityMultiplier : 1
        let pixelBytes = Double(input.storageMode.estimatedPixelBytesPerFrame) * density
        let hotExtraBytes = input.storageMode == .hybrid
            ? Double(StorageMode.measuredStillBytesPerFrame - StorageMode.measuredCompactedBytesPerFrame) * density
            : 0
        let hotHours = min(StorageMode.compactionHotWindow / 3_600, estimateActiveHoursPerDay)

        func gigabytes(_ framesPerHour: Double) -> Double {
            let pixelFrames = framesPerHour * estimateActiveHoursPerDay * pixelDays
            let textFrames = framesPerHour * estimateActiveHoursPerDay * textDays
            let hotFrames = pixelDays > 0 ? framesPerHour * hotHours : 0
            let bytes = pixelFrames * pixelBytes + hotFrames * hotExtraBytes + textFrames * estimateTextBytesPerFrame
            return bytes / 1_000_000_000
        }

        var low = gigabytes(rate.low)
        var high = gigabytes(rate.high)
        if input.maxStorageGB > 0 {
            low = min(low, input.maxStorageGB)
            high = min(high, input.maxStorageGB)
        }
        return sanitizedStorageEstimateRange(lowGB: low, highGB: high)
    }

    static func captureStorageEstimateText(_ input: CaptureStorageEstimateInput) -> String {
        formatStorageEstimate(range: captureStorageEstimateRange(input), capGB: input.maxStorageGB)
    }

    private static func sanitizedStorageEstimateRange(lowGB: Double, highGB: Double) -> StorageEstimateRange {
        let sanitizedLowGB = max(lowGB, 0)
        let sanitizedHighGB = max(highGB, sanitizedLowGB)
        return StorageEstimateRange(lowGB: sanitizedLowGB, highGB: sanitizedHighGB)
    }

    private static func formatStorageEstimate(range: StorageEstimateRange, capGB: Double) -> String {
        let lowStr = String(format: "%.1f", range.lowGB)
        let highStr = String(format: "%.1f", range.highGB)
        let text: String
        if range.highGB < 0.1 {
            text = "Estimated: <0.1 GB after 30 days"
        } else if lowStr == highStr {
            text = "Estimated: ~\(lowStr) GB after 30 days"
        } else {
            text = "Estimated: ~\(lowStr) to \(highStr) GB after 30 days"
        }
        if capGB > 0, range.highGB >= capGB - 0.0001 {
            return text + " (storage limit)"
        }
        return text
    }

    /// The scheduling the capture pipeline uses for the stored preferences (an explicit choice, else a customized
    /// interval keeps the timer).
    var effectiveCaptureSchedulingMode: CaptureSchedulingMode {
        CaptureSchedulingMode.resolved(storedMode: captureModeRaw, captureIntervalSeconds: captureIntervalSeconds)
    }

    var captureStorageEstimateInput: CaptureStorageEstimateInput {
        CaptureStorageEstimateInput(
            storageMode: StorageMode.resolved(storedMode: storageModeRaw),
            schedulingMode: effectiveCaptureSchedulingMode,
            captureIntervalSeconds: captureIntervalSeconds,
            captureOnWindowChange: captureOnWindowChange,
            captureOnMouseClick: captureOnMouseClick,
            captureOnTypingPause: captureOnTypingPause,
            captureOnScrollSettle: captureOnScrollSettle,
            captureOnClipboardChange: captureOnClipboardChange,
            heartbeatSeconds: captureHeartbeatSeconds,
            pixelDensity: CapturePixelDensity(rawValue: capturePixelDensityRaw) ?? .nominal,
            deduplicationThreshold: deduplicationThreshold,
            keepFramesOnMouseMovement: effectiveMousePositionStorageMultiplierEnabled,
            pixelRetentionDays: StorageMode.resolvedPixelRetentionDays(stored: pixelRetentionDays) ?? 0,
            textRetentionDays: retentionDays,
            maxStorageGB: maxStorageGB
        )
    }

    /// Estimated library size after 30 days for the current settings.
    var videoQualityEstimateText: String {
        Self.captureStorageEstimateText(captureStorageEstimateInput)
    }

    /// The estimate shown in Settings, in the interface language (`captureStorageEstimateText` stays English for tests).
    var storageEstimateValueText: String {
        Self.localizedStorageEstimateValue(range: storageEstimateRange, capGB: maxStorageGB)
    }

    var localizedStorageEstimateText: String {
        L10nFormat("Estimated: %@", storageEstimateValueText)
    }

    static func localizedStorageEstimateValue(range: StorageEstimateRange, capGB: Double) -> String {
        let lowStr = String(format: "%.1f", range.lowGB)
        let highStr = String(format: "%.1f", range.highGB)
        var text: String
        if range.highGB < 0.1 {
            text = L10n("<0.1 GB after 30 days")
        } else if lowStr == highStr {
            text = L10nFormat("~%@ GB after 30 days", lowStr)
        } else {
            text = L10nFormat("~%@ to %@ GB after 30 days", lowStr, highStr)
        }
        if capGB > 0, range.highGB >= capGB - 0.0001 {
            text += L10n(" (storage limit)")
        }
        return text
    }

    var storageEstimateRange: StorageEstimateRange {
        Self.captureStorageEstimateRange(captureStorageEstimateInput)
    }

    static func shouldApplyMousePositionStorageMultiplier(captureMousePosition: Bool) -> Bool {
        captureMousePosition
    }

    var effectiveMousePositionStorageMultiplierEnabled: Bool {
        Self.shouldApplyMousePositionStorageMultiplier(captureMousePosition: captureMousePosition)
    }

    static func storageEstimateDeltaDirection(
        previous: StorageEstimateRange,
        current: StorageEstimateRange
    ) -> StorageEstimateDeltaDirection? {
        let delta = current.midpointGB - previous.midpointGB
        if delta > 0.0001 {
            return .increase
        }
        if delta < -0.0001 {
            return .decrease
        }
        return nil
    }

    var deduplicationThresholdDisplayText: String {
        let percentage = deduplicationThreshold * 100
        return String(format: "%.2f%%", percentage)
    }

    /// Sensitivity description based on deduplication threshold
    var deduplicationSensitivityText: String {
        let threshold = deduplicationThreshold
        if threshold >= 1.0 {
            return "Records every frame (no deduplication)"
        } else if threshold >= 0.9998 {
            return "Keep the next frame when: a single word changes"
        } else if threshold >= 0.999 {
            return "Keep the next frame when: a few words change"
        } else if threshold >= 0.9985 {
            return "Keep the next frame when: several words change"
        } else if threshold >= 0.995 {
            return "Keep the next frame when: a line changes"
        } else if threshold >= 0.99 {
            return "Keep the next frame when: multiple lines change"
        } else {
            return "Keep the next frame when: a paragraph changes"
        }
    }

    var retentionDisplayText: String {
        retentionDisplayTextFor(retentionDays)
    }
}
