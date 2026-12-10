import XCTest
import Shared
@testable import Retrace

final class CaptureIntervalSettingsTests: XCTestCase {
    private func makeTestDefaults() -> UserDefaults {
        let suiteName = "io.retrace.tests.pause-reminder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func testMouseClickCaptureDefaultsToEnabled() {
        // Inactive until Input Monitoring is granted; the monitor never prompts on its own.
        XCTAssertTrue(SettingsDefaults.captureOnMouseClick)
        XCTAssertTrue(CaptureConfig().captureOnMouseClick)
    }

    func testStoredPreferencesKeepLegacyIntervalsOnTheTimer() {
        XCTAssertEqual(CaptureSchedulingMode.resolved(storedMode: nil, captureIntervalSeconds: nil), .eventDriven)
        XCTAssertEqual(CaptureSchedulingMode.resolved(storedMode: nil, captureIntervalSeconds: 2.0), .eventDriven)
        XCTAssertEqual(CaptureSchedulingMode.resolved(storedMode: nil, captureIntervalSeconds: 5.0), .timer)
        XCTAssertEqual(CaptureSchedulingMode.resolved(storedMode: nil, captureIntervalSeconds: 0), .timer)
        XCTAssertEqual(CaptureSchedulingMode.resolved(storedMode: "event", captureIntervalSeconds: 5.0), .eventDriven)
        XCTAssertEqual(CaptureSchedulingMode.resolved(storedMode: "timer", captureIntervalSeconds: 2.0), .timer)
        XCTAssertEqual(Resolution.capturePreference("Original"), .original)
        XCTAssertEqual(Resolution.capturePreference("1080p"), .hd1080)
        XCTAssertEqual(Resolution.capturePreference(nil), .original)
    }

    func testPauseReminderDelayUsesDefaultWhenUnset() {
        let defaults = makeTestDefaults()

        XCTAssertEqual(PauseReminderManager.remindLaterDelay(for: defaults), 30 * 60)
    }

    func testPauseReminderDelayUsesStoredMinutesWhenConfigured() {
        let defaults = makeTestDefaults()
        defaults.set(15.0, forKey: "pauseReminderDelayMinutes")

        XCTAssertEqual(PauseReminderManager.remindLaterDelay(for: defaults), 15 * 60)
    }

    func testRemainingPauseReminderDelayUsesUpdatedIntervalFromOriginalSnoozeTime() {
        let remindLaterRequestedAt = Date(timeIntervalSince1970: 1_000)
        let now = remindLaterRequestedAt.addingTimeInterval(10 * 60)

        XCTAssertEqual(
            PauseReminderManager.remainingRemindLaterDelay(
                since: remindLaterRequestedAt,
                configuredDelay: 30 * 60,
                now: now
            ),
            20 * 60,
            accuracy: 0.001
        )
    }

    func testRemainingPauseReminderDelayDropsToZeroWhenUpdatedIntervalAlreadyElapsed() {
        let remindLaterRequestedAt = Date(timeIntervalSince1970: 1_000)
        let now = remindLaterRequestedAt.addingTimeInterval(20 * 60)

        XCTAssertEqual(
            PauseReminderManager.remainingRemindLaterDelay(
                since: remindLaterRequestedAt,
                configuredDelay: 15 * 60,
                now: now
            ),
            0,
            accuracy: 0.001
        )
    }

    func testAutomaticCaptureConfigurationRequiresAtLeastOneTrigger() {
        XCTAssertTrue(
            SettingsView.hasAutomaticCaptureTrigger(
                captureIntervalSeconds: 2,
                captureOnWindowChange: false,
                captureOnMouseClick: false
            )
        )
        XCTAssertTrue(
            SettingsView.hasAutomaticCaptureTrigger(
                captureIntervalSeconds: 0,
                captureOnWindowChange: true,
                captureOnMouseClick: false
            )
        )
        XCTAssertTrue(
            SettingsView.hasAutomaticCaptureTrigger(
                captureIntervalSeconds: 0,
                captureOnWindowChange: false,
                captureOnMouseClick: true
            )
        )
        XCTAssertFalse(
            SettingsView.hasAutomaticCaptureTrigger(
                captureIntervalSeconds: 0,
                captureOnWindowChange: false,
                captureOnMouseClick: false
            )
        )
    }

    func testDisablingIntervalIsRejectedWhenItWouldTurnOffAllAutomaticTriggers() {
        XCTAssertTrue(
            SettingsView.shouldRejectCaptureIntervalSelection(
                0,
                captureOnWindowChange: false,
                captureOnMouseClick: false
            )
        )
        XCTAssertFalse(
            SettingsView.shouldRejectCaptureIntervalSelection(
                0,
                captureOnWindowChange: true,
                captureOnMouseClick: false
            )
        )
    }

