import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import KumandaCore
import Testing
@testable import KumandaServer

// MARK: - Fakes

final class FakeLinkAuthority: LinkAuthority, @unchecked Sendable {
    private struct Entry { var grant: LinkGrant; var revoked = false }
    private let lock = NSLock()
    private var byToken: [String: Entry] = [:]

    @discardableResult
    func add(token: String, linkID: String, mode: LinkMode = .control, expiresAt: Date? = Date().addingTimeInterval(3600)) -> LinkGrant {
        let grant = LinkGrant(linkID: linkID, mode: mode, expiresAt: expiresAt)
        lock.withLock { byToken[token] = Entry(grant: grant) }
        return grant
    }

    func revoke(linkID: String) {
        lock.withLock { for (k, v) in byToken where v.grant.linkID == linkID { byToken[k]?.revoked = true } }
    }

    func grant(forToken token: String) -> LinkGrant? {
        lock.withLock {
            guard let e = byToken[token], !e.revoked else { return nil }
            if let x = e.grant.expiresAt, x <= Date() { return nil }
            return e.grant
        }
    }

    func isValid(linkID: String) -> Bool {
        lock.withLock {
            byToken.values.contains { e in
                e.grant.linkID == linkID && !e.revoked && (e.grant.expiresAt.map { $0 > Date() } ?? true)
            }
        }
    }
}

final class FakeVideoSource: VideoSource, @unchecked Sendable {
    let queue = DispatchQueue(label: "fake.video")
    private let lock = NSLock()
    private var handlers: [Int: @Sendable (VideoEvent) -> Void] = [:]
    private var nextID = 0
    private var _subscribes = 0
    private var _cancels = 0
    private var _keyframeRequests = 0
    private var _maxWidths: [Int?] = []
    private var _seq: UInt32 = 0

    /// Sent to every new subscriber, in order (contract: state, config, keyframe).
    var onSubscribe: [VideoEvent]
    /// Emit a keyframe whenever one is requested.
    var answerKeyframeRequests = false
    var currentState: CaptureState = .idle

    static let config = StreamConfig(codec: "avc1.640028", width: 1600, height: 900, description: Data([1, 0x64, 0, 0x28, 0xFF, 0xE1]))

    init(onSubscribe: [VideoEvent] = [.state(.capturing), .config(FakeVideoSource.config)], keyframeOnSubscribe: Bool = true) {
        self.onSubscribe = onSubscribe
        if keyframeOnSubscribe { self.onSubscribe.append(.frame(FakeVideoSource.frame(seq: 0, key: true))) }
    }

    static func frame(seq: UInt32, key: Bool, size: Int = 16) -> EncodedFrame {
        var d = Data([UInt8(seq >> 24 & 0xFF), UInt8(seq >> 16 & 0xFF), UInt8(seq >> 8 & 0xFF), UInt8(seq & 0xFF)])
        if size > 4 { d.append(Data(repeating: key ? 0xAA : 0x55, count: size - 4)) }
        return EncodedFrame(data: d, isKeyframe: key, captureMicros: UInt64(seq) + 1)
    }

    static func seq(of payload: Data) -> UInt32 {
        payload.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    func subscribe(_ handler: @escaping @Sendable (VideoEvent) -> Void) -> VideoSubscription {
        let (id, initial): (Int, [VideoEvent]) = lock.withLock {
            nextID += 1
            handlers[nextID] = handler
            _subscribes += 1
            return (nextID, onSubscribe)
        }
        queue.async { for e in initial { handler(e) } }
        return FakeSubscription { [weak self] in self?.cancel(id) }
    }

    private func cancel(_ id: Int) {
        lock.withLock {
            if handlers.removeValue(forKey: id) != nil { _cancels += 1 }
        }
    }

    func requestKeyframe() {
        let answer: Bool = lock.withLock { _keyframeRequests += 1; return answerKeyframeRequests }
        if answer { emit(.frame(Self.frame(seq: nextSeq(), key: true))) }
    }

    func setMaxWidth(_ width: Int?) { lock.withLock { _maxWidths.append(width) } }

    var state: CaptureState { lock.withLock { currentState } }

    /// Sequence numbers for emitted frames (0 is the subscribe keyframe).
    func nextSeq() -> UInt32 { lock.withLock { _seq += 1; return _seq } }

    func emit(_ event: VideoEvent) {
        let hs = lock.withLock { Array(handlers.values) }
        queue.async { for h in hs { h(event) } }
    }

    /// Delivers synchronously on the source queue (deterministic hub tests).
    func emitSync(_ event: VideoEvent) {
        let hs = lock.withLock { Array(handlers.values) }
        queue.sync { for h in hs { h(event) } }
    }

    var subscribes: Int { lock.withLock { _subscribes } }
    var cancels: Int { lock.withLock { _cancels } }
    var activeSubscribers: Int { lock.withLock { handlers.count } }
    var keyframeRequests: Int { lock.withLock { _keyframeRequests } }
    var maxWidths: [Int?] { lock.withLock { _maxWidths } }
}

final class FakeSubscription: VideoSubscription, @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (() -> Void)?
    init(_ onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    func cancel() {
        let f = lock.withLock { () -> (() -> Void)? in defer { onCancel = nil }; return onCancel }
        f?()
    }
}

final class FakeInputSink: InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [InputEvent] = []
    private var _available = true

