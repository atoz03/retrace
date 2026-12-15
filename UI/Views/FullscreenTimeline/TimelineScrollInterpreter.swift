import AppKit

/// Turns scroll-wheel events into timeline scrub steps.
///
/// The timeline scrubs along one axis, chosen in Settings (left/right by default). Pointing devices report
/// scrolling in different ways:
/// - a classic mouse wheel reports one axis (usually vertical) in coarse steps, without gesture phases;
/// - trackpads and the Magic Mouse report phased gestures (`began`, `changed`, `ended`, then momentum);
/// - smooth-scrolling drivers for mice (Logitech Options+, Mos) report precise deltas, with or without phases.
///
/// Where the other axis is allowed (over the timeline window), a wheel that scrolls only the other axis scrubs
/// the timeline, and a phased gesture locks to the axis it mostly moves along over its first few points. So a
/// wheel whose driver turns it into a smooth phased gesture still scrubs, and a diagonal swipe does not jitter
/// between the axes.
struct TimelineScrollInterpreter {
    enum Orientation: Equatable {
        case horizontal
        case vertical
    }

    /// The parts of a scroll event the interpreter reads.
    struct Sample: Equatable {
        var deltaX: CGFloat
        var deltaY: CGFloat
        var hasPreciseDeltas: Bool
        var phase: NSEvent.Phase
        var momentumPhase: NSEvent.Phase
        /// Seconds, on any clock that only moves forward (`NSEvent.timestamp`).
        var timestamp: TimeInterval

        init(
            deltaX: CGFloat,
            deltaY: CGFloat,
            hasPreciseDeltas: Bool,
            phase: NSEvent.Phase = [],
            momentumPhase: NSEvent.Phase = [],
            timestamp: TimeInterval
        ) {
            self.deltaX = deltaX
            self.deltaY = deltaY
            self.hasPreciseDeltas = hasPreciseDeltas
            self.phase = phase
            self.momentumPhase = momentumPhase
            self.timestamp = timestamp
        }

        init(event: NSEvent) {
            self.init(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas,
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                timestamp: event.timestamp
            )
        }

        /// Part of a trackpad-style gesture (or its momentum) rather than a wheel step.
        var isGesture: Bool {
            hasPreciseDeltas && !(phase.isEmpty && momentumPhase.isEmpty)
        }
    }

    struct Scrub: Equatable {
        /// Positive moves toward newer frames.
        let delta: Double
        /// Precise (pixel) deltas, scrubbed continuously: trackpads, the Magic Mouse and smooth-scrolling drivers.
        let isContinuous: Bool
        /// The delta came from the axis other than the configured one.
        let usedOtherAxis: Bool
        /// Belongs to a gesture that began before the last `reset()`, such as momentum from a swipe made before
        /// the timeline opened.
        let continuesEarlierGesture: Bool
    }

    /// Travel (in points, both axes together) after which a gesture locks to an axis.
    static let axisLockDistance: CGFloat = 6
    /// The other axis wins a gesture only when it moved this many times farther than the configured axis.
    static let otherAxisDominance: CGFloat = 2
    /// A longer pause between gesture events starts a new gesture even without a `began` phase.
    static let gestureGap: TimeInterval = 0.35
    static let minimumDelta: CGFloat = 0.001

    private var lockedToOtherAxis: Bool?
    private var unlockedPreferredTravel: CGFloat = 0
    private var unlockedOtherTravel: CGFloat = 0
    private var lastGestureTimestamp: TimeInterval?
    private var sawGestureBeginSinceReset = false

    /// Forget the current gesture; call when the timeline starts listening again.
    mutating func reset() {
        self = TimelineScrollInterpreter()
    }

    mutating func interpret(
        _ sample: Sample,
        orientation: Orientation,
        allowsOtherAxis: Bool
    ) -> Scrub? {
        let preferred = orientation == .horizontal ? -sample.deltaX : -sample.deltaY
        let other = orientation == .horizontal ? -sample.deltaY : -sample.deltaX

        guard sample.isGesture else {
            // A wheel step: the configured axis when it moved, else (where allowed) the other one.
            if abs(preferred) > Self.minimumDelta {
                return Scrub(
                    delta: Double(preferred),
                    isContinuous: sample.hasPreciseDeltas,
                    usedOtherAxis: false,
                    continuesEarlierGesture: false
                )
            }
            if allowsOtherAxis, abs(other) > Self.minimumDelta {
                return Scrub(
                    delta: Double(other),
                    isContinuous: sample.hasPreciseDeltas,
                    usedOtherAxis: true,
                    continuesEarlierGesture: false
                )
            }
            return nil
        }

        let beginsGesture = sample.phase.contains(.began) || sample.phase.contains(.mayBegin)
        let followsGap = lastGestureTimestamp.map { sample.timestamp - $0 > Self.gestureGap } ?? true
        if beginsGesture {
            sawGestureBeginSinceReset = true
        }
        if beginsGesture || followsGap {
            lockedToOtherAxis = nil
            unlockedPreferredTravel = 0
            unlockedOtherTravel = 0
        }
        lastGestureTimestamp = sample.timestamp

        let usesOtherAxis: Bool
        if let locked = lockedToOtherAxis {
            usesOtherAxis = locked
        } else {
            unlockedPreferredTravel += abs(preferred)
            unlockedOtherTravel += abs(other)
            if unlockedPreferredTravel + unlockedOtherTravel >= Self.axisLockDistance {
                let locksToOther = allowsOtherAxis
                    && unlockedOtherTravel > unlockedPreferredTravel * Self.otherAxisDominance
                lockedToOtherAxis = locksToOther
                usesOtherAxis = locksToOther
            } else {
                // Until the gesture shows its direction, only the configured axis moves the timeline.
                usesOtherAxis = false
            }
        }

        let effectiveOther = usesOtherAxis && allowsOtherAxis
        let value = effectiveOther ? other : preferred
        guard abs(value) > Self.minimumDelta else { return nil }
        return Scrub(
            delta: Double(value),
            isContinuous: true,
            usedOtherAxis: effectiveOther,
            continuesEarlierGesture: !sawGestureBeginSinceReset
        )
    }
}
