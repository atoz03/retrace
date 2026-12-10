import SwiftUI
import AppKit
import Shared

/// Interface language chosen in Settings > General > Language.
///
/// The choice is stored in the settings suite under `appLanguage`. An explicit language is also written to
/// Retrace's own `AppleLanguages` preference before the first window or menu exists, so `Bundle.main`,
/// AppKit menus and SwiftUI all start in that language. A change made while Retrace runs applies at once to
/// SwiftUI text (through the `locale` environment of every window root) and to strings looked up with
/// `L10n`; menus AppKit already built need a restart, which Settings offers.
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    static let preferenceKey = "appLanguage"
    /// Marks an `AppleLanguages` value Retrace wrote itself, so "Follow System" removes only its own override
    /// and never a per-app language chosen in System Settings.
    static let managedAppleLanguagesKey = "appLanguageManagesAppleLanguages"
    static let supportedLocalizations = ["en", "zh-Hans"]

    /// Picker label: each language in its own script, "Follow System" in the current interface language.
    var pickerTitle: String {
        switch self {
        case .system: return L10n("Follow System")
        case .simplifiedChinese: return "简体中文"
        case .english: return "English"
        }
    }

    /// The `.lproj` this choice forces, or nil when Retrace follows macOS.
    var explicitLocalization: String? {
        switch self {
        case .system: return nil
        case .simplifiedChinese: return "zh-Hans"
        case .english: return "en"
        }
    }

    /// The localization this choice resolves to on this Mac.
    var resolvedLocalization: String {
        explicitLocalization ?? Self.systemLocalization()
    }

    private static var settingsStore: UserDefaults {
        UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
    }

    static var stored: AppLanguage {
        guard let raw = settingsStore.string(forKey: preferenceKey),
              let language = AppLanguage(rawValue: raw) else {
            return .system
        }
        return language
    }

    static func store(_ language: AppLanguage) {
        settingsStore.set(language.rawValue, forKey: preferenceKey)
    }

    /// The localization macOS would pick for Retrace from the user's language list, ignoring Retrace's override.
    static func systemLocalization() -> String {
        let globalLanguages = UserDefaults.standard
            .persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
        let preferences = (globalLanguages?.isEmpty == false ? globalLanguages : nil) ?? Locale.preferredLanguages
        return Bundle.preferredLocalizations(from: supportedLocalizations, forPreferences: preferences).first ?? "en"
    }

    /// Writes or clears Retrace's own `AppleLanguages`, which `Bundle.main` and AppKit read at launch.
    static func applyAppleLanguagesOverride(for language: AppLanguage) {
        let defaults = UserDefaults.standard
        if let localization = language.explicitLocalization {
            defaults.set([localization], forKey: "AppleLanguages")
            defaults.set(true, forKey: managedAppleLanguagesKey)
        } else if defaults.bool(forKey: managedAppleLanguagesKey) {
            defaults.removeObject(forKey: "AppleLanguages")
            defaults.removeObject(forKey: managedAppleLanguagesKey)
        }
    }

    /// Call first thing at launch, before any window, menu or localized string exists.
    static func applyStoredPreferenceAtLaunch() {
        let language = stored
        applyAppleLanguagesOverride(for: language)
        L10nBundle.use(localization: language.explicitLocalization)
    }
}

/// Live language state shared by every window root.
@MainActor
final class AppLanguageModel: ObservableObject {
    static let shared = AppLanguageModel()

    /// The localization `Bundle.main` (and so AppKit and SwiftUI by default) settled on for this launch.
    let launchLocalization: String

    @Published private(set) var selection: AppLanguage
    /// Locale given to SwiftUI roots while the selection differs from `launchLocalization`; nil leaves SwiftUI alone.
    @Published private(set) var environmentLocale: Locale?

    /// True when parts AppKit built at launch (menus, window chrome) still show the previous language.
    var needsRestart: Bool {
        selection.resolvedLocalization != launchLocalization
    }

    private init() {
        let launchLocalization = Bundle.main.preferredLocalizations.first ?? "en"
        let selection = AppLanguage.stored
        self.launchLocalization = launchLocalization
        self.selection = selection
        self.environmentLocale = Self.environmentLocale(for: selection, launchLocalization: launchLocalization)
    }

    func select(_ language: AppLanguage) {
        guard language != selection else { return }
        AppLanguage.store(language)
        AppLanguage.applyAppleLanguagesOverride(for: language)

        let resolved = language.resolvedLocalization
        L10nBundle.use(localization: resolved == launchLocalization ? nil : resolved)
        selection = language
        environmentLocale = Self.environmentLocale(for: language, launchLocalization: launchLocalization)
        NotificationCenter.default.post(name: .appLanguageDidChange, object: language.rawValue)
    }

    private static func environmentLocale(for language: AppLanguage, launchLocalization: String) -> Locale? {
        let resolved = language.resolvedLocalization
        guard resolved != launchLocalization else { return nil }
        if let region = Locale.current.region?.identifier, !region.isEmpty {
            return Locale(identifier: "\(resolved)_\(region)")
        }
        return Locale(identifier: resolved)
    }
}

/// Applies the chosen interface language to a window's SwiftUI content.
struct AppLanguageEnvironmentModifier: ViewModifier {
    @ObservedObject private var model = AppLanguageModel.shared

    func body(content: Content) -> some View {
        content.environment(\.locale, model.environmentLocale ?? .autoupdatingCurrent)
    }
}

extension View {
    /// Give a window root the interface language chosen in Settings.
    func retraceAppLanguage() -> some View {
        modifier(AppLanguageEnvironmentModifier())
    }
}

extension Notification.Name {
    /// Posted on the main thread after the interface language changes; `object` is the new `AppLanguage` raw value.
    static let appLanguageDidChange = Notification.Name("io.retrace.appLanguageDidChange")
}
