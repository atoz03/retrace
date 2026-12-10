import XCTest
import ImageIO
import Shared
@testable import Capture

final class CaptureTriggerSchedulingTests: XCTestCase {
    func testStartCaptureRejectsConfigurationWithoutAutomaticTriggers() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 13, pixelValue: 10)]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor
        )

        do {
            try await manager.startCapture(
                config: testConfig(
                    captureIntervalSeconds: 0,
                    captureOnWindowChange: false,
                    captureOnMouseClick: false
                )
            )
            XCTFail("Expected invalid configuration error")
        } catch let error as CaptureError {
            guard case .invalidConfiguration(let reason) = error else {
                return XCTFail("Unexpected capture error: \(error)")
            }
            XCTAssertEqual(reason, "At least one automatic capture trigger must be enabled.")
        }

        let isCapturing = await manager.isCapturing
        XCTAssertFalse(isCapturing)
    }

    func testUpdateConfigRejectsDisablingAllAutomaticTriggers() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 14, pixelValue: 10)]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 14, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor
        )

        try await manager.startCapture(config: testConfig())
        defer {
            Task { try? await manager.stopCapture() }
        }

        do {
            try await manager.updateConfig(
                testConfig(
                    captureIntervalSeconds: 0,
                    captureOnWindowChange: false,
                    captureOnMouseClick: false
                )
            )
            XCTFail("Expected invalid configuration error")
        } catch let error as CaptureError {
            guard case .invalidConfiguration(let reason) = error else {
                return XCTFail("Unexpected capture error: \(error)")
            }
            XCTAssertEqual(reason, "At least one automatic capture trigger must be enabled.")
        }

        let config = await manager.getConfig()
        XCTAssertEqual(config.captureIntervalSeconds, 1.0, accuracy: 0.0001)
        XCTAssertTrue(config.captureOnWindowChange)
        XCTAssertTrue(config.captureOnMouseClick)
    }

    func testMouseClickSchedulesExactlyOneCaptureAfterMouseUpSettleDelay() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 7, pixelValue: 10)], captureDelay: .milliseconds(100)
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 7, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor
        )

        try await manager.startCapture(config: testConfig())
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        await mouseClickMonitor.emitMouseDown()
        let captureCountBeforeMouseUp = await backend.captureCount()
        XCTAssertEqual(captureCountBeforeMouseUp, 0)

        let releasedAt = ContinuousClock.now
        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await collector.count() == 1 }
        let starts = await backend.captureStartTimes()
        XCTAssertEqual(starts.count, 1)
        if let startedAt = starts.first {
            XCTAssertGreaterThanOrEqual(releasedAt.duration(to: startedAt), .milliseconds(30),
                "Capture must respect the settle delay; completion can take longer under load")
        }
        let captureDisplayIDs = await backend.captureDisplayIDs()
        let frame = await collector.lastFrame()
        XCTAssertEqual(captureDisplayIDs, [7])
        XCTAssertEqual(frame?.metadata.captureTrigger, .click)
    }

    func testMouseClickSuppressesPendingWindowChangeCapture() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 1, pixelValue: 10)]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 1, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            appInfoProvider: FakeAppInfoProvider(
                metadata: FrameMetadata(
                    appBundleID: "com.apple.Safari",
                    appName: "Safari",
                    windowName: "Window A",
                    displayID: 1
                )
            )
        )

        try await manager.startCapture(config: testConfig())
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await displaySwitchMonitor.emitWindowChange()
        try await sleep(milliseconds: 10)
        await mouseClickMonitor.emitMouseUp()

        try await sleep(milliseconds: 90)
        let captureCount = await backend.captureCount()
        let collectedFrameCount = await collector.count()
        XCTAssertEqual(captureCount, 1)
        XCTAssertEqual(collectedFrameCount, 1)
    }

    func testMouseClickSuppressesPendingIntervalAndResetsNextInterval() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(displayID: 3, pixelValue: 10),
                makeFrame(displayID: 3, pixelValue: 80)
            ]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 3, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.02,
                mouseClickSettleDelay: 0.01,
                windowChangeSettleDelay: 0.03,
                startWithImmediateIntervalCapture: false
            )
        )

        try await manager.startCapture(
            config: testConfig(captureIntervalSeconds: 1.0)
        )
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        // Leave ample scheduling headroom instead of racing 10 ms timer gaps.
        try await sleep(milliseconds: 500)
        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await collector.count() == 1 }
        let first = await collector.lastFrame()
        XCTAssertEqual(first?.metadata.captureTrigger, .click)
        try await waitForOutcome { await collector.count() == 2 }
        let second = await collector.lastFrame()
        XCTAssertEqual(second?.metadata.captureTrigger, .interval)
        let receptions = await collector.receptionTimes()
        XCTAssertEqual(receptions.count, 2)
        if receptions.count == 2 {
            // A stale original timer would fire about half a second after the
            // click. The reset timer must wait the full configured interval.
            XCTAssertGreaterThanOrEqual(receptions[0].duration(to: receptions[1]), .milliseconds(850))
        }
        let finalCaptureCount = await backend.captureCount()
        XCTAssertEqual(finalCaptureCount, 2)
    }

    func testMouseClickWithinRefractoryIsDroppedInsteadOfBuffered() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(displayID: 5, pixelValue: 10),
                makeFrame(displayID: 5, pixelValue: 80)
            ]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 5, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let triggerRecorder = MouseClickOutcomeRecorder()
        let collector = FrameCollector()
        let clock = CaptureTestClock()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.05,
                mouseClickSettleDelay: 0.005,
                windowChangeSettleDelay: 0.03,
                startWithImmediateIntervalCapture: false
            ),
            now: { clock.now() }
        )
        await manager.setTriggerRecorder(triggerRecorder)

        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0))
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await collector.count() == 1 }
        // Advance the scheduler's injected clock, not a sleep which may resume
        // after the entire cooldown has elapsed on a loaded host.
        clock.advance(by: 0.015)
        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await triggerRecorder.contains(outcome: .debounced) }
        let countWithinCooldown = await backend.captureCount()
        XCTAssertEqual(countWithinCooldown, 1)

        // Suppression must expire: the next click outside the cooldown captures.
        clock.advance(by: 0.100)
        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await collector.count() == 2 }
        let countAfterCooldown = await backend.captureCount()
        XCTAssertEqual(countAfterCooldown, 2)
    }

    func testMouseMonitorUnavailableDoesNotBlockWindowCapture() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 2, pixelValue: 10)]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 2, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: false)
        let triggerRecorder = MouseClickOutcomeRecorder()
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor
        )
        await manager.setTriggerRecorder(triggerRecorder)

        try await manager.startCapture(config: testConfig())
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await displaySwitchMonitor.emitWindowChange()
        try await waitForOutcome { await collector.count() == 1 }

        let captureCount = await backend.captureCount()
        let collectedFrameCount = await collector.count()
        let hasMonitorUnavailableOutcome = await triggerRecorder.contains(outcome: .monitorUnavailable)
        XCTAssertEqual(captureCount, 1)
        XCTAssertEqual(collectedFrameCount, 1)
        XCTAssertTrue(hasMonitorUnavailableOutcome)
    }

    func testMouseClickMonitoringRetriesAfterPermissionGrantWithoutRestart() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 6, pixelValue: 10)]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 6, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: false)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor
        )

        try await manager.startCapture(config: testConfig())
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await mouseClickMonitor.emitMouseUp()
        try await sleep(milliseconds: 80)
        let captureCountBeforeRetry = await backend.captureCount()
        XCTAssertEqual(captureCountBeforeRetry, 0)

        await mouseClickMonitor.setStartResult(true)
        await manager.retryMouseClickMonitoringIfNeeded()
        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await collector.count() == 1 }

        let captureCountAfterRetry = await backend.captureCount()
        let collectedFrameCountAfterRetry = await collector.count()
        XCTAssertEqual(captureCountAfterRetry, 1)
        XCTAssertEqual(collectedFrameCountAfterRetry, 1)
    }

    func testClickTriggeredDuplicateFrameReportsDedupedOutcome() async throws {
        let duplicate = makeFrame(displayID: 4, pixelValue: 10)
        let backend = FakeScreenCaptureBackend(frames: [duplicate, duplicate])
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 4, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let triggerRecorder = MouseClickOutcomeRecorder()
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.01,
                mouseClickSettleDelay: 0.005,
                windowChangeSettleDelay: 0.03,
                startWithImmediateIntervalCapture: false
            )
        )
        await manager.setTriggerRecorder(triggerRecorder)

        try await manager.startCapture(config: testConfig())
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await triggerRecorder.contains(outcome: .captured) }
        // Distinct clicks must be outside the configured refractory interval.
        try await sleep(milliseconds: 25)
        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await triggerRecorder.contains(outcome: .deduped) }

        let collectedFrameCount = await collector.count()
        let hasCapturedOutcome = await triggerRecorder.contains(outcome: .captured)
        let hasDedupedOutcome = await triggerRecorder.contains(outcome: .deduped)
        XCTAssertEqual(collectedFrameCount, 1)
        XCTAssertTrue(hasCapturedOutcome)
        XCTAssertTrue(hasDedupedOutcome)
    }

    func testMouseClickFallsBackToCurrentCaptureDisplayWithoutPermission() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [makeFrame(displayID: 11, pixelValue: 30)]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 22, hasPermission: false)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor
        )

        try await manager.startCapture(config: testConfig())
        defer {
            Task { try? await manager.stopCapture() }
        }

        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await backend.captureCount() == 1 }

        let captureDisplayIDs = await backend.captureDisplayIDs()
        XCTAssertEqual(captureDisplayIDs, [22])
    }

    func testWindowChangeShortlyAfterMouseClickIsSuppressed() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(displayID: 9, pixelValue: 10),
                makeFrame(displayID: 9, pixelValue: 80)
            ]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 9, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.06,
                mouseClickSettleDelay: 0.005,
                windowChangeSettleDelay: 0.01,
                startWithImmediateIntervalCapture: false
            )
        )

        try await manager.startCapture(config: testConfig())
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await mouseClickMonitor.emitMouseUp()
        try await sleep(milliseconds: 20)
        await displaySwitchMonitor.emitWindowChange()
        try await sleep(milliseconds: 80)

        let captureCount = await backend.captureCount()
        let collectedFrameCount = await collector.count()
        XCTAssertEqual(captureCount, 1)
        XCTAssertEqual(collectedFrameCount, 1)
    }

    func testWindowChangeKeepsLatestAppActivationWhileEarlierEvaluationIsInFlight() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(
                    displayID: 15,
                    pixelValue: 20,
                    appBundleID: "com.google.Chrome",
                    appName: "Google Chrome",
                    windowName: "Docs"
                )
            ]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 15, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let firstLookupGate = AsyncGate()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            appInfoProvider: BlockingSequencedFakeAppInfoProvider(
                responses: [
                    FrameMetadata(
                        appBundleID: "com.apple.Safari",
                        appName: "Safari",
                        windowName: "Inbox",
                        displayID: 15
                    ),
                    FrameMetadata(
                        appBundleID: "com.google.Chrome",
                        appName: "Google Chrome",
                        windowName: "Docs",
                        displayID: 15
                    )
                ],
                firstLookupGate: firstLookupGate
            ),
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.02,
                mouseClickSettleDelay: 0.005,
                windowChangeSettleDelay: 0.005,
                startWithImmediateIntervalCapture: false
            )
        )

        try await manager.startCapture(
            config: testConfig(
                captureIntervalSeconds: 0,
                captureOnMouseClick: false
            )
        )
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        let firstEventTask = Task {
            await displaySwitchMonitor.emitActivationWindowChange(
                bundleID: "com.apple.Safari",
                appName: "Safari"
            )
        }
        try await sleep(milliseconds: 10)
        await displaySwitchMonitor.emitActivationWindowChange(
            bundleID: "com.google.Chrome",
            appName: "Google Chrome"
        )
        await firstLookupGate.open()
        await firstEventTask.value

        try await sleep(milliseconds: 40)
        let captureCount = await backend.captureCount()
        let collectedFrameCount = await collector.count()
        let lastCollectedFrame = await collector.lastFrame()
        XCTAssertEqual(captureCount, 1)
        XCTAssertEqual(collectedFrameCount, 1)
        XCTAssertEqual(lastCollectedFrame?.metadata.appBundleID, "com.google.Chrome")
        XCTAssertEqual(lastCollectedFrame?.metadata.windowName, "Docs")
    }

    func testActivationWindowChangeDropsFrameWhenCapturedMetadataDisagrees() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(
                    displayID: 16,
                    pixelValue: 30,
                    appBundleID: "com.google.Chrome",
                    appName: "Google Chrome",
                    windowName: "Docs"
                )
            ]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 16, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            appInfoProvider: FakeAppInfoProvider(
                metadata: FrameMetadata(
                    appBundleID: "com.apple.Safari",
                    appName: "Safari",
                    windowName: "Inbox",
                    displayID: 16
                )
            )
        )

        try await manager.startCapture(
            config: testConfig(
                captureIntervalSeconds: 0,
                captureOnMouseClick: false
            )
        )
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await displaySwitchMonitor.emitActivationWindowChange(
            bundleID: "com.apple.Safari",
            appName: "Safari"
        )

        try await sleep(milliseconds: 30)
        let captureCount = await backend.captureCount()
        let collectedFrameCount = await collector.count()
        XCTAssertEqual(captureCount, 1)
        XCTAssertEqual(collectedFrameCount, 0)
    }

    func testActivationWindowChangeRetryAfterDroppedCaptureStillSchedulesLaterRetry() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(
                    displayID: 17,
                    pixelValue: 30,
                    appBundleID: "com.google.Chrome",
                    appName: "Google Chrome",
                    windowName: "Docs"
                ),
                makeFrame(
                    displayID: 17,
                    pixelValue: 60,
                    appBundleID: "com.apple.Safari",
                    appName: "Safari",
                    windowName: "Inbox"
                )
            ]
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 17, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            appInfoProvider: FakeAppInfoProvider(
                metadata: FrameMetadata(
                    appBundleID: "com.apple.Safari",
                    appName: "Safari",
                    windowName: "Inbox",
                    displayID: 17
                )
            ),
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.02,
                mouseClickSettleDelay: 0.005,
                windowChangeSettleDelay: 0.005,
                startWithImmediateIntervalCapture: false
            )
        )

        try await manager.startCapture(
            config: testConfig(
                captureIntervalSeconds: 0,
                captureOnMouseClick: false
            )
        )
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        defer {
            streamTask.cancel()
            Task { try? await manager.stopCapture() }
        }

        await displaySwitchMonitor.emitActivationWindowChange(
            bundleID: "com.apple.Safari",
            appName: "Safari"
        )
        try await sleep(milliseconds: 35)
        await displaySwitchMonitor.emitActivationWindowChange(
            bundleID: "com.apple.Safari",
            appName: "Safari"
        )

        try await sleep(milliseconds: 45)
        let captureCount = await backend.captureCount()
        let collectedFrameCount = await collector.count()
        XCTAssertEqual(captureCount, 2)
        XCTAssertEqual(collectedFrameCount, 1)
    }

    func testOffCaptureIntervalDisablesPeriodicSchedulingButStillAllowsEventDrivenCapture() async throws {
        let backend = FakeScreenCaptureBackend(
            frames: [
                makeFrame(displayID: 12, pixelValue: 10),
                makeFrame(displayID: 12, pixelValue: 80)
            ], captureDelay: .milliseconds(100)
        )
        let displayMonitor = FakeDisplayMonitor(activeDisplayID: 12, hasPermission: true)
        let displaySwitchMonitor = FakeDisplaySwitchMonitor()
        let mouseClickMonitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            schedulingConfiguration: CaptureSchedulingConfiguration(
                minimumInterCaptureInterval: 0.02,
                mouseClickSettleDelay: 0.005,
                windowChangeSettleDelay: 0.01,
                startWithImmediateIntervalCapture: false
            )
        )

        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0))
        let stream = await manager.frameStream
        let streamTask = collectFrames(from: stream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        try await sleep(milliseconds: 80)
        let captureCountBeforeEvents = await backend.captureCount()
        XCTAssertEqual(captureCountBeforeEvents, 0)

        await displaySwitchMonitor.emitWindowChange()
        try await waitForOutcome { await collector.count() == 1 }
        let windowFrame = await collector.lastFrame()
        XCTAssertEqual(windowFrame?.metadata.captureTrigger, .windowFocus)
        let captureCountAfterWindowChange = await backend.captureCount()
        XCTAssertEqual(captureCountAfterWindowChange, 1)

        try await sleep(milliseconds: 80)
        let captureCountWithoutPeriodicReschedule = await backend.captureCount()
        XCTAssertEqual(captureCountWithoutPeriodicReschedule, 1)

        await mouseClickMonitor.emitMouseUp()
        try await waitForOutcome { await collector.count() == 2 }
        let clickFrame = await collector.lastFrame()
        XCTAssertEqual(clickFrame?.metadata.captureTrigger, .click)
        let finalCaptureCount = await backend.captureCount()
        let finalCollectedFrameCount = await collector.count()
        XCTAssertEqual(finalCaptureCount, 2)
        XCTAssertEqual(finalCollectedFrameCount, 2)
    }

    func testNativeScreenshotCandidatesPreserveDuplicateAndDimensionChangeDecisions() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent("UI/Assets.xcassets/InPageURLInstructions.imageset/safari_instructions.png") as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width / 2, height: image.height)))
        let backend = FakeScreenCaptureBackend(candidates: [image, image, crop].enumerated().map {
            CaptureFrameCandidate(image: $0.element, timestamp: Date().addingTimeInterval(Double($0.offset)), metadata: FrameMetadata(displayID: 1))
        })
        let clicks = FakeMouseClickMonitor(startResult: true)
        let manager = makeManager(backend: backend, displayMonitor: FakeDisplayMonitor(activeDisplayID: 1, hasPermission: true), displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: clicks)
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0, captureOnWindowChange: false))
        for expected in 1...3 {
            await clicks.emitMouseUp()
            for _ in 0..<100 {
                if await manager.getStatistics().totalFramesCaptured >= expected { break }
                try await sleep(milliseconds: 20)
            }
        }
        let stats = await manager.getStatistics()
        XCTAssertEqual(stats.totalFramesCaptured, 3)
        XCTAssertEqual(stats.framesDeduped, 1)
        try await manager.stopCapture()
    }

    func testFullQueuePausesCaptureUntilConsumerPullsAndStopReleasesProducer() async throws {
        let backend = FakeScreenCaptureBackend(frames: (0..<24).map {
            makeFrame(displayID: 13, pixelValue: UInt8($0), timestamp: Date(timeIntervalSince1970: Double($0)))
        })
        let manager = makeManager(backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: FakeMouseClickMonitor(startResult: true))
        let config = testConfig(captureIntervalSeconds: 0.04, captureOnWindowChange: false, captureOnMouseClick: false,
                                adaptiveCaptureEnabled: false)
        try await manager.startCapture(config: config)
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(10), clock: .continuous) }
            catch { return }
            try? await manager.stopCapture()
        }
        defer { watchdog.cancel() }
        let stream = await manager.frameStream
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await backend.captureCount() < 9, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        try await Task.sleep(for: .milliseconds(50), clock: .continuous)
        let blockedCount = await backend.captureCount()
        guard blockedCount == 9 else {
            try await manager.stopCapture()
            return XCTFail("Expected eight queued frames and one suspended capture; got \(blockedCount) captures")
        }
        var iterator = stream.makeAsyncIterator()
        for sequence in 0..<12 {
            let frame = await iterator.next()
            XCTAssertEqual(frame?.timestamp, Date(timeIntervalSince1970: Double(sequence)))
        }
        // Fill the queue again and stop with no consumer pulling. This must wake
        // the producer instead of holding shutdown hostage to storage progress.
        let secondDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await backend.captureCount() < 21, ContinuousClock.now < secondDeadline {
            try await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        let secondBlockedCount = await backend.captureCount()
        XCTAssertEqual(secondBlockedCount, 21)
        try await manager.stopCapture()
        let finished = await iterator.next()
        XCTAssertNil(finished)
        // An old suspended producer must not contaminate a restarted stream.
        try await manager.startCapture(config: config)
        var restartedIterator = await manager.frameStream.makeAsyncIterator()
        let restarted = await restartedIterator.next()
        XCTAssertEqual(restarted?.timestamp, Date(timeIntervalSince1970: 21))
        try await manager.stopCapture()
    }

    func testDisplayRetirementEventFollowsAcceptedScreenshotEvenWhenNoNewFrameArrives() async throws {
        let backend = FakeScreenCaptureBackend(frames: [makeFrame(displayID: 13, pixelValue: 10)])
        let monitor = FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true)
        let manager = makeManager(backend: backend, displayMonitor: monitor,
            displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: FakeMouseClickMonitor(startResult: true))
        let retired = expectation(description: "Capture reconciles an empty display set")
        await manager.setDisplayJournalRetirementHandler { displays in
            if displays.isEmpty { retired.fulfill() }
        }
        let config = testConfig(captureIntervalSeconds: 0.04, captureOnWindowChange: false, captureOnMouseClick: false)
        try await manager.startCapture(config: config)
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5), clock: .continuous) }
            catch { return }
            try? await manager.stopCapture()
        }
        defer { watchdog.cancel() }
        var iterator = await manager.eventStream.makeAsyncIterator()
        guard case .retainDisplays(let connected) = await iterator.next() else {
            try await manager.stopCapture()
            return XCTFail("Expected display lifecycle before first frame")
        }
        guard case .frame(let accepted) = await iterator.next() else {
            try await manager.stopCapture()
            return XCTFail("Expected accepted screenshot")
        }
        XCTAssertEqual(connected, [accepted.metadata.displayID])
        await monitor.setEmptyDisplayList(true)
        // Empty discovery uses no real screen backend and produces no new pixels.
        try await manager.updateConfig(config.updating(recordAllDisplays: true))
        guard case .retainDisplays(let remaining) = await iterator.next() else {
            try await manager.stopCapture()
            return XCTFail("Disconnect must wake an idle pipeline")
        }
        XCTAssertTrue(remaining.isEmpty)
        await fulfillment(of: [retired], timeout: 2)
        try await manager.stopCapture()
    }

    func testEmptyDisplayDiscoveryKeepsPeriodicRetriesAlive() async throws {
        let backend = FakeScreenCaptureBackend(frames: [])
        let monitor = FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true, emptyDisplayList: true)
        let manager = makeManager(backend: backend, displayMonitor: monitor,
            displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: FakeMouseClickMonitor(startResult: true))
        let config = testConfig(captureIntervalSeconds: 0.04, captureOnWindowChange: false, captureOnMouseClick: false)
            .updating(recordAllDisplays: true)
        try await manager.startCapture(config: config)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await monitor.discoveryCount() < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        let attempts = await monitor.discoveryCount()
        try await manager.stopCapture()
        XCTAssertGreaterThanOrEqual(attempts, 3)
    }

    func testGracefulStopWaitsForPersistenceAndDrainsTheInFlightScreenshot() async throws {
        let backend = FakeScreenCaptureBackend(frames: [makeFrame(displayID: 13, pixelValue: 10)])
        let manager = makeManager(backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: FakeMouseClickMonitor(startResult: true))
        let gate = AsyncGate()
        let persistenceStarted = FrameCollector()
        await manager.setFramePersistenceHandler { frame in
            await persistenceStarted.append(frame)
            await gate.wait()
            return frame
        }
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0.04,
            captureOnWindowChange: false, captureOnMouseClick: false))
        let stream = await manager.frameStream
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await persistenceStarted.count() == 0, ContinuousClock.now < deadline { await Task.yield() }
        let count = await persistenceStarted.count()
        XCTAssertEqual(count, 1)
        let stop = Task { try await manager.stopCapture(drain: true) }
        while await manager.isCapturing { await Task.yield() }
        await gate.open()
        try await stop.value
        var iterator = stream.makeAsyncIterator()
        let frame = await iterator.next()
        XCTAssertNotNil(frame)
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testPersistenceFailureDoesNotAdmitAnUnjournaledScreenshot() async throws {
        let backend = FakeScreenCaptureBackend(frames: [makeFrame(displayID: 13, pixelValue: 10)])
        let manager = makeManager(backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: FakeMouseClickMonitor(startResult: true))
        await manager.setFramePersistenceHandler { _ in throw StorageError.insufficientDiskSpace }
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0.04,
            captureOnWindowChange: false, captureOnMouseClick: false))
        var iterator = await manager.frameStream.makeAsyncIterator()
        let frame = await iterator.next()
        XCTAssertNil(frame)
        let running = await manager.isCapturing
        XCTAssertFalse(running)
    }

    func testEmergencyAbortReleasesAFullQueueDuringNormalDrain() async throws {
        let backend = FakeScreenCaptureBackend(frames: (0..<12).map {
            makeFrame(displayID: 13, pixelValue: UInt8($0))
        })
        let manager = makeManager(backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 13, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: FakeMouseClickMonitor(startResult: true))
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0.04,
            captureOnWindowChange: false, captureOnMouseClick: false, adaptiveCaptureEnabled: false))
        let stream = await manager.frameStream
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await backend.captureCount() < 9, ContinuousClock.now < deadline { await Task.yield() }
        let count = await backend.captureCount()
        XCTAssertEqual(count, 9)
        let drain = Task { try await manager.stopCapture(drain: true) }
        while await manager.isCapturing { await Task.yield() }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(3), clock: .continuous) }
            catch { return }
            XCTFail("Emergency abort did not release the draining producer")
            var fallback = stream.makeAsyncIterator()
            _ = await fallback.next()
        }
        defer { watchdog.cancel() }
        try await manager.stopCapture() // explicit emergency/abort path
        try await drain.value
        var iterator = stream.makeAsyncIterator()
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testMetadataEnrichmentDoesNotCopyAnotherAppsTitleOrURL() async throws {
        let frame = try await captureWithMetadataFallback(capturedBundleID: "com.example.editor",
                                                        lookupBundleID: "com.example.messenger")
        XCTAssertEqual(frame.metadata.appBundleID, "com.example.editor")
        XCTAssertNil(frame.metadata.appName)
        XCTAssertNil(frame.metadata.windowName)
        XCTAssertNil(frame.metadata.browserURL)
    }

    func testMetadataEnrichmentCanFillMissingFieldsFromTheSameApp() async throws {
        let frame = try await captureWithMetadataFallback(capturedBundleID: "com.example.editor",
                                                        lookupBundleID: "com.example.editor")
        XCTAssertEqual(frame.metadata.windowName, "Example document")
        XCTAssertEqual(frame.metadata.browserURL, "https://example.com/document")
    }

    func testMetadataEnrichmentCanSupplyAnEntireMissingAppIdentity() async throws {
        let frame = try await captureWithMetadataFallback(capturedBundleID: nil,
                                                        lookupBundleID: "com.example.editor")
        XCTAssertEqual(frame.metadata.appBundleID, "com.example.editor")
        XCTAssertEqual(frame.metadata.windowName, "Example document")
    }

    private func captureWithMetadataFallback(capturedBundleID: String?, lookupBundleID: String) async throws -> CapturedFrame {
        let mouse = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: FakeScreenCaptureBackend(frames: [makeFrame(displayID: 1, pixelValue: 20,
                                                                appBundleID: capturedBundleID)]),
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 1, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: mouse,
            appInfoProvider: FakeAppInfoProvider(metadata: FrameMetadata(
                appBundleID: lookupBundleID, appName: "Example app", windowName: "Example document",
                browserURL: "https://example.com/document", displayID: 1)))
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0))
        let task = collectFrames(from: await manager.frameStream, into: collector)
        defer { task.cancel() }
        await mouse.emitMouseUp()
        try await waitForOutcome { await collector.count() == 1 }
        try await manager.stopCapture()
        let frame = await collector.lastFrame()
        return try XCTUnwrap(frame)
    }

    // MARK: - Event-driven triggers

    func testTypingPauseCapturesOnceAfterKeyPressesStop() async throws {
        let backend = FakeScreenCaptureBackend(frames: [
            makeFrame(displayID: 31, pixelValue: 10),
            makeFrame(displayID: 31, pixelValue: 90)
        ])
        let monitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 31, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: monitor,
            schedulingConfiguration: eventSchedulingConfiguration()
        )
        try await manager.startCapture(config: testConfig(captureOnMouseClick: false, schedulingMode: .eventDriven))
        let streamTask = collectFrames(from: await manager.frameStream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        for _ in 0..<5 { await monitor.emit(.keyDown) }
        let duringTyping = await backend.captureCount()
        XCTAssertEqual(duringTyping, 0, "Key presses alone must not capture")

        try await waitForOutcome { await collector.count() == 1 }
        try await sleep(milliseconds: 250)
        let captures = await backend.captureCount()
        let frame = await collector.lastFrame()
        XCTAssertEqual(captures, 1, "One burst of typing yields one typing-pause capture")
        XCTAssertEqual(frame?.metadata.captureTrigger, .typingPause)
    }

    func testScrollSettleCapturesAfterScrollingStops() async throws {
        let backend = FakeScreenCaptureBackend(frames: [makeFrame(displayID: 32, pixelValue: 10)])
        let monitor = FakeMouseClickMonitor(startResult: true)
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 32, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: monitor,
            schedulingConfiguration: eventSchedulingConfiguration()
        )
        try await manager.startCapture(config: testConfig(captureOnMouseClick: false, schedulingMode: .eventDriven))
        let streamTask = collectFrames(from: await manager.frameStream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        for _ in 0..<8 { await monitor.emit(.scroll) }
        let duringScroll = await backend.captureCount()
        XCTAssertEqual(duringScroll, 0)
        try await waitForOutcome { await collector.count() == 1 }
        let frame = await collector.lastFrame()
        XCTAssertEqual(frame?.metadata.captureTrigger, .scrollSettle)
    }

    func testClipboardChangeAfterKeyPressCapturesWithoutSecondTypingCapture() async throws {
        let backend = FakeScreenCaptureBackend(frames: [
            makeFrame(displayID: 33, pixelValue: 10),
            makeFrame(displayID: 33, pixelValue: 90)
        ])
        let monitor = FakeMouseClickMonitor(startResult: true)
        let probe = FakeActivityProbe()
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 33, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: monitor,
            schedulingConfiguration: eventSchedulingConfiguration(),
            activityProbe: probe
        )
        try await manager.startCapture(config: testConfig(captureOnMouseClick: false, schedulingMode: .eventDriven))
        let streamTask = collectFrames(from: await manager.frameStream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        probe.advancePasteboard()
        await monitor.emit(.keyDown)
        try await waitForOutcome { await collector.count() == 1 }
        try await sleep(milliseconds: 300)
        let frame = await collector.lastFrame()
        let captures = await backend.captureCount()
        XCTAssertEqual(frame?.metadata.captureTrigger, .clipboard)
        XCTAssertEqual(captures, 1, "The clipboard capture already shows the settled typing")
    }

    func testClipboardChangeCoveredByClickCaptureDoesNotCaptureAgain() async throws {
        let backend = FakeScreenCaptureBackend(frames: [
            makeFrame(displayID: 34, pixelValue: 10),
            makeFrame(displayID: 34, pixelValue: 90)
        ])
        let monitor = FakeMouseClickMonitor(startResult: true)
        let probe = FakeActivityProbe()
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 34, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: monitor,
            schedulingConfiguration: eventSchedulingConfiguration(clipboardCheckDelay: 0.12),
            activityProbe: probe
        )
        try await manager.startCapture(config: testConfig(schedulingMode: .eventDriven))
        let streamTask = collectFrames(from: await manager.frameStream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        probe.advancePasteboard()
        await monitor.emit(.click)
        try await waitForOutcome { await collector.count() == 1 }
        try await sleep(milliseconds: 300)
        let frame = await collector.lastFrame()
        let captures = await backend.captureCount()
        XCTAssertEqual(frame?.metadata.captureTrigger, .click)
        XCTAssertEqual(captures, 1)
    }

    func testHeartbeatSuspendsWhileIdleAndResumesWhenActive() async throws {
        let backend = FakeScreenCaptureBackend(frames: [makeFrame(displayID: 35, pixelValue: 10)])
        let probe = FakeActivityProbe(idle: 600)
        let collector = FrameCollector()
        let counts = TriggerCountsRecorder()
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 35, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: FakeMouseClickMonitor(startResult: true),
            schedulingConfiguration: eventSchedulingConfiguration(
                heartbeat: CaptureHeartbeatPolicy(activeInterval: 0.05, idleInterval: 0.05,
                                                  recentInputWindow: 30, suspendAfterIdle: 120)
            ),
            activityProbe: probe
        )
        await manager.setTriggerCountsRecorder(counts)
        try await manager.startCapture(config: testConfig(captureOnMouseClick: false, schedulingMode: .eventDriven))
        let streamTask = collectFrames(from: await manager.frameStream, into: collector)

        try await sleep(milliseconds: 250)
        let whileIdle = await backend.captureCount()
        XCTAssertEqual(whileIdle, 0, "No heartbeat while idle past the suspend threshold")

        probe.setIdle(1)
        try await waitForOutcome { await collector.count() == 1 }
        let frame = await collector.lastFrame()
        XCTAssertEqual(frame?.metadata.captureTrigger, .heartbeat)

        streamTask.cancel()
        try await manager.stopCapture()
        try await waitForOutcome { await counts.reports().isEmpty == false }
        let report = await counts.reports().last
        XCTAssertEqual(report?.mode, "event")
        XCTAssertEqual(report?.kept["heartbeat"], 1)
        XCTAssertEqual(report?.heartbeatSuspended, 1)
    }

    func testHeartbeatDoesNotCaptureWhileScreenIsLocked() async throws {
        let backend = FakeScreenCaptureBackend(frames: [makeFrame(displayID: 36, pixelValue: 10)])
        let probe = FakeActivityProbe(idle: 1, locked: true)
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 36, hasPermission: true),
            displaySwitchMonitor: FakeDisplaySwitchMonitor(),
            mouseClickMonitor: FakeMouseClickMonitor(startResult: true),
            schedulingConfiguration: eventSchedulingConfiguration(
                heartbeat: CaptureHeartbeatPolicy(activeInterval: 0.03, idleInterval: 0.03,
                                                  recentInputWindow: 30, suspendAfterIdle: 120)
            ),
            activityProbe: probe
        )
        try await manager.startCapture(config: testConfig(captureOnMouseClick: false, schedulingMode: .eventDriven))
        addTeardownBlock { try await manager.stopCapture() }

        try await sleep(milliseconds: 200)
        let captures = await backend.captureCount()
        XCTAssertEqual(captures, 0)
    }

    func testSwitchToAnotherAppDuringSpacingIsDeferredNotDropped() async throws {
        let backend = FakeScreenCaptureBackend(frames: [
            makeFrame(displayID: 37, pixelValue: 10, appBundleID: "com.apple.Safari", appName: "Safari"),
            makeFrame(displayID: 37, pixelValue: 90, appBundleID: "com.apple.Notes", appName: "Notes")
        ])
        let monitor = FakeMouseClickMonitor(startResult: true)
        let switches = FakeDisplaySwitchMonitor()
        let collector = FrameCollector()
        let manager = makeManager(
            backend: backend,
            displayMonitor: FakeDisplayMonitor(activeDisplayID: 37, hasPermission: true),
            displaySwitchMonitor: switches,
            mouseClickMonitor: monitor,
            appInfoProvider: FakeAppInfoProvider(metadata: FrameMetadata(
                appBundleID: "com.apple.Notes", appName: "Notes", windowName: "Note", displayID: 37)),
            schedulingConfiguration: eventSchedulingConfiguration(minimumInterCaptureInterval: 0.25)
        )
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0, schedulingMode: .eventDriven))
        let streamTask = collectFrames(from: await manager.frameStream, into: collector)
        addTeardownBlock {
            streamTask.cancel()
            try await manager.stopCapture()
        }

        await monitor.emit(.click)
        try await waitForOutcome { await collector.count() == 1 }
        await switches.emitActivationWindowChange(bundleID: "com.apple.Notes", appName: "Notes")
        try await waitForOutcome { await collector.count() == 2 }
        let starts = await backend.captureStartTimes()
        let frame = await collector.lastFrame()
        XCTAssertEqual(frame?.metadata.captureTrigger, .appSwitch)
        if starts.count == 2 {
            XCTAssertGreaterThanOrEqual(starts[0].duration(to: starts[1]), .milliseconds(200),
                "The switch waits for the minimum spacing")
        }
    }

    func testExactRepeatIsSkippedBeforePixelConversion() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent("UI/Assets.xcassets/InPageURLInstructions.imageset/safari_instructions.png") as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let metadata = FrameMetadata(appBundleID: "com.apple.Safari", windowName: "Docs", displayID: 1)
        let renamed = FrameMetadata(appBundleID: "com.apple.Safari", windowName: "Docs (edited)", displayID: 1)
        let backend = FakeScreenCaptureBackend(candidates: [
            CaptureFrameCandidate(image: image, timestamp: Date(), metadata: metadata, windowID: 7),
            CaptureFrameCandidate(image: image, timestamp: Date().addingTimeInterval(1), metadata: metadata, windowID: 7),
            CaptureFrameCandidate(image: image, timestamp: Date().addingTimeInterval(2), metadata: renamed, windowID: 7)
        ])
        let clicks = FakeMouseClickMonitor(startResult: true)
        let manager = makeManager(backend: backend, displayMonitor: FakeDisplayMonitor(activeDisplayID: 1, hasPermission: true),
                                  displaySwitchMonitor: FakeDisplaySwitchMonitor(), mouseClickMonitor: clicks)
        try await manager.startCapture(config: testConfig(captureIntervalSeconds: 0, captureOnWindowChange: false))
        for expected in 1...3 {
            await clicks.emitMouseUp()
            for _ in 0..<100 {
                if await manager.getStatistics().totalFramesCaptured >= expected { break }
                try await sleep(milliseconds: 20)
            }
        }
        let stats = await manager.getStatistics()
        let fastSkipped = await manager.fastSkippedCaptureCount
        XCTAssertEqual(stats.totalFramesCaptured, 3)
        XCTAssertEqual(stats.framesDeduped, 2, "Identical pixels are still duplicates after a title change")
        XCTAssertEqual(fastSkipped, 1, "Only the unchanged window, title and pixels skip conversion")
        try await manager.stopCapture()
    }

    private func eventSchedulingConfiguration(
        minimumInterCaptureInterval: TimeInterval = 0.02,
        clipboardCheckDelay: TimeInterval = 0.03,
        heartbeat: CaptureHeartbeatPolicy = CaptureHeartbeatPolicy()
    ) -> CaptureSchedulingConfiguration {
        CaptureSchedulingConfiguration(
            minimumInterCaptureInterval: minimumInterCaptureInterval,
            mouseClickSettleDelay: 0.005,
            windowChangeSettleDelay: 0.005,
            startWithImmediateIntervalCapture: false,
            input: CaptureInputDebouncer(
                typingPauseDelay: 0.15,
                typingMinimumSpacing: 0.4,
                scrollSettleDelay: 0.1,
                clipboardCheckDelay: clipboardCheckDelay
            ),
            heartbeat: heartbeat
        )
    }

    private func makeManager(
        backend: FakeScreenCaptureBackend,
        displayMonitor: FakeDisplayMonitor,
        displaySwitchMonitor: FakeDisplaySwitchMonitor,
        mouseClickMonitor: FakeMouseClickMonitor,
        appInfoProvider: any CaptureAppInfoProviding = FakeAppInfoProvider(
            metadata: FrameMetadata(
                appBundleID: "com.apple.Safari",
                appName: "Safari",
                windowName: "Window A",
                displayID: 1
            )
        ),
        schedulingConfiguration: CaptureSchedulingConfiguration = CaptureSchedulingConfiguration(
            minimumInterCaptureInterval: 0.02,
            mouseClickSettleDelay: 0.03,
            windowChangeSettleDelay: 0.06,
            startWithImmediateIntervalCapture: false
        ),
        now: @escaping @Sendable () -> Date = { Date() },
        activityProbe: any CaptureActivityProbing = FakeActivityProbe()
    ) -> CaptureManager {
        CaptureManager(
            config: testConfig(),
            cgWindowListCapture: backend,
            displayMonitor: displayMonitor,
            displaySwitchMonitor: displaySwitchMonitor,
            mouseClickMonitor: mouseClickMonitor,
            appInfoProvider: appInfoProvider,
            schedulingConfiguration: schedulingConfiguration,
            now: now,
            permissionCheck: { true },
            activityProbe: activityProbe
        )
    }

    /// Timer mode by default: these tests pin the fixed-interval schedule.
    /// Event-driven tests pass `.eventDriven` with a fake activity probe.
    private func testConfig(
        captureIntervalSeconds: Double = 1.0,
        captureOnWindowChange: Bool = true,
        captureOnMouseClick: Bool = true,
        adaptiveCaptureEnabled: Bool = true,
        schedulingMode: CaptureSchedulingMode = .timer
    ) -> CaptureConfig {
        CaptureConfig(
            captureIntervalSeconds: captureIntervalSeconds,
            adaptiveCaptureEnabled: adaptiveCaptureEnabled,
            deduplicationThreshold: CaptureConfig.defaultDeduplicationThreshold,
            keepFramesOnMouseMovement: false,
            maxResolution: .hd1080,
            excludedAppBundleIDs: [],
            excludePrivateWindows: false,
            showCursor: true,
            captureOnWindowChange: captureOnWindowChange,
            captureOnMouseClick: captureOnMouseClick,
            schedulingMode: schedulingMode
        )
    }

    private func makeFrame(
        displayID: UInt32,
        pixelValue: UInt8,
        appBundleID: String? = nil,
        appName: String? = nil,
        windowName: String? = nil,
        timestamp: Date = Date()
    ) -> CapturedFrame {
        let width = 4
        let height = 4
        let bytesPerRow = width * 4
        let imageData = Data(repeating: pixelValue, count: bytesPerRow * height)
        return CapturedFrame(
            timestamp: timestamp,
            imageData: imageData,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            metadata: FrameMetadata(
                appBundleID: appBundleID,
                appName: appName,
                windowName: windowName,
                displayID: displayID
            )
        )
    }

    private func collectFrames(
        from stream: AsyncStream<CapturedFrame>,
        into collector: FrameCollector
    ) -> Task<Void, Never> {
        Task {
            for await frame in stream {
                await collector.append(frame)
            }
        }
    }

    private func waitForOutcome(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        let completed = await condition()
        XCTAssertTrue(completed, "Expected capture outcome before deadline", file: file, line: line)
    }

    private func sleep(milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds), clock: .continuous)
    }
}

