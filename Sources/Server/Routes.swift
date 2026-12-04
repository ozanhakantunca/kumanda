import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdWebSocket
import KumandaCore
import Logging
import NIOCore

extension KumandaServer {
    func addRoutes(to router: Router<BasicWebSocketRequestContext>) {
        router.get("/healthz") { _, _ -> Response in
            Response(status: .ok, headers: [.contentType: "text/plain; charset=utf-8", .cacheControl: "no-store"],
                     body: .init(byteBuffer: ByteBuffer(string: "ok")))
        }

        router.get("/l") { [self] request, _ -> Response in
            forbiddenResponse(.linkInvalid, request)
        }

        router.get("/l/:token") { [self] request, context -> Response in
            guard let token = context.parameters.get("token"), let grant = links.grant(forToken: token) else {
                logger.notice("link refused: unknown, expired or revoked")
                return forbiddenResponse(.linkInvalid, request)
            }
            let now = Date()
            if let e = grant.expiresAt, e <= now { return forbiddenResponse(.linkInvalid, request) }
            let (cookie, _) = sessions.create(for: grant, now: now)
            var headers = Self.baseHeaders(contentType: "text/plain; charset=utf-8")
            headers[.location] = "/"
            headers[.setCookie] = SessionStore.setCookieHeader(value: cookie, expiresAt: grant.expiresAt, now: now)
            logger.info("browser session created (\(grant.mode.rawValue))")
            return Response(status: .seeOther, headers: headers)
        }

        router.get("/") { [self] request, _ -> Response in
            guard validSession(request) != nil else {
                // A link opened from another site reaches `/` through a cross-site redirect chain, which
                // withholds the SameSite=Strict cookie. One same-origin reload brings it along.
                let crossSite = request.headers[Self.secFetchSite]?.lowercased() == "cross-site"
                return forbiddenResponse(.linkInvalid, request, retryOnce: crossSite)
            }
            guard let index = resources()?.index else {
                return Response(status: .internalServerError)
            }
            var headers = Self.baseHeaders(contentType: index.contentType)
            headers[.contentSecurityPolicy] = Self.indexCSP(authority: Self.authority(of: request))
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: index.data)))
        }

        for (path, file) in resources()?.files ?? [:] where path != "/" {
            router.get(RouterPath(path)) { _, _ -> Response in
                Response(status: .ok, headers: Self.baseHeaders(contentType: file.contentType),
                         body: .init(byteBuffer: ByteBuffer(bytes: file.data)))
            }
        }

        router.ws("/ws", shouldUpgrade: { [self] request, _ -> RouterShouldUpgrade in
            guard identityAllowed(request) else {
                logger.notice("WebSocket refused: Tailscale identity")
                throw HTTPError(.forbidden)
            }
            guard originAllowed(request) else {
                logger.notice("WebSocket refused: Origin does not match Host")
                throw HTTPError(.forbidden)
            }
            guard validSession(request) != nil else {
                logger.notice("WebSocket refused: no valid session")
                throw HTTPError(.forbidden)
            }
            return .upgrade([:])
        }, onUpgrade: { [self] inbound, outbound, context in
            await runViewer(inbound: inbound, outbound: outbound, request: context.request)
        })
    }

    static func indexCSP(authority: String?) -> String {
        var connect = "'self'"
        if let a = authority, !a.isEmpty,
           a.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ".-:[]".unicodeScalars.contains($0) }) {
            connect += " wss://\(a) ws://\(a)"
        }
        return "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src \(connect); "
            + "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    }

    // MARK: WebSocket viewer

    private enum Role: Sendable { case writer, reader, closer, graceExpired }

    func runViewer(inbound: WebSocketInboundStream, outbound: WebSocketOutboundWriter, request: Request) async {
        // Re-check: the link may have been revoked between shouldUpgrade and here.
        guard identityAllowed(request), let session = validSession(request) else {
            try? await outbound.close(.init(codeNumber: Int(WireCloseCode.linkInvalid)), reason: nil)
            return
        }
        let info = SessionInfo(
            id: SecureRandom.id(),
            linkID: session.linkID,
            login: login(of: request),
            userAgent: request.headers[.userAgent] ?? "",
            mode: session.mode,
            connectedAt: Date())
        let viewer = Viewer(info: info, expiresAt: session.expiresAt)
        let tracker = InputTracker()

        hub.add(viewer)
        events(.connected(info))
        logger.info("viewer connected (\(info.mode.rawValue)); \(hub.viewerCount) viewer(s)")

        let hub = self.hub
        let grace = timing.closeGrace
        do {
            try await withThrowingTaskGroup(of: Role.self) { group in
                group.addTask {
                    for await item in viewer.outbound {
                        switch item {
                        case .data(let buffer):
                            // One unfragmented frame of any size (writeBinaryMessage would split at maxFrameSize).
                            try await outbound.write(.binary(buffer))
                            hub.didWrite(viewer)
                        }
                    }
                    return .writer
                }
                group.addTask {
                    for await code in viewer.closeRequests {
                        try await outbound.close(.init(codeNumber: Int(code)), reason: nil)
                        return .closer
                    }
                    return .writer // stream finished without a close request: nothing to do
                }
                group.addTask { [self] in
                    for try await message in inbound.messages(maxSize: Self.maxInboundMessage) {
                        guard case .binary(let buffer) = message else { continue }
                        handleClientMessage(Array(buffer.readableBytesView), viewer: viewer, tracker: tracker)
                    }
                    return .reader
                }
                while let role = try await group.next() {
                    switch role {
                    case .writer:
                        continue
                    case .closer:
                        // Close frame sent: give the client a moment to answer it, then stop reading.
                        group.addTask {
                            try await kumandaSleep(grace)
                            return .graceExpired
                        }
                    case .reader, .graceExpired:
                        group.cancelAll()
                        return
                    }
                }
            }
        } catch {
            logger.debug("viewer connection ended: \(type(of: error))")
        }

        // Don't leave a button or key held down on the Mac.
        if viewer.mode == .control {
            let releases = tracker.releaseEvents()
            if !releases.isEmpty {
                let input = self.input
                inputQueue.async { for e in releases { input.handle(e) } }
            }
        }
        hub.remove(viewer)
        events(.disconnected(info))
        logger.info("viewer disconnected; \(hub.viewerCount) viewer(s)")
    }

    func handleClientMessage(_ bytes: [UInt8], viewer: Viewer, tracker: InputTracker) {
        let message: ClientMessage
        do {
            message = try ClientMessage.decode(bytes)
        } catch {
            // Describe only the error kind, never the payload.
            logger.debug("ignored malformed client message: \(error)")
            return
        }
        switch message {
        case .input(let event):
            guard viewer.mode == .control else { return } // view-only: dropped on the server
            tracker.note(event)
            let input = self.input
            inputQueue.async { input.handle(event) }
        case .keyframeRequest:
            hub.viewerRequestedKeyframe(viewer)
        case .setMaxWidth(let width):
            video.setMaxWidth(width == 0 ? nil : Int(width))
        case .stats(let json):
            if logger.logLevel <= .debug {
                logger.debug("client stats: \(String(decoding: json.prefix(1024), as: UTF8.self))")
            }
        case .ping(let t0):
            hub.sendPong(viewer, clientT0: t0)
        }
    }
}

/// What a control viewer is holding down, so a dropped connection can release it.
/// Touched only by the viewer's reader task and, after it ends, by the connection cleanup.
final class InputTracker: @unchecked Sendable {
    private var x: UInt16 = 0
    private var y: UInt16 = 0
    private var buttons: UInt8 = 0
    private var keys: Set<String> = []

    func note(_ event: InputEvent) {
        switch event {
        case .pointer(let px, let py, let b):
            x = px; y = py; buttons = b
        case .key(let code, let down, _):
            if down { keys.insert(code) } else { keys.remove(code) }
        case .wheel, .text:
            break
        }
    }

    func releaseEvents() -> [InputEvent] {
        var events: [InputEvent] = keys.sorted().map { .key(code: $0, down: false, modifiers: []) }
        if buttons != 0 { events.append(.pointer(x: x, y: y, buttons: 0)) }
        keys.removeAll()
        buttons = 0
        return events
    }
}
