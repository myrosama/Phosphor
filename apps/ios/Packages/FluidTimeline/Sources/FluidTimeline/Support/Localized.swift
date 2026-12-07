import Foundation

/// The package's strings, from its own catalogue (English and Russian).
func localized(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }
