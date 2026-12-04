import Foundation
import KumandaCore
import KumandaServer
import KumandaSystem
import os

/// Wires the data plane (capture, encoder, input) to the HTTP/WebSocket server. See docs/ARCHITECTURE.md.
/// All members run on the main actor; the server and data plane are thread-safe.
@MainActor
final class StreamingRuntime {
    enum State: Equatable {
        case stopped
        case starting
        case running
        /// The server could not listen (port taken, missing resources…). Shown in the menu and `kumanda status`.
        case failed(String)
    }

    private(set) var state: State = .stopped
    private let video: ScreenVideoSource
    private let server: KumandaServer
    private let sessionLog: SessionLog
    private var allowedLogins: Set<String>
    private let logger = Logger(subsystem: "io.github.ozanhakantunca.kumanda", category: "streaming")

    /// Called on the main actor whenever a viewer connects or disconnects.
    var onViewersChanged: (@MainActor () -> Void)?

    init(store: LinkStore, internalPort: Int, allowedLogins: Set<String>) {
        let video = ScreenVideoSource()
        var configuration = ServerConfiguration(allowedLogins: allowedLogins)
        configuration.port = internalPort
        let sessionLog = SessionLog()
        // The server calls `events` from its own threads. The relay is filled in once `self` exists.
        let relay = EventRelay()
        let server = KumandaServer(
            configuration: configuration,
            links: LinkStoreAuthority(store: store),
            video: video,
            input: EventInputSink(),
            events: { event in relay.send(event) }
        )
        self.video = video
        self.server = server
        self.sessionLog = sessionLog
        self.allowedLogins = allowedLogins
        relay.set { [weak self] event in
            sessionLog.record(event)
            Task { @MainActor in self?.onViewersChanged?() }
        }
    }

    func start() {
        guard state == .stopped || state.isFailed else { return }
        state = .starting
        Task {
            do {
                try await server.start()
                state = .running
                logger.info("streaming server listening")
            } catch {
                state = .failed(String(describing: error))
                logger.error("streaming server failed to start: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func stop() async {
        await server.stop()
        state = .stopped
    }

    var viewerCount: Int { server.viewerCount }
    var captureState: CaptureState { video.state }

    func closeSessions(linkID: String) { server.closeSessions(linkID: linkID) }
    func closeAllSessions() { server.closeAllSessions() }

    /// Keeps the allow-list in step with the settings and the tailnet owner login.
    func updateAllowedLogins(_ logins: Set<String>) {
        guard logins != allowedLogins else { return }
        allowedLogins = logins
        server.updateAllowedLogins(logins)
    }
}

extension StreamingRuntime.State {
    var isFailed: Bool { if case .failed = self { true } else { false } }
}

/// Forwards server session events to a handler installed after initialization.
private final class EventRelay: Sendable {
    private let handler = OSAllocatedUnfairLock<(@Sendable (SessionEvent) -> Void)?>(initialState: nil)
    func set(_ newHandler: @escaping @Sendable (SessionEvent) -> Void) { handler.withLock { $0 = newHandler } }
    func send(_ event: SessionEvent) { handler.withLock { $0 }?(event) }
}

/// Lets the server validate tokens against the link store without knowing about it.
struct LinkStoreAuthority: LinkAuthority {
    let store: LinkStore

    func grant(forToken token: String) -> LinkGrant? {
        store.validate(token: token).map { LinkGrant(linkID: $0.id, mode: $0.mode, expiresAt: $0.expiresAt) }
    }

    func isValid(linkID: String) -> Bool {
        store.list().contains { $0.id.caseInsensitiveCompare(linkID) == .orderedSame }
    }
}

/// Appends one line per viewer connect/disconnect to ~/Library/Logs/Kumanda/sessions.log.
/// Never records tokens, cookies, session ids or input.
final class SessionLog: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.sessionlog")
    private let formatter = ISO8601DateFormatter()

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Kumanda", isDirectory: true)) {
        url = directory.appendingPathComponent("sessions.log")
    }

    func record(_ event: SessionEvent) {
        let (kind, info) = switch event {
        case .connected(let info): ("connected", info)
        case .disconnected(let info): ("disconnected", info)
        }
        let agent = info.userAgent.replacingOccurrences(of: "\n", with: " ").prefix(160)
        let line = "\(formatter.string(from: Date())) \(kind) link=\(info.linkID) mode=\(info.mode.rawValue) "
            + "login=\(info.login ?? "-") agent=\"\(agent)\"\n"
        queue.async { [url] in
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                FileManager.default.createFile(atPath: url.path, contents: Data(line.utf8),
                                               attributes: [.posixPermissions: 0o600])
            }
        }
    }
}
