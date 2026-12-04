import AppKit
import ServiceManagement

/// Open at login through `SMAppService.mainApp`.
@MainActor
enum LoginItem {
    /// `SMAppService.mainApp` only works for a bundled app.
    static var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static var isEnabled: Bool {
        guard isAvailable else { return false }
        return status == .enabled
    }

    static var requiresApproval: Bool { isAvailable && status == .requiresApproval }

    /// On, or waiting for the user's approval in System Settings.
    static var isRequested: Bool { isEnabled || requiresApproval }

    /// Turns open at login on or off. Turning it on may need approval in System Settings, which is
    /// opened when `openSettingsIfNeeded`. Returns false if the change failed.
    @discardableResult
    static func setEnabled(_ enabled: Bool, openSettingsIfNeeded: Bool = true) -> Bool {
        guard isAvailable else { return false }
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled && service.status != .requiresApproval { try service.register() }
                if service.status == .requiresApproval && openSettingsIfNeeded {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            return true
        } catch {
            Log.loginItem.error("Login item change failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// `kumanda login-item` output.
    static var stateDescription: String {
        switch status {
        case .enabled: "Open at login: on"
        case .requiresApproval: "Open at login: waiting for your approval in System Settings > General > Login Items"
        case .notFound: "Open at login: off (macOS could not find the app; install it in /Applications)"
        default: "Open at login: off"
        }
    }

    @discardableResult
    static func toggle() -> Bool {
        setEnabled(!isRequested)
    }
}
