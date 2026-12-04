import Foundation
import KumandaCore
import KumandaSystem

/// A message that exists twice: localized for the menu, English for the CLI (whose output stays English).
struct ControlMessage: Sendable, Equatable {
    let localized: String
    let english: String

    private static let englishBundle: Bundle = {
        if let path = Bundle.main.path(forResource: "en", ofType: "lproj"), let bundle = Bundle(path: path) { return bundle }
        return .main
    }()

    init(_ value: String.LocalizationValue) {
        self.init(value, english: value)
    }

    /// For messages that embed another message (e.g. permission names): the same key, with the
    /// interpolated pieces already in the matching language.
    init(_ localizedValue: String.LocalizationValue, english englishValue: String.LocalizationValue) {
        localized = String(localized: localizedValue, table: "Control")
        english = String(localized: englishValue, table: "Control", bundle: Self.englishBundle)
    }

    /// "Screen Recording, Accessibility" in both languages.
    static func permissionNames(_ permissions: [Permission]) -> (localized: String, english: String) {
        (permissions.map { $0.displayName.localized }.joined(separator: ", "),
         permissions.map { $0.displayName.english }.joined(separator: ", "))
    }
}

/// Why a control-plane operation failed. `localizedDescription` (for the menu) says what is wrong and what
/// to do; `english` is the same for the CLI; `kind` picks the CLI exit code.
enum ControlPlaneError: LocalizedError, Equatable {
    case tailscaleNotInstalled
    case tailscaleNotRunning(state: String)
    case httpsNotEnabled
    case serveNotConfigured(port: Int)
    case portInUse(port: Int, target: String)
    case portNotOurs(port: Int, target: String)
    case funnelEnabled(port: Int)
    case tailscaleFailed(String)
    case permissionMissing([Permission])
    case storage(String)

    var message: ControlMessage {
        switch self {
        case .tailscaleNotInstalled:
            ControlMessage("Tailscale was not found. Install Tailscale and sign in, then run `kumanda setup`.")
        case .tailscaleNotRunning(let state):
            ControlMessage("Tailscale is not running or not signed in (state: \(state)). Open Tailscale and sign in, then run `kumanda setup`.")
        case .httpsNotEnabled:
            ControlMessage("HTTPS certificates are not enabled for your tailnet. Turn on HTTPS in the Tailscale admin console (DNS page), then run `kumanda setup`.")
        case .serveNotConfigured(let port):
            ControlMessage("Tailscale is not serving Kumanda on port \(String(port)). Run `kumanda setup`.")
        case .portInUse(let port, let target):
            ControlMessage("Port \(String(port)) is already used by another Tailscale serve entry (\(target)) and Kumanda never changes it. Free the port or set \"servePort\" in ~/.config/kumanda/config.json, then run `kumanda setup`.")
        case .portNotOurs(let port, let target):
            ControlMessage("Port \(String(port)) is not served by Kumanda (it points at \(target)), so it was left alone.")
        case .funnelEnabled(let port):
            ControlMessage("Tailscale Funnel is on for port \(String(port)), which would expose Kumanda to the public internet. Turn it off with `tailscale funnel --https=\(String(port)) off`, then try again.")
        case .tailscaleFailed(let detail):
            ControlMessage("Tailscale reported a problem: \(detail)")
        case .permissionMissing(let permissions):
            {
                let names = ControlMessage.permissionNames(permissions)
                return ControlMessage(
                    "Missing permission: \(names.localized). Allow Kumanda in System Settings > Privacy & Security, or use Permissions… in the Kumanda menu.",
                    english: "Missing permission: \(names.english). Allow Kumanda in System Settings > Privacy & Security, or use Permissions… in the Kumanda menu."
                )
            }()
        case .storage(let detail):
            ControlMessage("Kumanda could not save its link list: \(detail)")
        }
    }

    var english: String { message.english }
    var errorDescription: String? { message.localized }

    var kind: ControlFailure.Kind {
        switch self {
        case .permissionMissing: .permission
        case .storage: .failure
        default: .tailscale
        }
    }

    init(_ problem: TailscaleProblem, port: Int) {
        switch problem {
        case .notInstalled: self = .tailscaleNotInstalled
        case .notRunning(let state): self = .tailscaleNotRunning(state: state)
        case .httpsNotEnabled: self = .httpsNotEnabled
        case .serveNotConfigured: self = .serveNotConfigured(port: port)
        case .portInUse(let target): self = .portInUse(port: port, target: target)
        case .funnelEnabled: self = .funnelEnabled(port: port)
        case .failed(let detail): self = .tailscaleFailed(detail)
        }
    }

    init(_ error: TailscaleError) {
        switch error {
        case .notInstalled: self = .tailscaleNotInstalled
        case .notRunning(let state): self = .tailscaleNotRunning(state: state)
        case .httpsNotEnabled: self = .httpsNotEnabled
        case .portInUse(let port, let target): self = .portInUse(port: port, target: target)
        case .funnelEnabled(let port): self = .funnelEnabled(port: port)
        case .notOurs(let port, let target): self = .portNotOurs(port: port, target: target)
        default: self = .tailscaleFailed(error.description)
        }
    }
}

extension Permission {
    var displayName: ControlMessage {
        switch self {
        case .screenRecording: ControlMessage("Screen Recording")
        case .accessibility: ControlMessage("Accessibility")
        }
    }
}
