import SwiftUI
import AppKit
import Shared

struct ModernSettingsCard<Content: View>: View {
    let title: String
    let icon: String?
    let customIcon: AnyView?
    var dangerous: Bool = false
    var trailingAction: (() -> Void)? = nil
    var trailingActionIcon: String? = nil
    var trailingActionTooltip: String? = nil
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        icon: String,
        dangerous: Bool = false,
        trailingAction: (() -> Void)? = nil,
        trailingActionIcon: String? = nil,
        trailingActionTooltip: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.icon = icon
        self.customIcon = nil
        self.dangerous = dangerous
        self.trailingAction = trailingAction
        self.trailingActionIcon = trailingActionIcon
        self.trailingActionTooltip = trailingActionTooltip
        self.content = content
    }

    init<Icon: View>(
        title: String,
        dangerous: Bool = false,
        trailingAction: (() -> Void)? = nil,
        trailingActionIcon: String? = nil,
        trailingActionTooltip: String? = nil,
        @ViewBuilder iconView: () -> Icon,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.icon = nil
        self.customIcon = AnyView(iconView())
        self.dangerous = dangerous
        self.trailingAction = trailingAction
        self.trailingActionIcon = trailingActionIcon
        self.trailingActionTooltip = trailingActionTooltip
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Group header sits above the box, as in System Settings.
            HStack(spacing: 6) {
                if let customIcon {
                    customIcon
                        .frame(width: 14, height: 12, alignment: .center)
                        .opacity(0.8)
                } else if dangerous, let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.retraceDanger)
                }

                Text(LocalizedStringKey(title))
                    .font(RetraceFont.font(size: 13, weight: .semibold))
                    .foregroundColor(dangerous ? .retraceDanger : .retracePrimary.opacity(0.92))

                Spacer(minLength: 8)

                if let action = trailingAction, let actionIcon = trailingActionIcon {
                    Button(action: action) {
                        Image(systemName: actionIcon)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.retraceSecondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(LocalizedStringKey(trailingActionTooltip ?? ""))
                }
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 14) {
                content()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: .cornerRadiusCard, style: .continuous)
                    .fill(Color.retraceSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: .cornerRadiusCard, style: .continuous)
                    .strokeBorder(dangerous ? Color.retraceDanger.opacity(0.28) : Color.retraceHairline, lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One-pixel row separator inside a settings card.
struct SettingsRowDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.retraceHairline)
            .frame(height: 1)
    }
}

struct RewindLogoIcon: View {
    var color: Color = .white

    var body: some View {
        RewindLogoShape()
            .fill(color)
            .accessibilityHidden(true)
    }
}

struct RewindLogoShape: Shape {
    private static let bounds = CGRect(x: -0.25, y: -0.75, width: 65.75, height: 41.5)

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / Self.bounds.width, rect.height / Self.bounds.height)
        let scaledWidth = Self.bounds.width * scale
        let scaledHeight = Self.bounds.height * scale
        let offsetX = rect.midX - (scaledWidth / 2)
        let offsetY = rect.midY - (scaledHeight / 2)

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(
                x: offsetX + ((x - Self.bounds.minX) * scale),
                y: offsetY + ((y - Self.bounds.minY) * scale)
            )
        }

        var path = Path()
        path.move(to: point(32.1, 17.7))
        path.addLine(to: point(60.8, 0.6))
        path.addCurve(to: point(64.8, 3.5), control1: point(62.8, -0.6), control2: point(65.3, 1.2))
        path.addLine(to: point(63.8, 7.5))
        path.addCurve(to: point(63.8, 32.4), control1: point(61.8, 15.7), control2: point(61.8, 24.2))
        path.addLine(to: point(64.8, 36.4))
        path.addCurve(to: point(60.8, 39.3), control1: point(65.4, 38.7), control2: point(62.9, 40.5))
        path.addLine(to: point(32.1, 22.3))
        path.addCurve(to: point(31.6, 22.0), control1: point(31.9, 22.2), control2: point(31.8, 22.1))
        path.addCurve(to: point(33.0, 32.5), control1: point(31.7, 25.5), control2: point(32.2, 29.0))
        path.addLine(to: point(34.0, 36.5))
        path.addCurve(to: point(30.0, 39.4), control1: point(34.6, 38.8), control2: point(32.1, 40.6))
        path.addLine(to: point(1.5, 22.3))
        path.addCurve(to: point(1.5, 17.7), control1: point(-0.2, 21.3), control2: point(-0.2, 18.7))
        path.addLine(to: point(30.1, 0.6))
        path.addCurve(to: point(34.1, 3.5), control1: point(32.1, -0.6), control2: point(34.6, 1.2))
        path.addLine(to: point(33.1, 7.5))
        path.addCurve(to: point(31.7, 18.0), control1: point(32.3, 10.9), control2: point(31.8, 14.5))
        path.addCurve(to: point(32.1, 17.7), control1: point(31.8, 17.9), control2: point(32.0, 17.8))
        path.closeSubpath()
        return path
    }
}

