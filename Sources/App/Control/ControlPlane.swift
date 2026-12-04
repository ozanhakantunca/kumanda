import Foundation
import KumandaCore
import KumandaSystem
import os

/// The app's control plane, used by the menu and the CLI socket.
/// Owns the link store, the settings, the Tailscale bridge and the control socket.
///
/// Threading: everything here runs on the main actor. Slow work (the `tailscale` CLI) runs off the main
/// actor in the async paths (the control socket and `setupServe`). The synchronous menu paths
/// (`createLink`, `statusSummary`) read a cached Tailscale snapshot refreshed every 20 seconds, at launch,
/// and after every setup; `createLink` refreshes synchronously only if that snapshot is missing or stale.
@MainActor
final class ControlPlane {
    struct CreatedLink: Sendable {
        let id: String
        let url: URL
        let mode: LinkMode
        /// nil for a permanent link.
        let expiresAt: Date?
    }

    struct Dependencies {
        var store: LinkStore
        var settingsURL: URL
        var bridge: TailscaleBridge
        var isPermissionGranted: @Sendable (Permission) -> Bool
        var socketPath: () throws -> String
        var verifyPeer: CLIPeerVerifier
        var now: @Sendable () -> Date
        var version: String
        var log: @Sendable (String) -> Void
        /// Whether `start()` brings up capture + the HTTP/WebSocket server on the internal port. Off by
        /// default so unit tests never bind 127.0.0.1:47800; `live()` turns it on.
        var startsStreaming = false

        static func live() -> Dependencies {
            let logger = Logger(subsystem: "io.github.ozanhakantunca.kumanda", category: "control")
            let log: @Sendable (String) -> Void = { logger.info("\($0, privacy: .public)") }
            return Dependencies(
                store: LinkStore(log: log),
                settingsURL: Settings.configURL(),
                bridge: TailscaleBridge(),
                isPermissionGranted: { Permissions.isGranted($0) },
                socketPath: { try CLISocket.defaultPath() },
                verifyPeer: CLIPeerVerification.verify,
                now: { Date() },
                version: AppVersion.current(),
                log: log,
                startsStreaming: true
            )
        }
    }

    /// Called for `kumanda open`. The app delegate sets it to show the settings window.
    var openSettingsHandler: (@MainActor () -> Void)?

    /// Capture + encoder + input + HTTP/WebSocket server. Created by `start()`; nil in unit tests that
    /// never start the control plane.
    private(set) var streaming: StreamingRuntime?

    /// Called when viewers connect or disconnect, so the menu can refresh.
    var onViewersChanged: (@MainActor () -> Void)? {
        didSet { streaming?.onViewersChanged = onViewersChanged }
    }

    /// Viewers connected right now.
    var activeViewers: Int { streaming?.viewerCount ?? 0 }

    /// What `kumanda status` reports for capture: the capture state, or why the server is not running.
    var captureState: String {
        guard let streaming else { return "not-started" }
        switch streaming.state {
        case .failed(let reason): return "server-failed: \(reason)"
        case .starting: return "starting"
        case .stopped: return "stopped"
        case .running: return streaming.captureState.rawValue
        }
    }

    static let refreshInterval: Duration = .seconds(20)
    static let maximumSnapshotAge: TimeInterval = 45

    private let dependencies: Dependencies
    private let store: LinkStore
    private var settings: Settings
    private var server: CLIServer?
    private var refreshTask: Task<Void, Never>?
    private var snapshot: (inspection: TailscaleInspection, fetchedAt: Date)?

