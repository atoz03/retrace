import Foundation

/// Looks up a localized UI string in the app bundle (`Contents/Resources/<lang>.lproj/Localizable.strings`).
/// In unit test bundles where `Localizable.strings` is absent, returns `key` unchanged.
@inline(__always)
func L10n(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}