final class MouseClickMonitorTests: XCTestCase {
    func testStartMonitoringDoesNotRequireAccessibilityTrust() async throws {
        let launcher = MouseClickMonitorLaunchRecorder()
        let monitor = MouseClickMonitor(
            dependencies: .init(
                hasListenEventAccess: { true },
                makeSession: { _ in
                    TestMouseClickTapSession(
                        mode: .immediate(true),
                        launchRecorder: launcher
                    )
                }
            )
        )

        let started = await monitor.startMonitoring()
        let launchCount = await launcher.launchCount()
        XCTAssertTrue(started)
        XCTAssertEqual(launchCount, 1)

        await monitor.stopMonitoring()
    }

    func testConcurrentStartsShareSingleSetupAttempt() async throws {
        let launcher = MouseClickMonitorLaunchRecorder()
        let monitor = MouseClickMonitor(
            dependencies: .init(
                hasListenEventAccess: { true },
                makeSession: { _ in
                    TestMouseClickTapSession(
                        mode: .delayed(milliseconds: 20, result: true),
                        launchRecorder: launcher
                    )
                }
            )
        )

        async let first = monitor.startMonitoring()
        async let second = monitor.startMonitoring()

        let firstStarted = await first
        let secondStarted = await second
        let launchCount = await launcher.launchCount()
        XCTAssertTrue(firstStarted)
        XCTAssertTrue(secondStarted)
        XCTAssertEqual(launchCount, 1)

        await monitor.stopMonitoring()
    }