    func testDisablingEventDrivenTriggerIsRejectedWhenIntervalIsOffAndOtherTriggerIsOff() {
        XCTAssertTrue(
            SettingsView.shouldRejectEventDrivenTriggerDisable(
                captureIntervalSeconds: 0,
                otherEventDrivenTriggerEnabled: false
            )
        )
        XCTAssertFalse(
            SettingsView.shouldRejectEventDrivenTriggerDisable(
                captureIntervalSeconds: 2,
                otherEventDrivenTriggerEnabled: false
            )
        )
        XCTAssertFalse(
            SettingsView.shouldRejectEventDrivenTriggerDisable(
                captureIntervalSeconds: 0,
                otherEventDrivenTriggerEnabled: true
            )
        )
    }

    func testCaptureIntervalDisplayTextUsesNoneLabelWhenDisabled() {
        XCTAssertEqual(SettingsView.captureIntervalDisplayText(for: 0), "None")
    }

    func testCaptureIntervalPickerPlacesDisabledOptionAfterTimedIntervals() {
        XCTAssertEqual(CaptureIntervalPicker.intervals, [2, 5, 10, 15, 30, 60, 0])
        XCTAssertEqual(
            CaptureIntervalPicker.intervals.map(CaptureIntervalPicker.intervalLabel),
            ["2s", "5s", "10s", "15s", "30s", "1m", "None"]
        )
    }

    // MARK: - Storage estimate (event-trigger rates x measured StorageMode bytes per frame)

    private typealias EstimateInput = SettingsView.CaptureStorageEstimateInput

    private func estimateText(_ configure: (inout EstimateInput) -> Void = { _ in }) -> String {
        var input = EstimateInput()
        configure(&input)
        return SettingsView.captureStorageEstimateText(input)
    }

    private func estimateRange(_ configure: (inout EstimateInput) -> Void = { _ in }) -> SettingsView.StorageEstimateRange {
        var input = EstimateInput()
        configure(&input)
        return SettingsView.captureStorageEstimateRange(input)
    }

    private func keptFrames(_ configure: (inout EstimateInput) -> Void = { _ in }) -> (low: Double, high: Double) {
        var input = EstimateInput()
        configure(&input)
        return SettingsView.keptFramesPerActiveHour(input)
    }

    func testStorageEstimateDefaultsToHybridEventDrivenLibraryAfterThirtyDays() {
        // 125-495 kept frames an active hour, 8 active hours a day: 30 KB compacted pixels for 30 days, the last six
        // hours as 104 KB HEIC stills, 4 KB of text per frame.
        XCTAssertEqual(estimateText(), "Estimated: ~1.1 to 4.3 GB after 30 days")
    }

    func testStorageEstimateUsesMeasuredBytesPerStorageMode() {
        XCTAssertEqual(StorageMode.hybrid.estimatedPixelBytesPerFrame, 30_000)
        XCTAssertEqual(StorageMode.leanVideo.estimatedPixelBytesPerFrame, 30_000)
        XCTAssertEqual(StorageMode.eventStills.estimatedPixelBytesPerFrame, 104_000)
        XCTAssertEqual(StorageMode.textOnly.estimatedPixelBytesPerFrame, 0)

        XCTAssertEqual(estimateText { $0.storageMode = .textOnly }, "Estimated: ~0.1 to 0.5 GB after 30 days")
        XCTAssertEqual(estimateText { $0.storageMode = .leanVideo }, "Estimated: ~1.0 to 4.0 GB after 30 days")
        XCTAssertEqual(
            estimateText { $0.storageMode = .eventStills },
            "Estimated: ~3.2 to 10.0 GB after 30 days (storage limit)"
        )
        XCTAssertEqual(
            estimateText {
                $0.storageMode = .eventStills
                $0.maxStorageGB = 0
            },
            "Estimated: ~3.2 to 12.8 GB after 30 days"
        )

        let uncapped: [StorageMode: Double] = Dictionary(uniqueKeysWithValues: StorageMode.allCases.map { mode in
            (mode, estimateRange {
                $0.storageMode = mode
                $0.maxStorageGB = 0
            }.midpointGB)
        })
        XCTAssertLessThan(uncapped[.textOnly]!, uncapped[.leanVideo]!)
        XCTAssertLessThan(uncapped[.leanVideo]!, uncapped[.hybrid]!)
        XCTAssertLessThan(uncapped[.hybrid]!, uncapped[.eventStills]!)
    }

    func testStorageEstimateCountsEnabledEventTriggers() {
        let all = keptFrames()
        XCTAssertEqual(all.low, 125, accuracy: 0.001)
        XCTAssertEqual(all.high, 495, accuracy: 0.001)

        let withoutInputSettles = keptFrames {
            $0.captureOnTypingPause = false
            $0.captureOnScrollSettle = false
            $0.captureOnClipboardChange = false
        }
        XCTAssertEqual(withoutInputSettles.low, 88, accuracy: 0.001)
        XCTAssertEqual(withoutInputSettles.high, 330, accuracy: 0.001)

        let slowHeartbeat = keptFrames { $0.heartbeatSeconds = 60 }
        XCTAssertEqual(slowHeartbeat.low, 110, accuracy: 0.001)
        XCTAssertEqual(slowHeartbeat.high, 420, accuracy: 0.001)

        // Out-of-range heartbeats are clamped like the capture pipeline does (5...120 s).
        let clampedHeartbeat = keptFrames { $0.heartbeatSeconds = 1 }
        XCTAssertEqual(clampedHeartbeat.low, 107 + 720 * 0.05, accuracy: 0.001)
    }

