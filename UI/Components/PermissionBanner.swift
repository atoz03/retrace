import SwiftUI
import AppKit

/// Banner view for displaying permission-related warnings with action buttons
struct PermissionBanner: View {
    let message: String
    let actionTitle: String
    let action: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            // Warning icon
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.retraceTitle3)

            // Message
            Text(L10n(message))
                .font(.retraceCaption)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()

            // Action button
            Button(action: action) {
                Text(L10n(actionTitle))
                    .font(.retraceCaption2Medium)
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor)
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)

            // Dismiss button
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
                    .font(.retraceHeadline)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.1))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
    }
}

/// Helper to open System Settings to specific panes
struct SystemSettingsOpener {
    /// Open the main System Settings app.
    static func openSystemSettingsApp() {
        let url = URL(fileURLWithPath: "/System/Applications/System Settings.app")
        NSWorkspace.shared.open(url)
    }

    private static func openPrivacyPane(_ anchor: String) {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
        openSystemSettingsApp()
    }

    /// Open Accessibility privacy settings
    static func openAccessibilitySettings() {
        openPrivacyPane("Privacy_Accessibility")
    }

    /// Open Screen Recording privacy settings
    static func openScreenRecordingSettings() {
        openPrivacyPane("Privacy_ScreenCapture")
    }

    /// Open Input Monitoring privacy settings
    static func openListenEventSettings() {
        openPrivacyPane("Privacy_ListenEvent")
    }
}

// MARK: - Preview

struct PermissionBanner_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 16) {
            PermissionBanner(
                message: "Retrace needs Accessibility permission to detect which display you're working on.",
                actionTitle: "Open Settings",
                action: {},
                onDismiss: {}
            )
            .padding()

            PermissionBanner(
                message: "Screen recording permission is required to capture your screen.",
                actionTitle: "Grant Permission",
                action: {},
                onDismiss: {}
            )
            .padding()
        }
        .frame(width: 500)
    }
}