    func testStopMonitoringCancelsInFlightSetup() async throws {
        let launcher = MouseClickMonitorLaunchRecorder()
        let monitor = MouseClickMonitor(
            dependencies: .init(
                hasListenEventAccess: { true },
                makeSession: { _ in
                    TestMouseClickTapSession(
                        mode: .manual,
                        launchRecorder: launcher
                    )
                }
            )
        )

        let startTask = Task {
            await monitor.startMonitoring()
        }

        try await Task.sleep(for: .milliseconds(20), clock: .continuous)
        await monitor.stopMonitoring()

        let started = await startTask.value
        let launchCount = await launcher.launchCount()
        XCTAssertFalse(started)
        XCTAssertEqual(launchCount, 1)
    }
}

final class CaptureInputSchedulingPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func assertOffset(_ date: Date?, _ seconds: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
        guard let date else { return XCTFail("Expected a deadline", file: file, line: line) }
        XCTAssertEqual(date.timeIntervalSince(start), seconds, accuracy: 0.000_1, file: file, line: line)
    }

    func testTypingPauseWaitsForQuietAndKeepsTwoSecondSpacing() {
        var debouncer = CaptureInputDebouncer()
        debouncer.record(.keyDown, at: at(0), trackSettles: true)
        debouncer.record(.keyDown, at: at(0.5), trackSettles: true)
        assertOffset(debouncer.typingPauseDeadline, 1.2)
        XCTAssertFalse(debouncer.takeDue(at: at(1.1)).contains(.typingPause))
        XCTAssertTrue(debouncer.takeDue(at: at(1.201)).contains(.typingPause))

        // Typing resumes at once: the next pause waits for the 2 s spacing.
        debouncer.record(.keyDown, at: at(1.3), trackSettles: true)
        assertOffset(debouncer.typingPauseDeadline, 3.201)
        XCTAssertFalse(debouncer.takeDue(at: at(2.5)).contains(.typingPause))
        XCTAssertTrue(debouncer.takeDue(at: at(3.202)).contains(.typingPause))
        XCTAssertNil(debouncer.typingPauseDeadline)
    }

    func testScrollSettleAndClipboardChecks() {
        var debouncer = CaptureInputDebouncer()
        debouncer.record(.scroll, at: at(0), trackSettles: true)
        debouncer.record(.scroll, at: at(0.3), trackSettles: true)
        assertOffset(debouncer.nextDeadline, 0.7)
        XCTAssertEqual(debouncer.takeDue(at: at(0.701)), [.scrollSettle])

        debouncer.record(.click, at: at(1), trackSettles: true)
        assertOffset(debouncer.clipboardArmedAt, 1)
        XCTAssertEqual(debouncer.takeDue(at: at(1.301)), [.clipboardCheck])
        XCTAssertNil(debouncer.nextDeadline, "Clicks arm only the pasteboard check")
    }

    func testTimerModeTracksNoSettlesButStillChecksPasteboard() {
        var debouncer = CaptureInputDebouncer()
        debouncer.record(.keyDown, at: at(0), trackSettles: false)
        debouncer.record(.scroll, at: at(0), trackSettles: false)
        XCTAssertNil(debouncer.typingPauseDeadline)
        XCTAssertNil(debouncer.scrollSettleDeadline)
        XCTAssertEqual(debouncer.takeDue(at: at(1)), [.clipboardCheck])
    }

    func testCaptureAfterQuietInputSatisfiesPendingSettles() {
        var debouncer = CaptureInputDebouncer()
        debouncer.record(.keyDown, at: at(0), trackSettles: true)
        debouncer.record(.scroll, at: at(0), trackSettles: true)
        debouncer.noteCapture(at: at(0.1), quietPeriod: 0.3)
        XCTAssertNotNil(debouncer.typingPauseDeadline, "Too soon after input to show the result")
        debouncer.noteCapture(at: at(0.35), quietPeriod: 0.3)
        XCTAssertNil(debouncer.typingPauseDeadline)
        XCTAssertNil(debouncer.scrollSettleDeadline)
    }

    func testHeartbeatPolicy() {
        let policy = CaptureHeartbeatPolicy()
        XCTAssertEqual(policy.decision(secondsSinceInput: 5, screenLocked: false, displayAsleep: false), .capture(interval: 10))
        XCTAssertEqual(policy.decision(secondsSinceInput: 45, screenLocked: false, displayAsleep: false), .capture(interval: 60))
        XCTAssertEqual(policy.decision(secondsSinceInput: 121, screenLocked: false, displayAsleep: false), .suspended(recheckAfter: 60))
        XCTAssertEqual(policy.decision(secondsSinceInput: 1, screenLocked: true, displayAsleep: false), .suspended(recheckAfter: 60))
        XCTAssertEqual(policy.decision(secondsSinceInput: 1, screenLocked: false, displayAsleep: true), .suspended(recheckAfter: 60))
        XCTAssertEqual(policy.decision(secondsSinceInput: nil, screenLocked: false, displayAsleep: false), .capture(interval: 60))
    }

    func testTriggerCounterMetadataIsCountOnly() {
        var counter = CaptureTriggerCounter()
        counter.record(.typingPause, kept: true)
        counter.record(.typingPause, kept: true)
        counter.record(.click, kept: false)
        counter.recordHeartbeatSuspended()
        let metadata = counter.metadata(mode: .eventDriven)
        XCTAssertEqual(metadata["mode"] as? String, "event")
        XCTAssertEqual(metadata["kept"] as? Int, 2)
        XCTAssertEqual(metadata["deduped"] as? Int, 1)
        XCTAssertEqual(metadata["typing_pause"] as? Int, 2)
        XCTAssertEqual(metadata["heartbeatSuspended"] as? Int, 1)
        XCTAssertTrue(metadata.values.allSatisfy { $0 is Int || $0 is String })
    }

    func testStoredTriggersStayDecodableAcrossVersions() throws {
        for legacy in ["window", "interval", "mouse"] {
            XCTAssertNotNil(FrameCaptureTrigger(rawValue: legacy))
        }
        let unknown = #"{"displayID":1,"captureTrigger":"future_trigger"}"#
        let decoded = try JSONDecoder().decode(FrameMetadata.self, from: Data(unknown.utf8))
        XCTAssertNil(decoded.captureTrigger, "An unknown value from a newer version must not fail decoding")
        let current = #"{"displayID":1,"captureTrigger":"typing_pause"}"#
        XCTAssertEqual(try JSONDecoder().decode(FrameMetadata.self, from: Data(current.utf8)).captureTrigger, .typingPause)
    }
}

