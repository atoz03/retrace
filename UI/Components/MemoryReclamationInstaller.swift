import AppKit
import App
import Shared

/// Connects the app's caches and UI events to `MemoryReclamationCenter`, so memory the app can rebuild is given
/// back to the system instead of being compressed while Retrace sits in the background.
///
/// Handlers (each pass, in order):
/// - backend (`AppCoordinator.reclaimMemory`): expired captured frames, SQLite page caches, video decoders;
/// - UI: the timeline's in-memory frame copies, tape and display thumbnails, search result thumbnails. Each is
///   dropped only when it is not on screen, unless the system reports critical pressure.
///
/// Triggers: system memory pressure and the periodic timer (owned by the center), the timeline staying hidden
/// for a minute, and a titled window closing (debounced). Installing is idempotent.
@MainActor
enum MemoryReclamationInstaller {
    /// Delay after a titled window closes, so its views are torn down before the pass and a burst of closes runs
    /// one pass.
    static let windowCloseSettleDelay: TimeInterval = 3
    /// How long the timeline must stay hidden before a pass drops what it kept for its next open: the period in
    /// which a reopen restores the hidden timeline as it was left
    /// (`TimelineWindowController.hiddenStateCacheExpirationSeconds`), so a quick reopen stays warm.
    static let timelineHiddenDelay: TimeInterval = TimelineWindowController.hiddenStateCacheExpirationSeconds

    private static var isInstalled = false
    private static var windowCloseObserver: NSObjectProtocol?
    private static var pendingWindowCloseRequest: DispatchWorkItem?
    private static var pendingTimelineHideRequest: DispatchWorkItem?

    static func install(coordinator: AppCoordinator, center: MemoryReclamationCenter = .shared) {
        guard !isInstalled else { return }
        isInstalled = true

        center.register("ui") { level in
            await MainActor.run {
                reclaimUIMemory(level: level)
            }
        }
        Task {
            await coordinator.registerMemoryReclamation(center: center)
        }

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { notification in
            MainActor.assumeIsolated {
                // Titled windows only: menus, tooltips and popovers come and go constantly.
                guard let window = notification.object as? NSWindow,
                      window.styleMask.contains(.titled) else { return }
                scheduleAfterWindowClose()
            }
        }

        center.start()
    }

    /// The UI part of a pass. Runs on the main actor; every step only drops references.
    static func reclaimUIMemory(level: MemoryReclamationLevel) {
        let timeline = TimelineWindowController.shared
        if level == .critical || (level >= .elevated && !timeline.isVisible) {
            TapeThumbnailStore.shared.removeAll()
        }
        timeline.reclaimMemory(level: level)
    }

    /// Call when the timeline finished hiding. If it is still hidden after `timelineHiddenDelay`, an elevated pass
    /// drops what it kept for its next open.
    static func timelineDidHide() {
        guard isInstalled else { return }
        pendingTimelineHideRequest?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                pendingTimelineHideRequest = nil
                guard !TimelineWindowController.shared.isVisible else { return }
                MemoryReclamationCenter.shared.requestReclamation(.elevated, reason: "timeline hidden")
            }
        }
        pendingTimelineHideRequest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timelineHiddenDelay, execute: work)
    }

    private static func scheduleAfterWindowClose() {
        pendingWindowCloseRequest?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                pendingWindowCloseRequest = nil
                MemoryReclamationCenter.shared.requestReclamation(.elevated, reason: "window closed")
            }
        }
        pendingWindowCloseRequest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + windowCloseSettleDelay, execute: work)
    }
}
