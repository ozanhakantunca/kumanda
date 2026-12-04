import AppKit
import KumandaCore

/// The menu bar item and its menu. The menu is rebuilt every time it opens (`menuNeedsUpdate`).
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private struct LinkRequest {
        let ttl: LinkTTL
        let mode: LinkMode
    }

    private let controlPlane: ControlPlane
    private let showPermissions: () -> Void
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private lazy var linkWindow = LinkWindowController(controlPlane: controlPlane)

    init(controlPlane: ControlPlane, showPermissions: @escaping () -> Void) {
        self.controlPlane = controlPlane
        self.showPermissions = showPermissions
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "display", accessibilityDescription: "Kumanda")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Kumanda"
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        rebuild()
    }

    /// Switches the status item to a "being watched" look while anyone is connected.
    func updateViewerIndicator() {
        let viewers = controlPlane.activeViewers
        let symbol = viewers > 0 ? "display.trianglebadge.exclamationmark" : "display"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Kumanda")
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: "Kumanda")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = viewers > 0 ? "Kumanda · \(controlPlane.statusSummary())" : "Kumanda"
    }

    // MARK: Menu construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild()
    }

    private func rebuild() {
        menu.removeAllItems()

        let summary = NSMenuItem(title: controlPlane.statusSummary(), action: nil, keyEquivalent: "")
        summary.isEnabled = false
        menu.addItem(summary)
        menu.addItem(.separator())

        let create = NSMenuItem(title: appString("Create Link"), action: nil, keyEquivalent: "")
        create.submenu = makeCreateSubmenu()
        menu.addItem(create)
        menu.addItem(item(appString("Revoke All Links"), #selector(revokeAll)))
        menu.addItem(.separator())

        menu.addItem(item(appString("Set Up Tailscale…"), #selector(setUpTailscale)))
        menu.addItem(item(appString("Permissions…"), #selector(openPermissions)))
        let login = item(appString("Open at Login"), #selector(toggleLogin))
        login.state = LoginItem.isRequested ? .on : .off
        login.isEnabled = LoginItem.isAvailable
        menu.addItem(login)
        menu.addItem(.separator())

        menu.addItem(item(appString("Quit"), #selector(quit), key: "q"))
    }

    private func makeCreateSubmenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let defaultTTL = controlPlane.defaultTTL
        for ttl in LinkTTL.allCases {
            let title = ttl == defaultTTL
                ? appString("%@ (default)", ttl.localizedTitle)
                : ttl.localizedTitle
            let normal = item(title, #selector(createLink(_:)))
            normal.representedObject = LinkRequest(ttl: ttl, mode: .control)
            if ttl == defaultTTL { normal.state = .on }
            submenu.addItem(normal)

            // Holding ⌥ swaps the item for its view-only twin. An alternate must directly follow
            // the item it replaces and have the same key equivalent.
            let viewOnlyTitle = appString("%@ (view only)", ttl.localizedTitle)
            let alternate = item(viewOnlyTitle, #selector(createLink(_:)))
            alternate.representedObject = LinkRequest(ttl: ttl, mode: .viewOnly)
            alternate.keyEquivalentModifierMask = [.option]
            alternate.isAlternate = true
            submenu.addItem(alternate)
        }
        return submenu
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: Actions

    @objc private func createLink(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? LinkRequest else { return }
        do {
            let link = try controlPlane.createLink(ttl: request.ttl, mode: request.mode, label: nil)
            linkWindow.show(link: link, ttl: request.ttl)
        } catch {
            Log.menu.error("createLink failed: \(error.localizedDescription, privacy: .public)")
            showError(error)
        }
    }

    @objc private func revokeAll() {
        let alert = NSAlert()
        alert.messageText = appString("Revoke all links?")
        alert.informativeText = appString("Everyone using a Kumanda link will lose access.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: appString("Revoke All"))
        alert.addButton(withTitle: appString("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let count = controlPlane.revokeAll()
        Log.menu.info("Revoked \(count) links")
        linkWindow.close()
    }

    @objc private func setUpTailscale() {
        Task { @MainActor in
            do {
                try await controlPlane.setupServe()
                let alert = NSAlert()
                alert.messageText = appString("Kumanda")
                alert.informativeText = appString("Tailscale is set up. Links will work on your tailnet.")
                alert.addButton(withTitle: appString("OK"))
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            } catch {
                Log.menu.error("setupServe failed: \(error.localizedDescription, privacy: .public)")
                showError(error)
            }
        }
    }

    @objc private func openPermissions() {
        showPermissions()
    }

    @objc private func toggleLogin() {
        LoginItem.toggle()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = appString("Kumanda")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: appString("OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
