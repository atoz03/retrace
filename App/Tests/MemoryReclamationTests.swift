import Foundation
import XCTest
@testable import Shared

/// `MemoryReclamationCenter` runs registered handlers, folds requests made during a pass into one follow-up
/// pass at the highest level, and rate limits routine and elevated requests.
final class MemoryReclamationTests: XCTestCase {
    private actor Recorder {
        private(set) var events: [String] = []
        func record(_ event: String) { events.append(event) }
    }

    /// Holds the first handler call until the test opens it.
    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0

        func pass() async {
            arrivals += 1
            if isOpen { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for the condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10), clock: .continuous)
        }
    }

    func testHandlersRunInRegistrationOrderAtTheRequestedLevel() async {
        let center = MemoryReclamationCenter(relievesAllocator: false)
        let recorder = Recorder()
        center.register("first") { level in await recorder.record("first:\(level.rawValue)") }
        let second = center.register("second") { level in await recorder.record("second:\(level.rawValue)") }

        await center.reclaimNow(.elevated)
        let firstPass = await recorder.events
        XCTAssertEqual(firstPass, ["first:1", "second:1"])

        center.unregister(second)
        await center.reclaimNow(.critical)
        let secondPass = await recorder.events
        XCTAssertEqual(secondPass, ["first:1", "second:1", "first:2"])
        XCTAssertEqual(center.completedPassCount, 2)
    }

    func testRequestsDuringAPassBecomeOneFollowUpAtTheHighestLevel() async throws {
        let center = MemoryReclamationCenter(relievesAllocator: false)
        let recorder = Recorder()
        let gate = Gate()
        center.register("blocking") { level in
            await recorder.record("pass:\(level.rawValue)")
            await gate.pass()
        }

        XCTAssertTrue(center.requestReclamation(.routine, reason: "test"))
        try await waitUntil { await gate.arrivals == 1 }

        XCTAssertTrue(center.requestReclamation(.elevated, reason: "test"), "Joins the running pass")
        XCTAssertTrue(center.requestReclamation(.critical, reason: "test"), "Joins the running pass")
        XCTAssertFalse(center.requestReclamation(.routine, reason: "test"), "A routine pass just started")

        await gate.open()
        try await waitUntil { center.completedPassCount == 2 }
        let events = await recorder.events
        XCTAssertEqual(events, ["pass:0", "pass:2"], "One follow-up pass, at the highest level requested")
    }

    func testRoutineAndElevatedRequestsAreRateLimitedButCriticalIsNot() async throws {
        let center = MemoryReclamationCenter(relievesAllocator: false)
        let recorder = Recorder()
        center.register("record") { level in await recorder.record("pass:\(level.rawValue)") }

        XCTAssertTrue(center.requestReclamation(.elevated, reason: "test"))
        try await waitUntil { center.completedPassCount == 1 }
        XCTAssertFalse(center.requestReclamation(.elevated, reason: "test"))
        XCTAssertFalse(center.requestReclamation(.routine, reason: "test"), "An elevated pass covers routine work")
        XCTAssertTrue(center.requestReclamation(.critical, reason: "test"))
        try await waitUntil { center.completedPassCount == 2 }
        let events = await recorder.events
        XCTAssertEqual(events, ["pass:1", "pass:2"])
    }

    func testPeriodicPassIsElevatedOncePerIdlePeriod() {
        var idlePassDone = false
        let threshold = MemoryReclamationCenter.idleThreshold
        XCTAssertEqual(MemoryReclamationCenter.periodicLevel(idleSeconds: 10, idlePassDone: &idlePassDone), .routine)
        XCTAssertEqual(MemoryReclamationCenter.periodicLevel(idleSeconds: threshold, idlePassDone: &idlePassDone), .elevated)
        XCTAssertEqual(MemoryReclamationCenter.periodicLevel(idleSeconds: threshold * 3, idlePassDone: &idlePassDone), .routine)
        XCTAssertEqual(MemoryReclamationCenter.periodicLevel(idleSeconds: 1, idlePassDone: &idlePassDone), .routine)
        XCTAssertEqual(MemoryReclamationCenter.periodicLevel(idleSeconds: threshold + 1, idlePassDone: &idlePassDone), .elevated)
    }

    func testStartIsIdempotentAndStopCancelsTheSources() {
        let center = MemoryReclamationCenter(relievesAllocator: false)
        center.start()
        center.start()
        center.stop()
        center.stop()
    }

    func testAllocatorReliefRuns() {
        // Free some memory first so there is something to give back; the call must not crash or block.
        autoreleasepool {
            var buffers: [UnsafeMutableRawPointer] = []
            for _ in 0..<64 {
                if let buffer = malloc(256 * 1024) {
                    memset(buffer, 1, 256 * 1024)
                    buffers.append(buffer)
                }
            }
            buffers.forEach { free($0) }
        }
        XCTAssertGreaterThanOrEqual(MemoryReclamationCenter.relieveAllocator(), 0)
    }
}
