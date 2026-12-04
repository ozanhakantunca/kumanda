import CoreGraphics
import CoreVideo
import Foundation
import KumandaCore
import Testing
@testable import KumandaSystem

@Suite(.enabled(if: videoToolboxResponds, videoToolboxHangs)) struct ScreenVideoSourceTests {
    @Test func reportsPermissionMissingWithoutTouchingScreenCaptureKit() {
        let source = ScreenVideoSource(options: .init(), display: .main, stopGracePeriod: 0.2, permissionPollInterval: 0.05,
                                       screenRecordingGranted: { false })
        let recorder = EventRecorder()
        #expect(source.state == .idle)
        let subscription = source.subscribe { recorder.record($0) }
        #expect(waitUntil { source.state == .permissionMissing })
        #expect(waitUntil { recorder.summary == ["state:idle", "state:permission-missing"] })
        #expect(!source.hasActiveStream)

        // Cancelling the last subscriber stops the retry loop after the grace period.
        subscription.cancel()
        subscription.cancel()
        #expect(waitUntil { source.state == .idle })
    }

    @Test func aNewSubscriberLearnsThePermissionStateFirst() {
        let source = ScreenVideoSource(options: .init(), display: .main, stopGracePeriod: 5, permissionPollInterval: 0.05,
                                       screenRecordingGranted: { false })
        let first = source.subscribe { _ in }
        #expect(waitUntil { source.state == .permissionMissing })
        let recorder = EventRecorder()
        let second = source.subscribe { recorder.record($0) }
        #expect(waitUntil { !recorder.summary.isEmpty })
        #expect(recorder.summary.first == "state:permission-missing")
        first.cancel()
        second.cancel()
    }

    @Test func resubscribingWithinTheGracePeriodKeepsCaptureRunning() {
        let source = ScreenVideoSource(options: .init(), display: .main, stopGracePeriod: 0.4, permissionPollInterval: 0.05,
                                       screenRecordingGranted: { false })
        let first = source.subscribe { _ in }
        #expect(waitUntil { source.state == .permissionMissing })
        first.cancel()
        let second = source.subscribe { _ in } // a page reload
        Thread.sleep(forTimeInterval: 0.8)
        #expect(source.state == .permissionMissing) // not torn down by the first cancel's timer
        second.cancel()
        #expect(waitUntil { source.state == .idle })
    }

    @Test func targetSizeScalesDownKeepingAspectRatioWithEvenDimensions() {
        let native = CGSize(width: 2560, height: 1440)
        #expect(ScreenVideoSource.targetSize(native: native, maxWidth: 0) == (2560, 1440))
        #expect(ScreenVideoSource.targetSize(native: native, maxWidth: 1600) == (1600, 900))
        #expect(ScreenVideoSource.targetSize(native: native, maxWidth: 3000) == (2560, 1440)) // never upscaled
        let odd = ScreenVideoSource.targetSize(native: CGSize(width: 2880, height: 1800), maxWidth: 1001)
        #expect(odd.width % 2 == 0 && odd.height % 2 == 0)
        #expect(odd.width <= 1001)
        #expect(ScreenVideoSource.targetSize(native: CGSize(width: 3, height: 3), maxWidth: 0) == (2, 2))
    }

    private func attachedSource() -> ScreenVideoSource {
        let source = ScreenVideoSource(options: .init(), display: .main, stopGracePeriod: 5, permissionPollInterval: 5,
                                       screenRecordingGranted: { false })
        source.attachForTesting(geometry: DisplayGeometry(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 320, height: 180),
                                                          pixelSize: CGSize(width: 640, height: 360)))
        return source
    }

    @Test func staticScreenKeyframeRequestReencodesTheLastFrameImmediatelyWhenItIsOldEnough() {
        let source = attachedSource()
        let recorder = EventRecorder()
        _ = source.fanOut.add { recorder.record($0) }
        for step in 0..<3 { source.ingestForTesting(SyntheticFrames.nv12(width: 640, height: 360, step: step)) }
        #expect(waitUntil { recorder.frames.count == 3 })
        #expect(recorder.frames.map(\.isKeyframe) == [true, false, false])

        // The screen goes static: no more frames arrive. A request must still produce a keyframe at once.
        settle(0.15) // last frame is now older than 50 ms
        let before = Date()
        source.requestKeyframe()
        #expect(waitUntil(timeout: 2) { recorder.frames.count == 4 })
        #expect(Date().timeIntervalSince(before) < 0.04 + 0.2) // no ~50 ms wait; generous bound for CI jitter
        #expect(recorder.frames[3].isKeyframe)
        #expect(AVCC.isKeyframe(recorder.frames[3].data))
        source.detachForTesting()
    }

    @Test func aFreshFrameCarriesTheKeyframeRequestInsteadOfAReencode() {
        let source = attachedSource()
        // A wide window, so "fresh" does not depend on how fast this machine encodes (CI is slow).
        source.setStaticFrameAgeForTesting(1)
        let recorder = EventRecorder()
        _ = source.fanOut.add { recorder.record($0) }
        source.ingestForTesting(SyntheticFrames.nv12(width: 640, height: 360, step: 0))
        #expect(waitUntil { recorder.frames.count == 1 })

        source.ingestForTesting(SyntheticFrames.nv12(width: 640, height: 360, step: 1))
        source.requestKeyframe()                                              // last frame is still fresh
        source.ingestForTesting(SyntheticFrames.nv12(width: 640, height: 360, step: 2)) // the next real frame takes it
        settle(1.2)                                                            // the deferred re-encode must find nothing to do
        #expect(recorder.frames.map(\.isKeyframe) == [true, false, true])
        source.detachForTesting()
    }

    @Test func aRequestOnAScreenThatWentStaticRightAfterAFrameIsServedAfterAbout50ms() {
        let source = attachedSource()
        let recorder = EventRecorder()
        _ = source.fanOut.add { recorder.record($0) }
        source.ingestForTesting(SyntheticFrames.nv12(width: 640, height: 360, step: 0))
        source.ingestForTesting(SyntheticFrames.nv12(width: 640, height: 360, step: 1))
        source.requestKeyframe()
        #expect(waitUntil(timeout: 2) { recorder.frames.count == 3 })
        #expect(recorder.frames.last?.isKeyframe == true)
        source.detachForTesting()
    }

    @Test func scalingAStillFrameProducesAnNV12BufferOfTheRequestedSize() throws {
        let source = SyntheticFrames.nv12(width: 640, height: 360)
        let scaled = try #require(ScreenVideoSource.scaled(source, to: (320, 180)))
        #expect(CVPixelBufferGetWidth(scaled) == 320)
        #expect(CVPixelBufferGetHeight(scaled) == 180)
        #expect(CVPixelBufferGetPixelFormatType(scaled) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        // The encoder accepts it as a new-size frame: new config + keyframe.
        let collector = FrameCollector()
        let encoder = H264Encoder(settings: .init(bitrate: 2_000_000, frameRate: 30), onFrame: { collector.add($0, $1) })
        encoder.encode(scaled, pts: .zero, captureMicros: 1, forceKeyframe: false)
        encoder.flush()
        #expect(collector.outputs.first?.config?.width == 320)
        #expect(collector.outputs.first?.frame.isKeyframe == true)
        encoder.invalidate()
    }

    @Test func backoffGrowsAndIsCapped() {
        let delays = (1...8).map { ScreenVideoSource.backoff(failures: $0) }
        #expect(delays == [0.5, 1, 2, 4, 8, 15, 15, 15])
    }
}
