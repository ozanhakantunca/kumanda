import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdWebSocket
import KumandaCore
import Logging
import NIOCore
import ServiceLifecycle

// KumandaServer: HTTP + WebSocket on loopback behind `tailscale serve`. See docs/ARCHITECTURE.md.
//
// Routes: GET /l/:token (session cookie + 303 /), GET / (client, session required), static assets,
// GET /ws (stream + input), GET /healthz. The Tailscale identity check applies to all but /healthz.
// Never logs tokens, cookies, session ids or input content.

/// Internal timings, shortened by tests.
struct ServerTiming: Sendable {
    var statusInterval: Duration = .seconds(2)
    var sweepInterval: Duration = .seconds(5)
    /// How long to wait for the client's close reply after the server sent a close frame.
    var closeGrace: Duration = .seconds(2)
    var stopTimeout: Duration = .seconds(5)
}

public final class KumandaServer: Sendable {
    let configuration: ServerConfiguration
    let links: LinkAuthority
    let video: VideoSource
    let input: InputSink
    let events: @Sendable (SessionEvent) -> Void
    let timing: ServerTiming
    let hub: Hub
    let sessions = SessionStore()
    let logger: Logger

    private let allowedLogins: Locked<Set<String>>
    private let lifecycle = Locked<Lifecycle>(.stopped)
    let inputQueue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.server.input", qos: .userInteractive)
    private let resourcesCache = Locked<WebResources?>(nil)

    /// Inbound WebSocket frame/message limit. Text input is capped separately (`WireLimits.maxTextBytes`).
    static let maxInboundMessage = 64 * 1024

    private enum Lifecycle {
        case stopped
        case starting
        case running(group: ServiceGroup, task: Task<Void, Never>, port: Int)
    }

    public convenience init(
        configuration: ServerConfiguration, links: LinkAuthority, video: VideoSource, input: InputSink,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) {
        self.init(configuration: configuration, links: links, video: video, input: input, events: events,
                  timing: ServerTiming(), tuning: Hub.Tuning(), webResources: nil)
    }

    init(
        configuration: ServerConfiguration, links: LinkAuthority, video: VideoSource, input: InputSink,
        events: @escaping @Sendable (SessionEvent) -> Void, timing: ServerTiming, tuning: Hub.Tuning,
        webResources: WebResources?
    ) {
        self.configuration = configuration
        self.links = links
        self.video = video
        self.input = input
        self.events = events
        self.timing = timing
        let logger = Logger.kumandaServer()
        self.logger = logger
        self.hub = Hub(video: video, input: input, tuning: tuning, logger: logger)
        self.allowedLogins = Locked(Self.normalize(configuration.allowedLogins))
        if let webResources { resourcesCache.withLock { $0 = webResources } }
    }

    // MARK: Public API

    /// Returns once listening; throws if the host is not loopback or the port is taken.
    public func start() async throws {
        guard Loopback.isLoopbackHost(configuration.host) else {
            throw KumandaServerError.nonLoopbackHost(configuration.host)
        }
        guard resources() != nil else { throw KumandaServerError.webResourcesMissing }
        try lifecycle.withLock { state in
            guard case .stopped = state else { throw KumandaServerError.alreadyRunning }
            state = .starting
        }

        let (started, startedContinuation) = AsyncStream<Result<Int, any Error>>.makeStream()
        let app = makeApplication(onServerRunning: { channel in
            startedContinuation.yield(.success(channel.localAddress?.port ?? -1))
        })
        let group = ServiceGroup(configuration: .init(services: [app], logger: logger))
        let task = Task<Void, Never> {
            do {
                try await group.run()
                startedContinuation.yield(.failure(KumandaServerError.stoppedBeforeListening))
            } catch {
                startedContinuation.yield(.failure(error))
            }
            startedContinuation.finish()
        }

        for await result in started {
            switch result {
            case .success(let port):
                lifecycle.withLock { $0 = .running(group: group, task: task, port: port) }
                logger.info("listening on \(configuration.host):\(port)")
                return
            case .failure(let error):
                lifecycle.withLock { $0 = .stopped }
                logger.error("server failed to start: \(error)")
                throw error
            }
        }
        lifecycle.withLock { $0 = .stopped }
        throw KumandaServerError.stoppedBeforeListening
    }

