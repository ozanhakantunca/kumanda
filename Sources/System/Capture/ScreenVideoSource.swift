import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import KumandaCore
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// The streamed screen as one shared H.264 stream: ScreenCaptureKit (NV12, cursor included) feeding a
/// VideoToolbox encoder, fanned out to every subscriber.
///
/// Threading: all capture callbacks, encoder submission, keyframe requests, resizes and lifecycle
/// transitions run on one serial queue (`queue`, also the SCStream sample handler queue). Encoded frames
/// leave through `VideoFanOut` from the VideoToolbox output thread (an unfair-lock-protected subscriber
/// list, no actor hop); each subscriber's handler runs on its own serial queue.
///
/// Lifecycle: capture starts with the first subscriber and stops `stopGracePeriod` (5 s) after the last
/// one cancels, so a page reload does not restart it. A stopped stream (display sleep, resolution change,
/// ScreenCaptureKit error) is restarted with backoff while someone is subscribed.
public final class ScreenVideoSource: VideoSource, @unchecked Sendable {
    public struct Options: Sendable {
        public var bitrateCap = 8_000_000
        public var frameRate = 30
        public init() {}
    }

    // MARK: Configuration (immutable)

    private let options: Options
    private let display: DisplayProvider
    private let stopGracePeriod: TimeInterval
    private let permissionPollInterval: TimeInterval
    private let screenRecordingGranted: @Sendable () -> Bool

    private let queue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.capture", qos: .userInteractive)
    let fanOut = VideoFanOut() // internal: tests drive it directly

    // MARK: Queue-confined state

    private var desiredRunning = false
    private var starting = false
    /// Bumped by every start attempt and every stop; results of older attempts are discarded.
    private var epoch: UInt64 = 0
    private var stream: SCStream?
    private var streamHandler: StreamHandler?
    private var encoder: H264Encoder?
    private var activeGeometry: DisplayGeometry?
    private var maxWidth = 0
    private var appliedMaxWidth = 0
    private var forceKeyframe = true
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.zero
    private var lastFrameUptime: TimeInterval = 0
    /// A keyframe request re-encodes the last frame once it is this old (no fresh frame to carry it).
    private var staticFrameAge: TimeInterval = 0.05
    private var streamStartedUptime: TimeInterval = 0
    private var failures = 0
    private var stopWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var displayToken: DisplayChangeToken?

    public convenience init(options: Options = .init(), display: DisplayProvider = .main) {
        self.init(options: options, display: display, stopGracePeriod: 5, permissionPollInterval: 2,
                  screenRecordingGranted: { Permissions.isGranted(.screenRecording) })
    }

    init(options: Options, display: DisplayProvider, stopGracePeriod: TimeInterval, permissionPollInterval: TimeInterval,
         screenRecordingGranted: @escaping @Sendable () -> Bool) {
        self.options = options
        self.display = display
        self.stopGracePeriod = stopGracePeriod
        self.permissionPollInterval = permissionPollInterval
        self.screenRecordingGranted = screenRecordingGranted
    }

    deinit {
        stream?.stopCapture { _ in }
    }

    // MARK: VideoSource

    public var state: CaptureState { fanOut.state }

    public func subscribe(_ handler: @escaping @Sendable (VideoEvent) -> Void) -> VideoSubscription {
        let id = fanOut.add(handler)
        queue.async { [self] in subscriberAdded() }
        return FanOutSubscription { [weak self] in
            guard let self else { return }
            let result = self.fanOut.remove(id)
            if result.removed && result.isEmpty {
                self.queue.async { self.lastSubscriberLeft() }
            }
        }
    }

    public func requestKeyframe() {
        queue.async { [self] in requestKeyframeOnQueue() }
    }

    public func setMaxWidth(_ width: Int?) {
        let requested = max(width ?? 0, 0)
        queue.async { [self] in
            guard requested != maxWidth else { return }
            maxWidth = requested
            applyConfiguration()
        }
    }

    /// For tests: whether an SCStream is currently running.
    var hasActiveStream: Bool { queue.sync { stream != nil } }

    /// For tests: behaves as if capture were running at `geometry`, without ScreenCaptureKit. Frames are
    /// then fed through `ingestForTesting`.
    func attachForTesting(geometry: DisplayGeometry) {
        queue.sync {
            desiredRunning = true
            activeGeometry = geometry
            encoder = makeEncoder()
            forceKeyframe = true
            fanOut.setState(.capturing)
        }
    }

