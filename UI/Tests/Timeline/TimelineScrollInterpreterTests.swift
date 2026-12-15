import AppKit
import XCTest
@testable import Retrace

/// Event sequences as macOS reports them for a classic wheel, a trackpad and smooth-scrolling mouse drivers.
final class TimelineScrollInterpreterTests: XCTestCase {
    private typealias Sample = TimelineScrollInterpreter.Sample

    private func wheel(_ deltaY: CGFloat, deltaX: CGFloat = 0, at time: TimeInterval, precise: Bool = false) -> Sample {
        Sample(deltaX: deltaX, deltaY: deltaY, hasPreciseDeltas: precise, timestamp: time)
    }

    private func gesture(
        _ deltaX: CGFloat,
        _ deltaY: CGFloat,
        phase: NSEvent.Phase = .changed,
        momentum: NSEvent.Phase = [],
        at time: TimeInterval
    ) -> Sample {
        Sample(deltaX: deltaX, deltaY: deltaY, hasPreciseDeltas: true, phase: phase, momentumPhase: momentum, timestamp: time)
    }

    func testClassicWheelScrubsHorizontalTimelineFromTheFirstStep() {
        var interpreter = TimelineScrollInterpreter()
        let older = interpreter.interpret(wheel(1, at: 10), orientation: .horizontal, allowsOtherAxis: true)
        XCTAssertEqual(older?.delta, -1)
        XCTAssertEqual(older?.isContinuous, false)
        XCTAssertEqual(older?.usedOtherAxis, true)
        XCTAssertEqual(older?.continuesEarlierGesture, false)

        let newer = interpreter.interpret(wheel(-3, at: 10.05), orientation: .horizontal, allowsOtherAxis: true)
        XCTAssertEqual(newer?.delta, 3)
    }

    func testWheelOnConfiguredAxisNeverNeedsTheOtherAxis() {
        var interpreter = TimelineScrollInterpreter()
        let step = interpreter.interpret(wheel(2, at: 1), orientation: .vertical, allowsOtherAxis: false)
        XCTAssertEqual(step?.delta, -2)
        XCTAssertEqual(step?.usedOtherAxis, false)
    }

    func testOtherAxisIsIgnoredWhereNotAllowed() {
        var interpreter = TimelineScrollInterpreter()
        XCTAssertNil(interpreter.interpret(wheel(4, at: 1), orientation: .horizontal, allowsOtherAxis: false))
        XCTAssertNil(interpreter.interpret(
            gesture(0, 6, phase: .began, at: 2), orientation: .horizontal, allowsOtherAxis: false
        ))
        XCTAssertNil(interpreter.interpret(gesture(0, 9, at: 2.01), orientation: .horizontal, allowsOtherAxis: false))
    }

    /// Mos and Logitech smooth scrolling turn wheel steps into precise deltas without phases.
    func testPhaselessPreciseWheelScrubsContinuously() {
        var interpreter = TimelineScrollInterpreter()
        let step = interpreter.interpret(wheel(-2.5, at: 1, precise: true), orientation: .horizontal, allowsOtherAxis: true)
        XCTAssertEqual(step?.delta, 2.5)
        XCTAssertEqual(step?.isContinuous, true)
        XCTAssertEqual(step?.usedOtherAxis, true)
    }

    /// A smooth-scrolling driver that simulates a trackpad sends a phased vertical gesture with momentum.
    func testPhasedVerticalGestureLocksToTheOtherAxisAndKeepsItThroughMomentum() {
        var interpreter = TimelineScrollInterpreter()
        let orientation = TimelineScrollInterpreter.Orientation.horizontal
        XCTAssertNil(interpreter.interpret(gesture(0, 0, phase: .mayBegin, at: 1), orientation: orientation, allowsOtherAxis: true))
        // Under the lock distance nothing moves along the other axis yet.
        XCTAssertNil(interpreter.interpret(gesture(0, 3, phase: .began, at: 1.01), orientation: orientation, allowsOtherAxis: true))
        let locked = interpreter.interpret(gesture(0.5, 4, at: 1.02), orientation: orientation, allowsOtherAxis: true)
        XCTAssertEqual(locked?.delta, -4)
        XCTAssertEqual(locked?.usedOtherAxis, true)
        XCTAssertEqual(locked?.continuesEarlierGesture, false)

        let changed = interpreter.interpret(gesture(1, 8, at: 1.03), orientation: orientation, allowsOtherAxis: true)
        XCTAssertEqual(changed?.delta, -8)
        XCTAssertNil(interpreter.interpret(gesture(0, 0, phase: .ended, at: 1.04), orientation: orientation, allowsOtherAxis: true))
        let momentum = interpreter.interpret(
            gesture(0.2, 6, phase: [], momentum: .began, at: 1.06), orientation: orientation, allowsOtherAxis: true
        )
        XCTAssertEqual(momentum?.delta, -6)
        XCTAssertEqual(momentum?.usedOtherAxis, true)
    }