    func testStorageEstimateUsesFixedIntervalInTimerMode() {
        let timer = keptFrames {
            $0.schedulingMode = .timer
            $0.captureIntervalSeconds = 2
        }
        XCTAssertEqual(timer.low, 430, accuracy: 0.001)
        XCTAssertEqual(timer.high, 960, accuracy: 0.001)
        XCTAssertEqual(
            estimateText {
                $0.schedulingMode = .timer
                $0.captureIntervalSeconds = 2
            },
            "Estimated: ~3.7 to 8.3 GB after 30 days"
        )

        // Timer mode ignores the event-only triggers; with no interval only window changes and clicks remain.
        let noInterval = keptFrames {
            $0.schedulingMode = .timer
            $0.captureIntervalSeconds = 0
        }
        XCTAssertEqual(noInterval.low, 70, accuracy: 0.001)
        XCTAssertEqual(noInterval.high, 240, accuracy: 0.001)
    }

    func testStorageEstimateFollowsPixelAndTextRetention() {
        XCTAssertEqual(estimateText { $0.pixelRetentionDays = 7 }, "Estimated: ~0.4 to 1.5 GB after 30 days")
        // Pixels never outlive the text.
        XCTAssertEqual(estimateText { $0.textRetentionDays = 3 }, "Estimated: ~0.2 to 0.6 GB after 30 days")
        // 0 keeps pixels as long as the text: the full 30 days here.
        XCTAssertEqual(
            estimateRange { $0.pixelRetentionDays = 0 },
            estimateRange { $0.pixelRetentionDays = 30 }
        )
    }

    func testStorageEstimateScalesWithDensityDeduplicationAndMouseMovement() {
        let baseline = estimateRange { $0.maxStorageGB = 0 }
        XCTAssertGreaterThan(estimateRange {
            $0.maxStorageGB = 0
            $0.pixelDensity = .native
        }.midpointGB, baseline.midpointGB * 2)
        XCTAssertGreaterThan(estimateRange {
            $0.maxStorageGB = 0
            $0.deduplicationThreshold = 1.0
        }.midpointGB, baseline.midpointGB)
        XCTAssertLessThan(estimateRange {
            $0.maxStorageGB = 0
            $0.deduplicationThreshold = 0.98
        }.midpointGB, baseline.midpointGB)

        let moving = keptFrames { $0.keepFramesOnMouseMovement = true }
        XCTAssertEqual(moving.low, 125 * 1.15, accuracy: 0.001)
        XCTAssertEqual(moving.high, 495 * 1.15, accuracy: 0.001)
    }

    func testCaptureMousePositionDirectlyControlsStorageMultiplier() {
        XCTAssertFalse(
            SettingsView.shouldApplyMousePositionStorageMultiplier(captureMousePosition: false)
        )
        XCTAssertTrue(
            SettingsView.shouldApplyMousePositionStorageMultiplier(captureMousePosition: true)
        )
    }

    func testStorageEstimateDeltaDirectionTracksIncreaseAndDecrease() {
        let baseline = estimateRange()
        let increased = estimateRange { $0.keepFramesOnMouseMovement = true }

        XCTAssertEqual(
            SettingsView.storageEstimateDeltaDirection(previous: baseline, current: increased),
            .increase
        )
        XCTAssertEqual(
            SettingsView.storageEstimateDeltaDirection(previous: increased, current: baseline),
            .decrease
        )
        XCTAssertNil(
            SettingsView.storageEstimateDeltaDirection(previous: baseline, current: baseline)
        )
    }

    func testDeduplicationThresholdSliderUsesFiveBasisPointPercentSteps() {
        XCTAssertEqual(SettingsView.deduplicationThresholdSliderStep, 0.0005, accuracy: 0.000_000_1)
    }

    func testUsesDefaultShortcutReturnsTrueForMatchingDefaultShortcut() {
        XCTAssertTrue(
            SettingsView.usesDefaultShortcut(
                SettingsShortcutKey(from: .defaultTimeline),
                for: .timeline
            )
        )
    }

    func testUsesDefaultShortcutReturnsFalseForEmptyShortcut() {
        XCTAssertFalse(
            SettingsView.usesDefaultShortcut(
                .empty,
                for: .dashboard
            )
        )
    }

    func testUsesDefaultShortcutReturnsFalseForCustomShortcut() {
        XCTAssertFalse(
            SettingsView.usesDefaultShortcut(
                SettingsShortcutKey(key: "K", modifiers: [.command, .shift]),
                for: .comment
            )
        )
    }

    func testCanClearShortcutReturnsFalseForEmptyShortcut() {
        XCTAssertFalse(SettingsView.canClearShortcut(.empty))
    }

    func testCanClearShortcutReturnsTrueForAssignedShortcut() {
        XCTAssertTrue(
            SettingsView.canClearShortcut(
                SettingsShortcutKey(from: .defaultRecording)
            )
        )
    }
}