    /// For tests: delivers a "captured" frame exactly like the SCK sample handler would.
    func ingestForTesting(_ pixelBuffer: CVPixelBuffer) {
        queue.sync {
            lastPixelBuffer = pixelBuffer
            lastPTS = CMTimeAdd(lastPTS, CMTime(value: 33, timescale: 1000))
            lastFrameUptime = ProcessInfo.processInfo.systemUptime
            submit(pixelBuffer, pts: lastPTS, captureMicros: wallClockMicros())
        }
    }

    /// For tests: how old the last frame must be before a keyframe request re-encodes it.
    func setStaticFrameAgeForTesting(_ age: TimeInterval) {
        queue.sync { staticFrameAge = age }
    }

    /// For tests: stops encoder and capture state.
    func detachForTesting() {
        queue.sync { stopCapture() }
    }

    // MARK: Lifecycle (on queue)

    private func subscriberAdded() {
        stopWork?.cancel()
        stopWork = nil
        if !desiredRunning {
            desiredRunning = true
            failures = 0
            displayToken = display.observeChanges { [weak self] in
                guard let self else { return }
                queue.async { [weak self] in self?.displayReconfigured() }
            }
            attemptStart()
        } else if stream != nil {
            requestKeyframeOnQueue()
        } else if !starting {
            attemptStart() // retrying or waiting for a permission: try right away for the new viewer
        }
    }

