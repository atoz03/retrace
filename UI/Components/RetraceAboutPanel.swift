import AppKit
import SwiftUI

enum RetraceAboutPanel {
    struct Content {
        static let defaultWindowSize = NSSize(width: 420, height: 470)
        static let defaultDescriptionText =
            "Retrace is an open source, local-first screen memory for macOS. It captures what you see on events, extracts text locally, and makes your screen history searchable without sending it to the cloud."
        static let repositoryURL = URL(string: "https://github.com/atoz03/retrace")!
        static let creatorURL = URL(string: "https://github.com/atoz03/retrace")!

        let appName: String
        let versionText: String
        let branchText: String?
        let descriptionText: String
        let repositoryURL: URL
        let creatorURL: URL
        let windowSize: NSSize
    }

    static func makeContent(appName: String) -> Content {
        Content(
            appName: appName,
            versionText: BuildInfo.displayVersion,
            branchText: BuildInfo.displayBranch,
            descriptionText: Content.defaultDescriptionText,
            repositoryURL: Content.repositoryURL,
            creatorURL: Content.creatorURL,
            windowSize: Content.defaultWindowSize
        )
    }

    @MainActor
    static func makeWindow(appName: String) -> NSWindow {
        let content = makeContent(appName: appName)
        let hostingController = NSHostingController(rootView: RetraceAboutPanelView(content: content).retraceAppLanguage())
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: content.windowSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        window.contentViewController = hostingController
        window.title = L10nFormat("About %@", appName)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.moveToActiveSpace]
        window.setContentSize(content.windowSize)
        window.center()

        return window
    }
}

private struct RetraceAboutPanelView: View {
    let content: RetraceAboutPanel.Content

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 36)

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 96, height: 96)
                .shadow(color: .black.opacity(0.25), radius: 10, y: 5)

            Text(verbatim: content.appName)
                .font(.system(size: 24, weight: .semibold))
                .padding(.top, 16)

            Text("Local-first screen memory for macOS")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 4)

            HStack(spacing: 6) {
                Text(verbatim: content.versionText)
                if let branchText = content.branchText {
                    Text(verbatim: "·")
                    Text(verbatim: branchText)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .padding(.top, 12)
            .textSelection(.enabled)

            Text(LocalizedStringKey(content.descriptionText))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 360)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 24)

            Link(destination: content.repositoryURL) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                    Text(L10n("Open Source Repo"))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 22)

            Spacer(minLength: 28)
        }
        .padding(.horizontal, 32)
        .frame(width: content.windowSize.width, height: content.windowSize.height)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
    }
}
