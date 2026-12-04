import Foundation
import KumandaCore

/// Looks `key` (the English text) up in Localizable.strings (Contents/Resources/{en,tr}.lproj).
/// Unbundled runs (swift run) fall back to the key itself, which is the English text.
func appString(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

func appString(_ key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), locale: Locale.current, arguments: args)
}

extension LinkTTL {
    /// "30 minutes", "1 hour", "8 hours", "Permanent" in the UI language.
    var localizedTitle: String {
        switch self {
        case .thirtyMinutes: appString("30 minutes")
        case .oneHour: appString("1 hour")
        case .eightHours: appString("8 hours")
        case .permanent: appString("Permanent")
        }
    }
}
