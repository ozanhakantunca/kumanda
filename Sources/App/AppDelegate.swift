import AppKit
import KumandaSystem

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controlPlane = ControlPlane()
    private var statusMenu: StatusMenu?
    private var onboarding: OnboardingWindowController?

    private static let onboardingShownKey = "didShowOnboarding"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `kumanda open` shows the setup window (there is no separate Settings window yet).
        controlPlane.openSettingsHandler = { [weak self] in self?.showOnboarding() }
        controlPlane.onViewersChanged = { [weak self] in self?.statusMenu?.updateViewerIndicator() }
        controlPlane.start()
        statusMenu = StatusMenu(controlPlane: controlPlane, showPermissions: { [weak self] in self?.showOnboarding() })
        Log.app.info("Kumanda started")
        // First launch with a permission missing: guide the user. Never prompts by itself.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Self.onboardingShownKey), !Permissions.missing.isEmpty {
            defaults.set(true, forKey: Self.onboardingShownKey)
            showOnboarding()
        }
    }

    /// Close viewers cleanly (WebSocket 1001) and release the port before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await controlPlane.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func showOnboarding() {
        if onboarding == nil {
            onboarding = OnboardingWindowController(controlPlane: controlPlane) { [weak self] in
                self?.onboarding = nil
            }
        }
        onboarding?.present()
    }
}