    func testDiagonalTrackpadSwipeStaysOnTheConfiguredAxis() {
        var interpreter = TimelineScrollInterpreter()
        let orientation = TimelineScrollInterpreter.Orientation.horizontal
        let first = interpreter.interpret(gesture(4, 3, phase: .began, at: 1), orientation: orientation, allowsOtherAxis: true)
        XCTAssertEqual(first?.delta, -4)
        XCTAssertEqual(first?.usedOtherAxis, false)
        // Locked to the configured axis: a mostly vertical event in the same gesture does not switch axes.
        let later = interpreter.interpret(gesture(1, 9, at: 1.02), orientation: orientation, allowsOtherAxis: true)
        XCTAssertEqual(later?.delta, -1)
        XCTAssertEqual(later?.usedOtherAxis, false)
    }

    func testNewGestureAfterAPauseLocksAgain() {
        var interpreter = TimelineScrollInterpreter()
        let orientation = TimelineScrollInterpreter.Orientation.horizontal
        _ = interpreter.interpret(gesture(8, 0, phase: .began, at: 1), orientation: orientation, allowsOtherAxis: true)
        // No `began`, but after a pause: a new gesture, here a vertical one.
        XCTAssertNil(interpreter.interpret(gesture(0, 2, at: 2), orientation: orientation, allowsOtherAxis: true))
        let vertical = interpreter.interpret(gesture(0, 7, at: 2.01), orientation: orientation, allowsOtherAxis: true)
        XCTAssertEqual(vertical?.delta, -7)
        XCTAssertEqual(vertical?.usedOtherAxis, true)
    }

    func testMomentumFromBeforeResetIsMarkedUntilANewGestureBegins() {
        var interpreter = TimelineScrollInterpreter()
        let orientation = TimelineScrollInterpreter.Orientation.horizontal
        _ = interpreter.interpret(gesture(10, 0, phase: .began, at: 1), orientation: orientation, allowsOtherAxis: true)
        interpreter.reset()

        let carried = interpreter.interpret(
            gesture(12, 0, phase: [], momentum: .changed, at: 1.1), orientation: orientation, allowsOtherAxis: true
        )
        XCTAssertEqual(carried?.delta, -12)
        XCTAssertEqual(carried?.continuesEarlierGesture, true)

        // Wheel steps are never carried over.
        XCTAssertEqual(
            interpreter.interpret(wheel(1, at: 1.2), orientation: orientation, allowsOtherAxis: true)?.continuesEarlierGesture,
            false
        )

        let fresh = interpreter.interpret(gesture(9, 0, phase: .began, at: 1.3), orientation: orientation, allowsOtherAxis: true)
        XCTAssertEqual(fresh?.continuesEarlierGesture, false)
        let freshMomentum = interpreter.interpret(
            gesture(5, 0, phase: [], momentum: .began, at: 1.35), orientation: orientation, allowsOtherAxis: true
        )
        XCTAssertEqual(freshMomentum?.continuesEarlierGesture, false)
    }

    func testVerticalOrientationMapsHorizontalWheelAndSigns() {
        var interpreter = TimelineScrollInterpreter()
        let vertical = interpreter.interpret(wheel(-5, at: 1), orientation: .vertical, allowsOtherAxis: true)
        XCTAssertEqual(vertical?.delta, 5)
        XCTAssertEqual(vertical?.usedOtherAxis, false)
        let tilt = interpreter.interpret(wheel(0, deltaX: 2, at: 1.1), orientation: .vertical, allowsOtherAxis: true)
        XCTAssertEqual(tilt?.delta, -2)
        XCTAssertEqual(tilt?.usedOtherAxis, true)
    }
}
