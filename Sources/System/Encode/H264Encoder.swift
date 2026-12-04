import CoreMedia
import CoreVideo
import Foundation
import KumandaCore
import VideoToolbox

/// VideoToolbox H.264 encoder for the screen stream: High profile, AutoLevel, real time, no frame
/// reordering, low-latency rate control, bitrate capped, effectively infinite GOP (keyframes only on
/// demand, at start and when the picture size changes).
///
/// Threading: `encode`, `flush` and `invalidate` must be called from one serial context (the source's
/// queue). `onFrame` is called on a VideoToolbox thread, in output order; it must not block.
final class H264Encoder: @unchecked Sendable {
    struct Settings: Sendable {
        var bitrate: Int
        var frameRate: Int
        /// Hardware is required first; if the session cannot be created, a software session is tried.
        var requireHardware = true
    }

    /// Output of one encoded frame. `config` is set on keyframes only.
    typealias FrameHandler = @Sendable (EncodedFrame, StreamConfig?) -> Void

    private let settings: Settings
    private let onFrame: FrameHandler
    /// Called when VideoToolbox dropped a frame that carried a forced keyframe, so the owner can ask again.
    private let onKeyframeLost: @Sendable () -> Void

    private var session: VTCompressionSession?
    private var sessionSize = (width: 0, height: 0)

    init(settings: Settings, onFrame: @escaping FrameHandler, onKeyframeLost: @escaping @Sendable () -> Void = {}) {
        self.settings = settings
        self.onFrame = onFrame
        self.onKeyframeLost = onKeyframeLost
    }

    deinit { invalidate() }

    /// Picture size of the current session, 0x0 before the first frame.
    var currentSize: (width: Int, height: Int) { sessionSize }

    /// Submits one frame. A new session (first frame, size change, after an invalid-session error) always
    /// starts with a keyframe. Returns false if the frame could not be submitted.
    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, captureMicros: UInt64, forceKeyframe: Bool) -> Bool {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var key = forceKeyframe
        if session == nil || sessionSize.width != width || sessionSize.height != height {
            guard makeSession(width: width, height: height) else { return false }
            key = true
        }
        guard let session else { return false }

        let properties: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let onFrame = onFrame
        let onKeyframeLost = onKeyframeLost
        let carriesKeyframe = key
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: properties, infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr else {
                DataPlaneLog.encoder.error("encode failed: \(status)")
                if carriesKeyframe { onKeyframeLost() }
                return
            }
            guard let sampleBuffer else { // dropped by rate control
                if carriesKeyframe { onKeyframeLost() }
                return
            }
            guard let (frame, config) = Self.makeFrame(sampleBuffer, captureMicros: captureMicros, width: width, height: height) else {
                DataPlaneLog.encoder.error("could not read an encoded sample")
                if carriesKeyframe { onKeyframeLost() }
                return
            }
            onFrame(frame, config)
        }
        if status != noErr {
            DataPlaneLog.encoder.error("VTCompressionSessionEncodeFrame failed: \(status)")
            if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
                destroySession()
            }
            return false
        }
        return true
    }

    /// Blocks until every submitted frame has been delivered to `onFrame`.
    func flush() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    /// Delivers pending frames and releases the session.
    func invalidate() {
        destroySession()
    }

    // MARK: Session

    private func destroySession() {
        if let old = session {
            VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(old)
        }
        session = nil
        sessionSize = (0, 0)
    }

    private func makeSession(width: Int, height: Int) -> Bool {
        destroySession()
        guard let created = createSession(width: width, height: height, hardware: settings.requireHardware)
                ?? (settings.requireHardware ? createSession(width: width, height: height, hardware: false) : nil)
        else { return false }
        session = created
        sessionSize = (width, height)
        return true
    }

    private func createSession(width: Int, height: Int, hardware: Bool) -> VTCompressionSession? {
        var spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        if hardware { spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true }
        let sourceAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let session = created else {
            DataPlaneLog.encoder.error("VTCompressionSessionCreate failed (hardware=\(hardware)): \(status)")
            return nil
        }
        func set(_ key: CFString, _ value: CFTypeRef, _ name: String) {
            let result = VTSessionSetProperty(session, key: key, value: value)
            if result != noErr { DataPlaneLog.encoder.debug("VideoToolbox property \(name) rejected: \(result)") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue, "RealTime")
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel, "ProfileLevel")
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, "AllowFrameReordering")
        set(kVTCompressionPropertyKey_AverageBitRate, settings.bitrate as CFNumber, "AverageBitRate")
        // Hard cap: bytes per 1 s window. Low-latency rate control may ignore it.
        set(kVTCompressionPropertyKey_DataRateLimits, [settings.bitrate / 8, 1] as CFArray, "DataRateLimits")
        set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.frameRate as CFNumber, "ExpectedFrameRate")
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (settings.frameRate * 3600) as CFNumber, "MaxKeyFrameInterval")
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 3600 as CFNumber, "MaxKeyFrameIntervalDuration")
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, "ColorPrimaries")
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, "TransferFunction")
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, "YCbCrMatrix")
        VTCompressionSessionPrepareToEncodeFrames(session)
        DataPlaneLog.encoder.info("encoder session \(width)x\(height), \(self.settings.bitrate / 1000) kbps, hardware required: \(hardware)")
        return session
    }

    // MARK: Output

    private static func makeFrame(_ sampleBuffer: CMSampleBuffer, captureMicros: UInt64, width: Int, height: Int) -> (EncodedFrame, StreamConfig?)? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }
        let length = CMBlockBufferGetDataLength(block)
        var payload = Data(count: length)
        let copied = payload.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard length > 0, copied == kCMBlockBufferNoErr else { return nil }

        var config: StreamConfig?
        if isKeyframe {
            guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let built = makeConfig(from: description, width: width, height: height) else { return nil }
            config = built
        }
        return (EncodedFrame(data: payload, isKeyframe: isKeyframe, captureMicros: captureMicros), config)
    }

    /// SPS/PPS from the format description, turned into the codec string and avcC by the pure Core helpers.
    static func makeConfig(from description: CMFormatDescription, width: Int, height: Int) -> StreamConfig? {
        var count = 0
        var nalHeaderLength: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLength)
        guard status == noErr, count >= 2 else { return nil }
        var sps: [Data] = []
        var pps: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                description, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer, size > 0 else { return nil }
            let unit = Data(bytes: pointer, count: size)
            switch unit[0] & 0x1F {
            case H264.spsNALType: sps.append(unit)
            case H264.ppsNALType: pps.append(unit)
            default: break
            }
        }
        guard let avcC = H264.makeAVCC(sps: sps, pps: pps, nalLengthSize: Int(nalHeaderLength)),
              let codec = H264.codecString(sps: sps[0]) else { return nil }
        return StreamConfig(codec: codec, width: width, height: height, description: avcC)
    }
}
