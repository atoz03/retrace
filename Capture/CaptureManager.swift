import Foundation
import CoreGraphics
import Shared

struct CaptureAppSnapshot: Sendable {
    let name: String?
    let bundleID: String?
    let pid: pid_t

    var logDescription: String {
        "\(Self.debugField(name)) [\(Self.debugField(bundleID))] pid=\(pid)"
    }

    func matches(bundleID otherBundleID: String?, appName otherAppName: String?) -> Bool {
        if let bundleID = Self.normalized(bundleID),
           let otherBundleID = Self.normalized(otherBundleID) {
            return bundleID == otherBundleID
        }

        if let name = Self.normalized(name),
           let otherAppName = Self.normalized(otherAppName) {
            return name == otherAppName
        }

        return false
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func debugField(_ value: String?) -> String {
        normalized(value) ?? "nil"
    }
}

enum WindowChangeEventSource: String, Sendable {
    case appActivation = "app_activation"
    case axActivation = "ax_activation"
}

struct WindowChangeEvent: Sendable {
    let id: UInt64
    let source: WindowChangeEventSource
    let observedAt: Date
    let activatedApp: CaptureAppSnapshot?
    let workspaceFrontmostApp: CaptureAppSnapshot?
    /// The AX observer reported a title change rather than a focus change or move.
    var titleChanged = false

    /// Stored trigger for captures caused by this event.
    var kind: FrameCaptureTrigger {
        switch source {
        case .appActivation: return .appSwitch
        case .axActivation: return titleChanged ? .title : .windowFocus
        }
    }
}

private struct WindowChangeSignature: Sendable {
    let normalizedTitle: String?
    let normalizedBundleID: String?

