import SwiftUI
import KumandaSystem

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(appString("Welcome to Kumanda")).font(.title2.bold())
                Text(appString("Three quick steps before you can share your screen over Tailscale."))
                    .foregroundStyle(.secondary)
            }

            step(
                number: 1,
                title: appString("Screen Recording"),
                detail: appString("Lets Kumanda capture your screen."),
                done: model.screenRecordingGranted
            ) {
                Button(appString("Grant Access…")) { model.request(.screenRecording) }
            }
            step(
                number: 2,
                title: appString("Accessibility"),
                detail: appString("Lets remote viewers move the mouse and type."),
                done: model.accessibilityGranted
            ) {
                Button(appString("Grant Access…")) { model.request(.accessibility) }
            }
            step(
                number: 3,
                title: appString("Tailscale"),
                detail: appString("Publishes Kumanda on your tailnet only, never on the internet."),
                done: model.tailscale == .done
            ) {
                switch model.tailscale {
                case .working:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(appString("Setting up…"))
                    }
                case .idle, .failed, .done:
                    Button(appString("Set Up Tailscale")) { model.setUpTailscale() }
                }
            }
            if case .failed(let message) = model.tailscale {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 40)
            }

            Text(appString("Screen Recording may need Kumanda to be quit and reopened once it is granted."))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(appString("Done"), action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
    }

    private func step<Action: View>(
        number: Int, title: String, detail: String, done: Bool,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .font(.title2)
                .foregroundStyle(done ? Color.green : Color.secondary)
                .frame(width: 28)
                .accessibilityLabel(done ? appString("Granted") : appString("Not granted"))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                if !done { action().padding(.top, 2) }
            }
            Spacer(minLength: 0)
        }
    }
}
