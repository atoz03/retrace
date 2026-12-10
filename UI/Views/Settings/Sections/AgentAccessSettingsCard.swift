import SwiftUI
import AppKit
import Shared
import App
import Database

/// Settings > Advanced: "Allow AI agents", the switch behind `retrace mcp` and `retrace sql`, and the command that
/// registers the MCP server with Claude Code.
extension SettingsView {

    @ViewBuilder
    var aiAgentsCard: some View {
        ModernSettingsCard(title: "AI Agents", icon: "sparkles.rectangle.stack") {
            VStack(alignment: .leading, spacing: 12) {
                ModernToggleRow(
                    title: "Allow AI agents",
                    subtitle: L10nFormat("Lets AI tools on this Mac read your library through “%@ mcp” and “%@ sql”: search, screen text, app usage and images whose text is final. Read-only; redacted text stays redacted. Also turns on the terminal command.", CLILauncherManager.defaultCommandName, CLILauncherManager.defaultCommandName),
                    isOn: Binding(
                        get: { enableAgentAccess },
                        set: { allowed in
                            guard allowed != enableAgentAccess else { return }
                            if allowed {
                                isConfirmingAgentAccess = true
                            } else {
                                setAgentAccess(false)
                            }
                        }
                    )
                )

                if enableAgentAccess {
                    Divider()
                        .background(Color.white.opacity(0.1))

                    Text("Add Retrace to Claude Code")
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)

                    HStack(alignment: .top, spacing: 8) {
                        Text(mcpSetupCommand)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.retracePrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(0.05))
                            .cornerRadius(8)
                        Button(didCopyMCPCommand ? "Copied" : "Copy") {
                            copyMCPSetupCommand()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }

                    Text("Other MCP clients start the same program with the argument `mcp` (stdio). In Terminal, `\(CLILauncherManager.defaultCommandName) sql \"SELECT * FROM agent_frames LIMIT 5\"` queries the read-only views agent_frames, agent_text and agent_apps.")
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .alert("Allow AI agents to read your Retrace library?", isPresented: $isConfirmingAgentAccess) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { setAgentAccess(true) }
        } message: {
            Text("Any program you connect can search your screen history and read its text and images. What an agent reads may be sent to its AI service. Turn this off at any time.")
        }
    }

    var mcpSetupCommand: String {
        AgentAccess.mcpSetupCommand(
            executablePath: retraceCLILauncherManager.bundledCLIExecutablePath,
            serverName: CLILauncherManager.defaultCommandName
        )
    }

    func setAgentAccess(_ allowed: Bool) {
        enableAgentAccess = allowed
        if allowed, !enableRetraceCLI {
            // The agent commands need the CLI switch too.
            enableRetraceCLI = true
        }
        recordAgentAccessAction(allowed ? "enabled" : "disabled", source: "settings.advanced")
        showSettingsToast(allowed ? "AI agents can read your library" : "AI agents turned off")
    }

    func copyMCPSetupCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(mcpSetupCommand, forType: .string)
        didCopyMCPCommand = true
        recordAgentAccessAction("copied_mcp_command", source: "settings.advanced")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            didCopyMCPCommand = false
        }
    }

    /// `agent_access_action` with a fixed action name.
    func recordAgentAccessAction(_ action: String, source: String) {
        UIMetricsRecorder.recordDictionary(
            coordinator: coordinatorWrapper.coordinator,
            type: .agentAccessAction,
            payload: ["action": action, "source": source]
        )
    }
}
