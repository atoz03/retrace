import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Centralized app paths and identifiers
/// Single source of truth for all path constants used across the app
public enum AppPaths {

    /// Only the persistent bundled development identity uses the separate namespace.
    public static let isDevelopment = Bundle.main.bundleIdentifier == "io.retrace.app.dev"
    public static let settingsSuiteName: String = {
        #if DEBUG
        if let testSuite = settingsSuiteOverride { return testSuite }
        #endif
        return isDevelopment ? "io.retrace.app.dev" : "io.retrace.app"
    }()

    #if DEBUG
    /// Debug builds only: `RETRACE_SETTINGS_SUITE=io.retrace.tests.<name>` points this process at a throwaway
    /// preference suite, so CLI smoke tests never read or write the app's real settings. Other names are ignored.
    public static let settingsSuiteOverrideEnvironmentKey = "RETRACE_SETTINGS_SUITE"
    public static let settingsSuiteOverridePrefix = "io.retrace.tests."

    static var settingsSuiteOverride: String? {
        guard let raw = getenv(settingsSuiteOverrideEnvironmentKey) else { return nil }
        let value = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix(settingsSuiteOverridePrefix), value.count > settingsSuiteOverridePrefix.count,
              value.allSatisfy({ $0.isLetter || $0.isNumber || ".-_".contains($0) }) else { return nil }
        return value
    }
    #endif
    public static let applicationSupportName = isDevelopment ? "Retrace Dev" : "Retrace"
    public static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return isDevelopment ? base.appendingPathComponent(settingsSuiteName, isDirectory: true) : base
    }()

    // MARK: - Base Paths

    /// Default root storage path for all app data (tilde expanded)
    public static let defaultStorageRoot = NSString(string: "~/Library/Application Support/\(applicationSupportName)").expandingTildeInPath

    /// Default Rewind/MemoryVault storage root path (tilde expanded)
    public static let defaultRewindStorageRoot = NSString(string: "~/Library/Application Support/com.memoryvault.MemoryVault").expandingTildeInPath

    /// Default Rewind database path
    public static let defaultRewindDBPath = "\(defaultRewindStorageRoot)/db-enc.sqlite3"

    /// Environment variable that points this process at another storage root (for example the `retrace` CLI
    /// reading a library on an external drive). It takes precedence over the Settings location.
    public static let storageRootEnvironmentKey = "RETRACE_STORAGE_ROOT"

    /// Storage root from `RETRACE_STORAGE_ROOT`, when that is set to a non-empty value.
    public static var storageRootOverride: String? {
        guard let raw = getenv(storageRootEnvironmentKey) else { return nil }
        let value = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Root storage path for all app data (respects `RETRACE_STORAGE_ROOT`, then the custom location if set)
    public static var storageRoot: String {
        if let storageRootOverride { return storageRootOverride }
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        return defaults.string(forKey: "customRetraceDBLocation") ?? defaultStorageRoot
    }

    /// Expanded storage root path (tilde resolved)
    public static var expandedStorageRoot: String {
        NSString(string: storageRoot).expandingTildeInPath
    }

    // MARK: - Database

    /// Database file path (respects custom location if set)
    public static var databasePath: String {
        "\(storageRoot)/retrace.db"
    }

    /// Rewind/MemoryVault storage root (respects custom location if set)
    /// `customRewindDBLocation` stores a folder path. Legacy file-path values are normalized.
    public static var rewindStorageRoot: String {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        if let customLocation = defaults.string(forKey: "customRewindDBLocation") {
            let normalized = NSString(string: customLocation).expandingTildeInPath
            let fileManager = FileManager.default
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: normalized, isDirectory: &isDirectory), !isDirectory.boolValue {
                // Backward compatibility for older file-based setting values.
                return (normalized as NSString).deletingLastPathComponent
            }

            let lastComponent = (normalized as NSString).lastPathComponent.lowercased()
            if lastComponent.hasSuffix(".sqlite3") || lastComponent.hasSuffix(".db") {
                // Handle legacy values that point to a DB file that is no longer present.
                return (normalized as NSString).deletingLastPathComponent
            }
            return normalized
        }
        return defaultRewindStorageRoot
    }

    /// Expanded Rewind storage root path (tilde resolved)
    public static var expandedRewindStorageRoot: String {
        NSString(string: rewindStorageRoot).expandingTildeInPath
    }

    /// Rewind database path (db-enc.sqlite3 under rewindStorageRoot)
    public static var rewindDBPath: String {
        return "\(rewindStorageRoot)/db-enc.sqlite3"
    }

    /// Rewind chunks path (respects custom location if set)
    public static var rewindChunksPath: String {
        "\(rewindStorageRoot)/chunks"
    }

    /// Rewind rewind.db path (unencrypted database used for ID offset)
    public static var rewindUnencryptedDBPath: String {
        "\(rewindStorageRoot)/rewind.db"
    }

    // MARK: - Storage Directories
    // Computed on every read, so a storage location changed in Settings (or by `RETRACE_STORAGE_ROOT`)
    // is reflected without restarting the process.

    /// Encoded video segments (`chunks/YYYYMM/DD/<segment id>`), as written by the Storage module.
    public static var chunksPath: String {
        "\(expandedStorageRoot)/chunks"
    }

    /// Video segments storage path. Segments live in `chunks`; this is the historical name.
    public static var segmentsPath: String {
        chunksPath
    }

    /// Temp files path
    public static var tempPath: String {
        "\(expandedStorageRoot)/temp"
    }

    /// Models directory path (downloaded model weights)
    public static var modelsPath: String {
        "\(expandedStorageRoot)/models"
    }

    /// Still images kept beside the library (reserved for the short-lived screenshot tier, before compaction to video)
    public static var stillsPath: String {
        "\(expandedStorageRoot)/stills"
    }

    /// Optional, separately downloaded plugin packs (code that is not part of the lean app bundle)
    public static var pluginsPath: String {
        "\(expandedStorageRoot)/plugins"
    }

    /// The Smart Search plugin pack: the embedding helper and the reranker runtime, when installed on demand
    public static var smartSearchPluginPath: String {
        "\(pluginsPath)/SmartSearch"
    }

    // MARK: - Storage Volume

    /// Where macOS mounts external and removable volumes.
    public static let externalVolumesRoot = "/Volumes"

    /// Whether the volume a storage path depends on is there.
    public enum StorageVolumeStatus: Equatable, Sendable {
        /// The path is on the startup disk, or outside the external volumes folder: always present.
        case startupDisk
        /// The path is on an external volume that is mounted at `mountPoint`.
        case mounted(mountPoint: String)
        /// The path needs the volume at `mountPoint`, which is not mounted. Writing there would create
        /// a folder on the startup disk instead (a "shadow" folder that hides the volume when it returns).
        case unmounted(mountPoint: String)

        public var isAvailable: Bool {
            if case .unmounted = self { return false }
            return true
        }

        public var mountPoint: String? {
            switch self {
            case .startupDisk: return nil
            case .mounted(let mountPoint), .unmounted(let mountPoint): return mountPoint
            }
        }
    }

    /// The path with `~` expanded and `.`/`..` components removed.
    public static func standardizedPath(_ path: String) -> String {
        (NSString(string: path).expandingTildeInPath as NSString).standardizingPath
    }

    /// Whether `path` is `directory` itself or lies inside it, compared component by component, so
    /// `/Volumes/disk 2/Retrace` is not taken to be inside `/Volumes/disk`.
    public static func path(_ path: String, isWithin directory: String) -> Bool {
        let pathComponents = (standardizedPath(path) as NSString).pathComponents
        let directoryComponents = (standardizedPath(directory) as NSString).pathComponents
        guard pathComponents.count >= directoryComponents.count else { return false }
        return Array(pathComponents.prefix(directoryComponents.count)) == directoryComponents
    }

    /// The mount point an external path depends on: `<volumesRoot>/<Name>` for any path inside it, nil for a
    /// path on the startup disk.
    public static func expectedVolumeMountPoint(
        forPath path: String,
        volumesRoot: String = externalVolumesRoot
    ) -> String? {
        let pathComponents = (standardizedPath(path) as NSString).pathComponents
        let rootComponents = (standardizedPath(volumesRoot) as NSString).pathComponents
        guard pathComponents.count > rootComponents.count,
              Array(pathComponents.prefix(rootComponents.count)) == rootComponents else {
            return nil
        }
        return NSString.path(withComponents: Array(pathComponents.prefix(rootComponents.count + 1)))
    }

    /// Whether `path` is the root of a mounted file system, rather than an ordinary folder on its parent's
    /// volume. A folder left at `/Volumes/<Name>` after a drive disappears is not a mount point.
    public static func isMountPoint(_ path: String) -> Bool {
        let standardized = standardizedPath(path)
        var info = statfs()
        guard statfs(standardized, &info) == 0 else { return false }
        let mountedOn = withUnsafeBytes(of: &info.f_mntonname) { buffer -> String in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            return String(cString: base)
        }
        return standardizedPath(mountedOn) == standardized
    }

    /// Whether the volume holding `path` is present. Paths inside `<volumesRoot>/<Name>` need that exact
    /// mount point to be mounted; anything else is on the startup disk.
    public static func storageVolumeStatus(
        forPath path: String,
        volumesRoot: String = externalVolumesRoot
    ) -> StorageVolumeStatus {
        guard let mountPoint = expectedVolumeMountPoint(forPath: path, volumesRoot: volumesRoot) else {
            return .startupDisk
        }
        // `/Volumes/Macintosh HD` is a link back to `/`, not a mount point of its own.
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: mountPoint) {
            let resolved = URL(fileURLWithPath: destination, relativeTo: URL(fileURLWithPath: volumesRoot, isDirectory: true))
                .standardizedFileURL.path
            guard let target = expectedVolumeMountPoint(forPath: resolved, volumesRoot: volumesRoot),
                  target != mountPoint else {
                // A link out of the volumes folder points at the startup disk; a dangling one at nothing.
                return FileManager.default.fileExists(atPath: resolved) ? .startupDisk : .unmounted(mountPoint: mountPoint)
            }
            // A link to another volume depends on that volume being mounted.
            return isMountPoint(target) ? .mounted(mountPoint: target) : .unmounted(mountPoint: target)
        }
        return isMountPoint(mountPoint) ? .mounted(mountPoint: mountPoint) : .unmounted(mountPoint: mountPoint)
    }

    /// Whether the volume holding the storage root (or `path`) is mounted. False only for a path on an
    /// external volume that is not there, in which case nothing must be written below it.
    public static func isStorageVolumeAvailable(path: String = expandedStorageRoot) -> Bool {
        storageVolumeStatus(forPath: path).isAvailable
    }

    /// Mount point of the external volume holding the storage root, or nil when the library is on the startup disk.
    public static var storageVolumeURL: URL? {
        storageVolumeStatus(forPath: expandedStorageRoot).mountPoint.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    // MARK: - Keychain

    /// Keychain service identifier for database encryption
    public static let keychainService = isDevelopment ? "com.retrace.database.dev" : "com.retrace.database"

    /// Keychain account for SQLCipher key
    public static let keychainAccount = "sqlcipher-key"

    // MARK: - Logging

    /// Log subsystem identifier
    public static let logSubsystem = settingsSuiteName
}
