import Foundation
import Shared
#if canImport(AppKit)
import AppKit
#endif

public enum StorageVolumeNotification {
    /// Posted on the main thread, synchronously, when the drive holding the library has gone away.
    ///
    /// The process must not touch the database again: SQLite maps part of it into memory, and reading
    /// that mapping after its volume is gone raises SIGBUS. The app relaunches straight away into its
    /// startup check, which waits for the drive and then continues, recording again if it was before.
    public static let didDisconnect = Notification.Name("RetraceStorageVolumeDidDisconnect")
}

/// What a workspace volume notification means for the library.
public enum StorageVolumeEvent: String, Sendable, Equatable {
    /// The volume is about to be ejected. While the database is open a normal eject fails, but a forced
    /// eject can follow.
    case willUnmount
    /// The volume is gone.
    case didUnmount
    /// The volume is mounted again.
    case didMount

    /// The event a notification about the volume at `volumePath` is for the library at `storageRoot`, or nil
    /// when it concerns another volume.
    public static func matching(
        _ name: Notification.Name,
        volumePath: String,
        storageRoot: String
    ) -> StorageVolumeEvent? {
        guard AppPaths.path(storageRoot, isWithin: volumePath) else { return nil }
        #if canImport(AppKit)
        switch name {
        case NSWorkspace.willUnmountNotification: return .willUnmount
        case NSWorkspace.didUnmountNotification: return .didUnmount
        case NSWorkspace.didMountNotification: return .didMount
        default: return nil
        }
        #else
        return nil
        #endif
    }
}

/// Watches the external volume that holds the library. Libraries on the startup disk never match an event.
///
/// Handlers run on the main thread, inside the workspace notification, so a disconnect can be acted on
/// before anything else gets a chance to reach the database.
final class StorageVolumeMonitor: @unchecked Sendable {
    /// `recording_recovery_action` metadata waiting for the database to be reachable again.
    static let pendingMetricsDefaultsKey = "storageVolumePendingRecoveryMetrics"

    private let storageRoot: String
    private let onEvent: @Sendable (StorageVolumeEvent) -> Void
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    init(storageRoot: String, onEvent: @escaping @Sendable (StorageVolumeEvent) -> Void) {
        self.storageRoot = storageRoot
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    func start() {
        #if canImport(AppKit)
        lock.lock()
        defer { lock.unlock() }
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willUnmountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didMountNotification
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handle(notification)
            })
        }
        #endif
    }

    func stop() {
        #if canImport(AppKit)
        lock.lock()
        let removed = observers
        observers.removeAll()
        lock.unlock()
        let center = NSWorkspace.shared.notificationCenter
        removed.forEach(center.removeObserver)
        #endif
    }

    private func handle(_ notification: Notification) {
        #if canImport(AppKit)
        guard let volumeURL = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
              let event = StorageVolumeEvent.matching(
                notification.name,
                volumePath: volumeURL.path,
                storageRoot: storageRoot
              ) else { return }
        onEvent(event)
        #endif
    }

    // MARK: - Deferred metrics

    /// Keeps a `recording_recovery_action` event until the database can be written, for moments when it
    /// cannot be reached safely.
    static func deferRecoveryMetric(action: String, reason: String, defaults: UserDefaults) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["action": action, "reason": reason]),
              let metadata = String(data: data, encoding: .utf8) else { return }
        var pending = defaults.stringArray(forKey: pendingMetricsDefaultsKey) ?? []
        pending.append(metadata)
        // A drive that keeps dropping out must not grow this without bound.
        defaults.set(Array(pending.suffix(32)), forKey: pendingMetricsDefaultsKey)
    }

    static func flushDeferredRecoveryMetrics(
        defaults: UserDefaults,
        record: (String) async throws -> Void
    ) async {
        var pending = defaults.stringArray(forKey: pendingMetricsDefaultsKey) ?? []
        while let metadata = pending.first {
            do {
                try await record(metadata)
            } catch {
                break
            }
            pending.removeFirst()
            if pending.isEmpty {
                defaults.removeObject(forKey: pendingMetricsDefaultsKey)
            } else {
                defaults.set(pending, forKey: pendingMetricsDefaultsKey)
            }
        }
    }
}