struct ModernToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    var disabled: Bool = false
    var badge: String? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(title))
                        .font(.retraceCalloutMedium)
                        .foregroundColor(disabled ? .retraceSecondary : .retracePrimary)

                    if let badge = badge {
                        Text(LocalizedStringKey(badge))
                            .font(.retraceTinyBold)
                            .foregroundColor(.retraceAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(Color.retraceAccent.opacity(0.14))
                            )
                    }
                }

                if !subtitle.isEmpty {
                    Text(LocalizedStringKey(subtitle))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 12)

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: .retraceAccent))
                .controlSize(.small)
                .disabled(disabled)
        }
        .padding(.vertical, 1)
    }
}

struct ModernShortcutRow: View {
    let label: String
    let shortcut: String

    var body: some View {
        HStack {
            Text(LocalizedStringKey(label))
                .font(.retraceCalloutMedium)
                .foregroundColor(.retracePrimary)

            Spacer()

            Text(shortcut)
                .font(.retraceMono)
                .foregroundColor(.retraceSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.retraceControlFill)
                )
        }
    }
}

struct ModernPermissionRow: View {
    let label: String
    let status: PermissionStatus
    var enableAction: (() -> Void)? = nil
    var openSettingsAction: (() -> Void)? = nil
    @State private var isHoveringGrantedControl = false
    private static let grantedControlWidth: CGFloat = 120

    var body: some View {
        HStack {
            Text(LocalizedStringKey(label))
                .font(.retraceCalloutMedium)
                .foregroundColor(.retracePrimary)

            Spacer()

            if status == .granted {
                ZStack {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.retraceSuccess)
                            .frame(width: 6, height: 6)

                        Text(LocalizedStringKey(status.rawValue))
                            .font(.retraceCaptionMedium)
                            .foregroundColor(.retraceSecondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(width: Self.grantedControlWidth)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.retraceControlFill)
                    )
                    .opacity((openSettingsAction != nil && isHoveringGrantedControl) ? 0 : 1)

                    if let openSettingsAction {
                        Button(action: openSettingsAction) {
                            Text("Change")
                                .font(.retraceCaptionMedium)
                                .foregroundColor(.retracePrimary)
                                .padding(.vertical, 5)
                                .frame(width: Self.grantedControlWidth)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.white.opacity(0.12))
                                )
                        }
                        .buttonStyle(.plain)
                        .opacity(isHoveringGrantedControl ? 1 : 0)
                        .allowsHitTesting(isHoveringGrantedControl)
                    }
                }
                .onHover { hovering in
                    guard openSettingsAction != nil else { return }
                    withAnimation(.easeInOut(duration: 0.12)) {
                        isHoveringGrantedControl = hovering
                    }
                }
            } else {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.retraceWarning)
                            .frame(width: 6, height: 6)

                        Text("Not Enabled")
                            .font(.retraceCaptionMedium)
                            .foregroundColor(.retraceWarning)
                    }

                    if let action = enableAction {
                        Button(action: action) {
                            Text("Enable")
                                .font(.retraceCaptionMedium)
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.retraceAccent)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    if let settingsAction = openSettingsAction {
                        Button(action: settingsAction) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.retraceSecondary)
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.retraceControlFill)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Open System Settings")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct ModernSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    @GestureState private var isDragging = false

    var body: some View {
        GeometryReader { geometry in
            let trackWidth = geometry.size.width
            let thumbSize: CGFloat = 16
            let thumbPosition = trackWidth * progress

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 4)

                Capsule()
                    .fill(Color.retraceAccent)
                    .frame(width: max(0, thumbPosition), height: 4)

                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: Color.black.opacity(0.35), radius: isDragging ? 3 : 2, y: 1)
                    .scaleEffect(isDragging ? 1.08 : 1)
                    .offset(x: max(0, min(thumbPosition - thumbSize / 2, trackWidth - thumbSize)))
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, state, _ in
                        state = true
                    }
                    .onChanged { gestureValue in
                        let percentage = max(0, min(1, gestureValue.location.x / trackWidth))
                        let rawValue = range.lowerBound + (range.upperBound - range.lowerBound) * Double(percentage)
                        let steppedValue = round(rawValue / step) * step
                        let clampedValue = max(range.lowerBound, min(range.upperBound, steppedValue))
                        if clampedValue != value {
                            value = clampedValue
                        }
                    }
            )
            .animation(.easeOut(duration: 0.12), value: isDragging)
        }
        .frame(height: 20)
    }

    private var progress: CGFloat {
        CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
    }
}

