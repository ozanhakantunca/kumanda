import Foundation
import KumandaCore
import Logging
import NIOCore
import Testing
@testable import KumandaServer

/// Fan-out logic without a network: the test plays the writer task.
@Suite("Hub fan-out", .timeLimit(.minutes(1)))
struct HubTests {
    static func viewer(_ mode: LinkMode = .control) -> Viewer {
        Viewer(info: SessionInfo(id: SecureRandom.id(), linkID: "L", login: nil, userAgent: "", mode: mode, connectedAt: Date()),
               expiresAt: nil)
    }

    /// Takes `n` queued items from the viewer without telling the hub (a stalled socket).
    final class Drain: @unchecked Sendable {
        var iterator: AsyncStream<OutboundItem>.AsyncIterator
        init(_ v: Viewer) { iterator = v.outbound.makeAsyncIterator() }
        func take(_ n: Int) async -> [ServerMessage] {
            var out: [ServerMessage] = []
            for _ in 0..<n {
                guard case .data(let b)? = await iterator.next() else { break }
                out.append(try! ServerMessage.decode(b.bytes))
            }
            return out
        }
    }

    @Test func slowViewerSkipsToNextKeyframeAndRequestsOneAfterDraining() async throws {
        let video = FakeVideoSource()
        let hub = Hub(video: video, input: FakeInputSink(), tuning: .init(), logger: Logger(label: "test"))
        let slow = Self.viewer(), fast = Self.viewer()
        hub.add(slow)
        hub.add(fast)
        let slowDrain = Drain(slow), fastDrain = Drain(fast)
        #expect(await eventually { hub.isSubscribed })
        video.queue.sync {} // initial state/config/keyframe delivered

        // Fast viewer keeps up (written immediately); slow viewer never writes.
        func pumpFast() async {
            while hub.counters(fast).pending > 0 {
                _ = await fastDrain.take(1)
                hub.didWrite(fast)
            }
        }
        await pumpFast()
        let maxPending = hub.tuning.maxPending
        let start = hub.counters(slow)
        #expect(start.pending == 5) // status, status (2nd viewer), status (capture state), config, keyframe
        #expect(!start.needsKeyframe)

        for seq in 1...UInt32(100) {
            video.emitSync(.frame(FakeVideoSource.frame(seq: seq, key: false)))
            await pumpFast()
        }
        let behind = hub.counters(slow)
        #expect(behind.pending == maxPending + 1)
        #expect(behind.needsKeyframe)
        #expect(behind.skipped == 100 - (maxPending + 1 - start.pending))
        #expect(hub.counters(fast).skipped == 0)
        #expect(hub.counters(fast).sent == 101)

        // A keyframe while the slow viewer is still clogged is skipped for it, delivered to the fast one.
        let requestsBefore = video.keyframeRequests
        video.emitSync(.frame(FakeVideoSource.frame(seq: 101, key: true)))
        await pumpFast()
        #expect(hub.counters(slow).pending == maxPending + 1)
        #expect(hub.counters(slow).needsKeyframe)

        // Draining: deltas in order, and a keyframe request once the backlog is nearly empty.
        let backlog = await slowDrain.take(maxPending + 1)
        for _ in backlog { hub.didWrite(slow) }
        let frames = backlog.compactMap { m -> UInt32? in
            if case .frame(let key, _, let p) = m, !key { return FakeVideoSource.seq(of: p) } else { return nil }
        }
        #expect(frames == Array(1...UInt32(frames.count)))
        #expect(video.keyframeRequests == requestsBefore + 1)
        #expect(hub.counters(slow).pending == 0)

        // Deltas are still skipped; the next keyframe resumes the stream.
        video.emitSync(.frame(FakeVideoSource.frame(seq: 102, key: false)))
        #expect(hub.counters(slow).pending == 0)
        video.emitSync(.frame(FakeVideoSource.frame(seq: 103, key: true)))
        video.emitSync(.frame(FakeVideoSource.frame(seq: 104, key: false)))
        let resumed = await slowDrain.take(2)
        guard case .frame(true, _, let k) = resumed.first, case .frame(false, _, let d) = resumed.last else {
            Issue.record("expected keyframe then delta, got \(resumed)")
            return
        }
        #expect(FakeVideoSource.seq(of: k) == 103)
        #expect(FakeVideoSource.seq(of: d) == 104)
        #expect(!hub.counters(slow).needsKeyframe)

        hub.remove(slow)
        hub.remove(fast)
        #expect(video.cancels == 1)
    }