    /// Closes every viewer with 1001 and stops listening.
    public func stop() async {
        let running: (ServiceGroup, Task<Void, Never>)? = lifecycle.withLock { state in
            guard case .running(let group, let task, _) = state else { return nil }
            state = .stopped
            return (group, task)
        }
        guard let (group, task) = running else { return }
        // Let the 1001 close frames go out before the channels are torn down; on a slow machine the
        // graceful shutdown could otherwise close a socket before its close frame was written.
        if hub.close(where: { _ in true }, code: WireCloseCode.goingAway) > 0 {
            for _ in 0..<50 where hub.viewerCount > 0 {
                try? await kumandaSleep(.milliseconds(20))
            }
        }
        await group.triggerGracefulShutdown()
        let finished = await withTaskGroup(of: Bool.self) { tg in
            tg.addTask { await task.value; return true }
            tg.addTask { [timeout = timing.stopTimeout] in
                try? await kumandaSleep(timeout)
                return false
            }
            let first = await tg.next() ?? false
            tg.cancelAll()
            return first
        }
        if !finished {
            task.cancel()
            await task.value
        }
        logger.info("server stopped")
    }

    public var viewerCount: Int { hub.viewerCount }

    /// Immediately closes the link's WebSockets (4001) and forgets its browser sessions.
    /// Link ids match case-insensitively, like `LinkStore.revoke(id:)`.
    public func closeSessions(linkID: String) {
        sessions.remove(linkID: linkID)
        let n = hub.close(where: { $0.linkID.caseInsensitiveCompare(linkID) == .orderedSame }, code: WireCloseCode.linkInvalid)
        if n > 0 { logger.info("closed \(n) viewer(s) of a revoked link") }
    }

    public func closeAllSessions() {
        sessions.removeAll()
        let n = hub.close(where: { _ in true }, code: WireCloseCode.linkInvalid)
        if n > 0 { logger.info("closed all \(n) viewer(s)") }
    }

    /// Replaces the allowed logins; connected viewers whose login is no longer allowed are closed (4003).
    public func updateAllowedLogins(_ logins: Set<String>) {
        let normalized = Self.normalize(logins)
        allowedLogins.withLock { $0 = normalized }
        guard configuration.requireTailscaleIdentity else { return }
        let n = hub.close(where: { v in v.info.login.map { !normalized.contains($0.lowercased()) } ?? true },
                          code: WireCloseCode.forbidden)
        if n > 0 { logger.info("closed \(n) viewer(s) whose login is no longer allowed") }
    }

    /// The bound port while running (useful when configured with port 0).
    var boundPort: Int? {
        lifecycle.withLock { state in
            if case .running(_, _, let port) = state { return port }
            return nil
        }
    }

    // MARK: Application

    func resources() -> WebResources? {
        resourcesCache.withLock { cache in
            if let cache { return cache }
            cache = WebResources.load(from: WebResources.locateWebDirectory())
            return cache
        }
    }

    /// The Hummingbird application (also used directly by tests with `.router` / `.live`).
    func makeApplication(
        onServerRunning: @escaping @Sendable (any Channel) async -> Void = { _ in }
    ) -> some ApplicationProtocol {
        let router = Router(context: BasicWebSocketRequestContext.self)
        router.middlewares.add(IdentityMiddleware(server: self))
        addRoutes(to: router)
        return Application(
            router: router,
            server: .http1WebSocketUpgrade(
                webSocketRouter: router,
                configuration: .init(ws: .init(
                    maxFrameSize: Self.maxInboundMessage,
                    autoPing: .enabled(timePeriod: .seconds(15)),
                    closeTimeout: .seconds(3)))),
            configuration: .init(address: .hostname(configuration.host, port: configuration.port)),
            services: [ServerTicker(server: self)],
            onServerRunning: onServerRunning,
            logger: logger)
    }

    // MARK: Periodic work

    func sweep(now: Date = Date()) {
        let n = hub.close(where: { v in
            if let e = v.expiresAt, e <= now { return true }
            return !links.isValid(linkID: v.linkID)
        }, code: WireCloseCode.linkInvalid)
        if n > 0 { logger.info("sweep closed \(n) viewer(s) of expired or revoked links") }
        sessions.purge(now: now, isLinkValid: { links.isValid(linkID: $0) })
    }

    // MARK: Identity, sessions, origin

    static let loginHeader = HTTPField.Name("Tailscale-User-Login")!
    static let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!
    static let reasonHeader = HTTPField.Name("X-Kumanda-Reason")!