    convenience init() { self.init(dependencies: .live()) }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
        store = dependencies.store
        settings = Settings.load(from: dependencies.settingsURL, log: dependencies.log)
    }

    deinit { refreshTask?.cancel() }

    /// Opens the control socket and starts keeping the Tailscale snapshot fresh. Called once from
    /// applicationDidFinishLaunching.
    func start() {
        if streaming == nil, dependencies.startsStreaming {
            let streaming = StreamingRuntime(store: store, internalPort: settings.internalPort,
                                             allowedLogins: allowedLogins())
            streaming.onViewersChanged = onViewersChanged
            self.streaming = streaming
            streaming.start()
        }
        if server == nil {
            let server = CLIServer(socketPath: dependencies.socketPath, verifyPeer: dependencies.verifyPeer) { [weak self] data in
                await self?.handle(data)
            }
            if server.start() { self.server = server } else {
                dependencies.log("control socket could not be opened (another Kumanda may be running)")
            }
        }
        if refreshTask == nil {
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshTailscale()
                    try? await kumandaSleep(ControlPlane.refreshInterval)
                }
            }
        }
    }

    /// Stops the streaming server (closing viewers with 1001) and the control socket. Called on quit.
    func shutdown() async {
        await streaming?.stop()
        stop()
    }

    func stop() {
        server?.stop()
        server = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    var isServingControlSocket: Bool { server?.isListening ?? false }

    // MARK: Settings

    /// The TTL preselected in menus and used by `kumanda link` without --ttl.
    var defaultTTL: LinkTTL { settings.defaultTTL }

    var servePort: Int { settings.servePort }

    func reloadSettings() {
        settings = Settings.load(from: dependencies.settingsURL, log: dependencies.log)
    }

    // MARK: Links

    func createLink(ttl: LinkTTL, mode: LinkMode, label: String?) throws -> CreatedLink {
        let (link, url) = try issue(ttl: ttl, mode: mode, label: label, inspection: currentInspection())
        return CreatedLink(id: link.id, url: url, mode: link.mode, expiresAt: link.expiresAt)
    }

    /// Revoking also disconnects everyone watching through that link (close code 4001).
    @discardableResult func revoke(id: String) -> Bool {
        guard store.revoke(id: id) else { return false }
        streaming?.closeSessions(linkID: id)
        return true
    }

    @discardableResult func revokeAll() -> Int {
        let count = store.revokeAll()
        streaming?.closeAllSessions()
        return count
    }

    /// Who may connect: `allowedLogins` from the config file, else the tailnet owner. Empty (nobody) until
    /// the first Tailscale snapshot names the owner.
    func allowedLogins() -> Set<String> {
        if !settings.allowedLogins.isEmpty { return Set(settings.allowedLogins) }
        if let owner = snapshot?.inspection.status?.selfLogin { return [owner] }
        return []
    }

    /// Active links, newest last.
    func activeLinks() -> [Link] { store.list() }

    /// Checks everything a link needs, then creates it. Tailscale is checked before permissions because an
    /// agent can fix Tailscale (`kumanda setup`), while a permission needs the owner at the Mac.
    private func issue(ttl: LinkTTL, mode: LinkMode, label: String?, inspection: TailscaleInspection) throws -> (Link, URL) {
        let port = settings.servePort
        if let problem = inspection.problem { throw ControlPlaneError(problem, port: port) }
        guard let host = inspection.readyHost else { throw ControlPlaneError.tailscaleNotRunning(state: "no host name") }
        let missing = requiredPermissions(for: mode).filter { !dependencies.isPermissionGranted($0) }
        if !missing.isEmpty { throw ControlPlaneError.permissionMissing(missing) }
        let issued: IssuedLink
        do { issued = try store.create(ttl: ttl, mode: mode, label: label) } catch {
            throw ControlPlaneError.storage("\(error)")
        }
        // The token is base64url, so the URL is always valid; it is never logged.
        guard let url = URL(string: "https://\(host):\(port)/l/\(issued.token)") else {
            store.revoke(id: issued.link.id)
            throw ControlPlaneError.storage("could not build the link URL")
        }
        return (issued.link, url)
    }

    /// Seeing the screen needs Screen Recording; controlling it also needs Accessibility.
    private func requiredPermissions(for mode: LinkMode) -> [Permission] {
        mode == .viewOnly ? [.screenRecording] : [.screenRecording, .accessibility]
    }

    // MARK: Tailscale

    /// Configures `tailscale serve` for the configured port (idempotent).
    func setupServe() async throws {
        _ = try await setup(port: settings.servePort)
    }

    @discardableResult
    func setup(port: Int) async throws -> ServeChange {
        let bridge = dependencies.bridge
        let internalPort = settings.internalPort
        guard port != internalPort else {
            throw ControlPlaneError.tailscaleFailed("port \(port) is Kumanda's internal port; choose another")
        }
        let change: ServeChange
        do {
            change = try await Task.detached { try bridge.enableServe(port: port, internalPort: internalPort) }.value
        } catch let error as TailscaleError {
            await refreshTailscale()
            throw ControlPlaneError(error)
        }
        if port != settings.servePort {
            // Keep the links we hand out in step with the port we just set up. Only that key is written;
            // the rest of the user's config file is left as it is.
            do { try Settings.setValue(port, forKey: "servePort", in: dependencies.settingsURL) } catch {
                throw ControlPlaneError.storage("\(error)")
            }
            reloadSettings()
        }
        await refreshTailscale()
        return change
    }

    /// `kumanda setup --remove`: only when the port currently proxies to Kumanda.
    @discardableResult
    func removeServe(port: Int) async throws -> ServeChange {
        let bridge = dependencies.bridge
        let internalPort = settings.internalPort
        defer { Task { await self.refreshTailscale() } }
        do {
            return try await Task.detached { try bridge.disableServe(port: port, internalPort: internalPort) }.value
        } catch let error as TailscaleError {
            throw ControlPlaneError(error)
        }
    }

    @discardableResult
    func refreshTailscale() async -> TailscaleInspection {
        let bridge = dependencies.bridge
        let servePort = settings.servePort
        let internalPort = settings.internalPort
        let inspection = await Task.detached { bridge.inspect(servePort: servePort, internalPort: internalPort) }.value
        snapshot = (inspection, dependencies.now())
        streaming?.updateAllowedLogins(allowedLogins())
        return inspection
    }

    /// The cached snapshot, or a synchronous refresh when there is none or it is stale.
    private func currentInspection() -> TailscaleInspection {
        if let snapshot, dependencies.now().timeIntervalSince(snapshot.fetchedAt) < Self.maximumSnapshotAge {
            return snapshot.inspection
        }
        let inspection = dependencies.bridge.inspect(servePort: settings.servePort, internalPort: settings.internalPort)
        snapshot = (inspection, dependencies.now())
        return inspection
    }

    // MARK: Status

    /// One localized line for the top of the menu. Never blocks: it reads the cached snapshot.
    func statusSummary() -> String {
        let missing = Permission.allCases.filter { !dependencies.isPermissionGranted($0) }
        let port = settings.servePort
        guard let inspection = snapshot?.inspection else {
            if !missing.isEmpty { return Self.missingPermissionsLine(missing) }
            return String(localized: "Checking Tailscale…", table: "Control")
        }
        switch inspection.problem {
        case nil:
            break
        case .portInUse?:
            return String(localized: "Port \(String(port)) is used by something else", table: "Control")
        case .funnelEnabled?:
            return String(localized: "Port \(String(port)) is public (Funnel)", table: "Control")
        case .some:
            return String(localized: "Tailscale not set up", table: "Control")
        }
        if !missing.isEmpty { return Self.missingPermissionsLine(missing) }
        if let streaming, streaming.state.isFailed {
            return String(localized: "Streaming server could not start", table: "Control")
        }
        let viewers = activeViewers
        if viewers == 1 { return String(localized: "1 viewer connected", table: "Control") }
        if viewers > 1 { return String(localized: "\(String(viewers)) viewers connected", table: "Control") }
        let count = store.list().count
        switch count {
        case 0: return String(localized: "Ready", table: "Control")
        case 1: return String(localized: "Ready · 1 active link", table: "Control")
        default: return String(localized: "Ready · \(String(count)) active links", table: "Control")
        }
    }

    private static func missingPermissionsLine(_ missing: [Permission]) -> String {
        let names = ControlMessage.permissionNames(missing).localized
        return String(localized: "Missing permission: \(names)", table: "Control")
    }

    /// Everything `kumanda status` prints. Refreshes Tailscale first (off the main actor).
    func statusReport() async -> StatusReport {
        let inspection = await refreshTailscale()
        return makeStatusReport(inspection: inspection)
    }

    func makeStatusReport(inspection: TailscaleInspection) -> StatusReport {
        let port = settings.servePort
        let readiness: TailscaleReadiness
        switch inspection.problem {
        case nil: readiness = .ready
        case .notInstalled?: readiness = .notInstalled
        case .notRunning?: readiness = .notRunning
        case .httpsNotEnabled?: readiness = .httpsDisabled
        case .serveNotConfigured?: readiness = .notConfigured
        case .portInUse?: readiness = .portInUse
        case .funnelEnabled?: readiness = .funnelEnabled
        case .failed?: readiness = .error
        }
        let detail = inspection.problem.map { ControlPlaneError($0, port: port).english }
        return StatusReport(
            version: dependencies.version,
            permissions: Permission.allCases.map {
                StatusReport.PermissionState(name: $0.rawValue, granted: dependencies.isPermissionGranted($0))
            },
            tailscale: StatusReport.TailscaleState(
                cliPath: inspection.cliPath, dnsName: inspection.status?.dnsName,
                serve: readiness, servePort: port, detail: detail
            ),
            activeLinks: store.list().count,
            viewers: activeViewers,
            capture: captureState
        )
    }

    // MARK: Control socket

    /// One request frame in, one response frame out.
    func handle(_ data: Data) async -> Data? {
        let response: ControlResponse
        do {
            let request = try ControlProtocol.decode(ControlRequest.self, from: data)
            try request.validate()
            guard request.v == ControlProtocol.version else {
                return try? ControlProtocol.encode(ControlResponse.failure(
                    .failure,
                    "The running Kumanda uses control protocol \(ControlProtocol.version) but this command uses \(request.v). Quit Kumanda from its menu and run the command again."
                ))
            }
            response = await handle(request)
        } catch {
            response = .failure(.usage, "Invalid control request.")
        }
        return try? ControlProtocol.encode(response)
    }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        reloadSettings()
        dependencies.log("control request: \(request.command.rawValue)")
        do {
            switch request.command {
            case .link:
                let inspection = await refreshTailscale()
                let (link, url) = try issue(
                    ttl: request.ttl ?? settings.defaultTTL, mode: request.mode ?? .control,
                    label: request.label, inspection: inspection
                )
                return ControlResponse(link: LinkReport(link, url: url.absoluteString))
            case .links:
                return ControlResponse(links: store.list().map { LinkReport($0) })
            case .revoke:
                if request.all == true {
                    let count = revokeAll()
                    return ControlResponse(revoked: count, message: count == 1 ? "Revoked 1 link." : "Revoked \(count) links.")
                }
                let id = request.id ?? ""
                guard revoke(id: id) else {
                    return .failure(.failure, "No active link with id '\(id)'. Run `kumanda links` to see the ids.")
                }
                return ControlResponse(revoked: 1, message: "Revoked link \(id).")
            case .status:
                return ControlResponse(status: await statusReport())
            case .setup:
                let port = request.port ?? settings.servePort
                if request.remove == true {
                    let change = try await removeServe(port: port)
                    return ControlResponse(message: change == .changed
                        ? "Removed the Tailscale serve entry for port \(port)."
                        : "Port \(port) is not served by Tailscale; nothing to remove.")
                }
                let change = try await setup(port: port)
                let host = snapshot?.inspection.status?.dnsName
                let where_ = host.map { " (https://\($0):\(port))" } ?? ""
                return ControlResponse(message: change == .changed
                    ? "Tailscale now serves Kumanda on port \(port)\(where_)."
                    : "Tailscale already serves Kumanda on port \(port)\(where_); nothing to change.")
            case .open:
                openSettingsHandler?()
                return ControlResponse()
            case .loginItem:
                guard LoginItem.isAvailable else {
                    return .failure(.failure, "Open at login needs the installed Kumanda.app.")
                }
                if let enable = request.enable, !LoginItem.setEnabled(enable, openSettingsIfNeeded: true) {
                    return .failure(.failure, "macOS refused to change the login item. Try Open at Login in the Kumanda menu.")
                }
                return ControlResponse(message: LoginItem.stateDescription)
            }
        } catch let error as ControlPlaneError {
            return .failure(error.kind, error.english)
        } catch {
            return .failure(.failure, "\(error)")
        }
    }
}