/// Compact segmented control in the style of macOS: a recessed track with a raised selected segment.
struct ModernSegmentedPicker<T: Hashable, Content: View>: View {
    @Binding var selection: T
    let options: [T]
    @ViewBuilder let label: (T) -> Content

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection == option
                Button(action: { selection = option }) {
                    label(option)
                        .font(isSelected ? .retraceCaptionBold : .retraceCaptionMedium)
                        .foregroundColor(isSelected ? .retracePrimary : .retraceSecondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? Color.white.opacity(0.14) : Color.clear)
                                .shadow(color: isSelected ? Color.black.opacity(0.25) : .clear, radius: 1, y: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.retraceControlFill)
        )
        .animation(.easeOut(duration: 0.12), value: selection)
    }
}

struct ModernDropdown: View {
    @Binding var selection: Int
    let options: [(Int, String)]

    var body: some View {
        Menu {
            ForEach(options, id: \.0) { option in
                Button(action: { selection = option.0 }) {
                    if selection == option.0 {
                        Label(LocalizedStringKey(option.1), systemImage: "checkmark")
                    } else {
                        Text(LocalizedStringKey(option.1))
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(LocalizedStringKey(options.first(where: { $0.0 == selection })?.1 ?? ""))
                    .font(.retraceCalloutMedium)
                    .foregroundColor(.retracePrimary)

                Spacer(minLength: 4)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.retraceSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.retraceControlFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.retraceHairline, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
    }
}

struct ModernButton: View {
    let title: String
    let icon: String?
    let style: ButtonStyleType
    let action: () -> Void

    enum ButtonStyleType {
        case primary, secondary, danger
    }

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(LocalizedStringKey(title))
                    .font(.retraceCaptionMedium)
                    .lineLimit(1)
            }
            .foregroundColor(foregroundColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var foregroundColor: Color {
        switch style {
        case .primary: return .white
        case .secondary: return .retracePrimary
        case .danger: return .retraceDanger
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary: return Color.retraceAccent.opacity(isHovering ? 0.88 : 1)
        case .secondary: return Color.white.opacity(isHovering ? 0.12 : 0.08)
        case .danger: return Color.retraceDanger.opacity(isHovering ? 0.16 : 0.10)
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary: return Color.clear
        case .secondary: return Color.retraceHairline
        case .danger: return Color.retraceDanger.opacity(0.28)
        }
    }
}

/// A settings row: a title (with an optional one-line caption) on the left and its control on the right.
struct SettingsControlRow<Trailing: View>: View {
    let title: String
    var caption: String? = nil
    @ViewBuilder let trailing: () -> Trailing

    init(title: String, caption: String? = nil, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.caption = caption
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(title))
                    .font(.retraceCalloutMedium)
                    .foregroundColor(.retracePrimary)
                if let caption, !caption.isEmpty {
                    Text(LocalizedStringKey(caption))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing()
        }
    }
}

/// Interface font menu: system pairings and the Chinese families macOS provides. Families macOS offers as
/// downloads (Kaiti SC, Yuanti SC) are fetched through Core Text the first time they are chosen.
struct FontStylePicker: View {
    @Binding var selection: RetraceFontStyle
    @State private var activatingStyle: RetraceFontStyle?
    @State private var unavailableStyle: RetraceFontStyle?

    static let latinStyles: [RetraceFontStyle] = [.default, .rounded, .serif, .mono]
    static let chineseStyles: [RetraceFontStyle] = [.pingFang, .hiragino, .heiti, .songti, .kaiti, .yuanti]

    var body: some View {
        HStack(spacing: 8) {
            if activatingStyle != nil {
                ProgressView()
                    .controlSize(.small)
                    .help(L10n("Downloading font…"))
            } else if let unavailableStyle {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.retraceWarning)
                    .help(L10nFormat("%@ is not available on this Mac.", L10n(unavailableStyle.displayName)))
            }

            Picker("", selection: Binding(get: { selection }, set: { choose($0) })) {
                Section(L10n("System Fonts")) {
                    ForEach(Self.latinStyles) { style in
                        Text(verbatim: title(for: style)).tag(style)
                    }
                }
                Section(L10n("Chinese Fonts")) {
                    ForEach(Self.chineseStyles) { style in
                        Text(verbatim: title(for: style)).tag(style)
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .disabled(activatingStyle != nil)
        }
    }

    private func title(for style: RetraceFontStyle) -> String {
        let name = L10n(style.displayName)
        return style.isInstalled ? name : L10nFormat("%@ (Download)", name)
    }

    private func choose(_ style: RetraceFontStyle) {
        guard style != selection else { return }
        unavailableStyle = nil
        guard !style.isInstalled, let family = style.familyName else {
            selection = style
            return
        }
        activatingStyle = style
        RetraceFont.activateSystemFamily(family) { available in
            activatingStyle = nil
            if available {
                selection = style
            } else {
                unavailableStyle = style
            }
        }
    }
}

/// Live sample of an interface font: Chinese, Latin and figures together.
struct FontStylePreview: View {
    let style: RetraceFontStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "屏幕回溯，一搜即得 · Search everything you've seen")
                .font(RetraceFont.font(size: 15, weight: .semibold, style: style))
                .foregroundColor(.retracePrimary)
            Text(verbatim: "永和九年，岁在癸丑 — The quick brown fox jumps over the lazy dog 0123456789")
                .font(RetraceFont.font(size: 12, weight: .regular, style: style))
                .foregroundColor(.retraceSecondary)
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.16))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.retraceHairline, lineWidth: 1)
        )
        .accessibilityHidden(true)
    }
}

