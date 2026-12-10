import AppKit
import Foundation
import Shared
import XCTest
@testable import App

/// External-drive support against the real file system: what counts as a mounted library drive, and what
/// happens when it is missing. A disk image stands in for the external drive.
final class AppPathsStorageVolumeTests: XCTestCase {
    private var root: URL!
    private var volumesRoot: String { root.appendingPathComponent("Volumes").path }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppPathsStorageVolumeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: volumesRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testLibraryOnTheStartupDiskIsAlwaysAvailable() {
        let library = root.appendingPathComponent("Library/Retrace").path
        XCTAssertEqual(AppPaths.storageVolumeStatus(forPath: library, volumesRoot: volumesRoot), .startupDisk)
        XCTAssertTrue(AppPaths.isStorageVolumeAvailable(path: library))
        XCTAssertEqual(AppPaths.storageVolumeStatus(forPath: NSHomeDirectory()), .startupDisk)
    }

    func testFolderLeftWhereADriveWasMountedIsNotTheDrive() throws {
        let shadow = "\(volumesRoot)/Archive/Retrace"
        try FileManager.default.createDirectory(atPath: shadow, withIntermediateDirectories: true)

        XCTAssertEqual(
            AppPaths.storageVolumeStatus(forPath: shadow, volumesRoot: volumesRoot),
            .unmounted(mountPoint: "\(volumesRoot)/Archive")
        )
        XCTAssertFalse(AppPaths.isMountPoint("\(volumesRoot)/Archive"))
        XCTAssertTrue(AppPaths.isMountPoint("/"))
    }

    func testLinksInTheVolumesFolderFollowWhatTheyPointAt() throws {
        // Like `/Volumes/Macintosh HD -> /`.
        try FileManager.default.createSymbolicLink(atPath: "\(volumesRoot)/Startup", withDestinationPath: "/")
        XCTAssertEqual(
            AppPaths.storageVolumeStatus(forPath: "\(volumesRoot)/Startup\(NSHomeDirectory())/Retrace", volumesRoot: volumesRoot),
            .startupDisk
        )

        // A link to another drive's mount point is only as available as that drive.
        try FileManager.default.createDirectory(atPath: "\(volumesRoot)/Archive", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: "\(volumesRoot)/Alias", withDestinationPath: "Archive")
        XCTAssertEqual(
            AppPaths.storageVolumeStatus(forPath: "\(volumesRoot)/Alias/Retrace", volumesRoot: volumesRoot),
            .unmounted(mountPoint: "\(volumesRoot)/Archive")
        )

        try FileManager.default.createSymbolicLink(atPath: "\(volumesRoot)/Dangling", withDestinationPath: root.appendingPathComponent("gone").path)
        XCTAssertEqual(
            AppPaths.storageVolumeStatus(forPath: "\(volumesRoot)/Dangling/Retrace", volumesRoot: volumesRoot),
            .unmounted(mountPoint: "\(volumesRoot)/Dangling")
        )
    }

