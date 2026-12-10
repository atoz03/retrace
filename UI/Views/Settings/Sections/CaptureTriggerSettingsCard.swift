import SwiftUI
import Shared
import App
import Database

/// Settings > Capture: event-driven or fixed-interval capture, pixel density, the input triggers and the
/// heartbeat. Each control writes its preference (read at launch by `ServiceContainer`) and updates the running
/// capture config.
extension SettingsView {

    @ViewBuilder
    var captureTriggersCard: some View {
        ModernSettingsCard(title: "When to Capture", icon: "bolt.horizontal.circle") {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Capture schedule")
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)
                    ModernSegmentedPicker(
                        selection: captureSchedulingSelection,
                        options: CaptureSchedulingMode.allCases
                    ) { mode in
                        Text(LocalizedStringKey(Self.captureSchedulingLabel(mode)))
                    }
                    Text(LocalizedStringKey(Self.captureSchedulingDescription(effectiveCaptureSchedulingMode)))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                    .background(Color.white.opacity(0.1))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Image density")
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)
                    ModernSegmentedPicker(
                        selection: pixelDensitySelection,
                        options: CapturePixelDensity.allCases
                    ) { density in
                        Text(LocalizedStringKey(Self.pixelDensityLabel(density)))
                    }
                    Text(LocalizedStringKey(Self.pixelDensityDescription(currentPixelDensity)))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                    .background(Color.white.opacity(0.1))