    init(metadata: FrameMetadata) {
        self.normalizedTitle = Self.normalized(metadata.windowName)
        self.normalizedBundleID = Self.normalized(metadata.appBundleID)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

protocol ScreenCaptureBackend: Actor {
    func startCapture(config: CaptureConfig, displayID: CGDirectDisplayID?) async throws
    func stopCapture() async throws
    func updateConfig(_ config: CaptureConfig) async throws
    func captureFrame(displayID: CGDirectDisplayID) async -> CapturedFrame?
    func captureCandidate(displayID: CGDirectDisplayID) async -> CaptureFrameCandidate?
    func disableFaceBlurForConferenceCall(callID: String) async -> Bool
    func setOnConferenceFramePrivacyEvent(
        _ callback: (@Sendable (ConferenceFramePrivacyEvent) async -> Void)?
    ) async
}

extension ScreenCaptureBackend {
    func captureCandidate(displayID: CGDirectDisplayID) async -> CaptureFrameCandidate? {
        await captureFrame(displayID: displayID).map { CaptureFrameCandidate(frame: $0) }
    }
}

protocol CaptureDisplayMonitoring: Actor {
    func getAvailableDisplays() async throws -> [DisplayInfo]
    func getFocusedDisplay() async throws -> DisplayInfo?
    func getActiveDisplayID() -> UInt32
    func getActiveDisplayIDWithPermissionStatus() -> (UInt32, Bool)
}

protocol CaptureDisplaySwitchMonitoring: Actor {
    func setOnDisplaySwitch(_ callback: (@Sendable (UInt32, UInt32) async -> Void)?)
    func setOnAccessibilityPermissionDenied(_ callback: (@Sendable () async -> Void)?)
    func setOnWindowChange(_ callback: (@Sendable (WindowChangeEvent) async -> Void)?)
    func startMonitoring(initialDisplayID: UInt32)
    func stopMonitoring() async
}

/// Input timing source (clicks, key presses, scrolls); kinds only, never content.
protocol CaptureMouseClickMonitoring: Actor {
    func setOnInputEvent(_ callback: (@Sendable (CaptureInputEvent) async -> Void)?)
    func startMonitoring() async -> Bool
    func stopMonitoring() async
}

protocol CaptureAppInfoProviding: Sendable {
    func getFrontmostAppInfo(
        includeBrowserURL: Bool,
        preferredDisplayID: CGDirectDisplayID?
    ) async -> FrameMetadata
}

struct CaptureSchedulingConfiguration: Sendable {
    let minimumInterCaptureInterval: TimeInterval
    let mouseClickSettleDelay: TimeInterval
    let windowChangeSettleDelay: TimeInterval
    let startWithImmediateIntervalCapture: Bool
    /// Event-driven input settles (typing pause, scroll settle, clipboard check).
    var input = CaptureInputDebouncer()
    /// Event-driven keep-alive captures.
    var heartbeat = CaptureHeartbeatPolicy()
    /// Count-only trigger metrics are reported at most this often (and at stop).
    var triggerMetricInterval: TimeInterval = 60

    static let production = CaptureSchedulingConfiguration(
        minimumInterCaptureInterval: 1.0,
        mouseClickSettleDelay: 0.35,
        windowChangeSettleDelay: 0.35,
        startWithImmediateIntervalCapture: true
    )
}

/// Per-trigger capture counts for one reporting window; counts only.
public struct CaptureTriggerCountsReport: Sendable, Equatable {
    public let mode: String
    /// Kept captures per stored trigger (`FrameCaptureTrigger` raw values).
    public let kept: [String: Int]
    public let deduped: Int
    public let heartbeatSuspended: Int
}

public enum MouseClickCaptureOutcome: String, Sendable {
    case captured
    case debounced
    case superseded
    case monitorUnavailable = "monitor_unavailable"
    case deduped
}

/// Main coordinator for screen capture
/// Implements CaptureProtocol from Shared/Protocols
public actor CaptureManager: CaptureProtocol {
    private static let automaticTriggerConfigurationErrorReason =
        "At least one automatic capture trigger must be enabled."
    private static let activationAgreementTimeout: TimeInterval = 0.15

    private enum CaptureTrigger: Sendable, Equatable {
        case mouseClick
        /// `.appSwitch`, `.windowFocus` or `.title`.
        case windowChange(FrameCaptureTrigger)
        case typingPause
        case scrollSettle
        case clipboard
        /// Fixed timer (timer mode).
        case interval
        /// Adaptive keep-alive (event-driven mode).
        case heartbeat

        var priority: Int {
            switch self {
            case .mouseClick: return 5
            case .windowChange: return 4
            case .typingPause, .scrollSettle, .clipboard: return 3
            case .interval, .heartbeat: return 1
            }
        }

        var isWindowChange: Bool {
            if case .windowChange = self { return true }
            return false
        }

        /// Settled-input triggers wait out the minimum spacing instead of being
        /// dropped: the state they capture only exists once input has stopped.
        var defersDuringRefractory: Bool {
            switch self {
            case .typingPause, .scrollSettle, .clipboard: return true
            default: return false
            }
        }

        /// Triggers caused by the user's own input on the focused display.
        var followsActiveDisplay: Bool {
            switch self {
            case .mouseClick, .typingPause, .scrollSettle, .clipboard: return true
            default: return false
            }
        }

        var stored: FrameCaptureTrigger {
            switch self {
            case .mouseClick: return .click
            case .windowChange(let kind): return kind
            case .typingPause: return .typingPause
            case .scrollSettle: return .scrollSettle
            case .clipboard: return .clipboard
            case .interval: return .interval
            case .heartbeat: return .heartbeat
            }
        }

        func settleDelay(using configuration: CaptureSchedulingConfiguration) -> TimeInterval {
            switch self {
            case .mouseClick:
                return configuration.mouseClickSettleDelay
            case .windowChange:
                return configuration.windowChangeSettleDelay
            case .typingPause, .scrollSettle, .clipboard, .interval, .heartbeat:
                return 0
            }
        }

    }

    private struct PendingCapture: Sendable {
        let trigger: CaptureTrigger
        var fireTime: Date
        let windowChangeEvent: WindowChangeEvent?
        let windowChangeSignature: WindowChangeSignature?
        /// Waits for the end of the minimum capture spacing instead of being dropped.
        var defersDuringRefractory = false
    }

    private var multiDisplayBackends: [UInt32: CGWindowListCapture] = [:]
    private var deduplicationByDisplay: [UInt32: (CaptureFrameCandidate?, CapturedFrame?, CGPoint?)] = [:]
    private var focusedDisplayID: UInt32 = 0

    private let cgWindowListCapture: any ScreenCaptureBackend
    private let displayMonitor: any CaptureDisplayMonitoring
    private let displaySwitchMonitor: any CaptureDisplaySwitchMonitoring
    private let mouseClickMonitor: any CaptureMouseClickMonitoring
    private let deduplicator: FrameDeduplicator
    private let appInfoProvider: any CaptureAppInfoProviding
    private let schedulingConfiguration: CaptureSchedulingConfiguration
    private let permissionCheck: @Sendable () async -> Bool
    private let now: @Sendable () -> Date
    private let activityProbe: any CaptureActivityProbing

    // Event-driven scheduling state. Input is recorded as kinds and times only.
    private var inputDebouncer = CaptureInputDebouncer()
    private var inputDeadlineTask: Task<Void, Never>?
    private var inputDeadlineTarget: Date?
    private var lastObservedInputAt: Date?
    private var lastPasteboardChangeCount: Int?
    private var inputDeadlineToken: UInt64 = 0
    private var triggerCounter = CaptureTriggerCounter()
    private var lastTriggerMetricFlushAt: Date?
    private var heartbeatSuspended = false
    /// Exact repeats discarded before pixel conversion (diagnostics and tests).
    private(set) var fastSkippedCaptureCount = 0

    private var currentConfig: CaptureConfig
    private var lastKeptCandidate: CaptureFrameCandidate?
    private var lastKeptFrame: CapturedFrame?
    private var lastKeptMousePosition: CGPoint?
    private var _isCapturing = false

    private var frameChannel: BoundedFrameChannel?
    private var captureGeneration: UInt64 = 0
    private var _frameStream: AsyncStream<CapturedFrame>?

    private var stats = CaptureStatistics(
        totalFramesCaptured: 0,
        framesDeduped: 0,
        averageFrameSizeBytes: 0,
        captureStartTime: nil,
        lastFrameTime: nil
    )
    private var totalCapturedBytes: Int64 = 0

    private var hasShownAccessibilityWarning = false
    private var hasReportedMouseMonitorUnavailable = false
    private var mouseClickMonitoringNeedsRetry = false

    private var lastAcceptedWindowChangeSignature: WindowChangeSignature?
    private var isWindowChangeEvaluationInFlight = false
    private var latestWindowChangeEvent: WindowChangeEvent?
    private var deferredDisplaySyncTask: Task<Void, Never>?
    private var scheduledCaptureTask: Task<Void, Never>?
    private var activeCaptureTask: Task<Void, Never>?
    private var isDrainingCapture = false
    private var framePersistenceHandler: (@Sendable (CapturedFrame) async throws -> CapturedFrame?)?

    public func setFramePersistenceHandler(_ handler: (@Sendable (CapturedFrame) async throws -> CapturedFrame?)?) {
        framePersistenceHandler = handler
    }
    private var journalDisplayIDs: Set<UInt32>?
    private var displayJournalRetirementHandler: (@Sendable (Set<UInt32>) async -> Void)?

    public func setDisplayJournalRetirementHandler(
        _ handler: (@Sendable (Set<UInt32>) async -> Void)?
    ) {
        displayJournalRetirementHandler = handler
        journalDisplayIDs = nil
    }

    /// Use either this stream or frameStream, never both.
    public var eventStream: AsyncStream<CaptureStreamEvent> {
        if frameChannel == nil { _ = frameStream }
        return frameChannel!.eventStream
    }

    private var pendingCapture: PendingCapture?
    private var lastActualCaptureTime: Date?
    private var currentCaptureDisplayID: UInt32?
    private var isCaptureExecutionInFlight = false
    private var pipelinePerformance = CapturePerformanceDiagnostics(pipeline: true)
    private static let dedupedFrameBufferLimit = 8
    private static let dedupedFrameByteLimit = 64 * 1024 * 1024
    private static let memoryLedgerCurrentFrameTag = "capture.stream.currentFrame"
    private static let memoryLedgerLastKeptFrameTag = "capture.dedup.lastKeptFrame"
    private static let memoryLedgerSummaryIntervalSeconds: TimeInterval = 5

    nonisolated(unsafe) public var onAccessibilityPermissionWarning: (() -> Void)?
    nonisolated(unsafe) public var onCaptureStopped: (@Sendable () async -> Void)?
    nonisolated(unsafe) public var onCaptureObserved: (@Sendable (Date, String) async -> Void)?
    nonisolated(unsafe) public var onMouseClickCaptureOutcome: (@Sendable (MouseClickCaptureOutcome, Date) async -> Void)?
    /// Count-only per-trigger capture totals, about once a minute and at stop.
    nonisolated(unsafe) public var onCaptureTriggerCounts: (@Sendable (CaptureTriggerCountsReport, Date) async -> Void)?
    private var onConferenceFramePrivacyEvent: (@Sendable (ConferenceFramePrivacyEvent) async -> Void)?

    public init(config: CaptureConfig = .default) {
        let displayMonitor = DisplayMonitor()
        self.currentConfig = config
        self.cgWindowListCapture = CGWindowListCapture()
        self.displayMonitor = displayMonitor
        self.displaySwitchMonitor = DisplaySwitchMonitor(displayMonitor: displayMonitor)
        self.mouseClickMonitor = MouseClickMonitor()
        self.deduplicator = FrameDeduplicator()
        self.appInfoProvider = AppInfoProvider()
        self.schedulingConfiguration = .production
        self.permissionCheck = { await PermissionChecker.hasScreenRecordingPermission() }
        self.now = { Date() }
        self.activityProbe = SystemCaptureActivityProbe()
        self.inputDebouncer = CaptureSchedulingConfiguration.production.input
    }

    init(
        config: CaptureConfig,
        cgWindowListCapture: any ScreenCaptureBackend,
        displayMonitor: any CaptureDisplayMonitoring,
        displaySwitchMonitor: any CaptureDisplaySwitchMonitoring,
        mouseClickMonitor: any CaptureMouseClickMonitoring,
        deduplicator: FrameDeduplicator = FrameDeduplicator(),
        appInfoProvider: any CaptureAppInfoProviding = AppInfoProvider(),
        schedulingConfiguration: CaptureSchedulingConfiguration = .production,
        now: @escaping @Sendable () -> Date = { Date() },
        permissionCheck: @escaping @Sendable () async -> Bool = { await PermissionChecker.hasScreenRecordingPermission() },
        activityProbe: any CaptureActivityProbing = SystemCaptureActivityProbe()
    ) {
        self.currentConfig = config
        self.cgWindowListCapture = cgWindowListCapture
        self.displayMonitor = displayMonitor
        self.displaySwitchMonitor = displaySwitchMonitor
        self.mouseClickMonitor = mouseClickMonitor
        self.deduplicator = deduplicator
        self.appInfoProvider = appInfoProvider
        self.schedulingConfiguration = schedulingConfiguration
        self.permissionCheck = permissionCheck
        self.now = now
        self.activityProbe = activityProbe
        self.inputDebouncer = schedulingConfiguration.input
    }

    public func hasPermission() async -> Bool {
        await permissionCheck()
    }

    public func requestPermission() async -> Bool {
        await PermissionChecker.requestPermission()
    }

    public func startCapture(config: CaptureConfig) async throws {
        guard !_isCapturing else { return }
        guard !isDrainingCapture else {
            throw CaptureError.invalidConfiguration(reason: "Capture is still stopping")
        }
        try validateCaptureConfiguration(config)

        guard await hasPermission() else {
            throw CaptureError.permissionDenied
        }

        self.currentConfig = config

        captureGeneration &+= 1
        await frameChannel?.abort()
        let channel = BoundedFrameChannel(frameLimit: Self.dedupedFrameBufferLimit, byteLimit: Self.dedupedFrameByteLimit)
        frameChannel = channel
        journalDisplayIDs = nil
        _frameStream = channel.stream

        let activeDisplayID = await displayMonitor.getActiveDisplayID()
        currentCaptureDisplayID = activeDisplayID

        try await cgWindowListCapture.startCapture(
            config: config,
            displayID: activeDisplayID
        )
        await cgWindowListCapture.setOnConferenceFramePrivacyEvent { [weak self] event in
            await self?.onConferenceFramePrivacyEvent?(event)
        }

        _isCapturing = true
        resetCaptureState()

        await startDisplaySwitchMonitoring(initialDisplayID: activeDisplayID)
        await configureMouseClickMonitoring(enabled: Self.wantsInputMonitoring(config))
        if config.schedulingMode == .eventDriven {
            lastPasteboardChangeCount = await activityProbe.pasteboardChangeCount()
        }

        if intervalCaptureEnabled(), schedulingConfiguration.startWithImmediateIntervalCapture {
            enqueueCapture(trigger: periodicTrigger, requestedAt: now())
        } else if intervalCaptureEnabled() {
            scheduleNextIntervalCapture(from: now())
        }
    }

    public func stopCapture() async throws {
        try await stopCapture(drain: false)
    }

    /// Normal coordinator shutdown drains persisted work; interruption uses abort.
    public func stopCapture(drain: Bool) async throws {
        guard _isCapturing else {
            if isDrainingCapture, !drain {
                captureGeneration &+= 1
                await frameChannel?.abort()
            }
            return
        }
        _isCapturing = false
        isDrainingCapture = drain
        defer { isDrainingCapture = false }
        scheduledCaptureTask?.cancel()
        scheduledCaptureTask = nil
        pendingCapture = nil
        inputDeadlineTask?.cancel()
        inputDeadlineTask = nil
        inputDeadlineTarget = nil
        inputDebouncer.reset()
        flushTriggerCounts(force: true)
        let channel = frameChannel
        if drain {
            // The consumer remains alive while the in-flight screenshot finishes
            // journaling/admission. No new screenshot starts during this wait.
            await activeCaptureTask?.value
            await channel?.finish()
        } else {
            captureGeneration &+= 1
            await channel?.abort()
        }
        if drain { captureGeneration &+= 1 }
        activeCaptureTask = nil
        frameChannel = nil
        _frameStream = nil
        isWindowChangeEvaluationInFlight = false
        latestWindowChangeEvent = nil
        deferredDisplaySyncTask?.cancel()
        deferredDisplaySyncTask = nil

        await displaySwitchMonitor.stopMonitoring()
        await mouseClickMonitor.stopMonitoring()
        await cgWindowListCapture.setOnConferenceFramePrivacyEvent(nil)
        try await cgWindowListCapture.stopCapture()
        for backend in multiDisplayBackends.values { try await backend.stopCapture() }
        multiDisplayBackends.removeAll()
        deduplicationByDisplay.removeAll()
        let reports = pipelinePerformance.flush(at: CapturePerformanceFrame.now())
        pipelinePerformance.emit(reports)

        lastKeptCandidate = nil
        lastKeptFrame = nil
        lastKeptMousePosition = nil
        lastAcceptedWindowChangeSignature = nil
        updateCaptureMemoryLedger(currentFrameBytes: 0)
        currentCaptureDisplayID = nil
        lastActualCaptureTime = nil
        totalCapturedBytes = 0
        hasShownAccessibilityWarning = false
        hasReportedMouseMonitorUnavailable = false
        isCaptureExecutionInFlight = false
    }

    public var isCapturing: Bool {
        _isCapturing
    }

    public var frameStream: AsyncStream<CapturedFrame> {
        if let stream = _frameStream {
            return stream
        }

        let channel = BoundedFrameChannel(frameLimit: Self.dedupedFrameBufferLimit, byteLimit: Self.dedupedFrameByteLimit)
        frameChannel = channel
        let stream = channel.stream
        _frameStream = stream
        return stream
    }

    public func updateConfig(_ config: CaptureConfig) async throws {
        try await applyConfigUpdate(config)
    }

    public func updateConfig(
        _ transform: @Sendable (CaptureConfig) -> CaptureConfig
    ) async throws {
        try await applyConfigUpdate(transform(currentConfig))
    }

    private func applyConfigUpdate(_ config: CaptureConfig) async throws {
        try validateCaptureConfiguration(config)
        currentConfig = config

        if _isCapturing {
            try await cgWindowListCapture.updateConfig(config)
            for backend in multiDisplayBackends.values { try await backend.updateConfig(config) }
            await configureMouseClickMonitoring(enabled: Self.wantsInputMonitoring(config))
            if config.schedulingMode != .eventDriven {
                clearInputDeadlines()
                heartbeatSuspended = false
            }
            cancelDisabledPendingRequestIfNeeded()
            scheduleNextIntervalCapture(from: lastActualCaptureTime ?? now())
        }
    }

    public func getConfig() async -> CaptureConfig { currentConfig }

    public func getAvailableDisplays() async throws -> [DisplayInfo] {
        try await displayMonitor.getAvailableDisplays()
    }

    public func getFocusedDisplay() async throws -> DisplayInfo? {
        try await displayMonitor.getFocusedDisplay()
    }

    public func disableFaceBlurForConferenceCall(callID: String) async -> Bool {
        var changed = await cgWindowListCapture.disableFaceBlurForConferenceCall(callID: callID)
        for backend in multiDisplayBackends.values {
            let updated = await backend.disableFaceBlurForConferenceCall(callID: callID)
            changed = changed || updated
        }
        return changed
    }

    public func setOnConferenceFramePrivacyEvent(
        _ callback: (@Sendable (ConferenceFramePrivacyEvent) async -> Void)?
    ) {
        onConferenceFramePrivacyEvent = callback
    }

    public func getStatistics() -> CaptureStatistics {
        stats
    }

    private func validateCaptureConfiguration(_ config: CaptureConfig) throws {
        guard config.captureIntervalSeconds > 0 || config.captureOnWindowChange || config.captureOnMouseClick else {
            throw CaptureError.invalidConfiguration(
                reason: Self.automaticTriggerConfigurationErrorReason
            )
        }
    }

    private func resetCaptureState() {
        pipelinePerformance = CapturePerformanceDiagnostics(pipeline: true)
        scheduledCaptureTask?.cancel()
        scheduledCaptureTask = nil
        pendingCapture = nil
        isWindowChangeEvaluationInFlight = false
        latestWindowChangeEvent = nil
        deferredDisplaySyncTask?.cancel()
        deferredDisplaySyncTask = nil
        lastKeptCandidate = nil
        lastKeptFrame = nil
        lastKeptMousePosition = nil
        lastAcceptedWindowChangeSignature = nil
        updateCaptureMemoryLedger(currentFrameBytes: 0)
        totalCapturedBytes = 0
        lastActualCaptureTime = nil
        hasShownAccessibilityWarning = false
        hasReportedMouseMonitorUnavailable = false
        mouseClickMonitoringNeedsRetry = false
        isCaptureExecutionInFlight = false
        clearInputDeadlines()
        lastObservedInputAt = nil
        lastPasteboardChangeCount = nil
        heartbeatSuspended = false
        triggerCounter = CaptureTriggerCounter()
        lastTriggerMetricFlushAt = now()
        stats = CaptureStatistics(
            totalFramesCaptured: 0,
            framesDeduped: 0,
            averageFrameSizeBytes: 0,
            captureStartTime: now(),
            lastFrameTime: nil
        )
    }

    private func startDisplaySwitchMonitoring(initialDisplayID: UInt32) async {
        await displaySwitchMonitor.setOnDisplaySwitch { [weak self] oldDisplayID, newDisplayID in
            await self?.handleDisplaySwitch(from: oldDisplayID, to: newDisplayID)
        }
        await displaySwitchMonitor.setOnAccessibilityPermissionDenied { [weak self] in
            await self?.handleAccessibilityPermissionDenied()
        }
        await displaySwitchMonitor.setOnWindowChange { [weak self] event in
            await self?.handleWindowChange(event)
        }
        await displaySwitchMonitor.startMonitoring(initialDisplayID: initialDisplayID)
    }

    /// The listen-only input tap serves click capture and, in event-driven mode,
    /// typing-pause, scroll-settle and clipboard checks.
    private static func wantsInputMonitoring(_ config: CaptureConfig) -> Bool {
        config.captureOnMouseClick || config.schedulingMode == .eventDriven
    }

    private func configureMouseClickMonitoring(enabled: Bool) async {
        if enabled && _isCapturing {
            await mouseClickMonitor.setOnInputEvent { [weak self] event in
                await self?.handleInputEvent(event)
            }
            let hasFullCoverage = await mouseClickMonitor.startMonitoring()
            if hasFullCoverage {
                hasReportedMouseMonitorUnavailable = false
                mouseClickMonitoringNeedsRetry = false
            } else if !hasReportedMouseMonitorUnavailable {
                mouseClickMonitoringNeedsRetry = true
                hasReportedMouseMonitorUnavailable = true
                if currentConfig.captureOnMouseClick {
                    reportMouseClickOutcome(.monitorUnavailable)
                }
            } else {
                mouseClickMonitoringNeedsRetry = true
            }
        } else {
            await mouseClickMonitor.setOnInputEvent(nil)
            await mouseClickMonitor.stopMonitoring()
            hasReportedMouseMonitorUnavailable = false
            mouseClickMonitoringNeedsRetry = false
        }
    }

    public func retryMouseClickMonitoringIfNeeded() async {
        guard _isCapturing else { return }
        guard Self.wantsInputMonitoring(currentConfig) else { return }
        guard mouseClickMonitoringNeedsRetry else { return }

        await configureMouseClickMonitoring(enabled: true)
    }

    public func suspendMouseClickMonitoringForPermissionLoss() async {
        guard _isCapturing else { return }
        guard Self.wantsInputMonitoring(currentConfig) else { return }

        mouseClickMonitoringNeedsRetry = true
        await mouseClickMonitor.stopMonitoring()
    }

    /// Input arrives as a kind only; nothing about keys, positions or deltas.
    private func handleInputEvent(_ event: CaptureInputEvent) async {
        guard _isCapturing else { return }
        let time = now()
        lastObservedInputAt = time

        if event == .click, currentConfig.captureOnMouseClick {
            enqueueCapture(trigger: .mouseClick, requestedAt: time)
        }

        guard currentConfig.schedulingMode == .eventDriven else { return }
        if heartbeatSuspended {
            resumeHeartbeat()
        }
        inputDebouncer.record(event, at: time, trackSettles: true)
        scheduleInputDeadline()
    }

    // MARK: - Event-driven input settles

    private func scheduleInputDeadline() {
        guard let deadline = inputDebouncer.nextDeadline else {
            inputDeadlineTask?.cancel()
            inputDeadlineTask = nil
            inputDeadlineTarget = nil
            return
        }
        // An earlier wake-up re-evaluates and reschedules for later deadlines.
        if inputDeadlineTask != nil, let target = inputDeadlineTarget, target <= deadline {
            return
        }
        inputDeadlineTask?.cancel()
        inputDeadlineToken &+= 1
        let token = inputDeadlineToken
        inputDeadlineTarget = deadline
        inputDeadlineTask = Task { [weak self] in
            guard let self else { return }
            let delay = deadline.timeIntervalSince(self.now())
            if delay > 0 {
                try? await Task.sleep(for: Self.sleepDuration(seconds: delay), clock: .continuous)
            }
            guard !Task.isCancelled else { return }
            await self.processInputDeadlines(token: token)
        }
    }

    private func clearInputDeadlines() {
        inputDeadlineTask?.cancel()
        inputDeadlineTask = nil
        inputDeadlineTarget = nil
        inputDebouncer.reset()
    }

    private func processInputDeadlines(token: UInt64) async {
        if token == inputDeadlineToken {
            inputDeadlineTask = nil
            inputDeadlineTarget = nil
        }
        guard _isCapturing, currentConfig.schedulingMode == .eventDriven else { return }

        let due = inputDebouncer.takeDue(at: now())
        var trigger: CaptureTrigger?
        if due.contains(.clipboardCheck), currentConfig.captureOnClipboardChange {
            let armedAt = inputDebouncer.clipboardArmedAt
            let changed = await pasteboardChangedSinceLastCheck()
            guard _isCapturing, currentConfig.schedulingMode == .eventDriven else { return }
            // A capture taken after the input that armed the check already shows
            // the moment of copying.
            let capturedSinceInput = armedAt.flatMap { armed in
                lastActualCaptureTime.map { $0 >= armed }
            } ?? false
            if changed, !capturedSinceInput {
                trigger = .clipboard
            }
        }
        if trigger == nil, due.contains(.typingPause), currentConfig.captureOnTypingPause {
            trigger = .typingPause
        }
        if trigger == nil, due.contains(.scrollSettle), currentConfig.captureOnScrollSettle {
            trigger = .scrollSettle
        }
        if let trigger {
            enqueueCapture(trigger: trigger, requestedAt: now())
        }
        scheduleInputDeadline()
    }

    /// Compares the pasteboard change count with the last one seen. The
    /// pasteboard's contents are never read.
    private func pasteboardChangedSinceLastCheck() async -> Bool {
        guard let count = await activityProbe.pasteboardChangeCount() else { return false }
        defer { lastPasteboardChangeCount = count }
        guard let previous = lastPasteboardChangeCount else { return false }
        return count != previous
    }

    // MARK: - Adaptive heartbeat

    private var periodicTrigger: CaptureTrigger {
        currentConfig.schedulingMode == .eventDriven ? .heartbeat : .interval
    }

    private func heartbeatDecision() -> CaptureHeartbeatPolicy.Decision {
        let observedIdle = lastObservedInputAt.map { max(0, now().timeIntervalSince($0)) }
        let idle = [activityProbe.secondsSinceSystemInput(), observedIdle].compactMap { $0 }.min()
        var policy = schedulingConfiguration.heartbeat
        if let seconds = currentConfig.heartbeatIntervalSeconds {
            policy.activeInterval = seconds
            policy.idleInterval = max(policy.idleInterval, seconds)
        }
        return policy.decision(
            secondsSinceInput: idle,
            screenLocked: activityProbe.isScreenLocked(),
            displayAsleep: activityProbe.isDisplayAsleep(CGDirectDisplayID(currentCaptureDisplayID ?? 0))
        )
    }

    /// Re-checks a heartbeat when it fires. When it should not capture yet (or at
    /// all, while idle, locked or asleep) it is rescheduled and false is returned.
    private func heartbeatIsDue() -> Bool {
        let time = now()
        let next: Date
        switch heartbeatDecision() {
        case .suspended(let recheckAfter):
            if !heartbeatSuspended {
                heartbeatSuspended = true
                triggerCounter.recordHeartbeatSuspended()
                Log.debug("[CaptureManager] Heartbeat suspended while idle, locked or asleep", category: .capture)
            }
            next = time.addingTimeInterval(recheckAfter)
        case .capture(let interval):
            heartbeatSuspended = false
            guard let last = lastActualCaptureTime else { return true }
            let due = last.addingTimeInterval(interval)
            if due <= time.addingTimeInterval(0.05) { return true }
            next = due
        }
        pendingCapture = nil
        enqueueCapture(
            PendingCapture(trigger: .heartbeat, fireTime: next, windowChangeEvent: nil, windowChangeSignature: nil),
            bypassRefractoryDrop: true
        )
        return false
    }

    private func resumeHeartbeat() {
        heartbeatSuspended = false
        guard intervalCaptureEnabled() else { return }
        if let pending = pendingCapture, pending.trigger == .heartbeat {
            pendingCapture = nil
            reschedulePendingCaptureTask()
        }
        guard pendingCapture == nil else { return }
        scheduleNextIntervalCapture(from: now())
    }

    // MARK: - Trigger metrics

    private func flushTriggerCounts(force: Bool) {
        let time = now()
        if !force, let last = lastTriggerMetricFlushAt,
           time.timeIntervalSince(last) < schedulingConfiguration.triggerMetricInterval {
            return
        }
        lastTriggerMetricFlushAt = time
        guard !triggerCounter.isEmpty else { return }
        let counter = triggerCounter
        triggerCounter = CaptureTriggerCounter()
        guard let onCaptureTriggerCounts else { return }
        var kept: [String: Int] = [:]
        for (trigger, count) in counter.kept { kept[trigger.rawValue] = count }
        let report = CaptureTriggerCountsReport(
            mode: currentConfig.schedulingMode.rawValue,
            kept: kept,
            deduped: counter.deduped.values.reduce(0, +),
            heartbeatSuspended: counter.heartbeatSuspended
        )
        Task {
            await onCaptureTriggerCounts(report, time)
        }
    }

    private func handleWindowChange(_ event: WindowChangeEvent) async {
        guard _isCapturing else { return }
        guard currentConfig.captureOnWindowChange else { return }

        latestWindowChangeEvent = event

        guard !isWindowChangeEvaluationInFlight else {
            return
        }

        isWindowChangeEvaluationInFlight = true
        defer {
            isWindowChangeEvaluationInFlight = false
        }

        while let eventToEvaluate = latestWindowChangeEvent {
            latestWindowChangeEvent = nil
            await evaluateWindowChange(eventToEvaluate)
        }
    }

    private func evaluateWindowChange(_ event: WindowChangeEvent) async {
        guard _isCapturing else { return }
        guard currentConfig.captureOnWindowChange else { return }

        await syncCaptureDisplayIfNeeded()
        guard !hasQueuedNewerWindowChangeEvent(overriding: event) else { return }

        let currentMetadata = await appInfoProvider.getFrontmostAppInfo(
            includeBrowserURL: false,
            preferredDisplayID: nil
        )
        guard _isCapturing else { return }
        guard !hasQueuedNewerWindowChangeEvent(overriding: event) else { return }

        let decisionMetadata: FrameMetadata
        switch event.source {
        case .appActivation:
            let expectedApp = event.activatedApp ?? event.workspaceFrontmostApp
            let matchesExpected = expectedApp.map {
                $0.matches(bundleID: currentMetadata.appBundleID, appName: currentMetadata.appName)
            } ?? true

            if let expectedApp, !matchesExpected {
                let maxWaitSeconds = Self.activationAgreementTimeout
                let deadline = now().addingTimeInterval(maxWaitSeconds)
                let pollInterval = max(0.01, min(0.05, maxWaitSeconds / 6))
                guard let agreedMetadata = await waitForExpectedAppMatch(
                    expectedApp,
                    pollInterval: pollInterval,
                    deadline: deadline,
                    supersededBy: event
                ) else {
                    return
                }
                guard _isCapturing else { return }
                guard !hasQueuedNewerWindowChangeEvent(overriding: event) else { return }
                decisionMetadata = agreedMetadata
            } else {
                decisionMetadata = currentMetadata
            }
        case .axActivation:
            decisionMetadata = currentMetadata
        }

        let decisionSignature = WindowChangeSignature(metadata: decisionMetadata)
        guard !shouldSuppressWindowChangeCapture(for: decisionSignature) else {
            return
        }
        guard !hasQueuedNewerWindowChangeEvent(overriding: event) else { return }

        if event.source == .appActivation {
            enqueueCapture(
                trigger: .windowChange(event.kind),
                fireTime: now(),
                windowChangeEvent: event,
                windowChangeSignature: decisionSignature
            )
        } else {
            enqueueCapture(
                trigger: .windowChange(event.kind),
                requestedAt: now(),
                windowChangeEvent: event,
                windowChangeSignature: decisionSignature
            )
        }
    }

    private func enqueueCapture(
        trigger: CaptureTrigger,
        requestedAt: Date,
        windowChangeEvent: WindowChangeEvent? = nil,
        windowChangeSignature: WindowChangeSignature? = nil
    ) {
        let fireTime = requestedAt.addingTimeInterval(
            trigger.settleDelay(using: schedulingConfiguration)
        )
        enqueueCapture(
            trigger: trigger,
            fireTime: fireTime,
            windowChangeEvent: windowChangeEvent,
            windowChangeSignature: windowChangeSignature
        )
    }

    private func enqueueCapture(
        trigger: CaptureTrigger,
        fireTime: Date,
        windowChangeEvent: WindowChangeEvent? = nil,
        windowChangeSignature: WindowChangeSignature? = nil
    ) {
        let capture = PendingCapture(
            trigger: trigger,
            fireTime: fireTime,
            windowChangeEvent: windowChangeEvent,
            windowChangeSignature: windowChangeSignature
        )
        enqueueCapture(capture)
    }

    private func enqueueCapture(
        _ capture: PendingCapture,
        bypassRefractoryDrop: Bool = false
    ) {
        guard _isCapturing else { return }
        var capture = capture
        if shouldDeferDuringRefractory(capture) {
            // Settled input, periodic captures and switches to another app wait for
            // the minimum spacing; reschedulePendingCaptureTask clamps the time.
            capture.defersDuringRefractory = true
        } else if shouldDropRequestDuringRefractory(
            capture,
            bypassRefractoryDrop: bypassRefractoryDrop
        ) {
            if capture.trigger == .mouseClick {
                reportMouseClickOutcome(.debounced)
            }
            return
        }

        if let existing = pendingCapture {
            guard shouldReplacePendingCapture(existing: existing, with: capture) else {
                return
            }

            if existing.trigger == .mouseClick {
                reportMouseClickOutcome(.superseded)
            }
        }

        pendingCapture = capture
        reschedulePendingCaptureTask()
    }

    private func shouldReplacePendingCapture(
        existing: PendingCapture,
        with incoming: PendingCapture
    ) -> Bool {
        if incoming.trigger.priority > existing.trigger.priority {
            return true
        }
        if incoming.trigger.priority < existing.trigger.priority {
            return false
        }
        return incoming.fireTime >= existing.fireTime
    }

    private func reschedulePendingCaptureTask() {
        scheduledCaptureTask?.cancel()
        scheduledCaptureTask = nil

        guard var capture = pendingCapture, !isCaptureExecutionInFlight else { return }
        if capture.defersDuringRefractory, let lastActualCaptureTime {
            let refractoryEndsAt = lastActualCaptureTime.addingTimeInterval(
                schedulingConfiguration.minimumInterCaptureInterval
            )
            if capture.fireTime < refractoryEndsAt {
                capture.fireTime = refractoryEndsAt
                pendingCapture = capture
            }
        }

        scheduledCaptureTask = Task { [weak self] in
            guard let self else { return }

            let delay = capture.fireTime.timeIntervalSince(self.now())
            if delay > 0 {
                try? await Task.sleep(for: Self.sleepDuration(seconds: delay), clock: .continuous)
            }
            guard !Task.isCancelled else { return }
            await self.executePendingCapture()
        }
    }

    private func executePendingCapture() async {
        guard let pending = pendingCapture else { return }
        guard !isCaptureExecutionInFlight else { return }
        if pending.trigger == .heartbeat, !heartbeatIsDue() { return }

        let generation = captureGeneration
        let performance = CapturePerformanceFrame()
        let performanceStart = CapturePerformanceFrame.now()
        let batchStartedAt = now()
        performance.record(.queueDelay, milliseconds: max(0, batchStartedAt.timeIntervalSince(pending.fireTime) * 1000))
        defer {
            performance.record(.total, since: performanceStart)
            let reports = pipelinePerformance.record(performance.snapshot(), at: CapturePerformanceFrame.now())
            pipelinePerformance.emit(reports)
        }

        pendingCapture = nil
        activeCaptureTask = scheduledCaptureTask
        scheduledCaptureTask = nil
        isCaptureExecutionInFlight = true
        defer {
            if captureGeneration == generation {
                isCaptureExecutionInFlight = false
                activeCaptureTask = nil
                if _isCapturing {
                    // A capture taken once input had been quiet shows its result,
                    // so pending settle captures for that input are not needed.
                    inputDebouncer.noteCapture(at: batchStartedAt, quietPeriod: settledInputQuietPeriod)
                    scheduleInputDeadline()
                    // Schedule once per batch, including empty discovery and
                    // batches where every display/backend fails.
                    scheduleNextIntervalCapture(from: now())
                    reschedulePendingCaptureTask()
                    flushTriggerCounts(force: false)
                }
            }
        }

        var capture = pending
        // The pasteboard is also checked at heartbeats (no polling timer).
        if pending.trigger == .heartbeat, currentConfig.schedulingMode == .eventDriven,
           await pasteboardChangedSinceLastCheck() {
            capture = PendingCapture(trigger: .clipboard, fireTime: pending.fireTime,
                                     windowChangeEvent: nil, windowChangeSignature: nil)
        }
        guard _isCapturing, captureGeneration == generation else { return }
        switch capture.trigger {
        case .interval, .heartbeat: performance.increment(.intervalTrigger)
        case .mouseClick: performance.increment(.clickTrigger)
        case .windowChange: performance.increment(.windowTrigger)
        case .typingPause, .scrollSettle, .clipboard: performance.increment(.inputTrigger)
        }

        if capture.trigger.isWindowChange {
            await syncCaptureDisplayIfNeeded()
        }

        let activeDisplayID = await displayIDForCapture(trigger: capture.trigger)
        currentCaptureDisplayID = activeDisplayID
        focusedDisplayID = activeDisplayID
        let batchTimestamp = currentConfig.recordAllDisplays ? now() : nil
        let displays = currentConfig.recordAllDisplays
            ? (try? await displayMonitor.getAvailableDisplays().map(\.id)) ?? [activeDisplayID]
            : [activeDisplayID]
        if let handler = displayJournalRetirementHandler, let channel = frameChannel {
            let stableIDs = Set(displays.map { stableDisplayID(forRuntimeDisplayID: $0) })
            if journalDisplayIDs != stableIDs {
                await handler(stableIDs)
                guard _isCapturing, captureGeneration == generation,
                      await channel.send(.retainDisplays(stableIDs)),
                      _isCapturing, captureGeneration == generation else { return }
                journalDisplayIDs = stableIDs
            }
            guard _isCapturing, captureGeneration == generation else { return }
        }
        let disconnected = Set(multiDisplayBackends.keys).subtracting(displays)
        for id in disconnected {
            if let backend = multiDisplayBackends.removeValue(forKey: id) { try? await backend.stopCapture() }
            deduplicationByDisplay.removeValue(forKey: id)
        }
        for displayID in displays {
            guard _isCapturing, captureGeneration == generation else { break }
            let backend: any ScreenCaptureBackend
            if currentConfig.recordAllDisplays {
                if let existing = multiDisplayBackends[displayID] { backend = existing }
                else {
                    let created = CGWindowListCapture()
                    do {
                        try await created.startCapture(config: currentConfig, displayID: displayID)
                        await created.setOnConferenceFramePrivacyEvent { [weak self] event in
                            await self?.onConferenceFramePrivacyEvent?(event)
                        }
                        multiDisplayBackends[displayID] = created
                        backend = created
                    } catch {
                        Log.error("Failed to start display capture: \(error)", category: .capture)
                        continue
                    }
                }
            } else { backend = cgWindowListCapture }
            let state = deduplicationByDisplay[displayID]
            lastKeptCandidate = state?.0
            lastKeptFrame = state?.1
            lastKeptMousePosition = state?.2
            await executeCapture(capture, displayID: displayID, backend: backend,
                                 batchTimestamp: batchTimestamp, performance: performance)
            guard _isCapturing, captureGeneration == generation else { return }
            deduplicationByDisplay[displayID] = (lastKeptCandidate, lastKeptFrame, lastKeptMousePosition)
        }
        if capture.trigger.isWindowChange {
            await syncCaptureDisplayIfNeeded()
            scheduleDisplaySyncCheck()
        }
    }

    private func executeCapture(
        _ capture: PendingCapture, displayID: UInt32, backend: any ScreenCaptureBackend,
        batchTimestamp: Date?, performance: CapturePerformanceFrame
    ) async {
        let generation = captureGeneration

        let candidate = await backend.captureCandidate(displayID: displayID)
        guard _isCapturing, captureGeneration == generation else { return }
        let captureAttemptCompletedAt = now()
        if let candidate {
            lastActualCaptureTime = captureAttemptCompletedAt
            if displayID == focusedDisplayID, let windowChangeEvent = capture.windowChangeEvent {
                let shouldDropFrame = shouldDropWindowChangeCapture(
                    event: windowChangeEvent,
                    capturedMetadata: candidate.metadata
                )
                if shouldDropFrame {
                    performance.increment(.dropped)
                    if capture.trigger.isWindowChange {
                        await syncCaptureDisplayIfNeeded()
                        scheduleDisplaySyncCheck()
                    }
                    return
                }
            }
            if let windowChangeSignature = capture.windowChangeSignature {
                lastAcceptedWindowChangeSignature = windowChangeSignature
            }
            // Same window, title, saved AX text and exact native pixels as the last
            // kept frame: the similarity check could only discard it, so skip the
            // BGRA conversion and comparison. Mouse-movement keeps still compare.
            if currentConfig.adaptiveCaptureEnabled,
               currentConfig.deduplicationThreshold < 1,
               !currentConfig.keepFramesOnMouseMovement,
               lastKeptFrame != nil,
               let previous = lastKeptCandidate,
               candidate.isUnchanged(from: previous) {
                performance.increment(.fastSkipped)
                performance.increment(.deduplicated)
                fastSkippedCaptureCount += 1
                recordDeduplicatedCapture(trigger: capture.trigger, timestamp: candidate.timestamp)
                return
            }
            // An exact native-pixel duplicate would have similarity 1. Reuse the
            // prior BGRA bytes and preserve the normal mouse/threshold decision.
            // Near duplicates still go through the existing renderer/comparator.
            let pixelStart = CapturePerformanceFrame.now()
            let reusablePixels: Data?
            if currentConfig.adaptiveCaptureEnabled,
               currentConfig.deduplicationThreshold < 1,
               let previous = lastKeptCandidate,
               candidate.hasIdenticalPixels(to: previous) {
                reusablePixels = lastKeptFrame?.imageData
            } else {
                reusablePixels = nil
            }
            if reusablePixels != nil { performance.increment(.pixelReused) }
            let frame = candidate.materialize(reusingPixels: reusablePixels)
            performance.record(.materialize, since: pixelStart)
            if let frame {
                let handlingStart = CapturePerformanceFrame.now()
                let synchronizedFrame = CapturedFrame(
                    timestamp: batchTimestamp ?? frame.timestamp, imageData: frame.imageData,
                    width: frame.width, height: frame.height, bytesPerRow: frame.bytesPerRow,
                    metadata: frame.metadata, accessibilitySnapshot: frame.accessibilitySnapshot
                )
                // The optional OCR copy is converted only for frames that are kept.
                let kept = await handleCapturedFrame(
                    synchronizedFrame,
                    trigger: capture.trigger,
                    ocrImage: { candidate.materializeOCRImage() }
                )
                guard _isCapturing, captureGeneration == generation else { return }
                performance.record(.deduplication, since: handlingStart)
                performance.increment(kept ? .kept : .deduplicated)
                if kept {
                    lastKeptCandidate = candidate.droppingOCRImage()
                    updateCaptureMemoryLedger(currentFrameBytes: 0)
                }
            } else {
                performance.increment(.dropped)
            }
        } else {
            performance.increment(.dropped)
        }

    }

    private func displayIDForCapture(trigger: CaptureTrigger) async -> UInt32 {
        if trigger.followsActiveDisplay {
            let (activeDisplayID, hasPermission) = await displayMonitor.getActiveDisplayIDWithPermissionStatus()
            if hasPermission {
                return activeDisplayID
            }
            if let currentCaptureDisplayID {
                return currentCaptureDisplayID
            }
            return activeDisplayID
        }
        if let currentCaptureDisplayID {
            return currentCaptureDisplayID
        }
        return await displayMonitor.getActiveDisplayID()
    }

    /// Timer mode: the fixed interval. Event-driven mode: the adaptive heartbeat,
    /// re-checked when it fires.
    private func scheduleNextIntervalCapture(from referenceTime: Date) {
        guard _isCapturing else { return }
        guard intervalCaptureEnabled() else { return }

        let fireTime: Date
        switch currentConfig.schedulingMode {
        case .timer:
            fireTime = referenceTime.addingTimeInterval(currentConfig.captureIntervalSeconds)
        case .eventDriven:
            switch heartbeatDecision() {
            case .capture(let interval):
                fireTime = referenceTime.addingTimeInterval(interval)
            case .suspended(let recheckAfter):
                fireTime = now().addingTimeInterval(recheckAfter)
            }
        }
        let capture = PendingCapture(
            trigger: periodicTrigger,
            fireTime: fireTime,
            windowChangeEvent: nil,
            windowChangeSignature: nil
        )
        enqueueCapture(capture, bypassRefractoryDrop: true)
    }

    /// A capture this long after the last key press or scroll shows its result.
    private var settledInputQuietPeriod: TimeInterval {
        let input = schedulingConfiguration.input
        return min(input.typingPauseDelay, input.scrollSettleDelay, input.clipboardCheckDelay)
    }

    private func shouldDeferDuringRefractory(_ capture: PendingCapture) -> Bool {
        switch capture.trigger {
        case .typingPause, .scrollSettle, .clipboard, .interval, .heartbeat:
            return true
        case .windowChange(.appSwitch):
            // Switching to another app than the last kept frame shows new content;
            // it waits for the spacing rather than being lost.
            guard let app = capture.windowChangeEvent?.activatedApp
                    ?? capture.windowChangeEvent?.workspaceFrontmostApp else { return false }
            guard let previous = lastKeptFrame?.metadata else { return true }
            return !app.matches(bundleID: previous.appBundleID, appName: previous.appName)
        case .mouseClick, .windowChange:
            return false
        }
    }

    private func waitForExpectedAppMatch(
        _ expectedApp: CaptureAppSnapshot,
        pollInterval: TimeInterval,
        deadline: Date,
        supersededBy event: WindowChangeEvent
    ) async -> FrameMetadata? {
        while now() < deadline {
            if hasQueuedNewerWindowChangeEvent(overriding: event) {
                return nil
            }
            if Task.isCancelled { return nil }
            let metadata = await appInfoProvider.getFrontmostAppInfo(
                includeBrowserURL: false,
                preferredDisplayID: nil
            )
            if hasQueuedNewerWindowChangeEvent(overriding: event) {
                return nil
            }
            if expectedApp.matches(bundleID: metadata.appBundleID, appName: metadata.appName) {
                return metadata
            }
            let remaining = deadline.timeIntervalSince(now())
            let sleepSeconds = min(pollInterval, max(remaining, 0))
            if sleepSeconds > 0 {
                try? await Task.sleep(for: Self.sleepDuration(seconds: sleepSeconds), clock: .continuous)
            }
        }
        return nil
    }

    private func shouldDropRequestDuringRefractory(
        _ capture: PendingCapture,
        bypassRefractoryDrop: Bool = false
    ) -> Bool {
        guard bypassRefractoryDrop || !isCaptureExecutionInFlight else {
            return true
        }
        guard let lastActualCaptureTime else {
            return false
        }

        let refractoryEndsAt = lastActualCaptureTime.addingTimeInterval(
            schedulingConfiguration.minimumInterCaptureInterval
        )
        return capture.fireTime < refractoryEndsAt
    }

    private func cancelDisabledPendingRequestIfNeeded() {
        guard let pendingCapture else { return }

        let shouldCancel: Bool
        switch pendingCapture.trigger {
        case .mouseClick:
            shouldCancel = !currentConfig.captureOnMouseClick
        case .windowChange:
            shouldCancel = !currentConfig.captureOnWindowChange
        case .interval, .heartbeat:
            shouldCancel = !intervalCaptureEnabled() || pendingCapture.trigger != periodicTrigger
        case .typingPause, .scrollSettle, .clipboard:
            shouldCancel = currentConfig.schedulingMode != .eventDriven
        }

        guard shouldCancel else { return }
        self.pendingCapture = nil
        reschedulePendingCaptureTask()
    }

    private func intervalCaptureEnabled() -> Bool {
        currentConfig.captureIntervalSeconds > 0
    }

    private func handleDisplaySwitch(from oldDisplayID: UInt32, to newDisplayID: UInt32) async {
        await MainActor.run {
            NotificationCenter.default.post(
                name: .activeDisplayDidChange,
                object: nil,
                userInfo: ["displayID": newDisplayID]
            )
        }

        guard _isCapturing else { return }
        guard oldDisplayID != newDisplayID else {
            currentCaptureDisplayID = newDisplayID
            return
        }

        currentCaptureDisplayID = newDisplayID
    }

    private func handleAccessibilityPermissionDenied() async {
        guard !hasShownAccessibilityWarning else { return }
        hasShownAccessibilityWarning = true
        onAccessibilityPermissionWarning?()
    }

    private func persistCapturedFrame(_ frame: CapturedFrame) async -> CapturedFrame? {
        guard let handler = framePersistenceHandler else { return frame } // standalone capture/test consumers
        do { return try await handler(frame) }
        catch {
            Log.error("Capture journal write failed; stopping capture", category: .capture, error: error)
            try? await stopCapture()
            return nil
        }
    }

    private func handleCapturedFrame(
        _ frame: CapturedFrame,
        trigger: CaptureTrigger,
        ocrImage: () -> CapturedOCRImage? = { nil }
    ) async -> Bool {
        guard _isCapturing else { return false }
        var retained = false
        updateCaptureMemoryLedger(currentFrameBytes: Int64(frame.imageData.count))
        defer {
            updateCaptureMemoryLedger(currentFrameBytes: 0)
        }

        let triggerDescription = Self.triggerLogDescription(for: trigger)
        reportCaptureObserved(trigger: trigger, timestamp: frame.timestamp)
        totalCapturedBytes += Int64(frame.imageData.count)
        let totalFrames = stats.totalFramesCaptured + 1
        let currentMousePosition = currentConfig.keepFramesOnMouseMovement
            ? Self.mousePositionWithinCapturedFrame(frame)
            : nil

        if currentConfig.adaptiveCaptureEnabled {
            let similarity = lastKeptFrame.map { deduplicator.computeSimilarity(frame, $0) }
            let keepBySimilarity = similarity.map { $0 <= currentConfig.deduplicationThreshold } ?? true
            let keepByMouseMovement = Self.shouldKeepFrameForMouseMovement(
                enabled: currentConfig.keepFramesOnMouseMovement,
                previousMousePosition: lastKeptMousePosition,
                currentMousePosition: currentMousePosition
            )
            let shouldKeep = keepBySimilarity || keepByMouseMovement

            if shouldKeep {
                guard let channel = frameChannel else { return false }
                let enrichedFrame = await enrichFrameMetadata(frame, trigger: trigger, ocrImage: ocrImage())
                guard let persistedFrame = await persistCapturedFrame(enrichedFrame),
                      (_isCapturing || isDrainingCapture), frameChannel === channel,
                      await channel.send(persistedFrame),
                      (_isCapturing || isDrainingCapture), frameChannel === channel else { return false }
                retained = true
                lastKeptFrame = frame
                lastKeptMousePosition = currentMousePosition
                triggerCounter.record(trigger.stored, kept: true)

                stats = CaptureStatistics(
                    totalFramesCaptured: totalFrames,
                    framesDeduped: stats.framesDeduped,
                    averageFrameSizeBytes: Int(totalCapturedBytes / Int64(max(totalFrames, 1))),
                    captureStartTime: stats.captureStartTime,
                    lastFrameTime: enrichedFrame.timestamp
                )

                if trigger == .mouseClick {
                    reportMouseClickOutcome(.captured)
                }

                Log.recordRoutine(.captureKept)
                Log.debug(
                    Self.deduplicationAnalysisLogMessage(
                        triggerDescription: triggerDescription,
                        similarity: similarity,
                        threshold: currentConfig.deduplicationThreshold,
                        keepBySimilarity: keepBySimilarity,
                        keepByMouseMovement: keepByMouseMovement,
                        outcome: "kept"
                    ),
                    category: .capture
                )
            } else {
                triggerCounter.record(trigger.stored, kept: false)
                stats = CaptureStatistics(
                    totalFramesCaptured: totalFrames,
                    framesDeduped: stats.framesDeduped + 1,
                    averageFrameSizeBytes: Int(totalCapturedBytes / Int64(max(totalFrames, 1))),
                    captureStartTime: stats.captureStartTime,
                    lastFrameTime: stats.lastFrameTime
                )

                if trigger == .mouseClick {
                    reportMouseClickOutcome(.deduped)
                }

                Log.recordRoutine(.captureDeduplicated)
                Log.debug(
                    Self.deduplicationAnalysisLogMessage(
                        triggerDescription: triggerDescription,
                        similarity: similarity,
                        threshold: currentConfig.deduplicationThreshold,
                        keepBySimilarity: keepBySimilarity,
                        keepByMouseMovement: keepByMouseMovement,
                        outcome: "deduplicated"
                    ),
                    category: .capture
                )
            }
        } else {
            guard let channel = frameChannel else { return false }
            let enrichedFrame = await enrichFrameMetadata(frame, trigger: trigger, ocrImage: ocrImage())
            guard let persistedFrame = await persistCapturedFrame(enrichedFrame),
                  (_isCapturing || isDrainingCapture), frameChannel === channel,
                  await channel.send(persistedFrame),
                  (_isCapturing || isDrainingCapture), frameChannel === channel else { return false }

            stats = CaptureStatistics(
                totalFramesCaptured: totalFrames,
                framesDeduped: 0,
                averageFrameSizeBytes: Int(totalCapturedBytes / Int64(max(totalFrames, 1))),
                captureStartTime: stats.captureStartTime,
                lastFrameTime: enrichedFrame.timestamp
            )
            retained = true
            lastKeptFrame = frame
            lastKeptMousePosition = currentMousePosition
            triggerCounter.record(trigger.stored, kept: true)

            if trigger == .mouseClick {
                reportMouseClickOutcome(.captured)
            }

            Log.recordRoutine(.captureKept)
            Log.debug(
                Self.deduplicationAnalysisLogMessage(
                    triggerDescription: triggerDescription,
                    similarity: nil,
                    threshold: nil,
                    keepBySimilarity: nil,
                    keepByMouseMovement: false,
                    outcome: "kept"
                ),
                category: .capture
            )
        }
        return retained
    }

    /// Bookkeeping for a capture discarded before pixel conversion because it is
    /// identical to the last kept frame.
    private func recordDeduplicatedCapture(trigger: CaptureTrigger, timestamp: Date) {
        reportCaptureObserved(trigger: trigger, timestamp: timestamp)
        let estimatedBytes = Int64(lastKeptFrame?.imageData.count ?? 0)
        totalCapturedBytes += estimatedBytes
        let totalFrames = stats.totalFramesCaptured + 1
        stats = CaptureStatistics(
            totalFramesCaptured: totalFrames,
            framesDeduped: stats.framesDeduped + 1,
            averageFrameSizeBytes: Int(totalCapturedBytes / Int64(max(totalFrames, 1))),
            captureStartTime: stats.captureStartTime,
            lastFrameTime: stats.lastFrameTime
        )
        triggerCounter.record(trigger.stored, kept: false)
        if trigger == .mouseClick {
            reportMouseClickOutcome(.deduped)
        }
        Log.recordRoutine(.captureDeduplicated)
    }

    private func reportMouseClickOutcome(_ outcome: MouseClickCaptureOutcome) {
        guard let onMouseClickCaptureOutcome else { return }
        let timestamp = now()
        Task {
            await onMouseClickCaptureOutcome(outcome, timestamp)
        }
    }

    private func reportCaptureObserved(trigger: CaptureTrigger, timestamp: Date) {
        guard let onCaptureObserved else { return }
        let triggerDescription = Self.triggerLogDescription(for: trigger)
        Task {
            await onCaptureObserved(timestamp, triggerDescription)
        }
    }

    private func updateCaptureMemoryLedger(currentFrameBytes: Int64) {
        let normalizedCurrentFrameBytes = max(0, currentFrameBytes)
        let lastKeptFrameBytes = Int64(lastKeptFrame?.imageData.count ?? 0)
        let nativeBytes = lastKeptCandidate?.retainedImageBytes ?? 0
        MemoryLedger.set(tag: "capture.dedup.nativeImage", bytes: nativeBytes,
                         count: nativeBytes > 0 ? 1 : 0, unit: "images",
                         function: "capture.deduplication", kind: "native-image")

        MemoryLedger.set(
            tag: Self.memoryLedgerCurrentFrameTag,
            bytes: normalizedCurrentFrameBytes,
            count: normalizedCurrentFrameBytes > 0 ? 1 : 0,
            unit: "frames",
            function: "capture.stream",
            kind: "current-frame"
        )
        MemoryLedger.set(
            tag: Self.memoryLedgerLastKeptFrameTag,
            bytes: lastKeptFrameBytes,
            count: lastKeptFrame == nil ? 0 : 1,
            unit: "frames",
            function: "capture.deduplication",
            kind: "reference-frame",
            note: "estimated"
        )
        MemoryLedger.emitSummary(
            reason: "capture.stream.memory",
            category: .capture,
            minIntervalSeconds: Self.memoryLedgerSummaryIntervalSeconds
        )
    }

    static func shouldKeepFrameForMouseMovement(
        enabled: Bool,
        previousMousePosition: CGPoint?,
        currentMousePosition: CGPoint?,
        minimumMovementPoints: CGFloat = 1.0
    ) -> Bool {
        guard enabled else { return false }

        switch (previousMousePosition, currentMousePosition) {
        case (nil, nil):
            return false
        case (.some, nil), (nil, .some):
            return true
        case let (.some(previous), .some(current)):
            let distance = hypot(current.x - previous.x, current.y - previous.y)
            return distance >= minimumMovementPoints
        }
    }

    static func deduplicationAnalysisLogMessage(
        triggerDescription: String,
        similarity: Double?,
        threshold: Double?,
        keepBySimilarity: Bool?,
        keepByMouseMovement: Bool,
        outcome: String
    ) -> String {
        let similarityDescription = similarity.map(Self.percentageLogDescription(for:)) ?? "n/a"
        let thresholdDescription = threshold.map(Self.percentageLogDescription(for:)) ?? "disabled"
        let keepBySimilarityDescription = keepBySimilarity.map(String.init(describing:)) ?? "n/a"

        return "Deduplication analysis (trigger: \(triggerDescription), similarity: \(similarityDescription), threshold: \(thresholdDescription), keepBySimilarity: \(keepBySimilarityDescription), keepByMouseMovement: \(keepByMouseMovement), outcome: \(outcome))"
    }

    private static func triggerLogDescription(for trigger: CaptureTrigger) -> String {
        switch trigger {
        case .mouseClick:
            return "mouse_click"
        default:
            return trigger.stored.rawValue
        }
    }

    private static func percentageLogDescription(for value: Double) -> String {
        String(format: "%.2f%%", value * 100)
    }

    private static func mousePositionWithinCapturedFrame(_ frame: CapturedFrame) -> CGPoint? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        guard let event = CGEvent(source: nil) else { return nil }

        let location = event.location
        let displayBounds = CGDisplayBounds(CGDirectDisplayID(frame.metadata.displayID))
        guard displayBounds.width > 0,
              displayBounds.height > 0,
              displayBounds.contains(location) else {
            return nil
        }

        let relativeX = location.x - displayBounds.origin.x
        let relativeY = location.y - displayBounds.origin.y
        let scaleX = CGFloat(frame.width) / displayBounds.width
        let scaleY = CGFloat(frame.height) / displayBounds.height

        let x = relativeX * scaleX
        let y = relativeY * scaleY

        return CGPoint(
            x: min(max(x, 0), CGFloat(frame.width - 1)),
            y: min(max(y, 0), CGFloat(frame.height - 1))
        )
    }

    private func enrichFrameMetadata(
        _ frame: CapturedFrame,
        trigger: CaptureTrigger,
        ocrImage: CapturedOCRImage? = nil
    ) async -> CapturedFrame {
        let preferredDisplayID = frame.metadata.displayID == 0 ? nil : frame.metadata.displayID
        let shouldLookupBrowserURL: Bool = {
            guard frame.metadata.redactionReason == nil else { return false }
            guard let capturedBundleID = frame.metadata.appBundleID else { return true }
            return BrowserURLExtractor.isBrowser(capturedBundleID) || capturedBundleID == "com.apple.finder"
        }()
        let lookupMetadata = currentConfig.recordAllDisplays && frame.metadata.displayID != focusedDisplayID
            ? frame.metadata
            : await appInfoProvider.getFrontmostAppInfo(
            includeBrowserURL: shouldLookupBrowserURL,
            preferredDisplayID: preferredDisplayID
        )
        // Capture and the later foreground lookup can straddle an app switch.
        // Keep missing fields empty rather than borrowing another app's title or URL.
        let frontmostMetadata = frame.metadata.appBundleID == nil ||
            frame.metadata.appBundleID == lookupMetadata.appBundleID
            ? lookupMetadata
            : FrameMetadata(displayID: frame.metadata.displayID)
        let redactionReason = frame.metadata.redactionReason
        let preservedDisplayID = frame.metadata.displayID != 0 ? frame.metadata.displayID : frontmostMetadata.displayID
        let captureTrigger = frame.metadata.captureTrigger ?? trigger.stored

        let enrichedMetadata: FrameMetadata
        if redactionReason == nil {
            enrichedMetadata = FrameMetadata(
                appBundleID: frame.metadata.appBundleID ?? frontmostMetadata.appBundleID,
                appName: frame.metadata.appName ?? frontmostMetadata.appName,
                windowName: frame.metadata.windowName ?? frontmostMetadata.windowName,
                browserURL: frame.metadata.browserURL ?? frontmostMetadata.browserURL,
                redactionReason: redactionReason,
                captureTrigger: captureTrigger,
                displayID: stableDisplayID(forRuntimeDisplayID: preservedDisplayID),
                mousePosition: Self.mousePositionWithinCapturedFrame(frame),
                ocrRegions: frame.metadata.ocrRegions,
                isFocused: !currentConfig.recordAllDisplays || preservedDisplayID == focusedDisplayID
            )
        } else {
            enrichedMetadata = FrameMetadata(
                appBundleID: frame.metadata.appBundleID ?? frontmostMetadata.appBundleID,
                appName: frame.metadata.appName ?? frontmostMetadata.appName,
                windowName: nil,
                browserURL: nil,
                redactionReason: redactionReason,
                captureTrigger: captureTrigger,
                displayID: stableDisplayID(forRuntimeDisplayID: preservedDisplayID),
                mousePosition: Self.mousePositionWithinCapturedFrame(frame),
                ocrRegions: frame.metadata.ocrRegions,
                isFocused: !currentConfig.recordAllDisplays || preservedDisplayID == focusedDisplayID
            )
        }

        return CapturedFrame(
            timestamp: frame.timestamp,
            imageData: frame.imageData,
            width: frame.width,
            height: frame.height,
            bytesPerRow: frame.bytesPerRow,
            metadata: enrichedMetadata,
            accessibilitySnapshot: frame.accessibilitySnapshot,
            ocrImage: ocrImage ?? frame.ocrImage
        )
    }

    private func syncCaptureDisplayIfNeeded() async {
        guard _isCapturing else { return }

        let (activeDisplayID, hasAXPermission) = await displayMonitor.getActiveDisplayIDWithPermissionStatus()
        guard hasAXPermission else { return }

        guard let captureDisplayID = currentCaptureDisplayID else {
            currentCaptureDisplayID = activeDisplayID
            return
        }

        guard activeDisplayID != captureDisplayID else { return }
        await handleDisplaySwitch(from: captureDisplayID, to: activeDisplayID)
    }

    private func scheduleDisplaySyncCheck(delayMilliseconds: UInt64 = 300) {
        deferredDisplaySyncTask?.cancel()
        deferredDisplaySyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delayMilliseconds)), clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.syncCaptureDisplayIfNeeded()
        }
    }

    private static func sleepDuration(seconds: TimeInterval) -> Duration {
        let nanoseconds = max(Int64((seconds * 1_000_000_000).rounded()), 0)
        return .nanoseconds(nanoseconds)
    }

    private func shouldDropWindowChangeCapture(
        event: WindowChangeEvent,
        capturedMetadata: FrameMetadata
    ) -> Bool {
        guard let activatedApp = event.activatedApp else {
            return false
        }
        guard !activatedApp.matches(
            bundleID: capturedMetadata.appBundleID,
            appName: capturedMetadata.appName
        ) else {
            return false
        }
        return true
    }

    private func hasQueuedNewerWindowChangeEvent(overriding event: WindowChangeEvent) -> Bool {
        guard let newerEvent = latestWindowChangeEvent else { return false }
        return newerEvent.id != event.id
    }

    private func shouldSuppressWindowChangeCapture(for signature: WindowChangeSignature) -> Bool {
        guard let previousSignature = lastAcceptedWindowChangeSignature,
              let previousBundleID = previousSignature.normalizedBundleID,
              let bundleID = signature.normalizedBundleID,
              previousBundleID == bundleID,
              let previousTitle = previousSignature.normalizedTitle,
              let title = signature.normalizedTitle,
              !previousTitle.isEmpty,
              !title.isEmpty else {
            return false
        }

        return previousTitle.contains(title) || title.contains(previousTitle)
    }
}

extension CGWindowListCapture: ScreenCaptureBackend {}

extension DisplayMonitor: CaptureDisplayMonitoring {}

extension DisplaySwitchMonitor: CaptureDisplaySwitchMonitoring {
    func setOnDisplaySwitch(_ callback: (@Sendable (UInt32, UInt32) async -> Void)?) {
        onDisplaySwitch = callback
    }

    func setOnAccessibilityPermissionDenied(_ callback: (@Sendable () async -> Void)?) {
        onAccessibilityPermissionDenied = callback
    }

    func setOnWindowChange(_ callback: (@Sendable (WindowChangeEvent) async -> Void)?) {
        onWindowChange = callback
    }
}

extension AppInfoProvider: CaptureAppInfoProviding {}

extension MouseClickMonitor: CaptureMouseClickMonitoring {}

public extension Notification.Name {
    static let activeDisplayDidChange = Notification.Name("activeDisplayDidChange")
}

extension CaptureManager {
    private func stableDisplayID(forRuntimeDisplayID runtimeDisplayID: UInt32) -> UInt32 {
        DisplayIdentityRegistry.shared.displayID(for: runtimeDisplayID)
    }

}
