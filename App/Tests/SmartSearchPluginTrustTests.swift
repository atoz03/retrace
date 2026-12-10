import Foundation
import Shared
import XCTest

/// A Smart Search plugin runs with Retrace's privacy permissions, so only code signed by Retrace's own team may
/// load from the plugin folder. Checked with real binaries and the real Security framework.
final class SmartSearchPluginTrustTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SmartSearchPluginTrustTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testOnlyCodeSignedByTheAppsTeamIsTrusted() throws {
        let team = "ABCDE12345"

        // Validly signed, but by Apple rather than by the app's team.
        let appleSigned = root.appendingPathComponent("apple-signed")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: appleSigned)
        XCTAssertFalse(SmartSearchPlugin.isSignedBySameTeam(appleSigned, teamIdentifier: team))

        // Ad-hoc signed: anyone can produce this.
        let adHoc = root.appendingPathComponent("ad-hoc")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: adHoc)
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "--sign", "-", adHoc.path]), 0)
        XCTAssertFalse(SmartSearchPlugin.isSignedBySameTeam(adHoc, teamIdentifier: team))

        // Not signed at all.
        let script = root.appendingPathComponent("script")
        try "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        XCTAssertFalse(SmartSearchPlugin.isSignedBySameTeam(script, teamIdentifier: team))

        // Without a team of its own (an unsigned or ad-hoc build) the app trusts nothing, and a team value can't
        // smuggle extra clauses into the code requirement.
        XCTAssertFalse(SmartSearchPlugin.isSignedBySameTeam(appleSigned, teamIdentifier: nil))
        XCTAssertFalse(SmartSearchPlugin.isSignedBySameTeam(appleSigned, teamIdentifier: "\" or anchor apple"))
        XCTAssertFalse(SmartSearchPlugin.isSignedBySameTeam(root.appendingPathComponent("missing"), teamIdentifier: team))
    }

    func testPluginFolderFollowsTheStorageRoot() throws {
        let key = AppPaths.storageRootEnvironmentKey
        let previous = getenv(key).map { String(cString: $0) }
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        setenv(key, root.path, 1)

        XCTAssertEqual(SmartSearchPlugin.embeddingHelperURL.path, root.appendingPathComponent("plugins/SmartSearch/RetraceEmbeddingHelper").path)
        XCTAssertEqual(SmartSearchPlugin.rerankerRuntimeExecutableURL.path,
                       root.appendingPathComponent("plugins/SmartSearch/Runtime/RetraceRerankerHelper").path)
        // An executable placed there by someone else is not picked up.
        try FileManager.default.createDirectory(at: SmartSearchPlugin.directoryURL, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: SmartSearchPlugin.embeddingHelperURL)
        XCTAssertNil(SmartSearchPlugin.trustedExecutable(at: SmartSearchPlugin.embeddingHelperURL))
    }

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
