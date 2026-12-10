import Foundation
import Shared

/// Where the library lives and how full it is, for Settings > Storage. `load()` reads the mount table, the volume's
/// free space and walks `chunks/`, `stills/` and `wal/` like the storage cap does, so call it off the main thread.
public struct LibraryStatusSnapshot: Sendable, Equatable {
    public let storageRoot: String
    public let volume: AppPaths.StorageVolumeStatus
    /// Free space on the library's volume (bytes available for important usage), when it can be read.
    public let availableBytes: Int64?
    /// Bytes the storage cap counts (pixels, capture journal and database), nil while the drive is missing.
    public let usedBytes: Int64?
    /// The storage cap in bytes, nil when it is off.
    public let capBytes: Int64?

    public init(
        storageRoot: String,
        volume: AppPaths.StorageVolumeStatus,
        availableBytes: Int64?,
        usedBytes: Int64?,
        capBytes: Int64?
    ) {
        self.storageRoot = storageRoot
        self.volume = volume
        self.availableBytes = availableBytes
        self.usedBytes = usedBytes
        self.capBytes = capBytes
    }

    public static func load(
        storageRoot: String = AppPaths.expandedStorageRoot,
        defaults: UserDefaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
    ) -> LibraryStatusSnapshot {
        let volume = AppPaths.storageVolumeStatus(forPath: storageRoot)
        let capBytes = StorageCapEnforcer.capBytes(defaults: defaults)
        guard volume.isAvailable else {
            return LibraryStatusSnapshot(storageRoot: storageRoot, volume: volume, availableBytes: nil, usedBytes: nil, capBytes: capBytes)
        }
        let rootURL = URL(fileURLWithPath: storageRoot, isDirectory: true)
        // The library folder may not exist yet; measure free space on the nearest existing ancestor.
        var probe = rootURL
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            probe.deleteLastPathComponent()
        }
        let available = (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let used = FileManager.default.fileExists(atPath: rootURL.path)
            ? StorageCapEnforcer(storageRoot: rootURL).usedBytes()
            : 0
        return LibraryStatusSnapshot(
            storageRoot: storageRoot,
            volume: volume,
            availableBytes: available,
            usedBytes: used,
            capBytes: capBytes
        )
    }
}
