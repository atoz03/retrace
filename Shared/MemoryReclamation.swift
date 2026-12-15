import CoreGraphics
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// How much a memory reclamation pass gives back.
public enum MemoryReclamationLevel: Int, Comparable, Sendable, CaseIterable {
    /// Periodic housekeeping: expired entries and allocator caches only. Nothing that is on screen or will be
    /// needed soon is dropped.
    case routine = 0
    /// The timeline was hidden, a window closed, the user went idle, or the system reported memory pressure:
    /// also drop caches of things not on screen (decoded thumbnails, frame copies, video decoders).
    case elevated = 1
    /// The system reported critical memory pressure: drop every cache that can be rebuilt, on screen or not.
    case critical = 2

    public static func < (lhs: MemoryReclamationLevel, rhs: MemoryReclamationLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One place that gives memory the app can rebuild back to the system, so it is freed instead of compressed
/// or swapped while the app sits in the background.
///
/// Modules register handlers that drop their own caches at a level. A pass runs every handler in registration
/// order on a background task (handlers that touch UI state hop to the main actor themselves), then returns
/// free allocator pages to the system (`malloc_zone_pressure_relief`).
///
/// Passes are requested by the system memory-pressure source (warning: elevated, critical: critical), a periodic
/// timer (routine, or elevated once per idle period), and by the app (timeline hidden, window closed). Requests
/// made while a pass runs coalesce into one more pass at the highest level asked for. Routine and elevated
/// requests are rate limited; critical ones are not.
///
/// Thread-safe. The lock only guards bookkeeping: handlers always run outside it, so a handler may itself
/// request a pass without deadlocking.
public final class MemoryReclamationCenter: @unchecked Sendable {
    public static let shared = MemoryReclamationCenter()

    public typealias Handler = @Sendable (MemoryReclamationLevel) async -> Void

    /// Identifies a registered handler, for `unregister`.
    public struct Registration: Hashable, Sendable {
        fileprivate let id: UInt64
    }

    /// Minimum time between two routine passes.
    public static let routineMinimumInterval: TimeInterval = 60
    /// Minimum time between two elevated passes (a burst of window closes or pressure warnings runs once).
    public static let elevatedMinimumInterval: TimeInterval = 10
    /// How often the periodic timer requests a pass.
    public static let periodicInterval: TimeInterval = 5 * 60
    /// Seconds without keyboard or pointer input after which the periodic pass is elevated (once per idle period).
    public static let idleThreshold: TimeInterval = 5 * 60

    private struct Entry {
        let id: UInt64
        let name: String
        let handler: Handler
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextID: UInt64 = 0
    private var isRunning = false
    private var pendingLevel: MemoryReclamationLevel?
    private var lastPassStart: [MemoryReclamationLevel: Date] = [:]
    private var completedPasses = 0
    private var idlePassDoneForCurrentIdlePeriod = false
    private var pressureSource: DispatchSourceMemoryPressure?
    private var periodicTimer: DispatchSourceTimer?
    private let eventQueue = DispatchQueue(label: "io.retrace.memory-reclamation", qos: .utility)
    private let relievesAllocator: Bool

    /// - Parameter relievesAllocator: return free allocator pages to the system after each pass (tests turn
    ///   this off to stay fast and deterministic).
    public init(relievesAllocator: Bool = true) {
        self.relievesAllocator = relievesAllocator
    }

    deinit {
        pressureSource?.cancel()
        periodicTimer?.cancel()
    }

    // MARK: Registration

    @discardableResult
    public func register(_ name: String, handler: @escaping Handler) -> Registration {
        lock.lock()
        defer { lock.unlock() }
        nextID &+= 1
        entries.append(Entry(id: nextID, name: name, handler: handler))
        return Registration(id: nextID)
    }

    public func unregister(_ registration: Registration) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.id == registration.id }
    }

    /// Passes finished since the center was created.
    public var completedPassCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return completedPasses
    }

    // MARK: Requests

    /// Asks for a pass at `level`. Returns at once; the pass runs on a background task. A request made while a
    /// pass runs is folded into one follow-up pass at the highest level asked for.
    ///
    /// - Parameter reason: why the pass is wanted, for the call site's reader (not logged).
    /// - Returns: whether the request will be served, by a new pass or the follow-up of the running one (false
    ///   when rate limited).
    @discardableResult
    public func requestReclamation(_ level: MemoryReclamationLevel, reason: StaticString) -> Bool {
        switch admit(level, now: Date()) {
        case .start(let start):
            Task.detached(priority: .utility) { [self] in
                await self.runPasses(startingAt: start)
            }
            return true
        case .joined:
            return true
        case .rateLimited:
            return false
        }
    }

