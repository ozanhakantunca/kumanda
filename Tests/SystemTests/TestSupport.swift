import CoreVideo
import Foundation
import KumandaCore
import os
import Testing
import VideoToolbox
@testable import KumandaSystem

/// Whether creating a VideoToolbox H.264 session returns within 20 seconds on this machine.
///
/// On headless macOS 26 CI machines `VTCompressionSessionCreate` can block forever: it looks up camera
/// devices through CoreMediaIO, whose XPC request never gets a reply there. Concurrent tests then wait on
/// the same `dispatch_once` and the whole test process freezes. Tests that need a real encoder are
/// skipped instead. The probe runs once, on its own thread, so a stuck call blocks nothing else.
let videoToolboxResponds: Bool = {
    let done = DispatchSemaphore(value: 0)
    let probe = Thread {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 64, height: 64, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if status == noErr, let session { VTCompressionSessionInvalidate(session) }
        done.signal()
    }
    probe.name = "kumanda.videotoolbox-probe"
    probe.start()
    return done.wait(timeout: .now() + 20) == .success
}()

let videoToolboxHangs: Comment = "VTCompressionSessionCreate does not return on this machine (headless CI)"

enum SyntheticFrames {
    /// A NV12 (`420v`) pixel buffer with a diagonal gradient and a block that moves with `step`.
    static func nv12(width: Int, height: Int, step: Int = 0) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &buffer)
        precondition(status == kCVReturnSuccess && buffer != nil, "CVPixelBufferCreate failed: \(status)")
        let pixelBuffer = buffer!
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let blockX = (step * 16) % max(width - 64, 1)
        for row in 0..<height {
            for column in 0..<width {
                var value = UInt8(truncatingIfNeeded: 16 + (row + column) * 200 / (width + height))
                if column >= blockX, column < blockX + 64, row >= height / 3, row < height / 3 + 64 { value = 235 }
                yBase[row * yStride + column] = value
            }
        }
        let cBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        for row in 0..<(height / 2) {
            for column in 0..<(width / 2) {
                cBase[row * cStride + column * 2] = UInt8(truncatingIfNeeded: 96 + column * 64 / max(width / 2, 1))
                cBase[row * cStride + column * 2 + 1] = UInt8(truncatingIfNeeded: 96 + row * 64 / max(height / 2, 1))
            }
        }
        return pixelBuffer
    }
}

/// Thread-safe recorder for encoder output.
final class FrameCollector: @unchecked Sendable {
    struct Output { let frame: EncodedFrame; let config: StreamConfig? }
    private let lock = OSAllocatedUnfairLock(initialState: [Output]())
    var outputs: [Output] { lock.withLock { $0 } }
    func add(_ frame: EncodedFrame, _ config: StreamConfig?) { lock.withLock { $0.append(Output(frame: frame, config: config)) } }
}

/// Thread-safe recorder for the events a subscriber handler sees.
final class EventRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [VideoEvent]())
    var events: [VideoEvent] { lock.withLock { $0 } }
    func record(_ event: VideoEvent) { lock.withLock { $0.append(event) } }

    /// A compact description of the sequence: "state:idle", "config:640x360", "key", "frame".
    var summary: [String] {
        events.map { event in
            switch event {
            case let .state(state): "state:\(state.rawValue)"
            case let .config(config): "config:\(config.width)x\(config.height)"
            case let .frame(frame): frame.isKeyframe ? "key" : "frame"
            }
        }
    }
    var frames: [EncodedFrame] { events.compactMap { if case let .frame(frame) = $0 { frame } else { nil } } }
    var configs: [StreamConfig] { events.compactMap { if case let .config(config) = $0 { config } else { nil } } }
}

/// Polls `condition` until it holds or `timeout` passes. Returns whether it held.
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// Lets queued work settle (e.g. events handed to subscriber queues).
func settle(_ seconds: TimeInterval = 0.1) { Thread.sleep(forTimeInterval: seconds) }

func makeEncodedFrame(key: Bool, size: Int = 8) -> EncodedFrame {
    EncodedFrame(data: Data(repeating: key ? 0x65 : 0x41, count: size), isKeyframe: key, captureMicros: 1)
}
