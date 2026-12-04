import CoreMedia
import Foundation
import KumandaCore
import Testing
@testable import KumandaSystem

/// Drives the real VideoToolbox encoder with synthetic NV12 buffers; no Screen Recording needed.
@Suite(.enabled(if: videoToolboxResponds, videoToolboxHangs)) struct H264EncoderTests {
    private func makeEncoder(_ collector: FrameCollector) -> H264Encoder {
        H264Encoder(settings: .init(bitrate: 4_000_000, frameRate: 30),
                    onFrame: { frame, config in collector.add(frame, config) })
    }

    private func pts(_ index: Int) -> CMTime { CMTime(value: CMTimeValue(index * 33), timescale: 1000) }

    private func encode(_ encoder: H264Encoder, width: Int, height: Int, frames: Range<Int>, firstIndex: Int = 0, force: Bool = false) {
        for index in frames {
            let buffer = SyntheticFrames.nv12(width: width, height: height, step: index)
            #expect(encoder.encode(buffer, pts: pts(firstIndex + index), captureMicros: UInt64(index), forceKeyframe: force && index == frames.lowerBound))
        }
        encoder.flush()
    }

    @Test func firstOutputIsAKeyframeWithConfig() throws {
        let collector = FrameCollector()
        let encoder = makeEncoder(collector)
        encode(encoder, width: 640, height: 360, frames: 0..<1)
        let first = try #require(collector.outputs.first)
        #expect(first.frame.isKeyframe)
        let config = try #require(first.config)
        #expect(config.width == 640)
        #expect(config.height == 360)
        #expect(config.codec.hasPrefix("avc1.64")) // High profile
        #expect(first.frame.captureMicros == 0)
        encoder.invalidate()
    }

    @Test func framesAreValidAVCCAndKeyframeFlagMatchesTheBitstream() throws {
        let collector = FrameCollector()
        let encoder = makeEncoder(collector)
        encode(encoder, width: 640, height: 360, frames: 0..<8)
        let outputs = collector.outputs
        #expect(outputs.count == 8)
        for output in outputs {
            #expect(AVCC.isValid(output.frame.data))
            #expect(AVCC.isKeyframe(output.frame.data) == output.frame.isKeyframe)
        }
        #expect(outputs.first?.frame.isKeyframe == true)
        // Infinite GOP: nothing but the first frame is a keyframe, and only keyframes carry a config.
        #expect(outputs.dropFirst().allSatisfy { !$0.frame.isKeyframe && $0.config == nil })
        encoder.invalidate()
    }

    @Test func configIsDerivedFromTheSPS() throws {
        let collector = FrameCollector()
        let encoder = makeEncoder(collector)
        encode(encoder, width: 640, height: 360, frames: 0..<1)
        let config = try #require(collector.outputs.first?.config)
        let record = try #require(H264.parseAVCC(config.description))
        #expect(record.sps.count == 1)
        #expect(record.pps.count == 1)
        #expect(record.nalLengthSize == 4)
        #expect(H264.codecString(sps: record.sps[0]) == config.codec)
        #expect(H264.codecString(avcC: config.description) == config.codec)
        // The record is byte-identical to what the pure builder makes from the same parameter sets.
        #expect(H264.makeAVCC(sps: record.sps, pps: record.pps) == config.description)
        encoder.invalidate()
    }

    @Test func forcedKeyframeProducesAKeyframe() throws {
        let collector = FrameCollector()
        let encoder = makeEncoder(collector)
        encode(encoder, width: 640, height: 360, frames: 0..<4)
        encode(encoder, width: 640, height: 360, frames: 4..<5, force: true)
        encode(encoder, width: 640, height: 360, frames: 5..<7)
        let outputs = collector.outputs
        #expect(outputs.count == 7)
        #expect(outputs[4].frame.isKeyframe)
        #expect(AVCC.isKeyframe(outputs[4].frame.data))
        #expect(outputs[4].config != nil)
        #expect(!outputs[5].frame.isKeyframe)
        encoder.invalidate()
    }

    @Test func changingSizeStartsANewSessionWithANewConfigAndAKeyframe() throws {
        let collector = FrameCollector()
        let encoder = makeEncoder(collector)
        encode(encoder, width: 640, height: 360, frames: 0..<3)
        encode(encoder, width: 480, height: 270, frames: 3..<6, firstIndex: 0)
        let outputs = collector.outputs
        #expect(outputs.count == 6)
        let resized = outputs[3]
        #expect(resized.frame.isKeyframe)
        let config = try #require(resized.config)
        #expect(config.width == 480)
        #expect(config.height == 270)
        #expect(config != outputs[0].config)
        #expect(!outputs[4].frame.isKeyframe)
        #expect(encoder.currentSize == (480, 270))
        encoder.invalidate()
    }

    @Test func invalidateIsIdempotentAndASessionRestartsOnDemand() throws {
        let collector = FrameCollector()
        let encoder = makeEncoder(collector)
        encode(encoder, width: 640, height: 360, frames: 0..<2)
        encoder.invalidate()
        encoder.invalidate()
        #expect(encoder.currentSize == (0, 0))
        encode(encoder, width: 640, height: 360, frames: 2..<3)
        #expect(collector.outputs.count == 3)
        #expect(collector.outputs[2].frame.isKeyframe)
        encoder.invalidate()
    }

    @Test func encoderThroughTheFanOutOrdersConfigBeforeKeyframes() throws {
        let fanOut = VideoFanOut()
        let encoder = H264Encoder(settings: .init(bitrate: 4_000_000, frameRate: 30),
                                  onFrame: { frame, config in fanOut.publish(frame, config: config) })
        let recorder = EventRecorder()
        _ = fanOut.add { recorder.record($0) }
        encode(encoder, width: 640, height: 360, frames: 0..<2)
        encode(encoder, width: 480, height: 270, frames: 2..<4)
        #expect(waitUntil { recorder.frames.count == 4 })
        #expect(recorder.summary == ["state:idle", "config:640x360", "key", "frame", "config:480x270", "key", "frame"])
        encoder.invalidate()
    }
}
