import SwiftUI
import Shared
import AppKit
import App
import Database
import Carbon.HIToolbox
import ScreenCaptureKit
import SQLCipher
import ServiceManagement
import Darwin
import Carbon
import UniformTypeIdentifiers

extension SettingsView {
    var generalSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            languageCard
            appearanceCard
            startupCard
            keyboardShortcutsCard
            updatesCard
        }
    }

    // MARK: - General Cards (extracted for search)

    @ViewBuilder
    var languageCard: some View {
        ModernSettingsCard(title: "Language", icon: "globe") {
            SettingsControlRow(title: "Interface Language") {
                Picker("", selection: Binding(
                    get: { appLanguageModel.selection },
                    set: { applyAppLanguage($0) }
                )) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.pickerTitle).tag(language)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }

            if appLanguageModel.needsRestart {
                SettingsRowDivider()
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.retraceAccent)
                    Text("Restart Retrace to update the menu bar and window titles.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    ModernButton(title: "Restart Now", icon: nil, style: .primary) {
                        restartForLanguageChange()
                    }
                }
            }
        }
    }

    @ViewBuilder
    var keyboardShortcutsCard: some View {
        ModernSettingsCard(title: "Keyboard Shortcuts (Global)", icon: "command") {
            VStack(spacing: 10) {
                settingsShortcutRecorderRow(
                    label: "Open Timeline",
                    kind: .timeline,
                    shortcut: $timelineShortcut,
                    isRecording: $isRecordingTimelineShortcut,
                    otherShortcuts: [dashboardShortcut, recordingShortcut, systemMonitorShortcut, commentShortcut]
                )

                SettingsRowDivider()

                settingsShortcutRecorderRow(
                    label: "Open Dashboard",
                    kind: .dashboard,
                    shortcut: $dashboardShortcut,
                    isRecording: $isRecordingDashboardShortcut,
                    otherShortcuts: [timelineShortcut, recordingShortcut, systemMonitorShortcut, commentShortcut]
                )

                SettingsRowDivider()

                settingsShortcutRecorderRow(
                    label: "Toggle Recording",
                    kind: .recording,
                    shortcut: $recordingShortcut,
                    isRecording: $isRecordingRecordingShortcut,
                    otherShortcuts: [timelineShortcut, dashboardShortcut, systemMonitorShortcut, commentShortcut]
                )

                SettingsRowDivider()

                settingsShortcutRecorderRow(
                    label: "System Monitor",
                    kind: .systemMonitor,
                    shortcut: $systemMonitorShortcut,
                    isRecording: $isRecordingSystemMonitorShortcut,
                    otherShortcuts: [timelineShortcut, dashboardShortcut, recordingShortcut, commentShortcut]
                )

                SettingsRowDivider()

                settingsShortcutRecorderRow(
                    label: "Quick Comment",
                    kind: .comment,
                    shortcut: $commentShortcut,
                    isRecording: $isRecordingCommentShortcut,
                    otherShortcuts: [timelineShortcut, dashboardShortcut, recordingShortcut, systemMonitorShortcut]
                )

                if let error = shortcutError {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.retraceTiny)
                            .foregroundColor(.retraceWarning)
                        Text(LocalizedStringKey(error))
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceWarning)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // Cancel recording if user clicks outside
            if isRecordingTimelineShortcut || isRecordingDashboardShortcut || isRecordingRecordingShortcut || isRecordingSystemMonitorShortcut || isRecordingCommentShortcut {
                isRecordingTimelineShortcut = false
                isRecordingDashboardShortcut = false
                isRecordingRecordingShortcut = false
                isRecordingSystemMonitorShortcut = false
                isRecordingCommentShortcut = false
                recordingTimeoutTask?.cancel()
            }
        }
        .task {
            // Load saved shortcuts on appear
            await loadSavedShortcuts()
        }
    }

    @ViewBuilder
    var updatesCard: some View {
        ModernSettingsCard(title: "Updates", icon: "arrow.down.circle") {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Group {
                        if let url = BuildInfo.commitURL {
                            Text(verbatim: BuildInfo.fullVersion)
                                .onTapGesture { NSWorkspace.shared.open(url) }
                                .onHover { hovering in
                                    if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                                }
                        } else {
                            Text(verbatim: BuildInfo.fullVersion)
                        }
                    }
                    .font(.retraceCalloutMedium)
                    .foregroundColor(.retracePrimary)

                    Group {
                        if let lastCheck = UpdaterManager.shared.lastUpdateCheckDate {
                            Text("Last checked: \(lastCheck.formatted(date: .abbreviated, time: .shortened))")
                        } else if BuildInfo.isDevBuild && BuildInfo.buildDate != "unknown" {
                            Text("Built \(BuildInfo.buildDate)")
                        } else {
                            Text("Current Version")
                        }
                    }
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)
                }

                Spacer(minLength: 12)

                ModernButton(
                    title: UpdaterManager.shared.isCheckingForUpdates ? "Checking..." : "Check Now",
                    icon: "arrow.clockwise",
                    style: .secondary
                ) {
                    UpdaterManager.shared.checkForUpdates()
                }
                .disabled(UpdaterManager.shared.isCheckingForUpdates || !UpdaterManager.shared.canCheckForUpdates)
            }

            SettingsRowDivider()

            ModernToggleRow(
                title: "Automatically Check for Updates",
                subtitle: "",
                isOn: $updaterManager.automaticUpdateChecksEnabled
            )

            ModernToggleRow(
                title: "Automatically Download and Install Updates",
                subtitle: "",
                isOn: $updaterManager.automaticallyDownloadsUpdatesEnabled
            )
        }
    }

    @ViewBuilder
    var startupCard: some View {
        ModernSettingsCard(title: "Startup", icon: "power") {
            ModernToggleRow(
                title: "Launch at Login",
                subtitle: "",
                isOn: $launchAtLogin
            )
            .onChange(of: launchAtLogin) { newValue in
                setLaunchAtLogin(enabled: newValue)
            }

            SettingsRowDivider()

            ModernToggleRow(
                title: "Show Dock Icon",
                subtitle: "",
                isOn: $showDockIcon
            )
            .onChange(of: showDockIcon) { newValue in
                setDockIconVisibility(visible: newValue)
            }

            SettingsRowDivider()

            ModernToggleRow(
                title: "Show Menu Bar Icon",
                subtitle: "",
                isOn: $showMenuBarIcon
            )
            .onChange(of: showMenuBarIcon) { newValue in
                setMenuBarIconVisibility(visible: newValue)
            }
        }
    }

    @ViewBuilder
    var appearanceCard: some View {
        ModernSettingsCard(title: "Appearance", icon: "paintbrush") {
            // Font
            VStack(alignment: .leading, spacing: 10) {
                SettingsControlRow(title: "Font") {
                    HStack(spacing: 6) {
                        settingsResetButton(isVisible: fontStyle != SettingsDefaults.fontStyle) {
                            applyFontStyle(SettingsDefaults.fontStyle)
                        }
                        FontStylePicker(selection: Binding(
                            get: { fontStyle },
                            set: { applyFontStyle($0) }
                        ))
                    }
                }
                FontStylePreview(style: fontStyle)
            }

            SettingsRowDivider()

            // Accent color
            SettingsControlRow(title: "Accent Color") {
                HStack(spacing: 10) {
                    settingsResetButton(isVisible: colorThemePreference != SettingsDefaults.colorTheme) {
                        colorThemePreference = SettingsDefaults.colorTheme
                        MilestoneCelebrationManager.setColorThemePreference(.blue)
                    }
                    ColorThemePicker(
                        selection: Binding(
                            get: {
                                MilestoneCelebrationManager.ColorTheme(rawValue: colorThemePreference) ?? .blue
                            },
                            set: { newValue in
                                colorThemePreference = newValue.rawValue
                                MilestoneCelebrationManager.setColorThemePreference(newValue)
                            }
                        )
                    )
                }
            }

            SettingsRowDivider()

            ModernToggleRow(
                title: "Timeline colored button borders",
                subtitle: "",
                isOn: $timelineColoredBorders
            )

            SettingsRowDivider()

            // Dashboard app usage layout
            SettingsControlRow(title: "Dashboard app usage layout") {
                HStack(spacing: 6) {
                    settingsResetButton(isVisible: dashboardAppUsageViewMode != SettingsDefaults.dashboardAppUsageViewMode) {
                        dashboardAppUsageViewMode = SettingsDefaults.dashboardAppUsageViewMode
                        DashboardViewModel.recordDeveloperSettingToggle(
                            coordinator: coordinatorWrapper.coordinator,
                            source: "settings.appearance",
                            settingKey: "dashboardAppUsageViewMode",
                            isEnabled: false
                        )
                    }
                    ModernSegmentedPicker(
                        selection: dashboardAppUsageViewModeBinding,
                        options: DashboardAppUsageViewModeSetting.allCases
                    ) { option in
                        Text(LocalizedStringKey(option.shortLabel))
                    }
                    .frame(width: 168)
                }
            }

            SettingsRowDivider()

            // Scrubbing animation
            VStack(alignment: .leading, spacing: 8) {
                SettingsControlRow(title: "Scrubbing animation", caption: scrubbingAnimationDescriptionText) {
                    HStack(spacing: 6) {
                        settingsResetButton(isVisible: scrubbingAnimationDuration != SettingsDefaults.scrubbingAnimationDuration) {
                            scrubbingAnimationDuration = SettingsDefaults.scrubbingAnimationDuration
                            showScrubbingAnimationUpdateFeedback()
                        }
                        settingsValueText(scrubbingAnimationDisplayText)
                    }
                }
                ModernSlider(value: $scrubbingAnimationDuration, range: 0...0.20, step: 0.01)
                    .onChange(of: scrubbingAnimationDuration) { _ in
                        showScrubbingAnimationUpdateFeedback()
                    }
            }

            SettingsRowDivider()

            // Scroll sensitivity
            VStack(alignment: .leading, spacing: 8) {
                SettingsControlRow(title: "Scroll sensitivity", caption: scrollSensitivityDescriptionText) {
                    HStack(spacing: 6) {
                        settingsResetButton(isVisible: scrollSensitivity != SettingsDefaults.scrollSensitivity) {
                            scrollSensitivity = SettingsDefaults.scrollSensitivity
                        }
                        settingsValueText(scrollSensitivityDisplayText)
                    }
                }
                ModernSlider(value: $scrollSensitivity, range: 0.1...1.0, step: 0.05)
            }

            SettingsRowDivider()

            // Scroll orientation
            SettingsControlRow(
                title: "Timeline scroll orientation",
                caption: L10n(timelineScrollOrientation.description)
            ) {
                HStack(spacing: 6) {
                    settingsResetButton(isVisible: timelineScrollOrientation != SettingsDefaults.timelineScrollOrientation) {
                        timelineScrollOrientation = SettingsDefaults.timelineScrollOrientation
                    }
                    ModernSegmentedPicker(
                        selection: $timelineScrollOrientation,
                        options: TimelineScrollOrientation.allCases
                    ) { option in
                        Text(LocalizedStringKey(option.shortLabel))
                    }
                    .frame(width: 168)
                }
            }
            .id(Self.timelineScrollOrientationAnchorID)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.retraceAccent.opacity(shellViewModel.isTimelineScrollOrientationHighlighted ? 0.12 : 0))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                Color.retraceAccent.opacity(shellViewModel.isTimelineScrollOrientationHighlighted ? 0.8 : 0),
                                lineWidth: 1.5
                            )
                    )
                    .padding(-8)
            )
            .animation(.easeInOut(duration: 0.2), value: shellViewModel.isTimelineScrollOrientationHighlighted)
        }
    }

    // MARK: - Appearance helpers

    func applyFontStyle(_ style: RetraceFontStyle) {
        guard style != fontStyle else { return }
        fontStyle = style
        RetraceFont.currentStyle = style
        recordSettingsValueChanged("retraceFontStyle", value: style.rawValue, source: "settings.general")
    }

    func applyAppLanguage(_ language: AppLanguage) {
        guard language != appLanguageModel.selection else { return }
        appLanguageModel.select(language)
        recordSettingsValueChanged(AppLanguage.preferenceKey, value: language.rawValue, source: "settings.general")
    }

    /// Relaunch so AppKit rebuilds menus and window chrome in the new language; recording resumes if it was on.
    func restartForLanguageChange() {
        if coordinatorWrapper.isRunning {
            restartAndResumeRecording()
        } else {
            restartApp()
        }
    }

    /// Small "reset to default" icon shown beside a control only while its value differs from the default.
    @ViewBuilder
    func settingsResetButton(isVisible: Bool, action: @escaping () -> Void) -> some View {
        if isVisible {
            Button(action: action) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.retraceSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n("Reset to Default"))
            .accessibilityLabel(L10n("Reset to Default"))
        }
    }

    /// Current value of a slider, right-aligned in its row.
    func settingsValueText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.retraceCaptionMedium.monospacedDigit())
            .foregroundColor(.retraceSecondary)
            .frame(minWidth: 44, alignment: .trailing)
    }

    // MARK: - Shortcut Recorder Row

    func settingsShortcutRecorderRow(
        label: String,
        kind: ManagedShortcutKind,
        shortcut: Binding<SettingsShortcutKey>,
        isRecording: Binding<Bool>,
        otherShortcuts: [SettingsShortcutKey]
    ) -> some View {
        let defaultShortcut = Self.defaultShortcut(for: kind)
        let isUsingDefaultShortcut = Self.usesDefaultShortcut(shortcut.wrappedValue, for: kind)
        let canClearShortcut = Self.canClearShortcut(shortcut.wrappedValue)

        return HStack(spacing: 10) {
            Text(LocalizedStringKey(label))
                .font(.retraceCalloutMedium)
                .foregroundColor(.retracePrimary)

            Spacer(minLength: 12)

            if !isRecording.wrappedValue {
                HStack(spacing: 2) {
                    shortcutControlButton(
                        systemName: "arrow.counterclockwise",
                        isEnabled: !isUsingDefaultShortcut,
                        helpText: isUsingDefaultShortcut ? "Already using default shortcut" : "Reset to default shortcut"
                    ) {
                        shortcut.wrappedValue = defaultShortcut
                        persistShortcutChange(kind)
                    }

                    shortcutControlButton(
                        systemName: "xmark",
                        isEnabled: canClearShortcut,
                        helpText: canClearShortcut ? "Clear shortcut" : "Shortcut is already cleared"
                    ) {
                        shortcut.wrappedValue = .empty
                        persistShortcutChange(kind)
                    }
                }
            }

            // Shortcut display/recorder button
            Button(action: {
                // Cancel any other recording first
                isRecordingTimelineShortcut = false
                isRecordingDashboardShortcut = false
                isRecordingRecordingShortcut = false
                isRecordingSystemMonitorShortcut = false
                isRecordingCommentShortcut = false
                shortcutError = nil
                recordingTimeoutTask?.cancel()

                // Then start this one
                isRecording.wrappedValue = true

                // Start 10 second timeout
                recordingTimeoutTask = Task {
                    try? await Task.sleep(for: .seconds(10), clock: .continuous)
                    if !Task.isCancelled {
                        await MainActor.run {
                            isRecording.wrappedValue = false
                        }
                    }
                }
            }) {
                Group {
                    if isRecording.wrappedValue {
                        Text("Press keys...")
                            .font(.retraceCaptionMedium)
                            .foregroundColor(.retraceAccent)
                    } else if shortcut.wrappedValue.isEmpty {
                        Text("None")
                            .font(.retraceCaptionMedium)
                            .foregroundColor(.retraceSecondary)
                    } else {
                        HStack(spacing: 3) {
                            ForEach(shortcut.wrappedValue.modifierSymbols, id: \.self) { symbol in
                                shortcutKeycap(symbol)
                            }
                            shortcutKeycap(shortcut.wrappedValue.key)
                        }
                    }
                }
                .frame(minWidth: 96, minHeight: 24)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isRecording.wrappedValue ? Color.retraceAccent.opacity(0.12) : Color.retraceControlFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            isRecording.wrappedValue ? Color.retraceAccent.opacity(0.85) : Color.retraceHairline,
                            lineWidth: 1
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                SettingsShortcutCaptureField(
                    isRecording: isRecording,
                    capturedShortcut: shortcut,
                    otherShortcuts: otherShortcuts,
                    onDuplicateAttempt: {
                        shortcutError = "This shortcut is already in use"
                    },
                    onShortcutCaptured: {
                        persistShortcutChange(kind)
                    }
                )
                .frame(width: 0, height: 0)
            )
        }
    }

    /// One key of a shortcut, drawn as a flat keycap.
    func shortcutKeycap(_ symbol: String) -> some View {
        Text(verbatim: symbol)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundColor(.retracePrimary)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, symbol.count > 1 ? 5 : 0)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.white.opacity(0.10))
            )
    }

    @ViewBuilder
    func shortcutControlButton(
        systemName: String,
        isEnabled: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.retraceSecondary.opacity(isEnabled ? 1 : 0.35))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(LocalizedStringKey(helpText))
        .accessibilityLabel(LocalizedStringKey(helpText))
    }

    func loadSavedShortcuts() async {
        let timeline = await onboardingManager.timelineShortcut
        let dashboard = await onboardingManager.dashboardShortcut
        let recording = await onboardingManager.recordingShortcut
        let systemMonitor = await onboardingManager.systemMonitorShortcut
        let comment = await onboardingManager.commentShortcut

        let timelineValue = SettingsShortcutKey(from: timeline)
        let dashboardValue = SettingsShortcutKey(from: dashboard)
        let recordingValue = SettingsShortcutKey(from: recording)
        let systemMonitorValue = SettingsShortcutKey(from: systemMonitor)
        let commentValue = SettingsShortcutKey(from: comment)

        timelineShortcut = timelineValue
        dashboardShortcut = dashboardValue
        recordingShortcut = recordingValue
        systemMonitorShortcut = systemMonitorValue
        commentShortcut = commentValue
    }

    func saveShortcut(_ kind: ManagedShortcutKind) async {
        switch kind {
        case .timeline:
            await onboardingManager.setTimelineShortcut(timelineShortcut.toConfig)
        case .dashboard:
            await onboardingManager.setDashboardShortcut(dashboardShortcut.toConfig)
        case .recording:
            await onboardingManager.setRecordingShortcut(recordingShortcut.toConfig)
        case .systemMonitor:
            await onboardingManager.setSystemMonitorShortcut(systemMonitorShortcut.toConfig)
        case .comment:
            await onboardingManager.setCommentShortcut(commentShortcut.toConfig)
        }

        recordShortcutDefaultStateMetric(for: kind)
        MenuBarManager.shared?.reloadShortcuts()
    }

    func saveAllShortcuts() async {
        await onboardingManager.setTimelineShortcut(timelineShortcut.toConfig)
        await onboardingManager.setDashboardShortcut(dashboardShortcut.toConfig)
        await onboardingManager.setRecordingShortcut(recordingShortcut.toConfig)
        await onboardingManager.setSystemMonitorShortcut(systemMonitorShortcut.toConfig)
        await onboardingManager.setCommentShortcut(commentShortcut.toConfig)
        MenuBarManager.shared?.reloadShortcuts()
    }

    // MARK: - Capture Settings
}
