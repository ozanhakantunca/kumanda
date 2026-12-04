import Foundation
import KumandaCore
import Testing
@testable import KumandaSystem

@Suite struct VideoFanOutTests {
    private func config(_ width: Int, _ height: Int = 100) -> StreamConfig {
        StreamConfig(codec: "avc1.640028", width: width, height: height, description: Data([1, 2, 3, 4]))
    }

    @Test func newSubscriberGetsStateThenConfigThenFramesFromTheFirstKeyframe() {
        let fanOut = VideoFanOut()
        fanOut.setState(.capturing)
        fanOut.publish(makeEncodedFrame(key: true), config: config(640))

        let recorder = EventRecorder()
        _ = fanOut.add { recorder.record($0) }
        fanOut.publish(makeEncodedFrame(key: false), config: nil)   // delta frame before the keyframe: skipped
        fanOut.publish(makeEncodedFrame(key: false), config: nil)
        fanOut.publish(makeEncodedFrame(key: true), config: config(640)) // same config: not repeated
        fanOut.publish(makeEncodedFrame(key: false), config: nil)
        settle()
        #expect(recorder.summary == ["state:capturing", "config:640x100", "key", "frame"])
    }

    @Test func subscriberBeforeAnyConfigGetsOnlyState() {
        let fanOut = VideoFanOut()
        let recorder = EventRecorder()
        _ = fanOut.add { recorder.record($0) }
        fanOut.publish(makeEncodedFrame(key: false), config: nil)
        settle()
        #expect(recorder.summary == ["state:idle"])
        fanOut.publish(makeEncodedFrame(key: true), config: config(640))
        settle()
        #expect(recorder.summary == ["state:idle", "config:640x100", "key"])
    }

    @Test func configChangeIsBroadcastBeforeTheKeyframe() {
        let fanOut = VideoFanOut()
        let a = EventRecorder(), b = EventRecorder()
        _ = fanOut.add { a.record($0) }
        fanOut.publish(makeEncodedFrame(key: true), config: config(640))
        _ = fanOut.add { b.record($0) }
        fanOut.publish(makeEncodedFrame(key: true), config: config(320))
        fanOut.publish(makeEncodedFrame(key: false), config: nil)
        settle()
        #expect(a.summary == ["state:idle", "config:640x100", "key", "config:320x100", "key", "frame"])
        #expect(b.summary == ["state:idle", "config:640x100", "config:320x100", "key", "frame"])
        #expect(fanOut.config?.width == 320)
    }

    @Test func stateChangesAreBroadcastOnceAndOnlyWhenTheyChange() {
        let fanOut = VideoFanOut()
        let recorder = EventRecorder()
        _ = fanOut.add { recorder.record($0) }
        fanOut.setState(.starting)
        fanOut.setState(.starting)
        fanOut.setState(.capturing)
        fanOut.setState(.permissionMissing)
        settle()
        #expect(recorder.summary == ["state:idle", "state:starting", "state:capturing", "state:permission-missing"])
        #expect(fanOut.state == .permissionMissing)
    }

    @Test func removeReportsTheLastSubscriberAndStopsDelivery() {
        let fanOut = VideoFanOut()
        let recorder = EventRecorder()
        let first = fanOut.add { recorder.record($0) }
        let second = fanOut.add { _ in }
        #expect(fanOut.subscriberCount == 2)
        #expect(fanOut.remove(first) == (removed: true, isEmpty: false))
        #expect(fanOut.remove(first) == (removed: false, isEmpty: false))
        #expect(fanOut.remove(second) == (removed: true, isEmpty: true))
        settle()
        let before = recorder.events.count
        fanOut.publish(makeEncodedFrame(key: true), config: config(640))
        settle()
        #expect(recorder.events.count == before)
    }

    @Test func subscriptionCancelIsIdempotent() {
        let calls = LockedCounter()
        let subscription = FanOutSubscription { calls.increment() }
        subscription.cancel()
        subscription.cancel()
        #expect(calls.value == 1)
    }

    @Test func eachSubscriberSeesEventsInOrderOnItsOwnQueue() {
        let fanOut = VideoFanOut()
        let recorders = (0..<3).map { _ in EventRecorder() }
        for recorder in recorders { _ = fanOut.add { recorder.record($0) } }
        fanOut.publish(makeEncodedFrame(key: true), config: config(640))
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            for _ in 0..<50 { fanOut.publish(makeEncodedFrame(key: false, size: worker + 1), config: nil) }
        }
        #expect(waitUntil { recorders.allSatisfy { $0.frames.count == 201 } })
        let sizes = recorders.map { $0.frames.map(\.data.count) }
        #expect(sizes[0] == sizes[1] && sizes[1] == sizes[2]) // identical order for every subscriber
        #expect(recorders.allSatisfy { $0.summary.prefix(3) == ["state:idle", "config:640x100", "key"] })
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
