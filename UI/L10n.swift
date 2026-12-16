import Foundation

/// Looks up a localized UI string in the app bundle (`Contents/Resources/<lang>.lproj/Localizable.strings`),
/// in the language chosen in Settings > General > Language (see `AppLanguage`).
/// In unit test bundles where `Localizable.strings` is absent, returns `key` unchanged.
@inline(__always)
func L10n(_ key: String) -> String {
    L10nBundle.current.localizedString(forKey: key, value: key, table: nil)
}

/// Looks up a context key (`"menu.recording"`) whose English text differs from the key.
/// Use it where one English word needs different translations in different places.
func L10n(_ key: String, default defaultValue: String) -> String {
    L10nBundle.current.localizedString(forKey: key, value: defaultValue, table: nil)
}

/// Localized format string filled with `arguments`, for text built outside SwiftUI (`"Quit %@"`).
func L10nFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: L10n(key), locale: L10nBundle.formattingLocale, arguments: arguments)
}

/// The bundle `L10n` reads: the `.lproj` of the language picked in Settings, or the main bundle
/// (which follows macOS) when Retrace follows the system language.
enum L10nBundle {
    private static let lock = NSLock()
    private static var bundle: Bundle = .main
    private static var locale: Locale = .current

    static var current: Bundle {
        lock.lock()
        defer { lock.unlock() }
        return bundle
    }

    static var formattingLocale: Locale {
        lock.lock()
        defer { lock.unlock() }
        return locale
    }

    /// Point lookups at `localization` (`"zh-Hans"`, `"en"`), or at the main bundle for `nil`.
    static func use(localization: String?) {
        var resolved: Bundle = .main
        var resolvedLocale: Locale = .current
        if let localization,
           let path = Bundle.main.path(forResource: localization, ofType: "lproj"),
           let lprojBundle = Bundle(path: path) {
            resolved = lprojBundle
            resolvedLocale = Locale(identifier: localization)
        }
        lock.lock()
        bundle = resolved
        locale = resolvedLocale
        lock.unlock()
    }
}

extension Bundle {
    /// Safely resolves the SwiftPM `Retrace_Retrace.bundle` resource bundle without triggering
    /// SwiftPM's generated `Bundle.module` `fatalError` when packaged under `Contents/Resources/`.
    static let retraceModuleResourceBundle: Bundle? = {
        let bundleName = "Retrace_Retrace.bundle"
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent(bundleName),
            Bundle.main.bundleURL.appendingPathComponent(bundleName),
        ]
        for case let url? in candidates {
            if let bundle = Bundle(url: url) {
                return bundle
            }
        }
        #if SWIFT_PACKAGE
        if Bundle.main.bundleURL.pathExtension != "app" {
            return Bundle.module
        }
        #endif
        return nil
    }()
}
