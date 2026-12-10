import Foundation
import AppKit
import CoreGraphics
import Shared

/// User input the capture scheduler reacts to. Only the kind and the time it was
/// observed are kept: never key codes, characters, modifiers, positions or deltas.
enum CaptureInputEvent: Sendable, Equatable {
    /// A left or right mouse button was released.
    case click
    case keyDown
    case scroll
}

/// Settle deadlines derived from input timing alone. Pure and clock-free: callers
/// pass the times, which keeps the policy testable without sleeping.
struct CaptureInputDebouncer: Sendable {
    enum Due: Sendable, Equatable {
        case typingPause
        case scrollSettle
        case clipboardCheck
    }

    /// Typing counts as paused this long after the last key press.
    var typingPauseDelay: TimeInterval = 0.7
    /// At most one typing-pause capture per this interval.
    var typingMinimumSpacing: TimeInterval = 2.0
    /// Scrolling counts as settled this long after the last scroll event.
    var scrollSettleDelay: TimeInterval = 0.4
    /// The pasteboard is checked this long after the last click or key press.
    var clipboardCheckDelay: TimeInterval = 0.3

    private(set) var lastKeyDownAt: Date?
    private(set) var lastScrollAt: Date?
    private(set) var lastTypingPauseAt: Date?
    /// Time of the input that armed the most recent pasteboard check.
    private(set) var clipboardArmedAt: Date?
    private var typingPending = false
    private var scrollPending = false
    private var clipboardCheckAt: Date?

    init(
        typingPauseDelay: TimeInterval = 0.7,
        typingMinimumSpacing: TimeInterval = 2.0,
        scrollSettleDelay: TimeInterval = 0.4,
        clipboardCheckDelay: TimeInterval = 0.3
    ) {
        self.typingPauseDelay = typingPauseDelay
        self.typingMinimumSpacing = typingMinimumSpacing
        self.scrollSettleDelay = scrollSettleDelay
        self.clipboardCheckDelay = clipboardCheckDelay
    }

    mutating func record(_ event: CaptureInputEvent, at time: Date, trackSettles: Bool) {
        switch event {
        case .click:
            clipboardCheckAt = time.addingTimeInterval(clipboardCheckDelay)
            clipboardArmedAt = time
        case .keyDown:
            clipboardCheckAt = time.addingTimeInterval(clipboardCheckDelay)
            clipboardArmedAt = time
            guard trackSettles else { return }
            lastKeyDownAt = time
            typingPending = true
        case .scroll:
            guard trackSettles else { return }
            lastScrollAt = time
            scrollPending = true
        }
    }

    var typingPauseDeadline: Date? {
        guard typingPending, let lastKeyDownAt else { return nil }
        let pause = lastKeyDownAt.addingTimeInterval(typingPauseDelay)
        guard let lastTypingPauseAt else { return pause }
        return max(pause, lastTypingPauseAt.addingTimeInterval(typingMinimumSpacing))
    }

    var scrollSettleDeadline: Date? {
        guard scrollPending, let lastScrollAt else { return nil }
        return lastScrollAt.addingTimeInterval(scrollSettleDelay)
    }

    var nextDeadline: Date? {
        [typingPauseDeadline, scrollSettleDeadline, clipboardCheckAt].compactMap { $0 }.min()
    }

    /// Removes and returns everything due at `time`.
    mutating func takeDue(at time: Date) -> [Due] {
        var due: [Due] = []
        if let deadline = clipboardCheckAt, deadline <= time {
            clipboardCheckAt = nil
            due.append(.clipboardCheck)
        }
        if let deadline = typingPauseDeadline, deadline <= time {
            typingPending = false
            lastTypingPauseAt = time
            due.append(.typingPause)
        }
        if let deadline = scrollSettleDeadline, deadline <= time {
            scrollPending = false
            due.append(.scrollSettle)
        }
        return due
    }