    private func lastSubscriberLeft() {
        stopWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, fanOut.subscriberCount == 0 else { return }
            stopCapture()
        }
        stopWork = work
        queue.asyncAfter(deadline: .now() + stopGracePeriod, execute: work)
    }

    private func stopCapture() {
        desiredRunning = false
        starting = false
        epoch &+= 1
        retryWork?.cancel()
        retryWork = nil
        displayToken = nil
        stopStream()
        fanOut.setState(.idle)
        DataPlaneLog.capture.info("capture stopped (no viewers)")
    }

    /// Tears down the SCStream and encoder; does not touch `desiredRunning`.
    private func stopStream() {
        let old = stream
        stream = nil
        streamHandler = nil
        activeGeometry = nil
        lastPixelBuffer = nil
        encoder?.invalidate()
        encoder = nil
        old?.stopCapture { error in
            if let error { DataPlaneLog.capture.debug("stopCapture: \(error.localizedDescription)") }
        }
    }

    private func attemptStart() {
        dispatchPrecondition(condition: .onQueue(queue))
        retryWork?.cancel()
        retryWork = nil
        guard desiredRunning, stream == nil, !starting else { return }

        // Never call a request API: without the grant, only poll the preflight, which cannot prompt.
        guard screenRecordingGranted() else {
            fanOut.setState(.permissionMissing)
            scheduleRetry(after: permissionPollInterval)
            return
        }
        let geometry = display.geometry
        guard geometry.isUsable else {
            DataPlaneLog.capture.notice("no usable display, retrying")
            scheduleRetry(after: failureDelay())
            return
        }

        starting = true
        epoch &+= 1
        let attempt = epoch
        let requestedWidth = maxWidth
        let frameRate = options.frameRate
        if failures == 0 { fanOut.setState(.starting) }

        Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let scDisplay = content.displays.first(where: { $0.displayID == geometry.displayID }) else {
                    throw CaptureError.displayNotFound
                }
                let handler = StreamHandler(owner: self)
                let configuration = Self.makeConfiguration(native: geometry.pixelSize, maxWidth: requestedWidth, frameRate: frameRate)
                let stream = SCStream(filter: SCContentFilter(display: scDisplay, excludingWindows: []),
                                      configuration: configuration, delegate: handler)
                guard let self else { return }
                try stream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: self.queue)
                try await stream.startCapture()
                self.queue.async {
                    self.didStart(stream: stream, handler: handler, geometry: geometry, appliedWidth: requestedWidth, attempt: attempt)
                }
            } catch {
                guard let self else { return }
                self.queue.async { [weak self] in self?.didFailToStart(error, attempt: attempt) }
            }
        }
    }

    private func didStart(stream newStream: SCStream, handler: StreamHandler, geometry: DisplayGeometry, appliedWidth: Int, attempt: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard attempt == epoch, desiredRunning else {
            newStream.stopCapture { _ in } // stopped or superseded while starting
            return
        }
        starting = false
        stream = newStream
        streamHandler = handler
        activeGeometry = geometry
        appliedMaxWidth = appliedWidth
        streamStartedUptime = ProcessInfo.processInfo.systemUptime
        forceKeyframe = true
        lastPixelBuffer = nil
        encoder = makeEncoder()
        fanOut.setState(.capturing)
        DataPlaneLog.capture.info("capture started: \(Int(geometry.pixelSize.width))x\(Int(geometry.pixelSize.height)) px")
        if display.geometry != geometry { // reconfigured while we were starting: its notification came too early
            displayReconfigured()
            return
        }
        if maxWidth != appliedMaxWidth { applyConfiguration() } // changed while we were starting
    }

    private func didFailToStart(_ error: Error, attempt: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard attempt == epoch, desiredRunning else { return }
        starting = false
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.Code.userDeclined.rawValue {
            DataPlaneLog.capture.notice("screen recording declined")
            fanOut.setState(.permissionMissing)
            scheduleRetry(after: permissionPollInterval)
            return
        }
        DataPlaneLog.capture.error("capture start failed: \(nsError.domain) \(nsError.code)")
        scheduleRetry(after: failureDelay())
    }

    fileprivate func streamStopped(_ handler: StreamHandler, error: Error) {
        queue.async { [self] in
            guard handler === streamHandler else { return }
            let nsError = error as NSError
            DataPlaneLog.capture.notice("capture stream stopped: \(nsError.domain) \(nsError.code)")
            stopStream()
            guard desiredRunning else { return }
            scheduleRetry(after: failureDelay())
        }
    }

    /// Counts a failure and returns the backoff before the next attempt: 0.5 s, 1, 2, 4, 8, then 15 s.
    /// A stream that ran for at least 10 s starts the count over.
    private func failureDelay() -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        if streamStartedUptime > 0, now - streamStartedUptime > 10 { failures = 0 }
        streamStartedUptime = 0
        failures += 1
        fanOut.setState(failures >= 3 ? .failed : .starting)
        return Self.backoff(failures: failures)
    }

    static func backoff(failures: Int) -> TimeInterval {
        min(15, 0.5 * pow(2, Double(max(failures - 1, 0))))
    }

    private func scheduleRetry(after delay: TimeInterval) {
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.attemptStart() }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func displayReconfigured() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard desiredRunning, let active = activeGeometry else { return }
        let current = display.geometry
        if current == active { return }
        DataPlaneLog.capture.notice("display reconfigured, restarting capture")
        stopStream()
        failures = 0
        scheduleRetry(after: 0.3) // let the reconfiguration settle
    }

    // MARK: Configuration

    static func targetSize(native: CGSize, maxWidth: Int) -> (width: Int, height: Int) {
        var width = Int(native.width), height = Int(native.height)
        if maxWidth > 0, maxWidth < width {
            height = Int((Double(height) * Double(maxWidth) / Double(width)).rounded())
            width = maxWidth
        }
        return (max(width & ~1, 2), max(height & ~1, 2)) // even dimensions for 4:2:0
    }

    private static func makeConfiguration(native: CGSize, maxWidth: Int, frameRate: Int) -> SCStreamConfiguration {
        let size = targetSize(native: native, maxWidth: maxWidth)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // NV12
        configuration.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(frameRate, 1)))
        configuration.showsCursor = true
        configuration.queueDepth = 4 // one buffer stays retained for keyframe re-encodes
        configuration.scalesToFit = true
        return configuration
    }

    /// Resizes the running stream. The next captured frame arrives at the new size, which makes the
    /// encoder start a new session: a new `.config` and a keyframe go out together.
    private func applyConfiguration() {
        guard let stream, let geometry = activeGeometry else { return } // picked up by didStart otherwise
        appliedMaxWidth = maxWidth
        let configuration = Self.makeConfiguration(native: geometry.pixelSize, maxWidth: maxWidth, frameRate: options.frameRate)
        DataPlaneLog.capture.info("max width -> \(self.maxWidth == 0 ? "native" : String(self.maxWidth)) (\(configuration.width)x\(configuration.height))")
        stream.updateConfiguration(configuration) { error in
            if let error { DataPlaneLog.capture.error("updateConfiguration failed: \((error as NSError).code)") }
        }
        // A static screen may deliver no new frame after the change, which would leave viewers at the old size.
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.resizeStaticFrameIfNeeded() }
    }

    /// If no frame at the requested size has arrived yet, scales the last one (hardware pixel transfer)
    /// and encodes that, so a resize also takes effect while nothing on screen changes.
    private func resizeStaticFrameIfNeeded() {
        guard let source = lastPixelBuffer, encoder != nil, let geometry = activeGeometry else { return }
        let expected = Self.targetSize(native: geometry.pixelSize, maxWidth: maxWidth)
        guard CVPixelBufferGetWidth(source) != expected.width || CVPixelBufferGetHeight(source) != expected.height,
              let scaled = Self.scaled(source, to: expected) else { return }
        lastPixelBuffer = scaled
        lastPTS = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000))
        lastFrameUptime = ProcessInfo.processInfo.systemUptime
        submit(scaled, pts: lastPTS, captureMicros: wallClockMicros())
    }

    static func scaled(_ source: CVPixelBuffer, to size: (width: Int, height: Int)) -> CVPixelBuffer? {
        var destination: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        guard CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attributes as CFDictionary, &destination) == kCVReturnSuccess, let destination else { return nil }
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session else { return nil }
        defer { VTPixelTransferSessionInvalidate(session) }
        guard VTPixelTransferSessionTransferImage(session, from: source, to: destination) == noErr else { return nil }
        return destination
    }

    private func makeEncoder() -> H264Encoder {
        let fanOut = fanOut
        return H264Encoder(
            settings: .init(bitrate: options.bitrateCap, frameRate: options.frameRate),
            onFrame: { frame, config in fanOut.publish(frame, config: config) },
            onKeyframeLost: { [weak self] in
                // Rate control dropped the keyframe: ask again shortly (not in a tight loop).
                guard let self else { return }
                queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.requestKeyframeOnQueue() }
            })
    }

    // MARK: Frames (on queue)

    fileprivate func handleSample(_ sampleBuffer: CMSampleBuffer, from handler: StreamHandler) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard handler === streamHandler, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int, SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return } // idle / blank / suspended frames carry no new picture

        let displayTime = (info[.displayTime] as? UInt64) ?? mach_absolute_time()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        lastPixelBuffer = pixelBuffer
        lastPTS = pts
        lastFrameUptime = ProcessInfo.processInfo.systemUptime
        submit(pixelBuffer, pts: pts, captureMicros: machTimeToWallMicros(displayTime))
    }

    private func submit(_ pixelBuffer: CVPixelBuffer, pts: CMTime, captureMicros: UInt64) {
        guard let encoder else { return }
        if encoder.encode(pixelBuffer, pts: pts, captureMicros: captureMicros, forceKeyframe: forceKeyframe) {
            forceKeyframe = false
        }
    }

    // MARK: Keyframes (on queue)

    /// The next encoded frame becomes a keyframe. If the screen is static (no new frame to carry the
    /// request), the last pixel buffer is re-encoded: at once when it is older than ~50 ms, otherwise
    /// when 50 ms have passed since it arrived and no fresh frame took the request.
    private func requestKeyframeOnQueue() {
        dispatchPrecondition(condition: .onQueue(queue))
        forceKeyframe = true
        guard encoder != nil, lastPixelBuffer != nil else { return } // the first captured frame carries it
        let age = ProcessInfo.processInfo.systemUptime - lastFrameUptime
        if age >= staticFrameAge {
            reencodeLastFrame()
        } else {
            queue.asyncAfter(deadline: .now() + (staticFrameAge - age)) { [weak self] in self?.reencodeLastFrame() }
        }
    }

    private func reencodeLastFrame() {
        guard forceKeyframe, let pixelBuffer = lastPixelBuffer, encoder != nil, let geometry = activeGeometry else { return }
        // A buffer from before a resize would rebuild the encoder at the old size; wait for a new frame instead.
        let expected = Self.targetSize(native: geometry.pixelSize, maxWidth: maxWidth)
        guard CVPixelBufferGetWidth(pixelBuffer) == expected.width, CVPixelBufferGetHeight(pixelBuffer) == expected.height else { return }
        lastPTS = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000)) // strictly increasing
        submit(pixelBuffer, pts: lastPTS, captureMicros: wallClockMicros())
    }

    // MARK: Errors and callbacks

    private enum CaptureError: Error { case displayNotFound }

    /// SCStream output and delegate. Holds the owner weakly; the stream is owned by the source.
    fileprivate final class StreamHandler: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        private weak var owner: ScreenVideoSource?

        init(owner: ScreenVideoSource?) { self.owner = owner }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen else { return }
            owner?.handleSample(sampleBuffer, from: self)
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            owner?.streamStopped(self, error: error)
        }
    }
}