                VStack(alignment: .leading, spacing: 4) {
                    ModernToggleRow(
                        title: "Capture after a typing pause",
                        subtitle: "Shortly after you stop typing, at most every 2 seconds.",
                        isOn: triggerBinding(
                            get: { captureOnTypingPause },
                            set: { captureOnTypingPause = $0 },
                            key: CaptureTriggerPreferences.typingPauseKey,
                            transform: { config, enabled in config.updating(captureOnTypingPause: enabled) }
                        ),
                        disabled: !isEventDrivenCapture
                    )
                    ModernToggleRow(
                        title: "Capture when scrolling stops",
                        subtitle: "Once a scroll has settled, so long pages are kept as you read them.",
                        isOn: triggerBinding(
                            get: { captureOnScrollSettle },
                            set: { captureOnScrollSettle = $0 },
                            key: CaptureTriggerPreferences.scrollSettleKey,
                            transform: { config, enabled in config.updating(captureOnScrollSettle: enabled) }
                        ),
                        disabled: !isEventDrivenCapture
                    )
                    ModernToggleRow(
                        title: "Capture when the clipboard changes",
                        subtitle: "After a copy, checked when you click or press a key. The clipboard's contents are never read.",
                        isOn: triggerBinding(
                            get: { captureOnClipboardChange },
                            set: { captureOnClipboardChange = $0 },
                            key: CaptureTriggerPreferences.clipboardChangeKey,
                            transform: { config, enabled in config.updating(captureOnClipboardChange: enabled) }
                        ),
                        disabled: !isEventDrivenCapture
                    )
                    Text(captureInputTriggerNote)
                        .font(.retraceCaption2)
                        .foregroundColor(hasListenEventAccess || !isEventDrivenCapture ? .retraceSecondary.opacity(0.8) : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                    .background(Color.white.opacity(0.1))

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Heartbeat")
                            .font(.retraceCalloutMedium)
                            .foregroundColor(isEventDrivenCapture ? .retracePrimary : .retraceSecondary)
                        Text("While you are active, capture at least this often. It slows to once a minute when idle and stops while you are away.")
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    ModernDropdown(selection: heartbeatSelection, options: heartbeatOptions)
                        .frame(width: 160)
                        .disabled(!isEventDrivenCapture)
                        .opacity(isEventDrivenCapture ? 1 : 0.5)
                }
            }
        }
    }

    var isEventDrivenCapture: Bool {
        effectiveCaptureSchedulingMode == .eventDriven
    }

    var currentPixelDensity: CapturePixelDensity {
        CapturePixelDensity(rawValue: capturePixelDensityRaw) ?? .nominal
    }

    static func captureSchedulingLabel(_ mode: CaptureSchedulingMode) -> String {
        switch mode {
        case .eventDriven: return "On activity (recommended)"
        case .timer: return "Fixed interval"
        }
    }

    static func captureSchedulingDescription(_ mode: CaptureSchedulingMode) -> String {
        switch mode {
        case .eventDriven:
            return "Captures when something changes: app and window switches, title changes, clicks, typing pauses, scroll settles and clipboard changes, plus the heartbeat below. Nothing is captured while you are away."
        case .timer:
            return "Captures every capture interval (Capture Rate below), plus window changes and clicks when they are on. Uses more storage and power."
        }
    }

    static func pixelDensityLabel(_ density: CapturePixelDensity) -> String {
        switch density {
        case .nominal: return "1x (recommended)"
        case .native: return "Retina 2x"
        }
    }

    static func pixelDensityDescription(_ density: CapturePixelDensity) -> String {
        switch density {
        case .nominal:
            return "One pixel per point. Apps whose accessibility text is not good enough are still read from a temporary 2x copy, so small text stays legible to OCR."
        case .native:
            return "Keeps every screen at full Retina resolution: sharper images at about three times the storage."
        }
    }

    private var captureInputTriggerNote: String {
        guard isEventDrivenCapture else {
            return "Typing, scroll, clipboard and heartbeat captures are used only when capturing on activity."
        }
        if hasListenEventAccess {
            return "Uses Input Monitoring to notice that you typed, scrolled or clicked. Which keys you press is never recorded."
        }
        return "Typing, scroll and clipboard captures need Input Monitoring permission (System Settings > Privacy & Security). Retrace never asks on its own; until it is granted, the other triggers keep working."
    }

    private var captureSchedulingSelection: Binding<CaptureSchedulingMode> {
        Binding(
            get: { effectiveCaptureSchedulingMode },
            set: { mode in
                guard mode != effectiveCaptureSchedulingMode || captureModeRaw == nil else { return }
                captureModeRaw = mode.rawValue
                applyCaptureSettingChange(key: CaptureSchedulingMode.preferenceKey, value: mode.rawValue) {
                    $0.updating(schedulingMode: mode)
                }
            }
        )
    }

    private var pixelDensitySelection: Binding<CapturePixelDensity> {
        Binding(
            get: { currentPixelDensity },
            set: { density in
                guard density != currentPixelDensity else { return }
                capturePixelDensityRaw = density.rawValue
                applyCaptureSettingChange(key: CapturePixelDensity.preferenceKey, value: density.rawValue) {
                    $0.updating(pixelDensity: density)
                }
            }
        )
    }

    private func triggerBinding(
        get: @escaping () -> Bool,
        set: @escaping (Bool) -> Void,
        key: String,
        transform: @escaping @Sendable (CaptureConfig, Bool) -> CaptureConfig
    ) -> Binding<Bool> {
        Binding(
            get: get,
            set: { enabled in
                guard get() != enabled else { return }
                set(enabled)
                applyCaptureSettingChange(key: key, value: enabled) { transform($0, enabled) }
            }
        )
    }

    private var heartbeatOptions: [(Int, String)] {
        var seconds = [5, 10, 20, 30, 60, 120]
        let current = Int((CaptureTriggerPreferences.clampedHeartbeat(captureHeartbeatSeconds)
            ?? CaptureTriggerPreferences.defaultHeartbeatSeconds).rounded())
        if !seconds.contains(current) {
            seconds.append(current)
            seconds.sort()
        }
        return seconds.map { ($0, Self.heartbeatLabel($0)) }
    }

    static func heartbeatLabel(_ seconds: Int) -> String {
        let text = seconds >= 60 && seconds % 60 == 0 ? L10nFormat("%lld min", seconds / 60) : L10nFormat("%lld s", seconds)
        return seconds == Int(CaptureTriggerPreferences.defaultHeartbeatSeconds) ? L10nFormat("%@ (default)", text) : text
    }

    private var heartbeatSelection: Binding<Int> {
        Binding(
            get: {
                Int((CaptureTriggerPreferences.clampedHeartbeat(captureHeartbeatSeconds)
                    ?? CaptureTriggerPreferences.defaultHeartbeatSeconds).rounded())
            },
            set: { seconds in
                let value = Double(seconds)
                guard value != captureHeartbeatSeconds else { return }
                captureHeartbeatSeconds = value
                applyCaptureSettingChange(key: CaptureTriggerPreferences.heartbeatSecondsKey, value: seconds) {
                    $0.updating(heartbeatIntervalSeconds: .some(value))
                }
            }
        )
    }

    /// Applies a capture setting to the running capture, records `settings_value_changed`, and confirms.
    func applyCaptureSettingChange(
        key: String,
        value: Any,
        transform: @escaping @Sendable (CaptureConfig) -> CaptureConfig
    ) {
        Task {
            await applyCaptureConfigMutation(
                successLog: "[SettingsView] Capture setting updated",
                failureLog: "[SettingsView] Failed to update a capture setting",
                transform: transform
            )
        }
        recordSettingsValueChanged(key, value: value, source: "settings.capture")
        showCaptureUpdateFeedback()
    }
}