    func testAttachedDiskImageIsAvailableUntilItIsDetached() throws {
        let image = root.appendingPathComponent("drive.dmg").path
        let mountPoint = "\(volumesRoot)/RetraceTestDrive"
        try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
        guard run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "8m", "-fs", "APFS", "-volname", "RetraceTestDrive", image]) == 0,
              run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mountPoint, image]) == 0 else {
            throw XCTSkip("hdiutil cannot create or attach disk images here")
        }
        var attached = true
        defer { if attached { _ = run("/usr/bin/hdiutil", ["detach", "-force", "-quiet", mountPoint]) } }

        let library = "\(mountPoint)/Retrace"
        try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
        XCTAssertTrue(AppPaths.isMountPoint(mountPoint))
        XCTAssertEqual(AppPaths.storageVolumeStatus(forPath: library, volumesRoot: volumesRoot), .mounted(mountPoint: mountPoint))
        XCTAssertNoThrow(try RetraceCLIService.requireStorageVolume(storageRoot: library, volumesRoot: volumesRoot))

        XCTAssertEqual(run("/usr/bin/hdiutil", ["detach", "-quiet", mountPoint]), 0)
        attached = false
        XCTAssertFalse(AppPaths.isMountPoint(mountPoint))
        XCTAssertEqual(AppPaths.storageVolumeStatus(forPath: library, volumesRoot: volumesRoot), .unmounted(mountPoint: mountPoint))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library), "the library went with the drive")
    }

    func testCLIRefusesALibraryWhoseDriveIsNotConnected() throws {
        let library = "\(volumesRoot)/Archive/Retrace"
        XCTAssertThrowsError(try RetraceCLIService.requireStorageVolume(storageRoot: library, volumesRoot: volumesRoot)) { error in
            guard let cliError = error as? CLIError else { return XCTFail("unexpected error \(error)") }
            XCTAssertEqual(cliError, .storageUnavailable(storageRoot: library, mountPoint: "\(volumesRoot)/Archive"))
            XCTAssertEqual(cliError.payload.code, "storage_unavailable")
            XCTAssertEqual(cliError.exitCode, 69)
        }
        // Nothing was created where the drive should be.
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(volumesRoot)/Archive"))
    }

    func testStorageRootEnvironmentVariableMovesEveryLibraryPath() throws {
        let key = AppPaths.storageRootEnvironmentKey
        let previous = getenv(key).map { String(cString: $0) }
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let library = root.appendingPathComponent("Elsewhere/Retrace").path

        setenv(key, library, 1)
        XCTAssertEqual(AppPaths.storageRoot, library)
        XCTAssertEqual(AppPaths.chunksPath, "\(library)/chunks")
        XCTAssertEqual(AppPaths.databasePath, "\(library)/retrace.db")
        XCTAssertEqual(AppPaths.smartSearchPluginPath, "\(library)/plugins/SmartSearch")

        setenv(key, "   ", 1)
        XCTAssertNil(AppPaths.storageRootOverride, "a blank value must not point the library at the working directory")
    }

    func testVolumeNotificationsMatchOnlyTheLibrarysDrive() {
        let library = "/Volumes/Archive/Retrace"
        XCTAssertEqual(StorageVolumeEvent.matching(NSWorkspace.didUnmountNotification, volumePath: "/Volumes/Archive", storageRoot: library), .didUnmount)
        XCTAssertEqual(StorageVolumeEvent.matching(NSWorkspace.willUnmountNotification, volumePath: "/Volumes/Archive", storageRoot: library), .willUnmount)
        XCTAssertEqual(StorageVolumeEvent.matching(NSWorkspace.didMountNotification, volumePath: "/Volumes/Archive/", storageRoot: library), .didMount)
        // A drive whose name starts the same is another drive.
        XCTAssertNil(StorageVolumeEvent.matching(NSWorkspace.didUnmountNotification, volumePath: "/Volumes/Arch", storageRoot: library))
        XCTAssertNil(StorageVolumeEvent.matching(NSWorkspace.didUnmountNotification, volumePath: "/Volumes/Archive", storageRoot: "/Volumes/Archive 2/Retrace"))
    }

    func testDisconnectMetricsWaitForTheDatabaseInOrder() async throws {
        let suiteName = "AppPathsStorageVolumeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        StorageVolumeMonitor.deferRecoveryMetric(action: "relaunched", reason: "storage_volume_unmounted", defaults: defaults)
        StorageVolumeMonitor.deferRecoveryMetric(action: "paused", reason: "storage_volume_ejecting", defaults: defaults)

        // The database is still unreachable: everything stays queued.
        struct Unreachable: Error {}
        await StorageVolumeMonitor.flushDeferredRecoveryMetrics(defaults: defaults) { _ in throw Unreachable() }
        XCTAssertEqual(defaults.stringArray(forKey: StorageVolumeMonitor.pendingMetricsDefaultsKey)?.count, 2)

        var recorded: [[String: String]] = []
        await StorageVolumeMonitor.flushDeferredRecoveryMetrics(defaults: defaults) { metadata in
            let object = try JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: String]
            recorded.append(try XCTUnwrap(object))
        }
        XCTAssertEqual(recorded, [
            ["action": "relaunched", "reason": "storage_volume_unmounted"],
            ["action": "paused", "reason": "storage_volume_ejecting"]
        ])
        XCTAssertNil(defaults.object(forKey: StorageVolumeMonitor.pendingMetricsDefaultsKey))
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