    /// Runs a pass at `level` now (or waits for the running pass and the follow-up that covers this request),
    /// ignoring the rate limits. For tests and explicit maintenance.
    public func reclaimNow(_ level: MemoryReclamationLevel) async {
        if case .start(let start) = admit(level, now: Date(), ignoringRateLimit: true) {
            await runPasses(startingAt: start)
            return
        }
        // A pass is running: wait until it and the follow-up pass (which includes `level`) are done.
        while isPassRunning() {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
    }

    // MARK: System triggers

    /// Starts listening to system memory pressure and the periodic timer. Idempotent.
    public func start() {
        lock.lock()
        defer { lock.unlock() }
        if pressureSource == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: eventQueue)
            source.setEventHandler { [weak self] in
                self?.handlePressureEvent()
            }
            source.resume()
            pressureSource = source
        }
        if periodicTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: eventQueue)
            let interval = Self.periodicInterval
            timer.schedule(
                deadline: .now() + interval,
                repeating: interval,
                leeway: .seconds(Int(interval / 5))
            )
            timer.setEventHandler { [weak self] in
                self?.handlePeriodicTick()
            }
            timer.resume()
            periodicTimer = timer
        }
    }

    public func stop() {
        lock.lock()
        let source = pressureSource
        let timer = periodicTimer
        pressureSource = nil
        periodicTimer = nil
        lock.unlock()
        source?.cancel()
        timer?.cancel()
    }

    /// The periodic pass level: elevated the first time it finds the user idle, routine otherwise.
    static func periodicLevel(
        idleSeconds: TimeInterval,
        idlePassDone: inout Bool
    ) -> MemoryReclamationLevel {
        guard idleSeconds >= idleThreshold else {
            idlePassDone = false
            return .routine
        }
        if idlePassDone { return .routine }
        idlePassDone = true
        return .elevated
    }

    /// Seconds since the last keyboard, mouse or trackpad input in this login session.
    public static func secondsSinceLastInput() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    // MARK: Internals

    private func handlePressureEvent() {
        lock.lock()
        let event = pressureSource?.data ?? []
        lock.unlock()
        if event.contains(.critical) {
            Log.warning("[MEMORY] System memory pressure is critical; releasing caches", category: .app)
            requestReclamation(.critical, reason: "memory pressure critical")
        } else if event.contains(.warning) {
            Log.info("[MEMORY] System memory pressure warning; releasing caches", category: .app)
            requestReclamation(.elevated, reason: "memory pressure warning")
        }
    }

    private func handlePeriodicTick() {
        let idleSeconds = Self.secondsSinceLastInput()
        lock.lock()
        let level = Self.periodicLevel(idleSeconds: idleSeconds, idlePassDone: &idlePassDoneForCurrentIdlePeriod)
        lock.unlock()
        requestReclamation(level, reason: "periodic")
    }

    private enum Admission {
        case start(MemoryReclamationLevel)
        case joined
        case rateLimited
    }

    /// Decides whether a request starts a pass now, joins the running one (as its follow-up), or is dropped.
    private func admit(
        _ level: MemoryReclamationLevel,
        now: Date,
        ignoringRateLimit: Bool = false
    ) -> Admission {
        lock.lock()
        defer { lock.unlock() }
        if !ignoringRateLimit, let minimumInterval = Self.minimumInterval(for: level),
           let last = lastPassStart.filter({ $0.key >= level }).values.max(),
           now.timeIntervalSince(last) < minimumInterval {
            return .rateLimited
        }
        if isRunning {
            pendingLevel = max(pendingLevel ?? level, level)
            return .joined
        }
        isRunning = true
        lastPassStart[level] = now
        return .start(level)
    }

    private static func minimumInterval(for level: MemoryReclamationLevel) -> TimeInterval? {
        switch level {
        case .routine: return routineMinimumInterval
        case .elevated: return elevatedMinimumInterval
        case .critical: return nil
        }
    }

    private func isPassRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRunning
    }

    private func handlerSnapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    /// Ends a pass. Returns the level of the follow-up pass to run, if requests arrived meanwhile.
    private func finishPass(now: Date) -> MemoryReclamationLevel? {
        lock.lock()
        defer { lock.unlock() }
        completedPasses += 1
        guard let next = pendingLevel else {
            isRunning = false
            return nil
        }
        pendingLevel = nil
        lastPassStart[next] = now
        return next
    }

    private func runPasses(startingAt level: MemoryReclamationLevel) async {
        var level: MemoryReclamationLevel? = level
        while let current = level {
            let started = Date()
            for entry in handlerSnapshot() {
                await entry.handler(current)
            }
            let relievedBytes = relievesAllocator ? Self.relieveAllocator() : 0
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            if current >= .elevated {
                Log.info(
                    "[MEMORY] Reclamation pass level=\(current.rawValue) handlers=\(handlerSnapshot().count) relievedBytes=\(relievedBytes) durationMs=\(milliseconds)",
                    category: .app
                )
            } else {
                Log.debug(
                    "[MEMORY] Reclamation pass level=\(current.rawValue) relievedBytes=\(relievedBytes) durationMs=\(milliseconds)",
                    category: .app
                )
            }
            level = finishPass(now: Date())
        }
    }

    /// Returns free pages held by the malloc zones to the system. Returns the bytes released.
    @discardableResult
    public static func relieveAllocator() -> Int {
        #if canImport(Darwin)
        return Int(malloc_zone_pressure_relief(nil, 0))
        #else
        return 0
        #endif
    }
}
