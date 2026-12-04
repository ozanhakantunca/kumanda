import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import HummingbirdWSClient
import HummingbirdWSTesting
import KumandaCore
import Logging
import NIOCore
import NIOWebSocket
import Testing
@testable import KumandaServer

/// Reads server messages, decoding each.
struct MessageReader {
    var iterator: WebSocketInboundMessageStream.AsyncIterator

    init(_ inbound: WebSocketInboundStream) {
        iterator = inbound.messages(maxSize: 1 << 22).makeAsyncIterator()
    }

    mutating func next() async throws -> ServerMessage? {
        while let message = try await iterator.next() {
            if case .binary(let buffer) = message { return try ServerMessage.decode(buffer.bytes) }
        }
        return nil
    }

    /// Skips status/pong messages until something else arrives.
    mutating func nextNonStatus() async throws -> ServerMessage? {
        while let m = try await next() {
            switch m {
            case .status, .pong: continue
            default: return m
            }
        }
        return nil
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
    var get: T { lock.withLock { value } }
}

func wsConfig(cookie: String?, origin: String?, login: String? = Fixture.login, port: Int) -> WebSocketClientConfiguration {
    var h = headers(login: login, cookie: cookie, origin: origin)
    h[.userAgent] = "KumandaTests/1.0"
    return WebSocketClientConfiguration(maxFrameSize: 1 << 22, additionalHeaders: h)
}

func send(_ outbound: WebSocketOutboundWriter, _ message: ClientMessage) async throws {
    try await outbound.write(.binary(ByteBuffer(bytes: message.encoded())))
}

@Suite("WebSocket sessions", .timeLimit(.minutes(1)))
struct WebSocketTests {
    // MARK: shouldUpgrade rejections

    @Test func upgradeRejections() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        f.links.add(token: "gone", linkID: "L2")
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let origin = "http://localhost:\(port)"
            let cookie = try await openLink(client, token: "good")
            let goneCookie = try await openLink(client, token: "gone")
            f.links.revoke(linkID: "L2")