    static func normalize(_ logins: Set<String>) -> Set<String> {
        Set(logins.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    func login(of request: Request) -> String? {
        guard let value = request.headers[Self.loginHeader]?.trimmingCharacters(in: .whitespaces), !value.isEmpty
        else { return nil }
        return value
    }

    func identityAllowed(_ request: Request) -> Bool {
        guard configuration.requireTailscaleIdentity else { return true }
        guard let login = login(of: request) else { return false }
        return allowedLogins.withLock { $0.contains(login.lowercased()) }
    }

    /// The browser session behind the request's cookie, if its link is still valid.
    func validSession(_ request: Request) -> HTTPSession? {
        guard let cookie = SessionStore.cookieValue(fromHeaders: request.headers[values: .cookie]),
              let session = sessions.lookup(cookieValue: cookie),
              links.isValid(linkID: session.linkID)
        else { return nil }
        return session
    }

    static func authority(of request: Request) -> String? {
        request.head.authority
    }

    /// `Origin` must be `https://<Host>`; `http://<Host>` only for loopback hosts.
    ///
    /// Browsers send exactly one Origin, always with the page's http(s) scheme, and page scripts cannot
    /// add another. `ws:`/`wss:` values only come from non-browser WebSocket clients (swift-websocket adds
    /// one of its own), so they carry no page identity and are ignored; exactly one http(s) Origin must
    /// remain, and it must match.
    func originAllowed(_ request: Request) -> Bool {
        let pageOrigins = request.headers[values: .origin]
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.hasPrefix("ws://") && !$0.hasPrefix("wss://") }
        guard pageOrigins.count == 1, let origin = pageOrigins.first,
              let authority = Self.authority(of: request)?.lowercased()
        else { return false }
        let bare = authority.hasSuffix(":443") ? String(authority.dropLast(4)) : authority
        if origin == "https://\(authority)" || origin == "https://\(bare)" { return true }
        if Loopback.isLoopbackHost(Loopback.hostName(fromAuthority: authority)) {
            let bareHTTP = authority.hasSuffix(":80") ? String(authority.dropLast(3)) : authority
            return origin == "http://\(authority)" || origin == "http://\(bareHTTP)"
        }
        return false
    }

    func forbiddenResponse(_ kind: Pages.Kind, _ request: Request, retryOnce: Bool = false) -> Response {
        let html = Pages.forbiddenHTML(kind, acceptLanguage: request.headers[.acceptLanguage], retryOnce: retryOnce)
        var headers = Self.baseHeaders(contentType: "text/html; charset=utf-8")
        headers[.contentSecurityPolicy] = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
        headers[.vary] = "Accept-Language, Cookie"
        // Read by the web client's reconnect probe to pick the right final screen.
        headers[Self.reasonHeader] = kind == .forbidden ? "forbidden" : "link-invalid"
        return Response(status: .forbidden, headers: headers, body: .init(byteBuffer: ByteBuffer(string: html)))
    }

    static func baseHeaders(contentType: String) -> HTTPFields {
        var h = HTTPFields()
        h[.contentType] = contentType
        h[.cacheControl] = "no-store"
        h[HTTPField.Name("X-Content-Type-Options")!] = "nosniff"
        h[HTTPField.Name("Referrer-Policy")!] = "no-referrer"
        h[HTTPField.Name("X-Frame-Options")!] = "DENY"
        return h
    }
}

// MARK: - Middleware

/// Tailscale identity on every route except /healthz.
struct IdentityMiddleware<Context: RequestContext>: RouterMiddleware {
    let server: KumandaServer

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        if request.uri.path == "/healthz" { return try await next(request, context) }
        guard server.identityAllowed(request) else {
            server.logger.notice("request refused: Tailscale identity missing or not allowed")
            return server.forbiddenResponse(.forbidden, request)
        }
        return try await next(request, context)
    }
}

// MARK: - Periodic service

/// Status every `statusInterval`, link sweep every `sweepInterval`. Stops on graceful shutdown.
struct ServerTicker: Service {
    let server: KumandaServer

    func run() async throws {
        let timing = server.timing
        let server = self.server
        try? await cancelWhenGracefulShutdown {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    while true {
                        try await kumandaSleep(timing.statusInterval)
                        server.hub.broadcastStatus()
                    }
                }
                group.addTask {
                    while true {
                        try await kumandaSleep(timing.sweepInterval)
                        server.sweep()
                    }
                }
                _ = try await group.next()
            }
        }
    }
}