    func handle(_ event: InputEvent) { lock.withLock { _events.append(event) } }
    var isAvailable: Bool {
        get { lock.withLock { _available } }
        set { lock.withLock { _available = newValue } }
    }
    var events: [InputEvent] { lock.withLock { _events } }
}

final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [SessionEvent] = []
    func record(_ e: SessionEvent) { lock.withLock { _events.append(e) } }
    var connected: Int { lock.withLock { _events.filter { if case .connected = $0 { true } else { false } }.count } }
    var disconnected: Int { lock.withLock { _events.filter { if case .disconnected = $0 { true } else { false } }.count } }
    var all: [SessionEvent] { lock.withLock { _events } }
}

// MARK: - Fixture

struct Fixture {
    static let login = "user@example.com"
    let links = FakeLinkAuthority()
    let video: FakeVideoSource
    let input = FakeInputSink()
    let recorder = EventRecorder()
    let server: KumandaServer

    init(
        video: FakeVideoSource = FakeVideoSource(),
        requireIdentity: Bool = true,
        allowed: Set<String> = [Fixture.login],
        port: Int = 0,
        timing: ServerTiming = ServerTiming(statusInterval: .seconds(2), sweepInterval: .seconds(5), closeGrace: .milliseconds(500), stopTimeout: .seconds(3)),
        tuning: Hub.Tuning = .init()
    ) {
        self.video = video
        var config = ServerConfiguration(allowedLogins: allowed)
        config.requireTailscaleIdentity = requireIdentity
        config.port = port
        let recorder = self.recorder
        server = KumandaServer(
            configuration: config, links: links, video: video, input: input,
            events: { recorder.record($0) }, timing: timing, tuning: tuning, webResources: nil)
    }
}

// MARK: - Helpers

let loginField = HTTPField.Name("Tailscale-User-Login")!

func headers(login: String? = Fixture.login, cookie: String? = nil, origin: String? = nil, extra: [(HTTPField.Name, String)] = []) -> HTTPFields {
    var h = HTTPFields()
    if let login { h[loginField] = login }
    if let cookie { h[.cookie] = cookie }
    if let origin { h[.origin] = origin }
    for (k, v) in extra { h[k] = v }
    return h
}

/// `kumanda_session=<value>` from a Set-Cookie header.
func cookiePair(from setCookie: String?) -> String? {
    guard let setCookie, let first = setCookie.split(separator: ";").first else { return nil }
    let pair = first.trimmingCharacters(in: .whitespaces)
    return pair.hasPrefix("kumanda_session=") ? pair : nil
}

/// Visits `/l/<token>` and returns the session cookie pair.
func openLink(_ client: some TestClientProtocol, token: String, login: String? = Fixture.login) async throws -> String {
    let response = try await client.execute(uri: "/l/\(token)", method: .get, headers: headers(login: login))
    #expect(response.status == .seeOther)
    return try #require(cookiePair(from: response.headers[.setCookie]))
}

/// Polls until `condition` holds or the timeout passes.
func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

extension ByteBuffer {
    var bytes: [UInt8] { Array(readableBytesView) }
}