/// Accent color picker: small swatches in the style of the macOS accent color control.
struct ColorThemePicker: View {
    @Binding var selection: MilestoneCelebrationManager.ColorTheme

    var body: some View {
        HStack(spacing: 10) {
            ForEach(MilestoneCelebrationManager.ColorTheme.allCases) { theme in
                themeOptionButton(for: theme)
            }
        }
    }

    @ViewBuilder
    private func themeOptionButton(for theme: MilestoneCelebrationManager.ColorTheme) -> some View {
        let isSelected = selection == theme

        Button(action: {
            selection = theme
        }) {
            ZStack {
                Circle()
                    .fill(theme.glowColor)
                    .frame(width: 18, height: 18)
                if isSelected {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 6, height: 6)
                }
            }
            .frame(width: 24, height: 24)
            .overlay(
                Circle()
                    .strokeBorder(isSelected ? theme.glowColor.opacity(0.9) : Color.clear, lineWidth: 1.5)
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L10n(theme.displayName))
        .accessibilityLabel(L10n(theme.displayName))
    }
}

struct CaptureIntervalPicker: View {
    @Binding var selectedInterval: Double
    static let intervals: [Double] = [2, 5, 10, 15, 30, 60, 0]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.intervals, id: \.self) { interval in
                let isSelected = selectedInterval == interval
                Text(LocalizedStringKey(Self.intervalLabel(interval)))
                    .font(isSelected ? .retraceCaptionBold : .retraceCaptionMedium)
                    .foregroundColor(isSelected ? .retracePrimary : .retraceSecondary)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color.white.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedInterval = interval
                    }
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.retraceControlFill)
        )
    }

    static func intervalLabel(_ interval: Double) -> String {
        if interval <= 0 {
            return "None"
        }
        if interval >= 60 {
            return "\(Int(interval / 60))m"
        }
        return "\(Int(interval))s"
    }
}