private actor FakeScreenCaptureBackend: ScreenCaptureBackend {
    private var candidates: [CaptureFrameCandidate] = []
    private var frames: [CapturedFrame]
    private var displayIDs: [UInt32] = []
    private let captureDelay: Duration
    private var captureStarts: [ContinuousClock.Instant] = []

    init(frames: [CapturedFrame], captureDelay: Duration = .zero) {
        self.frames = frames
        self.captureDelay = captureDelay
    }

    init(candidates: [CaptureFrameCandidate]) {
        frames = []
        self.candidates = candidates
        captureDelay = .zero
    }

    func captureCandidate(displayID: CGDirectDisplayID) async -> CaptureFrameCandidate? {
        if !candidates.isEmpty {
            captureStarts.append(.now)
            displayIDs.append(displayID)
            return candidates.removeFirst()
        }
        return await captureFrame(displayID: displayID).map { CaptureFrameCandidate(frame: $0) }
    }

    func startCapture(config: CaptureConfig, displayID: CGDirectDisplayID?) async throws {}
    func stopCapture() async throws {}
    func updateConfig(_ config: CaptureConfig) async throws {}
    func disableFaceBlurForConferenceCall(callID: String) async -> Bool { true }
    func setOnConferenceFramePrivacyEvent(
        _ callback: (@Sendable (ConferenceFramePrivacyEvent) async -> Void)?
    ) async {}

    func captureFrame(displayID: CGDirectDisplayID) async -> CapturedFrame? {
        captureStarts.append(.now)
        if captureDelay > .zero { try? await Task.sleep(for: captureDelay, clock: .continuous) }
        displayIDs.append(displayID)
        guard !frames.isEmpty else { return nil }
        return frames.removeFirst()
    }

    func captureStartTimes() -> [ContinuousClock.Instant] { captureStarts }

    func captureCount() -> Int {
        displayIDs.count
    }

    func captureDisplayIDs() -> [UInt32] {
        displayIDs
    }
}