            let cases: [(String, WebSocketClientConfiguration)] = [
                ("no cookie", wsConfig(cookie: nil, origin: origin, port: port)),
                ("bogus cookie", wsConfig(cookie: "kumanda_session=AAAAAAAAAAAAAAAAAAAAAA", origin: origin, port: port)),
                ("no origin", wsConfig(cookie: cookie, origin: nil, port: port)),
                ("foreign origin", wsConfig(cookie: cookie, origin: "https://evil.example", port: port)),
                ("origin wrong port", wsConfig(cookie: cookie, origin: "http://localhost:1", port: port)),
                ("origin https other host", wsConfig(cookie: cookie, origin: "https://example-mac.tail0000.ts.net:7443", port: port)),
                ("missing login", wsConfig(cookie: cookie, origin: origin, login: nil, port: port)),
                ("wrong login", wsConfig(cookie: cookie, origin: origin, login: "intruder@example.com", port: port)),
                ("revoked link", wsConfig(cookie: goneCookie, origin: origin, port: port)),
            ]
            for (name, config) in cases {
                await #expect(throws: (any Error).self, "\(name)") {
                    try await client.ws("/ws", configuration: config) { _, _, _ in
                        Issue.record("\(name): upgrade should have been refused")
                    }
                }
            }
            #expect(f.server.viewerCount == 0)
            #expect(f.video.subscribes == 0)
            #expect(f.recorder.connected == 0)
        }
    }

    @Test func originRules() {
        let f = Fixture()
        func request(authority: String, origin: String?, more: [String] = []) -> Request {
            var fields = HTTPFields()
            if let origin { fields.append(HTTPField(name: .origin, value: origin)) }
            for o in more { fields.append(HTTPField(name: .origin, value: o)) }
            return Request(head: HTTPRequest(method: .get, scheme: nil, authority: authority, path: "/ws", headerFields: fields),
                           body: .init(buffer: ByteBuffer()))
        }
        let tailnet = "example-mac.tail0000.ts.net:7443"
        #expect(f.server.originAllowed(request(authority: tailnet, origin: "https://example-mac.tail0000.ts.net:7443")))
        #expect(f.server.originAllowed(request(authority: tailnet, origin: "HTTPS://Example-Mac.tail0000.ts.net:7443")))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "http://example-mac.tail0000.ts.net:7443")))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "https://example-mac.tail0000.ts.net")))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "https://evil.example")))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: nil)))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "null")))
        #expect(f.server.originAllowed(request(authority: "example-mac.tail0000.ts.net:443", origin: "https://example-mac.tail0000.ts.net")))
        #expect(f.server.originAllowed(request(authority: "127.0.0.1:47800", origin: "http://127.0.0.1:47800")))
        #expect(f.server.originAllowed(request(authority: "localhost:47800", origin: "http://localhost:47800")))
        #expect(!f.server.originAllowed(request(authority: "localhost:47800", origin: "http://127.0.0.1:47800")))
        // Non-browser clients add a ws: Origin of their own; it is ignored, but two page origins are refused.
        #expect(f.server.originAllowed(request(authority: tailnet, origin: "ws://localhost", more: ["https://example-mac.tail0000.ts.net:7443"])))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "wss://example-mac.tail0000.ts.net:7443")))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "https://example-mac.tail0000.ts.net:7443", more: ["https://evil.example"])))
        #expect(!f.server.originAllowed(request(authority: tailnet, origin: "https://example-mac.tail0000.ts.net:7443, https://evil.example")))
    }

    // MARK: Accepted sessions

    @Test func controlSessionReceivesStateConfigKeyframeAndSendsInput() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1", expiresAt: Date().addingTimeInterval(3600))
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let cookie = try await openLink(client, token: "good")
            let received = Box<[ServerMessage]>([])
            try await client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: "http://localhost:\(port)", port: port)) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                // status first, config before the first frame, first frame is a keyframe
                while let m = try await reader.next() {
                    received.with { $0.append(m) }
                    if case .frame = m { break }
                }
                f.video.emit(.frame(FakeVideoSource.frame(seq: 1, key: false)))
                if let m = try await reader.nextNonStatus() { received.with { $0.append(m) } }

                try await send(outbound, .input(.pointer(x: 100, y: 200, buttons: 1)))
                try await send(outbound, .input(.wheel(dx: 0, dy: 40)))
                try await send(outbound, .input(.key(code: "KeyC", down: true, modifiers: .command)))
                try await send(outbound, .input(.text("ğüşıöç")))
                try await send(outbound, .setMaxWidth(1600))
                try await send(outbound, .setMaxWidth(0))
                try await send(outbound, .keyframeRequest)
                try await send(outbound, .stats(Data("{}".utf8)))
                try await send(outbound, .ping(clientT0: 77))
                // malformed and unknown messages are ignored, the connection stays up
                try await outbound.write(.binary(ByteBuffer(bytes: [0x22, 1, 0, 9, 0x41])))
                try await outbound.write(.binary(ByteBuffer(bytes: [0x7F])))
                try await outbound.write(.text("hello"))
                while let m = try await reader.next() {
                    if case .pong(let t0, let server) = m {
                        #expect(t0 == 77)
                        #expect(server > 1_700_000_000_000_000)
                        break
                    }
                }
                #expect(await eventually { f.input.events.count == 4 })
                #expect(f.server.viewerCount == 1)
            }

            let messages = received.get
            guard case .status(let status) = messages.first else {
                Issue.record("first message is not status: \(messages.first.map { "\($0)" } ?? "none")")
                return
            }
            #expect(status.mode == .control)
            #expect(status.viewers == 1)
            #expect(status.input == true)
            #expect(status.expiresAt != nil)
            let firstConfig = messages.firstIndex { if case .config = $0 { true } else { false } }
            let firstFrame = messages.firstIndex { if case .frame = $0 { true } else { false } }
            #expect(firstConfig != nil && firstFrame != nil && firstConfig! < firstFrame!)
            if case .config(let c) = messages[firstConfig!] { #expect(c == FakeVideoSource.config) }
            if case .frame(let key, let micros, let payload) = messages[firstFrame!] {
                #expect(key)
                #expect(micros == 1)
                #expect(FakeVideoSource.seq(of: payload) == 0)
            }
            if case .frame(let key, _, let payload) = messages.last {
                #expect(!key)
                #expect(FakeVideoSource.seq(of: payload) == 1)
            } else {
                Issue.record("no delta frame after the keyframe")
            }

            #expect(Array(f.input.events.prefix(4)) == [
                .pointer(x: 100, y: 200, buttons: 1),
                .wheel(dx: 0, dy: 40),
                .key(code: "KeyC", down: true, modifiers: .command),
                .text("ğüşıöç"),
            ])
            #expect(f.video.maxWidths == [1600, nil])
            #expect(f.video.keyframeRequests >= 1)

            // On disconnect the held button and key are released.
            #expect(await eventually {
                f.input.events.suffix(2) == [.key(code: "KeyC", down: false, modifiers: []), .pointer(x: 100, y: 200, buttons: 0)]
            })
            #expect(await eventually { f.server.viewerCount == 0 })
            #expect(await eventually { f.recorder.disconnected == 1 })
            #expect(f.recorder.connected == 1)
            if case .connected(let info) = f.recorder.all.first {
                #expect(info.linkID == "L1")
                #expect(info.login == Fixture.login)
                #expect(info.mode == .control)
                #expect(info.userAgent == "KumandaTests/1.0")
                #expect(info.id.count == 22)
            }
        }
    }

    @Test func viewOnlyInputIsDropped() async throws {
        let f = Fixture()
        f.links.add(token: "watch", linkID: "LV", mode: .viewOnly)
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let cookie = try await openLink(client, token: "watch")
            try await client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: "http://localhost:\(port)", port: port)) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                guard case .status(let s) = try await reader.next() else {
                    Issue.record("expected status first")
                    return
                }
                #expect(s.mode == .viewOnly)
                try await send(outbound, .input(.pointer(x: 1, y: 2, buttons: 1)))
                try await send(outbound, .input(.key(code: "KeyA", down: true, modifiers: [])))
                try await send(outbound, .input(.text("secret")))
                try await send(outbound, .input(.wheel(dx: 1, dy: 1)))
                // Non-input messages still work for view-only viewers.
                try await send(outbound, .setMaxWidth(1280))
                try await send(outbound, .ping(clientT0: 5))
                while let m = try await reader.next() {
                    if case .pong = m { break }
                }
                #expect(await eventually { f.video.maxWidths == [1280] })
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(f.input.events.isEmpty)
        }
    }

    @Test func inputUnavailableIsReportedInStatus() async throws {
        let f = Fixture()
        f.input.isAvailable = false
        f.video.currentState = .permissionMissing
        f.video.onSubscribe = [.state(.permissionMissing)]
        f.links.add(token: "good", linkID: "L1", expiresAt: nil)
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let cookie = try await openLink(client, token: "good")
            try await client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: "http://localhost:\(port)", port: port)) { inbound, _, _ in
                var reader = MessageReader(inbound)
                guard case .status(let s) = try await reader.next() else {
                    Issue.record("expected status first")
                    return
                }
                #expect(s.input == false)
                #expect(s.capture == .permissionMissing)
                #expect(s.expiresAt == nil)
            }
        }
    }

    // MARK: Closing

    @Test func closeSessionsClosesWith4001() async throws {
        let f = Fixture()
        f.links.add(token: "a", linkID: "LA")
        f.links.add(token: "b", linkID: "LB")
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let origin = "http://localhost:\(port)"
            let ca = try await openLink(client, token: "a")
            let cb = try await openLink(client, token: "b")
            async let closeA = client.ws("/ws", configuration: wsConfig(cookie: ca, origin: origin, port: port)) { inbound, _, _ in
                var reader = MessageReader(inbound)
                while try await reader.next() != nil {}
            }
            async let closeB = client.ws("/ws", configuration: wsConfig(cookie: cb, origin: origin, port: port)) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                _ = try await reader.next()
                // stays connected until A is gone
                #expect(await eventually { f.server.viewerCount == 1 && f.recorder.disconnected == 1 })
                try await outbound.close(.normalClosure, reason: nil)
            }
            #expect(await eventually { f.server.viewerCount == 2 })
            f.server.closeSessions(linkID: "LA")
            let frameA = try await closeA
            #expect(frameA?.closeCode == .unknown(4001))
            _ = try await closeB
        }
    }

    @Test func sweepClosesSessionsOfInvalidLinks() async throws {
        let timing = ServerTiming(statusInterval: .seconds(2), sweepInterval: .milliseconds(100), closeGrace: .milliseconds(300), stopTimeout: .seconds(3))
        let f = Fixture(timing: timing)
        f.links.add(token: "short", linkID: "LS", expiresAt: Date().addingTimeInterval(1.0))
        f.links.add(token: "rev", linkID: "LR")
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let origin = "http://localhost:\(port)"
            let cs = try await openLink(client, token: "short")
            let cr = try await openLink(client, token: "rev")
            async let expired = client.ws("/ws", configuration: wsConfig(cookie: cs, origin: origin, port: port)) { inbound, _, _ in
                var reader = MessageReader(inbound)
                while try await reader.next() != nil {}
            }
            async let revoked = client.ws("/ws", configuration: wsConfig(cookie: cr, origin: origin, port: port)) { inbound, _, _ in
                var reader = MessageReader(inbound)
                while try await reader.next() != nil {}
            }
            #expect(await eventually { f.server.viewerCount == 2 })
            f.links.revoke(linkID: "LR") // no closeSessions call: only the sweep notices
            let r = try await revoked
            #expect(r?.closeCode == .unknown(4001))
            let e = try await expired // the 1 s link runs out
            #expect(e?.closeCode == .unknown(4001))
            #expect(await eventually { f.server.sessions.count == 0 })
        }
    }

    @Test func revokedLoginIsClosedWith4003() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let cookie = try await openLink(client, token: "good")
            async let close = client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: "http://localhost:\(port)", port: port)) { inbound, _, _ in
                var reader = MessageReader(inbound)
                while try await reader.next() != nil {}
            }
            #expect(await eventually { f.server.viewerCount == 1 })
            f.server.updateAllowedLogins(["someone-else@example.com"])
            #expect(try await close?.closeCode == .unknown(4003))
        }
    }

    // MARK: Fan-out

    @Test func subscriptionIsSharedAndCancelledWhenTheLastViewerLeaves() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let origin = "http://localhost:\(port)"
            let cookie = try await openLink(client, token: "good")
            let leaveFirst = Box(false)
            async let first: WebSocketCloseFrame? = client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: origin, port: port)) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                _ = try await reader.nextNonStatus()
                #expect(await eventually { leaveFirst.get })
                try await outbound.close(.normalClosure, reason: nil)
            }
            #expect(await eventually { f.server.viewerCount == 1 && f.video.activeSubscribers == 1 })
            try await client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: origin, port: port)) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                // the second viewer gets config + a keyframe from the shared subscription
                guard case .config = try await reader.nextNonStatus() else { Issue.record("expected config"); return }
                f.video.emit(.frame(FakeVideoSource.frame(seq: 7, key: true)))
                guard case .frame(let key, _, _) = try await reader.nextNonStatus() else { Issue.record("expected frame"); return }
                #expect(key)
                #expect(f.video.subscribes == 1)
                #expect(f.video.keyframeRequests >= 1) // forced for the joining viewer
                leaveFirst.with { $0 = true }
                #expect(await eventually { f.server.viewerCount == 1 })
                #expect(f.video.cancels == 0)
                try await outbound.close(.normalClosure, reason: nil)
            }
            _ = try await first
            #expect(await eventually { f.video.cancels == 1 && f.video.activeSubscribers == 0 })
            #expect(!f.server.hub.isSubscribed)

            // A new viewer subscribes again.
            try await client.ws("/ws", configuration: wsConfig(cookie: cookie, origin: origin, port: port)) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                _ = try await reader.nextNonStatus()
                #expect(f.video.subscribes == 2)
                try await outbound.close(.normalClosure, reason: nil)
            }
            #expect(await eventually { f.video.cancels == 2 })
        }
    }

    @Test func slowClientSkipsToTheNextKeyframe() async throws {
        let video = FakeVideoSource()
        video.answerKeyframeRequests = true
        let f = Fixture(video: video)
        f.links.add(token: "good", linkID: "L1")
        let frameSize = 128 * 1024
        let total: UInt32 = 400
        try await f.server.makeApplication().test(.live) { client in
            let port = try #require(client.port)
            let cookie = try await openLink(client, token: "good")
            var config = wsConfig(cookie: cookie, origin: "http://localhost:\(port)", port: port)
            config.maxFrameSize = 1 << 22
            try await client.ws("/ws", configuration: config) { inbound, outbound, _ in
                var reader = MessageReader(inbound)
                // initial keyframe (seq 0)
                while let m = try await reader.nextNonStatus() { if case .frame = m { break } }
                let requestsBefore = f.video.keyframeRequests

                // Stop reading and flood: the server must start skipping instead of queueing everything.
                var seqs: [UInt32] = []
                for _ in 1...total { seqs.append(f.video.nextSeq()) }
                for s in seqs { f.video.emit(.frame(FakeVideoSource.frame(seq: s, key: false, size: frameSize))) }
                let viewer = try #require(f.server.hub.allViewers.first)
                #expect(await eventually(timeout: .seconds(10)) { f.server.hub.counters(viewer).skipped > 0 })

                // Resume reading: deltas in order, then a gap, then a keyframe answering the server's request.
                var deltas: [UInt32] = []
                var keySeq: UInt32?
                while let m = try await reader.nextNonStatus() {
                    guard case .frame(let key, _, let payload) = m else { continue }
                    if key { keySeq = FakeVideoSource.seq(of: payload); break }
                    deltas.append(FakeVideoSource.seq(of: payload))
                }
                #expect(!deltas.isEmpty)
                #expect(deltas == Array(seqs.prefix(deltas.count)), "deltas arrive in order without holes before the skip")
                #expect(deltas.count < Int(total), "some deltas were skipped")
                #expect(deltas.count <= f.server.hub.tuning.maxPending + 64, "bounded backlog")
                let k = try #require(keySeq)
                #expect(k > seqs.last!, "the resync keyframe comes after the flood")
                #expect(f.video.keyframeRequests > requestsBefore)
                let counters = f.server.hub.counters(viewer)
                #expect(counters.skipped > 0)
                try await outbound.close(.normalClosure, reason: nil)
            }
        }
    }

    // MARK: Lifecycle

    @Test func startStopAndGoingAway() async throws {
        let f = Fixture(port: 0)
        f.links.add(token: "good", linkID: "L1")
        try await f.server.start()
        let port = try #require(f.server.boundPort)
        #expect(port > 0)
        await #expect(throws: KumandaServerError.alreadyRunning) { try await f.server.start() }

        // cookie via a raw HTTP request
        let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(5)))
        client.connect()
        let r = try await client.get("/l/good", headers: headers())
        let cookie = try #require(cookiePair(from: r.head.headerFields[.setCookie]))
        let health = try await client.get("/healthz")
        #expect(health.status == .ok)
        try await client.shutdown()

        let logger = Logger(label: "test")
        async let closeFrame = WebSocketClient.connect(
            url: "ws://127.0.0.1:\(port)/ws",
            configuration: wsConfig(cookie: cookie, origin: "http://127.0.0.1:\(port)", port: port),
            logger: logger
        ) { inbound, _, _ in
            var reader = MessageReader(inbound)
            while try await reader.next() != nil {}
        }
        #expect(await eventually { f.server.viewerCount == 1 })
        await f.server.stop()
        #expect(try await closeFrame?.closeCode == .goingAway)
        #expect(f.server.boundPort == nil)
        #expect(f.server.viewerCount == 0)
        #expect(await eventually { f.video.activeSubscribers == 0 })

        // restartable
        try await f.server.start()
        #expect(f.server.boundPort != nil)
        await f.server.stop()
    }

    @Test func refusesNonLoopbackHost() async throws {
        for host in ["0.0.0.0", "100.64.0.1", "::"] {
            var config = ServerConfiguration(allowedLogins: [])
            config.host = host
            config.port = 0
            let server = KumandaServer(configuration: config, links: FakeLinkAuthority(), video: FakeVideoSource(),
                                       input: FakeInputSink(), events: { _ in })
            await #expect(throws: KumandaServerError.nonLoopbackHost(host)) { try await server.start() }
        }
    }

    @Test func portInUseThrows() async throws {
        let first = Fixture(port: 0)
        try await first.server.start()
        let port = try #require(first.server.boundPort)
        let second = Fixture(port: port)
        await #expect(throws: (any Error).self) { try await second.server.start() }
        #expect(second.server.boundPort == nil)
        await first.server.stop()
    }
}
