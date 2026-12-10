import SwiftUI
import AppKit
import Shared

/// Smarter Search in a lean build: search by meaning needs the Smart Search plugin pack, which the app does not
/// bundle. Provides one-click download & installation into `<storageRoot>/plugins/SmartSearch`.
struct SmartSearchPluginCard: View {
    enum PluginState: Equatable {
        case checking
        case notInstalled
        case installing(String)
        case untrusted
        case installed
        case failed(String)
    }

    /// Records the fixed action name `plugin_folder_opened`.
    let onOpenFolder: () -> Void
    @State private var state: PluginState = .checking

    private var pluginURL: URL { SmartSearchPlugin.directoryURL }

    var body: some View {
        ModernSettingsCard(title: "Smarter Search", icon: "sparkle.magnifyingglass") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text(L10n("Search by meaning"))
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)
                    Text(L10n("OPTIONAL PLUGIN"))
                        .font(.retraceTinyBold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.retraceAccent.opacity(0.3))
                        .cornerRadius(4)
                }

                Text(L10n("This build leaves out on-device semantic search to stay small: the Smart Search plugin pack (an embedding helper and a local reranker) is not bundled, which saves about 577 MB. Keyword search, filters, the timeline and AI agent access work without it."))
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n("Plugin folder"))
                        .font(.retraceCaption2Medium)
                        .foregroundColor(.retraceSecondary)
                    Text(pluginURL.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.retracePrimary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    if case .installing = state {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Circle()
                            .fill(stateColor)
                            .frame(width: 8, height: 8)
                    }

                    Text(stateText)
                        .font(.retraceCaption2)
                        .foregroundColor(stateTextColor)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer()

                    actionButtons
                }
            }
        }
        .task { await checkPlugin() }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch state {
        case .installing:
            EmptyView()
        case .installed:
            Button(L10n("Uninstall")) {
                uninstallPlugin()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(L10n("Restart Now")) {
                AppRelaunch.relaunch()
            }
            .buttonStyle(.borderedProminent)
            .tint(.retraceAccent)
            .controlSize(.small)
        case .checking, .notInstalled, .untrusted, .failed:
            Button(L10n("Show in Finder")) {
                revealPluginFolder()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(L10n("Install Plugin")) {
                Task { await installPlugin() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.retraceAccent)
            .controlSize(.small)
            .disabled(!AppPaths.isStorageVolumeAvailable())
        }
    }

    private var stateText: String {
        switch state {
        case .checking:
            return L10n("Checking…")
        case .notInstalled:
            return L10n("Not installed.")
        case .installing(let step):
            return step
        case .untrusted:
            return L10n("Found, but not signed by this app's developer, so it is not used.")
        case .installed:
            return L10n("Installed. Restart Retrace to turn on Smarter Search.")
        case .failed(let message):
            return message
        }
    }

    private var stateColor: Color {
        switch state {
        case .checking, .notInstalled, .installing: return .retraceSecondary
        case .untrusted, .failed: return .orange
        case .installed: return .green
        }
    }

    private var stateTextColor: Color {
        switch state {
        case .failed: return .orange
        default: return .retraceSecondary
        }
    }

    /// Checks the plugin files and their trust off the main thread.
    private func checkPlugin() async {
        let helperURL = SmartSearchPlugin.embeddingHelperURL
        state = await Task.detached(priority: .utility) { () -> PluginState in
            guard FileManager.default.fileExists(atPath: helperURL.path) else { return .notInstalled }
            return SmartSearchPlugin.trustedExecutable(at: helperURL) == nil ? .untrusted : .installed
        }.value
    }

    private func installPlugin() async {
        guard AppPaths.isStorageVolumeAvailable() else {
            state = .failed(L10n("Library drive is not connected."))
            return
        }

        state = .installing(L10n("Downloading Smart Search plugin…"))
        let destDir = pluginURL
        let archiveURL = SmartSearchPlugin.pluginArchiveURL
        let checksumURL = SmartSearchPlugin.pluginChecksumURL

        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let (tempArchive, archiveResponse) = try await URLSession.shared.download(from: archiveURL)
                defer { try? FileManager.default.removeItem(at: tempArchive) }

                if let http = archiveResponse as? HTTPURLResponse, http.statusCode != 200 {
                    throw NSError(
                        domain: "SmartSearchPlugin",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                    )
                }

                // Verify SHA-256 if checksum asset is published alongside the archive.
                if let (checksumData, checksumResp) = try? await URLSession.shared.data(from: checksumURL),
                   let http = checksumResp as? HTTPURLResponse, http.statusCode == 200,
                   let checksumLine = String(data: checksumData, encoding: .utf8)?
                       .split(whereSeparator: { $0.isWhitespace })
                       .first {
                    let expected = String(checksumLine).lowercased()
                    let actual = try SmartSearchPlugin.sha256Hex(of: tempArchive).lowercased()
                    if expected != actual {
                        throw NSError(
                            domain: "SmartSearchPlugin",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: L10n("Plugin checksum mismatch.")]
                        )
                    }
                }

                await MainActor.run {
                    state = .installing(L10n("Extracting plugin…"))
                }

                try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

                let tar = Process()
                tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                tar.arguments = ["-xzf", tempArchive.path, "-C", destDir.path]
                try tar.run()
                tar.waitUntilExit()
                guard tar.terminationStatus == 0 else {
                    throw NSError(
                        domain: "SmartSearchPlugin",
                        code: Int(tar.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: L10n("Failed to extract plugin archive.")]
                    )
                }

                let helperURL = destDir.appendingPathComponent("RetraceEmbeddingHelper")
                guard FileManager.default.fileExists(atPath: helperURL.path) else {
                    throw NSError(
                        domain: "SmartSearchPlugin",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: L10n("Plugin executable missing from archive.")]
                    )
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)
                try SmartSearchPlugin.recordTrustedExecutable(helperURL)
                return .success(())
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success:
            await checkPlugin()
        case .failure(let error):
            state = .failed("\(L10n("Install failed:")) \(error.localizedDescription)")
        }
    }

    private func uninstallPlugin() {
        let destDir = pluginURL
        Task.detached(priority: .userInitiated) {
            try? FileManager.default.removeItem(at: destDir)
            SmartSearchPlugin.clearTrustedExecutableHashes()
            await MainActor.run {
                state = .notInstalled
            }
        }
    }

    /// Opens the plugin folder, or the nearest folder above it that exists. Nothing is created: the library may be
    /// on a drive that is not connected.
    private func revealPluginFolder() {
        onOpenFolder()
        let start = pluginURL
        Task.detached(priority: .userInitiated) {
            var url = start
            while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
                url.deleteLastPathComponent()
            }
            let target = url
            await MainActor.run { _ = NSWorkspace.shared.open(target) }
        }
    }
}
