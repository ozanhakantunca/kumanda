import Foundation
import KumandaCore
import Logging
import NIOCore

/// What a viewer's writer task sends next.
enum OutboundItem: Sendable {
    case data(ByteBuffer)
}

/// One connected WebSocket viewer. Mutable fan-out state is guarded by `Hub`'s lock.
final class Viewer: @unchecked Sendable {
    let info: SessionInfo
    let expiresAt: Date?
    /// Drained by the connection's writer task.
    let outbound: AsyncStream<OutboundItem>
    /// Yields at most one close code; the connection's closer task sends the close frame.
    let closeRequests: AsyncStream<UInt16>

    fileprivate let outboundContinuation: AsyncStream<OutboundItem>.Continuation
    fileprivate let closeContinuation: AsyncStream<UInt16>.Continuation

    // Guarded by Hub.lock
    fileprivate var needsKeyframe = true
    fileprivate var sentConfig: StreamConfig?
    fileprivate var pending = 0
    fileprivate var lastKeyframeRequest: ContinuousClock.Instant?
    fileprivate var lastClientKeyframeRequest: ContinuousClock.Instant?
    fileprivate var closing = false
    fileprivate(set) var framesSent = 0
    fileprivate(set) var framesSkipped = 0

    var mode: LinkMode { info.mode }
    var linkID: String { info.linkID }

    init(info: SessionInfo, expiresAt: Date?) {
        self.info = info
        self.expiresAt = expiresAt
        (outbound, outboundContinuation) = AsyncStream.makeStream(of: OutboundItem.self)
        (closeRequests, closeContinuation) = AsyncStream.makeStream(of: UInt16.self)
    }
}

/// Fan-out of the one shared `VideoSource` subscription to all viewers.
///
/// - Subscribes when the first viewer arrives and cancels when the last one leaves.
/// - Every viewer starts in "needs keyframe"; it gets status, then config (when known), then frames from a keyframe.
/// - Each viewer has a bounded backlog: more than `maxPending` unwritten frames → skip until the next keyframe,
///   and request one once the backlog has drained.
/// - Called from the video source's queue and from NIO tasks; a plain lock, no actor hop per frame.
final class Hub: @unchecked Sendable {
    struct Tuning: Sendable {
        /// Backlog after which a viewer skips to the next keyframe (contract: about 45 frames).
        var maxPending = 45
        /// A skipping viewer asks for a keyframe once its backlog is at or below this.
        var resumeBelow = 4
        /// Retry interval for an unanswered keyframe request.
        var keyframeRetry: Duration = .seconds(1)
        /// Minimum spacing of client-initiated keyframe requests (`0x30`) per viewer.
        var clientKeyframeSpacing: Duration = .milliseconds(250)
        /// Beyond this backlog, status/pong messages are dropped too (the viewer is effectively stalled).
        var maxControlBacklog = 120
    }

    let video: VideoSource
    let input: InputSink
    let tuning: Tuning
    private let logger: Logger
    private let clock = ContinuousClock()

    private let lock = NSLock()
    private var viewers: [String: Viewer] = [:]
    private var subscription: VideoSubscription?
    private var subscribing = false
    private var generation = 0
    private var currentConfig: StreamConfig?
    private var captureState: CaptureState?

    init(video: VideoSource, input: InputSink, tuning: Tuning = .init(), logger: Logger) {
        self.video = video
        self.input = input
        self.tuning = tuning
        self.logger = logger
    }

    var viewerCount: Int { locked { viewers.count } }

    var allViewers: [Viewer] { locked { Array(viewers.values) } }

    var isSubscribed: Bool { locked { subscription != nil } }

    /// Fan-out counters of one viewer (tests, diagnostics).
    func counters(_ v: Viewer) -> (sent: Int, skipped: Int, pending: Int, needsKeyframe: Bool) {
        locked { (v.framesSent, v.framesSkipped, v.pending, v.needsKeyframe) }
    }

    // MARK: Viewers

    func add(_ viewer: Viewer) {
        let inputAvailable = input.isAvailable
        let fallbackState = video.state
        let alreadySubscribed: Bool = locked {
            viewers[viewer.info.id] = viewer
            viewer.lastKeyframeRequest = clock.now
            enqueueStatus(viewer, inputAvailable: inputAvailable, fallbackState: fallbackState)
            if let config = currentConfig {
                enqueueConfig(viewer, config)
            }
            return subscription != nil
        }
        if alreadySubscribed {
            video.requestKeyframe()
        } else {
            ensureSubscribed()
        }
        broadcastStatus(except: viewer.info.id)
    }

    func remove(_ viewer: Viewer) {
        let cancelled: VideoSubscription? = locked {
            guard viewers.removeValue(forKey: viewer.info.id) != nil else { return nil }
            viewer.closing = true
            viewer.outboundContinuation.finish()
            viewer.closeContinuation.finish()
            guard viewers.isEmpty else { return nil }
            generation += 1
            currentConfig = nil
            captureState = nil
            defer { subscription = nil }
            return subscription
        }
        cancelled?.cancel()
        broadcastStatus()
    }

    /// Asks the viewer's connection to close with `code`. Nothing more is queued for it.
    func close(_ viewer: Viewer, code: UInt16) {
        locked {
            guard !viewer.closing else { return }
            viewer.closing = true
            viewer.closeContinuation.yield(code)
            viewer.closeContinuation.finish()
            viewer.outboundContinuation.finish()
        }
    }