private actor FakeDisplayMonitor: CaptureDisplayMonitoring {
    private let activeDisplayID: UInt32
    private let hasPermission: Bool
    private var emptyDisplayList: Bool
    func setEmptyDisplayList(_ empty: Bool) { emptyDisplayList = empty }
    private var discoveries = 0
    func discoveryCount() -> Int { discoveries }

    init(activeDisplayID: UInt32, hasPermission: Bool, emptyDisplayList: Bool = false) {
        self.activeDisplayID = activeDisplayID
        self.hasPermission = hasPermission
        self.emptyDisplayList = emptyDisplayList
    }

    func getAvailableDisplays() async throws -> [DisplayInfo] {
        discoveries += 1
        if emptyDisplayList { return [] }
        return [
            DisplayInfo(
                id: activeDisplayID,
                width: 100,
                height: 100,
                scaleFactor: 1,
                isMain: true,
                name: "Test"
            )
        ]
    }

    func getFocusedDisplay() async throws -> DisplayInfo? {
        (try await getAvailableDisplays()).first
    }

    func getActiveDisplayID() -> UInt32 {
        activeDisplayID
    }

    func getActiveDisplayIDWithPermissionStatus() -> (UInt32, Bool) {
        (activeDisplayID, hasPermission)
    }
}