struct PauseReminderDelayPicker: View {
    @Binding var selectedMinutes: Double

    private let options: [(minutes: Double, label: String)] = [
        (1, "1m"), (5, "5m"), (15, "15m"), (30, "30m"), (60, "1h"),
        (120, "2h"), (240, "4h"), (480, "8h"), (0, "Never"),
    ]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.minutes) { option in
                let isSelected = selectedMinutes == option.minutes
                Text(LocalizedStringKey(option.label))
                    .font(isSelected ? .retraceCaptionBold : .retraceCaptionMedium)
                    .foregroundColor(isSelected ? .retracePrimary : .retraceSecondary)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color.white.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedMinutes = option.minutes
                    }
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.retraceControlFill)
        )
    }
}

struct RetentionPolicyPicker: View {
    var displayDays: Int
    var onPreviewChange: (Int) -> Void
    var onSelectionEnd: (Int) -> Void

    private let options: [(days: Int, label: String)] = [
        (3, "3D"), (7, "1W"), (14, "2W"), (30, "1M"),
        (60, "2M"), (90, "3M"), (180, "6M"), (365, "1Y"), (0, "Forever")
    ]

    private var sliderIndex: Double {
        Double(options.firstIndex(where: { $0.days == displayDays }) ?? (options.count - 1))
    }

    @State private var lastSelectedDays: Int?

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let totalWidth = geometry.size.width
                let horizontalInset: CGFloat = totalWidth / CGFloat(options.count) / 2
                let trackWidth = totalWidth - (horizontalInset * 2)
                let segmentWidth = trackWidth / CGFloat(options.count - 1)

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white.opacity(0.10))
                        .frame(width: trackWidth, height: 4)
                        .offset(x: horizontalInset)

                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.retraceAccent)
                        .frame(width: max(0, CGFloat(sliderIndex) * segmentWidth), height: 4)
                        .offset(x: horizontalInset)

                    HStack(spacing: 0) {
                        ForEach(0..<options.count, id: \.self) { index in
                            Circle()
                                .fill(index == Int(sliderIndex) ? Color.white : (index < Int(sliderIndex) ? Color.retraceAccent : Color.white.opacity(0.22)))
                                .frame(width: index == Int(sliderIndex) ? 16 : 6, height: index == Int(sliderIndex) ? 16 : 6)
                                .shadow(color: index == Int(sliderIndex) ? Color.black.opacity(0.35) : .clear, radius: 2, y: 1)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let adjustedX = value.location.x - horizontalInset
                            let index = Int(round(adjustedX / segmentWidth))
                            let clampedIndex = max(0, min(options.count - 1, index))
                            let newDays = options[clampedIndex].days
                            if newDays != displayDays {
                                lastSelectedDays = newDays
                                onPreviewChange(newDays)
                            }
                        }
                        .onEnded { _ in
                            if let selectedDays = lastSelectedDays {
                                onSelectionEnd(selectedDays)
                                lastSelectedDays = nil
                            }
                        }
                )
            }
            .frame(height: 30)

            HStack(spacing: 0) {
                ForEach(0..<options.count, id: \.self) { index in
                    Text(LocalizedStringKey(options[index].label))
                        .font(index == Int(sliderIndex) ? .retraceTinyBold : .retraceTiny)
                        .foregroundColor(index == Int(sliderIndex) ? .retracePrimary : .retraceSecondary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}