    func close(where predicate: (Viewer) -> Bool, code: UInt16) -> Int {
        let targets = allViewers.filter(predicate)
        for v in targets { close(v, code: code) }
        return targets.count
    }

    /// The writer task wrote one queued item.
    func didWrite(_ viewer: Viewer) {
        let request: Bool = locked {
            viewer.pending = max(0, viewer.pending - 1)
            guard viewer.needsKeyframe, !viewer.closing, viewer.pending <= tuning.resumeBelow else { return false }
            if let last = viewer.lastKeyframeRequest, clock.now - last < tuning.keyframeRetry { return false }
            viewer.lastKeyframeRequest = clock.now
            return true
        }
        if request { video.requestKeyframe() }
    }

    /// `0x30` from a viewer (decoder error / reset): skip deltas until a keyframe and ask for one.
    func viewerRequestedKeyframe(_ viewer: Viewer) {
        let request: Bool = locked {
            viewer.needsKeyframe = true
            if let last = viewer.lastClientKeyframeRequest, clock.now - last < tuning.clientKeyframeSpacing { return false }
            viewer.lastClientKeyframeRequest = clock.now
            viewer.lastKeyframeRequest = clock.now
            return true
        }
        if request { video.requestKeyframe() }
    }

    func sendPong(_ viewer: Viewer, clientT0: UInt64) {
        let msg = ServerMessage.pong(clientT0: clientT0, serverMicros: WallClock.wallMicros()).encoded()
        locked { enqueueControl(viewer, ByteBuffer(bytes: msg)) }
    }

    /// Status to every viewer (each with its own mode/expiry).
    func broadcastStatus(except excluded: String? = nil) {
        let inputAvailable = input.isAvailable
        let fallbackState = video.state
        locked {
            for (id, v) in viewers where id != excluded {
                enqueueStatus(v, inputAvailable: inputAvailable, fallbackState: fallbackState)
            }
        }
    }

    // MARK: Video subscription

    private func ensureSubscribed() {
        let gen: Int? = locked {
            guard subscription == nil, !subscribing, !viewers.isEmpty else { return nil }
            subscribing = true
            generation += 1
            return generation
        }
        guard let gen else { return }
        let sub = video.subscribe { [weak self] event in
            self?.handle(event, generation: gen)
        }
        let stale: Bool = locked {
            subscribing = false
            if generation == gen, !viewers.isEmpty {
                subscription = sub
                return false
            }
            return true
        }
        if stale {
            sub.cancel()
            // A viewer may have arrived while the stale subscribe was in flight.
            ensureSubscribed()
        } else {
            logger.debug("video subscription started")
        }
    }

    func handle(_ event: VideoEvent, generation gen: Int) {
        switch event {
        case .state(let state):
            let changed: Bool = locked {
                guard gen == generation else { return false }
                defer { captureState = state }
                return captureState != state
            }
            if changed {
                logger.info("capture state: \(state.rawValue)")
                broadcastStatus()
            }
        case .config(let config):
            locked {
                guard gen == generation else { return }
                currentConfig = config
                for v in viewers.values where v.sentConfig != config {
                    enqueueConfig(v, config)
                }
            }
        case .frame(let frame):
            publish(frame, generation: gen)
        }
    }

    private func publish(_ frame: EncodedFrame, generation gen: Int) {
        var buffer = ByteBufferAllocator().buffer(capacity: WireLimits.frameHeaderBytes + frame.data.count)
        buffer.writeBytes(Wire.frameHeader(isKeyframe: frame.isKeyframe, captureMicros: frame.captureMicros))
        buffer.writeBytes(frame.data)

        locked {
            guard gen == generation else { return }
            for v in viewers.values where !v.closing {
                if v.needsKeyframe {
                    guard frame.isKeyframe, v.pending <= tuning.maxPending else {
                        v.framesSkipped += 1
                        continue
                    }
                    if let config = currentConfig, v.sentConfig != config {
                        enqueueConfig(v, config)
                    }
                    v.needsKeyframe = false
                } else if v.pending > tuning.maxPending {
                    // Can't keep up: drop until the next keyframe instead of growing the queue.
                    // The keyframe is requested once the backlog drains (didWrite).
                    v.needsKeyframe = true
                    v.lastKeyframeRequest = nil
                    v.framesSkipped += 1
                    logger.info("viewer behind by \(v.pending) messages; skipping to the next keyframe")
                    continue
                }
                v.pending += 1
                v.framesSent += 1
                v.outboundContinuation.yield(.data(buffer))
            }
        }
    }

    // MARK: Queueing (caller holds the lock)

    private func enqueueStatus(_ v: Viewer, inputAvailable: Bool, fallbackState: CaptureState) {
        let status = StatusMessage(
            viewers: viewers.count,
            capture: captureState ?? fallbackState,
            mode: v.mode,
            input: inputAvailable,
            expiresAt: v.expiresAt)
        enqueueControl(v, ByteBuffer(bytes: ServerMessage.status(status).encoded()))
    }

    private func enqueueConfig(_ v: Viewer, _ config: StreamConfig) {
        guard !v.closing, v.pending <= tuning.maxControlBacklog else { return }
        v.sentConfig = config
        v.pending += 1
        v.outboundContinuation.yield(.data(ByteBuffer(bytes: ServerMessage.config(config).encoded())))
    }

    private func enqueueControl(_ v: Viewer, _ buffer: ByteBuffer) {
        guard !v.closing, v.pending <= tuning.maxControlBacklog else { return }
        v.pending += 1
        v.outboundContinuation.yield(.data(buffer))
    }

    private func locked<R>(_ body: () throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

