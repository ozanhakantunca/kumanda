import SwiftUI
import KumandaCore

struct LinkWindowView: View {
    @ObservedObject var model: LinkWindowModel

    var body: some View {
        VStack(spacing: 12) {
            if let qr = QRCode.image(for: model.urlString) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .padding(8)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }

            Text(model.urlString)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Text(model.expiryText)
                if model.isViewOnly {
                    Text("·")
                    Text(appString("View only")).fontWeight(.semibold)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            Picker(appString("Duration"), selection: Binding(
                get: { model.ttl },
                set: { model.changeDuration(to: $0) }
            )) {
                ForEach(LinkTTL.allCases, id: \.self) { ttl in
                    Text(ttl.localizedTitle).tag(ttl)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let message = model.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button(appString("Revoke"), role: .destructive) { model.revoke() }
                Spacer()
                Button(model.copied ? appString("Copied") : appString("Copy")) { model.copy() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}
