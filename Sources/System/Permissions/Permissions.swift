import AppKit
import CoreGraphics

/// The two TCC permissions Kumanda needs (shared by onboarding and `kumanda status`).
public enum Permission: String, CaseIterable, Sendable {
    /// Screen & System Audio Recording: ScreenCaptureKit capture.
    case screenRecording = "screen-recording"
    /// Accessibility (PostEvent): injecting mouse and keyboard events with CGEvent.
    case accessibility
}

public enum Permissions {
    /// Current state. Never shows a prompt, so it is safe to call at launch and from the CLI.
    public static func isGranted(_ permission: Permission) -> Bool {
        switch permission {
        case .screenRecording: CGPreflightScreenCaptureAccess()
        // CGPreflightPostEventAccess() can keep answering false until the app relaunches after the user
        // turns Accessibility on; AXIsProcessTrusted() follows the switch live (seen on macOS 26).
        case .accessibility: AXIsProcessTrusted() || CGPreflightPostEventAccess()
        }
    }

    public static var missing: [Permission] { Permission.allCases.filter { !isGranted($0) } }

    /// Shows the system prompt (macOS shows it at most once per app identity) and opens the matching
    /// System Settings pane. Call only from an explicit user action, never automatically at launch.
    @MainActor public static func request(_ permission: Permission) {
        switch permission {
        case .screenRecording: _ = CGRequestScreenCaptureAccess()
        case .accessibility: _ = CGRequestPostEventAccess()
        }
        openSettings(for: permission)
    }

    @MainActor public static func openSettings(for permission: Permission) {
        let anchor = switch permission {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