private actor FakeDisplaySwitchMonitor: CaptureDisplaySwitchMonitoring {
    private var onDisplaySwitch: (@Sendable (UInt32, UInt32) async -> Void)?
    private var onAccessibilityPermissionDenied: (@Sendable () async -> Void)?
    private var onWindowChange: (@Sendable (WindowChangeEvent) async -> Void)?
    private var nextEventID: UInt64 = 0

    func setOnDisplaySwitch(_ callback: (@Sendable (UInt32, UInt32) async -> Void)?) {
        onDisplaySwitch = callback
    }

    func setOnAccessibilityPermissionDenied(_ callback: (@Sendable () async -> Void)?) {
        onAccessibilityPermissionDenied = callback
    }

    func setOnWindowChange(_ callback: (@Sendable (WindowChangeEvent) async -> Void)?) {
        onWindowChange = callback
    }

    func startMonitoring(initialDisplayID: UInt32) {}
    func stopMonitoring() async {}

    func emitWindowChange() async {
        nextEventID += 1
        await onWindowChange?(
            WindowChangeEvent(
                id: nextEventID,
                source: .axActivation,
                observedAt: Date(),
                activatedApp: nil,
                workspaceFrontmostApp: nil
            )
        )
    }

    func emitActivationWindowChange(bundleID: String, appName: String) async {
        nextEventID += 1
        let activatedApp = CaptureAppSnapshot(
            name: appName,
            bundleID: bundleID,
            pid: 42
        )
        await onWindowChange?(
            WindowChangeEvent(
                id: nextEventID,
                source: .appActivation,
                observedAt: Date(),
                activatedApp: activatedApp,
                workspaceFrontmostApp: activatedApp
            )
        )
    }
}

