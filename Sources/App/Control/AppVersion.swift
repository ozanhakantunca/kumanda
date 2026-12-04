import Foundation

enum AppVersion {
    /// `CFBundleShortVersionString` of the app bundle this executable belongs to, or "dev" when unbundled.
    /// The CLI usually runs through a symlink (`~/.local/bin/kumanda`), where `Bundle.main` can miss the
    /// bundle, so the symlink is resolved and `Contents/Info.plist` read directly as a fallback.
    static func current(bundle: Bundle = .main) -> String {
        if let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty {
            return version
        }
        if let executable = bundle.executableURL?.resolvingSymlinksInPath() {
            let plist = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
            if let info = NSDictionary(contentsOf: plist), let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty {
                return version
            }
        }
        return "dev"
    }
}
