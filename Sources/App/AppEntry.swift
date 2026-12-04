import AppKit

/// Starts the menu bar app.
enum AppEntry {
    @MainActor static func run() -> Never {
        let app = NSApplication.shared
        // No Dock icon, even when run unbundled (Info.plist also sets LSUIElement).
        app.setActivationPolicy(.accessory)
        // NSApplication.delegate is weak; `run()` never returns, so this local keeps it alive.
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
        exit(0)
    }
}
