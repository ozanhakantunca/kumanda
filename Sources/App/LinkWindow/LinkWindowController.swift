import AppKit
import SwiftUI
import KumandaCore

/// A small floating window shown after a link is created. The link is already on the pasteboard.
@MainActor
final class LinkWindowController {
    private let controlPlane: ControlPlane
    private var window: NSPanel?

    init(controlPlane: ControlPlane) {
        self.controlPlane = controlPlane
    }

    func show(link: ControlPlane.CreatedLink, ttl: LinkTTL) {
        let model = LinkWindowModel(controlPlane: controlPlane, link: link, ttl: ttl) { [weak self] in
            self?.close()
        }
        let hosting = NSHostingController(rootView: LinkWindowView(model: model))
        let panel: NSPanel
        if let existing = window {
            panel = existing
            panel.contentViewController = hosting
        } else {
            panel = NSPanel(contentViewController: hosting)
            panel.styleMask = [.titled, .closable, .utilityWindow]
            panel.level = .floating
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.center()
            window = panel
        }
        panel.title = appString("Kumanda Link")
        panel.setContentSize(hosting.view.fittingSize)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }
}