    /// A capture that ran after activity had already been quiet for `quietPeriod`
    /// shows its result, so the pending settle captures are not needed.
    mutating func noteCapture(at time: Date, quietPeriod: TimeInterval) {
        if typingPending, let lastKeyDownAt, lastKeyDownAt.addingTimeInterval(quietPeriod) <= time {
            typingPending = false
            lastTypingPauseAt = time
        }
        if scrollPending, let lastScrollAt, lastScrollAt.addingTimeInterval(quietPeriod) <= time {
            scrollPending = false
        }
    }

    mutating func reset() {
        self = CaptureInputDebouncer(
            typingPauseDelay: typingPauseDelay,
            typingMinimumSpacing: typingMinimumSpacing,
            scrollSettleDelay: scrollSettleDelay,
            clipboardCheckDelay: clipboardCheckDelay
        )
    }
}

/// Keep-alive captures in event-driven mode: frequent while the user is active,
/// sparse while idle, none while idle for long, locked or with the display asleep.
struct CaptureHeartbeatPolicy: Sendable, Equatable {
    enum Decision: Sendable, Equatable {
        /// Capture once this long has passed since the last capture.
        case capture(interval: TimeInterval)
        /// Do not capture; look again after this long.
        case suspended(recheckAfter: TimeInterval)
    }

    var activeInterval: TimeInterval = 10
    var idleInterval: TimeInterval = 60
    /// Input within this window counts as active.
    var recentInputWindow: TimeInterval = 30
    var suspendAfterIdle: TimeInterval = 120

    func decision(secondsSinceInput: TimeInterval?, screenLocked: Bool, displayAsleep: Bool) -> Decision {
        if screenLocked || displayAsleep { return .suspended(recheckAfter: idleInterval) }
        guard let idle = secondsSinceInput, idle.isFinite, idle >= 0 else {
            return .capture(interval: idleInterval)
        }
        if idle >= suspendAfterIdle { return .suspended(recheckAfter: idleInterval) }
        return .capture(interval: idle < recentInputWindow ? activeInterval : idleInterval)
    }
}

/// System state the scheduler reads; injected so tests need no real input.
protocol CaptureActivityProbing: Sendable {
    /// Seconds since any keyboard or mouse input, from the system's own counter.
    func secondsSinceSystemInput() -> TimeInterval?
    func isScreenLocked() -> Bool
    func isDisplayAsleep(_ displayID: CGDirectDisplayID) -> Bool
    /// The general pasteboard's change count. Contents are never read.
    func pasteboardChangeCount() async -> Int?
}

struct SystemCaptureActivityProbe: CaptureActivityProbing {
    func secondsSinceSystemInput() -> TimeInterval? {
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return nil }
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
            || (session["CGSSessionScreenIsLocked"] as? Int) == 1
    }

    func isDisplayAsleep(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsAsleep(displayID == 0 ? CGMainDisplayID() : displayID) != 0
    }

    func pasteboardChangeCount() async -> Int? {
        await MainActor.run { NSPasteboard.general.changeCount }
    }
}

/// Counts capture outcomes per trigger for the `capture_trigger_counts` metric.
struct CaptureTriggerCounter: Sendable {
    private(set) var kept: [FrameCaptureTrigger: Int] = [:]
    private(set) var deduped: [FrameCaptureTrigger: Int] = [:]
    private(set) var heartbeatSuspended = 0

    var isEmpty: Bool { kept.isEmpty && deduped.isEmpty && heartbeatSuspended == 0 }

    mutating func record(_ trigger: FrameCaptureTrigger, kept wasKept: Bool) {
        if wasKept { kept[trigger, default: 0] += 1 } else { deduped[trigger, default: 0] += 1 }
    }

    mutating func recordHeartbeatSuspended() { heartbeatSuspended += 1 }

    /// Flat, count-only metadata: one key per trigger (kept captures), plus totals.
    func metadata(mode: CaptureSchedulingMode) -> [String: Any] {
        var payload: [String: Any] = [
            "mode": mode.rawValue,
            "kept": kept.values.reduce(0, +),
            "deduped": deduped.values.reduce(0, +),
            "heartbeatSuspended": heartbeatSuspended
        ]
        for (trigger, count) in kept { payload[trigger.rawValue] = count }
        return payload
    }
}