private actor FakeMouseClickMonitor: CaptureMouseClickMonitoring {
    private var startResult: Bool
    private var inputCallback: (@Sendable (CaptureInputEvent) async -> Void)?
    private var isMonitoring = false

    init(startResult: Bool) {
        self.startResult = startResult
    }

    func setOnInputEvent(_ callback: (@Sendable (CaptureInputEvent) async -> Void)?) {
        inputCallback = callback
    }

    func emit(_ event: CaptureInputEvent) async {
        guard isMonitoring else { return }
        await inputCallback?(event)
    }

    func startMonitoring() async -> Bool {
        isMonitoring = startResult
        return startResult
    }

    func stopMonitoring() async {
        isMonitoring = false
    }

    func setStartResult(_ startResult: Bool) {
        self.startResult = startResult
    }

    func emitMouseDown() async {}

    func emitMouseUp() async {
        await emit(.click)
    }
}

private struct FakeAppInfoProvider: CaptureAppInfoProviding {
    let metadata: FrameMetadata

    func getFrontmostAppInfo(
        includeBrowserURL: Bool,
        preferredDisplayID: CGDirectDisplayID?
    ) async -> FrameMetadata {
        metadata
    }
}

private actor BlockingSequencedFakeAppInfoProvider: CaptureAppInfoProviding {
    private var responses: [FrameMetadata]
    let firstLookupGate: AsyncGate

    init(responses: [FrameMetadata], firstLookupGate: AsyncGate) {
        self.responses = responses
        self.firstLookupGate = firstLookupGate
    }

    private var lookupCount = 0

    func getFrontmostAppInfo(
        includeBrowserURL: Bool,
        preferredDisplayID: CGDirectDisplayID?
    ) async -> FrameMetadata {
        lookupCount += 1
        let lookupNumber = lookupCount
        if lookupNumber == 1 {
            await firstLookupGate.wait()
        }
        guard let firstResponse = responses.first else {
            return FrameMetadata(displayID: preferredDisplayID ?? 0)
        }
        if responses.count > 1 {
            responses.removeFirst()
        }
        return firstResponse
    }
}

