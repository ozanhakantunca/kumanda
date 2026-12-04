import AppKit
import KumandaSystem

@MainActor
final class OnboardingModel: ObservableObject {
    enum TailscaleState: Equatable {
        case idle
        case working
        case done
        case failed(String)
    }

    @Published private(set) var screenRecordingGranted = Permissions.isGranted(.screenRecording)
    @Published private(set) var accessibilityGranted = Permissions.isGranted(.accessibility)
    @Published private(set) var tailscale: TailscaleState = .idle

    private let controlPlane: ControlPlane
    private var timer: Timer?

    init(controlPlane: ControlPlane) {
        self.controlPlane = controlPlane
    }

    func granted(_ permission: Permission) -> Bool {
        permission == .screenRecording ? screenRecordingGranted : accessibilityGranted
    }

    /// Re-reads the permission state about once a second while the window is open. Never prompts.
    func startPolling() {
        guard timer == nil else { return }
        refresh()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        let screen = Permissions.isGranted(.screenRecording)
        let access = Permissions.isGranted(.accessibility)
        if screen != screenRecordingGranted { screenRecordingGranted = screen }
        if access != accessibilityGranted { accessibilityGranted = access }
    }

    /// Only called from a button press.
    func request(_ permission: Permission) {
        Permissions.request(permission)
    }

    func setUpTailscale() {
        guard tailscale != .working else { return }
        tailscale = .working
        Task { @MainActor in
            do {
                try await controlPlane.setupServe()
                tailscale = .done
            } catch {
                Log.onboarding.error("setupServe failed: \(error.localizedDescription, privacy: .public)")
                tailscale = .failed(error.localizedDescription)
            }
        }
    }
}
