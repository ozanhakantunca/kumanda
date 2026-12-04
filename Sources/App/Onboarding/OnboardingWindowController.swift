import AppKit
import SwiftUI

/// Hosts the onboarding view in a regular window. Polling runs only while the window is open.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let model: OnboardingModel
    private let onClose: () -> Void

    init(controlPlane: ControlPlane, onClose: @escaping () -> Void) {
        self.onClose = onClose
        model = OnboardingModel(controlPlane: controlPlane)
        window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init()
        let view = OnboardingView(model: model) { [weak window] in window?.close() }
        window.contentViewController = NSHostingController(rootView: view)
        window.title = appString("Kumanda")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
        onClose()
    }
}
