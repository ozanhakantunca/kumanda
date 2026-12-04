import AppKit
import KumandaCore

/// State behind the link window. Changing the duration creates a new link (same mode) and revokes
/// the previous one, so only one link from this window is ever live.
@MainActor
final class LinkWindowModel: ObservableObject {
    @Published private(set) var link: ControlPlane.CreatedLink
    @Published private(set) var ttl: LinkTTL
    @Published private(set) var copied = false
    @Published private(set) var errorMessage: String?

    private let controlPlane: ControlPlane
    private let onRevoked: () -> Void
    private var copiedResetTask: Task<Void, Never>?

    init(controlPlane: ControlPlane, link: ControlPlane.CreatedLink, ttl: LinkTTL, onRevoked: @escaping () -> Void) {
        self.controlPlane = controlPlane
        self.link = link
        self.ttl = ttl
        self.onRevoked = onRevoked
        copyToPasteboard()
    }

    var urlString: String { link.url.absoluteString }
    var isViewOnly: Bool { link.mode == .viewOnly }

    /// "Expires at 18:42" (with the date when it is not today) or "Permanent link".
    var expiryText: String {
        guard let expiresAt = link.expiresAt else { return appString("Permanent link") }
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeStyle = .short
        formatter.dateStyle = Calendar.current.isDateInToday(expiresAt) ? .none : .short
        return appString("Expires at %@", formatter.string(from: expiresAt))
    }

    func copy() {
        copyToPasteboard()
        copied = true
        copiedResetTask?.cancel()
        copiedResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.copied = false
        }
    }

    func changeDuration(to newTTL: LinkTTL) {
        guard newTTL != ttl else { return }
        do {
            let new = try controlPlane.createLink(ttl: newTTL, mode: link.mode, label: nil)
            controlPlane.revoke(id: link.id)
            link = new
            ttl = newTTL
            errorMessage = nil
            copyToPasteboard()
        } catch {
            Log.linkWindow.error("duration change failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
        }
    }

    func revoke() {
        controlPlane.revoke(id: link.id)
        onRevoked()
    }

    private func copyToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(link.url.absoluteString, forType: .string)
    }
}
