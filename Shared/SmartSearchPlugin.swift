import Foundation
import CryptoKit
#if canImport(Security)
import Security
#endif

/// The optional Smart Search plugin pack, installed on demand under `<storage root>/plugins/SmartSearch`
/// (`AppPaths.smartSearchPluginPath`). Lean builds ship no Smart Search code, so it can only come from here:
///
///     plugins/SmartSearch/RetraceEmbeddingHelper              semantic search embedding helper
///     plugins/SmartSearch/Runtime/RetraceRerankerHelper       standalone reranker runtime
///     plugins/SmartSearch/Runtime/runtime-info.json           its minimum macOS version
///
/// The model weights themselves stay in `<storage root>/models`, checked against the identity pinned in the app.
///
/// Whatever Retrace launches runs with Retrace's privacy permissions, Screen Recording included, and the storage
/// root can be on an external drive that anyone can write to. A plugin executable is therefore used only when it
/// carries a valid signature from the same team as the running app.
public enum SmartSearchPlugin {
    public static var directoryURL: URL {
        URL(fileURLWithPath: AppPaths.smartSearchPluginPath, isDirectory: true)
    }

    public static var embeddingHelperURL: URL {
        directoryURL.appendingPathComponent("RetraceEmbeddingHelper")
    }

    public static var rerankerRuntimeExecutableURL: URL {
        directoryURL.appendingPathComponent("Runtime/RetraceRerankerHelper")
    }

    public static let pluginArchiveURL = URL(
        string: "https://github.com/atoz03/retrace/releases/latest/download/Retrace-SmartSearch-Plugin-arm64.tar.gz"
    )!

    public static let pluginChecksumURL = URL(
        string: "https://github.com/atoz03/retrace/releases/latest/download/Retrace-SmartSearch-Plugin-arm64.tar.gz.sha256"
    )!

    private static let trustedHashesDefaultsKey = "smartSearchTrustedPluginSHA256"

    /// Records the SHA-256 digest of a plugin executable installed via the in-app installer
    /// in the app's private UserDefaults domain (so ad-hoc builds can verify integrity safely).
    public static func recordTrustedExecutable(_ url: URL) throws {
        let digest = try sha256Hex(of: url)
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        var map = defaults.dictionary(forKey: trustedHashesDefaultsKey) as? [String: String] ?? [:]
        map[url.lastPathComponent] = digest
        defaults.set(map, forKey: trustedHashesDefaultsKey)
    }

    /// Clears any recorded in-app installed plugin hashes (e.g. on uninstall).
    public static func clearTrustedExecutableHashes() {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        defaults.removeObject(forKey: trustedHashesDefaultsKey)
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func matchesRecordedTrustedHash(_ url: URL) -> Bool {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        guard let map = defaults.dictionary(forKey: trustedHashesDefaultsKey) as? [String: String],
              let expected = map[url.lastPathComponent],
              !expected.isEmpty,
              let actual = try? sha256Hex(of: url) else {
            return false
        }
        return actual.lowercased() == expected.lowercased()
    }

    /// `url` when an executable is there and is signed by this app's team (or matches a hash recorded by the
    /// in-app plugin installer); nil otherwise.
    public static func trustedExecutable(at url: URL) -> URL? {
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        if isSignedBySameTeam(url, teamIdentifier: currentTeamIdentifier) || matchesRecordedTrustedHash(url) {
            return url
        }
        return nil
    }

    /// The running app's team, or nil for an unsigned or ad-hoc signed build, which then trusts no plugin.
    public static let currentTeamIdentifier: String? = {
        #if canImport(Security)
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information = information as? [String: Any] else {
            return nil
        }
        return information[kSecCodeInfoTeamIdentifier as String] as? String
        #else
        return nil
        #endif
    }()

    /// Whether the code at `url` is validly signed with an Apple-issued certificate of `teamIdentifier`.
    /// Results are kept per file version (inode, size and modification time), so checking again is cheap.
    public static func isSignedBySameTeam(_ url: URL, teamIdentifier: String?) -> Bool {
        guard let teamIdentifier, !teamIdentifier.isEmpty,
              teamIdentifier.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII }) else {
            return false
        }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return false }
        let version = FileVersion(
            path: url.path,
            team: teamIdentifier,
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec)
        )
        if let cached = verdicts.withLock({ $0[version] }) { return cached }
        let verdict = checkSignature(url, teamIdentifier: teamIdentifier)
        verdicts.withLock { $0[version] = verdict }
        return verdict
    }

    private struct FileVersion: Hashable {
        let path: String
        let team: String
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
    }

    private static let verdicts = VerdictCache()

    private final class VerdictCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [FileVersion: Bool] = [:]

        func withLock<T>(_ body: (inout [FileVersion: Bool]) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&values)
        }
    }

    private static func checkSignature(_ url: URL, teamIdentifier: String) -> Bool {
        #if canImport(Security)
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        let requirementText = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
        #else
        return false
        #endif
    }
}