private actor FrameCollector {
    private var frames: [CapturedFrame] = []
    private var receptions: [ContinuousClock.Instant] = []

    func append(_ frame: CapturedFrame) {
        frames.append(frame)
        receptions.append(.now)
    }

    func receptionTimes() -> [ContinuousClock.Instant] { receptions }

    func count() -> Int {
        frames.count
    }

    func lastFrame() -> CapturedFrame? {
        frames.last
    }
}

private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor MouseClickOutcomeRecorder {
    private var outcomes: [MouseClickCaptureOutcome] = []

    func append(_ outcome: MouseClickCaptureOutcome) {
        outcomes.append(outcome)
    }

    func contains(outcome: MouseClickCaptureOutcome) -> Bool {
        outcomes.contains(outcome)
    }
}

private actor MouseClickMonitorLaunchRecorder {
    private var launchCountValue = 0

    func recordLaunch() {
        launchCountValue += 1
    }

    func launchCount() -> Int {
        launchCountValue
    }
}

private extension CaptureManager {
    func setTriggerRecorder(_ recorder: MouseClickOutcomeRecorder) {
        onMouseClickCaptureOutcome = { outcome, _ in
            await recorder.append(outcome)
        }
    }
}

private final class TestMouseClickTapSession: MouseClickTapSessionControlling, @unchecked Sendable {
    enum Mode {
        case immediate(Bool)
        case delayed(milliseconds: Int, result: Bool)
        case manual
    }

    private let mode: Mode
    private let launchRecorder: MouseClickMonitorLaunchRecorder
    private let stateLock = NSLock()
    private var startContinuation: CheckedContinuation<Bool, Never>?

    init(
        mode: Mode,
        launchRecorder: MouseClickMonitorLaunchRecorder
    ) {
        self.mode = mode
        self.launchRecorder = launchRecorder
    }

    func start() async -> Bool {
        await launchRecorder.recordLaunch()

        switch mode {
        case let .immediate(result):
            return result
        case let .delayed(milliseconds, result):
            return await withCheckedContinuation { continuation in
                storeContinuation(continuation)
                Task {
                    try? await Task.sleep(for: .milliseconds(milliseconds), clock: .continuous)
                    self.resumeStartIfNeeded(result)
                }
            }
        case .manual:
            return await withCheckedContinuation { continuation in
                storeContinuation(continuation)
            }
        }
    }

    func stop() async {
        resumeStartIfNeeded(false)
    }

    private func storeContinuation(_ continuation: CheckedContinuation<Bool, Never>) {
        stateLock.lock()
        startContinuation = continuation
        stateLock.unlock()
    }

    private func resumeStartIfNeeded(_ result: Bool) {
        stateLock.lock()
        let continuation = startContinuation
        startContinuation = nil
        stateLock.unlock()

        continuation?.resume(returning: result)
    }
}

/// Only tests advance this clock; capture reads it from its actor/executor.
private final class CaptureTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_700_000_000)

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        date = date.addingTimeInterval(seconds)
    }
}

private final class FakeActivityProbe: CaptureActivityProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var idle: TimeInterval?
    private var locked: Bool
    private var asleep: Bool
    private var changeCount = 0

    init(idle: TimeInterval? = 1, locked: Bool = false, asleep: Bool = false) {
        self.idle = idle
        self.locked = locked
        self.asleep = asleep
    }

    func secondsSinceSystemInput() -> TimeInterval? { lock.withLock { idle } }
    func isScreenLocked() -> Bool { lock.withLock { locked } }
    func isDisplayAsleep(_ displayID: CGDirectDisplayID) -> Bool { lock.withLock { asleep } }
    func pasteboardChangeCount() async -> Int? { lock.withLock { changeCount } }

    func setIdle(_ seconds: TimeInterval?) { lock.withLock { idle = seconds } }
    /// Simulates a copy: only the change count moves.
    func advancePasteboard() { lock.withLock { changeCount += 1 } }
}

private actor TriggerCountsRecorder {
    private var received: [CaptureTriggerCountsReport] = []
    func append(_ report: CaptureTriggerCountsReport) { received.append(report) }
    func reports() -> [CaptureTriggerCountsReport] { received }
}

private extension CaptureManager {
    func setTriggerCountsRecorder(_ recorder: TriggerCountsRecorder) {
        onCaptureTriggerCounts = { report, _ in
            await recorder.append(report)
        }
    }
}
