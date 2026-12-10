import SwiftUI
import AppKit
import Shared

/// Smarter Search in a lean build: search by meaning needs the Smart Search plugin pack, which the app does not
/// bundle. Shown instead of switches that could not work, with where the plugin goes and whether one is there.
struct SmartSearchPluginCard: View {
    enum PluginState: Equatable {
        case checking
        case notInstalled
        /// Files are there but not signed by this app's team, so they are not used.
        case untrusted
        /// A trusted plugin is there; this running build checked for one only at launch.
        case installed
    }

    /// Records the fixed action name `plugin_folder_opened`.
    let onOpenFolder: () -> Void
    @State private var state: PluginState = .checking

    private var pluginURL: URL { SmartSearchPlugin.directoryURL }

    var body: some View {
        ModernSettingsCard(title: "Smarter Search", icon: "sparkle.magnifyingglass") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Search by meaning")
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)
                    Text("OPTIONAL PLUGIN")
                        .font(.retraceTinyBold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.retraceAccent.opacity(0.3))
                        .cornerRadius(4)
                }

                Text("This build leaves out on-device semantic search to stay small: the Smart Search plugin pack (an embedding helper and a local reranker) is not bundled, which saves about 577 MB. Keyword search, filters, the timeline and AI agent access work without it.")
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Plugin folder")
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
                    Circle()
                        .fill(stateColor)
                        .frame(width: 8, height: 8)
                    Text(stateText)
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Show in Finder") { revealPluginFolder() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .task { await checkPlugin() }
    }

    private var stateText: String {
        switch state {
        case .checking: return "Checking…"
        case .notInstalled: return "Not installed."
        case .untrusted: return "Found, but not signed by this app's developer, so it is not used."
        case .installed: return "Installed. Restart Retrace to turn on Smarter Search."
        }
    }

    private var stateColor: Color {
        switch state {
        case .checking, .notInstalled: return .retraceSecondary
        case .untrusted: return .orange
        case .installed: return .green
        }
    }

    /// Checks the plugin files and their code signature off the main thread.
    private func checkPlugin() async {
        let helperURL = SmartSearchPlugin.embeddingHelperURL
        state = await Task.detached(priority: .utility) { () -> PluginState in
            guard FileManager.default.fileExists(atPath: helperURL.path) else { return .notInstalled }
            return SmartSearchPlugin.trustedExecutable(at: helperURL) == nil ? .untrusted : .installed
        }.value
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