    @Test func newViewerGetsStatusThenConfigThenKeyframeOnly() async throws {
        let video = FakeVideoSource()
        let hub = Hub(video: video, input: FakeInputSink(), tuning: .init(), logger: Logger(label: "test"))
        let first = Self.viewer()
        hub.add(first)
        #expect(await eventually { hub.isSubscribed })
        video.queue.sync {}

        let late = Self.viewer(.viewOnly)
        let requests = video.keyframeRequests
        hub.add(late)
        #expect(video.keyframeRequests == requests + 1) // forced keyframe for the joiner
        let drain = Drain(late)
        video.emitSync(.frame(FakeVideoSource.frame(seq: 1, key: false))) // skipped: not a keyframe
        video.emitSync(.frame(FakeVideoSource.frame(seq: 2, key: true)))
        let got = await drain.take(3)
        guard case .status(let s) = got[0] else { Issue.record("status first: \(got)"); return }
        #expect(s.mode == .viewOnly)
        #expect(s.viewers == 2)
        #expect(s.capture == .capturing)
        guard case .config(let c) = got[1] else { Issue.record("config second: \(got)"); return }
        #expect(c == FakeVideoSource.config)
        guard case .frame(true, _, let p) = got[2] else { Issue.record("keyframe third: \(got)"); return }
        #expect(FakeVideoSource.seq(of: p) == 2)
        #expect(hub.counters(late).skipped == 1)

        // A resize: new config goes to everyone right away.
        let resized = StreamConfig(codec: "avc1.640032", width: 2560, height: 1440, description: Data([1, 2, 3]))
        video.emitSync(.config(resized))
        guard case .config(let c2) = await drain.take(1).first else { Issue.record("config after resize"); return }
        #expect(c2 == resized)
        hub.remove(first)
        hub.remove(late)
    }

    @Test func clientKeyframeRequestsAreRateLimitedAndGateDeltas() async throws {
        let video = FakeVideoSource()
        let hub = Hub(video: video, input: FakeInputSink(), tuning: .init(), logger: Logger(label: "test"))
        let v = Self.viewer()
        hub.add(v)
        #expect(await eventually { hub.isSubscribed })
        video.queue.sync {}
        try await Task.sleep(for: .milliseconds(300)) // past the join-time request
        let before = video.keyframeRequests
        for _ in 0..<10 { hub.viewerRequestedKeyframe(v) }
        #expect(video.keyframeRequests == before + 1)
        #expect(hub.counters(v).needsKeyframe)
        let pending = hub.counters(v).pending
        video.emitSync(.frame(FakeVideoSource.frame(seq: 1, key: false)))
        #expect(hub.counters(v).pending == pending) // delta dropped until the keyframe
        hub.remove(v)
    }

    @Test func staleSubscriptionIsCancelledAndEventsIgnored() async throws {
        let video = FakeVideoSource()
        let hub = Hub(video: video, input: FakeInputSink(), tuning: .init(), logger: Logger(label: "test"))
        let v = Self.viewer()
        hub.add(v)
        hub.remove(v)
        #expect(video.cancels == 1)
        #expect(!hub.isSubscribed)
        // late events of the cancelled subscription do nothing
        video.queue.sync {}
        #expect(hub.viewerCount == 0)
    }
}
