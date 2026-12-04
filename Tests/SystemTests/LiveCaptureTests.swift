import Foundation
import KumandaCore
import Testing
@testable import KumandaSystem

/// Captures the real main display. Needs the Screen Recording grant, so it only runs when
/// `KUMANDA_LIVE_CAPTURE=1`:
///
///     KUMANDA_LIVE_CAPTURE=1 swift test --scratch-path .build-d --filter LiveCaptureTests
///
/// Never asserts on posted input (Accessibility is not required here).
@Suite(.serialized) struct LiveCaptureTests {
    static let enabled = ProcessInfo.processInfo.environment["KUMANDA_LIVE_CAPTURE"] == "1"

    @Test(.enabled(if: LiveCaptureTests.enabled, "set KUMANDA_LIVE_CAPTURE=1 to capture the real screen"))
    func streamsKeyframeFirstThenFramesAndStopsAfterTheGracePeriod() throws {
        let source = ScreenVideoSource(options: .init(), display: .main, stopGracePeriod: 0.5, permissionPollInterval: 2,
                                       screenRecordingGranted: { Permissions.isGranted(.screenRecording) })
        try #require(Permissions.isGranted(.screenRecording), "Screen Recording is not granted to this process")
        let recorder = EventRecorder()
        let subscription = source.subscribe { recorder.record($0) }

        #expect(waitUntil(timeout: 10) { recorder.frames.count >= 1 })
        // A static desktop delivers few frames of its own; keyframe requests re-encode the last one.
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval: 0.8)
            source.requestKeyframe()
        }
        Thread.sleep(forTimeInterval: 0.5)
        let summary = recorder.summary

        // Order: state(s), config, then a keyframe before any other frame.
        #expect(recorder.events.contains { if case .state(.capturing) = $0 { true } else { false } })
        let firstFrameIndex = try #require(summary.firstIndex { $0 == "key" || $0 == "frame" })
        #expect(summary[firstFrameIndex] == "key")
        let firstConfigIndex = try #require(summary.firstIndex { $0.hasPrefix("config:") })
        #expect(firstConfigIndex < firstFrameIndex)
        #expect(summary.prefix(1) == ["state:idle"] || summary.prefix(1) == ["state:starting"] || summary.prefix(1) == ["state:capturing"])

        let frames = recorder.frames
        #expect(frames.count >= 3)
        #expect(frames.filter(\.isKeyframe).count >= 2) // the first one and at least one requested
        #expect(frames.allSatisfy { AVCC.isValid($0.data) && AVCC.isKeyframe($0.data) == $0.isKeyframe })

        let config = try #require(recorder.configs.first)
        let record = try #require(H264.parseAVCC(config.description))
        #expect(H264.codecString(sps: record.sps[0]) == config.codec)
        #expect(config.codec.hasPrefix("avc1.64"))
        let geometry = DisplayProvider.main.geometry
        #expect(config.width == Int(geometry.pixelSize.width) & ~1)
        #expect(config.height == Int(geometry.pixelSize.height) & ~1)
        #expect(source.state == .capturing)
        #expect(source.hasActiveStream)

        // A second viewer joining a (probably static) screen still gets config + keyframe promptly.
        let late = EventRecorder()
        let lateSubscription = source.subscribe { late.record($0) }
        #expect(waitUntil(timeout: 2) { late.frames.first?.isKeyframe == true })
        #expect(Array(late.summary.prefix(3)) == ["state:capturing", "config:\(config.width)x\(config.height)", "key"])
        lateSubscription.cancel()

        // Scaling down: a new config arrives before the next keyframe.
        let configsBefore = recorder.configs.count
        source.setMaxWidth(640)
        #expect(waitUntil(timeout: 5) {
            source.requestKeyframe()
            return recorder.configs.count > configsBefore
        })
        let scaled = try #require(recorder.configs.last)
        #expect(scaled.width <= 640)
        #expect(scaled.width * config.height / config.width - scaled.height <= 2) // aspect ratio kept
        let afterScaleSummary = recorder.summary
        let scaledConfigIndex = try #require(afterScaleSummary.lastIndex { $0.hasPrefix("config:") })
        #expect(afterScaleSummary.dropFirst(scaledConfigIndex + 1).first(where: { $0 == "key" || $0 == "frame" }) == "key")
        source.setMaxWidth(nil)

        // Cancel: capture continues during the grace period and stops after it.
        subscription.cancel()
        #expect(source.hasActiveStream)
        #expect(waitUntil(timeout: 5) { source.state == .idle })
        #expect(!source.hasActiveStream)

        // The next subscriber restarts it.
        let again = EventRecorder()
        let secondRun = source.subscribe { again.record($0) }
        #expect(waitUntil(timeout: 10) { again.frames.first?.isKeyframe == true })
        secondRun.cancel()
        #expect(waitUntil(timeout: 5) { source.state == .idle })
    }
}
