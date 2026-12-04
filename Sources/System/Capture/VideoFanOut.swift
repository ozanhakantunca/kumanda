import Foundation
import KumandaCore
import os

/// The subscriber list of a `VideoSource`: current state and config, per-subscriber ordering and
/// keyframe gating. Producers call `publish` from any thread (the VideoToolbox output thread, in
/// practice); there is no actor hop on the hot path.
///
/// Ordering: every event is handed to the subscriber's own serial queue while the lock is held, so the
/// order in which events enter the lock is the order each handler sees them. A new subscriber receives
/// `.state`, then `.config` when known, then only frames from the first keyframe on.
final class VideoFanOut: @unchecked Sendable {
    private final class Subscriber: @unchecked Sendable {
        let id: UInt64
        let queue: DispatchQueue
        let handler: @Sendable (VideoEvent) -> Void
        /// True until a keyframe has been delivered; non-key frames are skipped meanwhile.
        var needsKeyframe = true

        init(id: UInt64, handler: @escaping @Sendable (VideoEvent) -> Void) {
            self.id = id
            self.queue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.video-subscriber.\(id)", qos: .userInteractive)
            self.handler = handler
        }

        func send(_ event: VideoEvent) {
            let handler = handler
            queue.async { handler(event) }
        }
    }

    private struct State {
        var subscribers: [UInt64: Subscriber] = [:]
        var nextID: UInt64 = 1
        var captureState: CaptureState = .idle
        var config: StreamConfig?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var state: CaptureState { lock.withLock { $0.captureState } }
    var config: StreamConfig? { lock.withLock { $0.config } }
    var subscriberCount: Int { lock.withLock { $0.subscribers.count } }

    /// Adds a subscriber and queues its initial `.state` and `.config`. Returns its id.
    func add(_ handler: @escaping @Sendable (VideoEvent) -> Void) -> UInt64 {
        lock.withLock { s in
            let subscriber = Subscriber(id: s.nextID, handler: handler)
            s.nextID += 1
            subscriber.send(.state(s.captureState))
            if let config = s.config { subscriber.send(.config(config)) }
            s.subscribers[subscriber.id] = subscriber
            return subscriber.id
        }
    }

    /// Removes a subscriber. Returns true if it was still subscribed and it was the last one.
    @discardableResult
    func remove(_ id: UInt64) -> (removed: Bool, isEmpty: Bool) {
        lock.withLock { s in
            let removed = s.subscribers.removeValue(forKey: id) != nil
            return (removed, s.subscribers.isEmpty)
        }
    }

    /// Publishes a state change to all subscribers when it differs from the current one.
    func setState(_ newState: CaptureState) {
        lock.withLock { s in
            guard s.captureState != newState else { return }
            s.captureState = newState
            for subscriber in s.subscribers.values { subscriber.send(.state(newState)) }
        }
    }

    /// Publishes one encoded frame. `config` is the decoder configuration of the encoder session that
    /// produced a keyframe; when it differs from the current one it is sent to everyone before the frame.
    func publish(_ frame: EncodedFrame, config: StreamConfig?) {
        lock.withLock { s in
            if frame.isKeyframe, let config, config != s.config {
                s.config = config
                for subscriber in s.subscribers.values { subscriber.send(.config(config)) }
            }
            for subscriber in s.subscribers.values {
                if subscriber.needsKeyframe {
                    guard frame.isKeyframe else { continue }
                    subscriber.needsKeyframe = false
                }
                subscriber.send(.frame(frame))
            }
        }
    }
}

/// Handle returned from `subscribe`. Idempotent `cancel`; deinit does not cancel (the server owns the
/// lifetime and must call `cancel`).
final class FanOutSubscription: VideoSubscription, @unchecked Sendable {
    private let onCancel: @Sendable () -> Void
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(onCancel: @escaping @Sendable () -> Void) { self.onCancel = onCancel }

    func cancel() {
        let first = cancelled.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { onCancel() }
    }
}
