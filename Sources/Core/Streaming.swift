import Foundation

// Shared streaming contracts between KumandaSystem (producers) and KumandaServer (consumer).
// The seams between capture, encoding, input and the server. See docs/ARCHITECTURE.md.

/// Decoder configuration for WebCodecs `VideoDecoder.configure`.
public struct StreamConfig: Sendable, Equatable {
    /// e.g. "avc1.640032", derived from the SPS.
    public let codec: String
    public let width: Int
    public let height: Int
    /// avcC record (AVCDecoderConfigurationRecord).
    public let description: Data

    public init(codec: String, width: Int, height: Int, description: Data) {
        self.codec = codec
        self.width = width
        self.height = height
        self.description = description
    }
}

/// One encoded H.264 access unit in AVCC form (4-byte big-endian length-prefixed NAL units).
public struct EncodedFrame: Sendable {
    public let data: Data
    public let isKeyframe: Bool
    /// Wall clock capture time, µs since the Unix epoch.
    public let captureMicros: UInt64

    public init(data: Data, isKeyframe: Bool, captureMicros: UInt64) {
        self.data = data
        self.isKeyframe = isKeyframe
        self.captureMicros = captureMicros
    }
}

public enum CaptureState: String, Sendable, Equatable {
    /// No subscribers; nothing is captured.
    case idle
    case starting
    case capturing
    /// Screen Recording is not granted to this app.
    case permissionMissing = "permission-missing"
    case failed
}

public enum VideoEvent: Sendable {
    /// Sent to a new subscriber first (when known) and again whenever the encoder is reconfigured.
    case config(StreamConfig)
    case frame(EncodedFrame)
    case state(CaptureState)
}

public protocol VideoSubscription: AnyObject, Sendable {
    /// Idempotent. The last cancelled subscription stops capture.
    func cancel()
}

/// One shared H.264 stream for all viewers. Thread-safe. Capture runs only while someone is subscribed.
public protocol VideoSource: AnyObject, Sendable {
    /// Starts capture if needed and forces a keyframe. `handler` is called on a private serial queue,
    /// in order: `.state`, then `.config` when known, then frames beginning with a keyframe.
    /// The handler must return quickly (enqueue, don't block).
    func subscribe(_ handler: @escaping @Sendable (VideoEvent) -> Void) -> VideoSubscription
    /// Next frame becomes a keyframe; if the screen is static, the last frame is re-encoded as one.
    func requestKeyframe()
    /// Scale the stream down to at most this width (aspect preserved); nil = native. Last caller wins.
    func setMaxWidth(_ width: Int?)
    var state: CaptureState { get }
}

/// Input from a viewer, already decoded from the wire. Coordinates are normalized to 0...65535 over the
/// streamed display; `buttons` uses the DOM `MouseEvent.buttons` mask (1 left, 2 right, 4 middle).
public enum InputEvent: Sendable, Equatable {
    case pointer(x: UInt16, y: UInt16, buttons: UInt8)
    /// Pixels, DOM sign convention (+dy scrolls down).
    case wheel(dx: Int16, dy: Int16)
    /// `code` is DOM `KeyboardEvent.code`; map it with `KeyCodeMap`.
    case key(code: String, down: Bool, modifiers: KeyModifiers)
    /// Text typed as characters (soft keyboards, IME, "send text"). Never log its content.
    case text(String)
}

public protocol InputSink: AnyObject, Sendable {
    /// Called on the server's input queue, in arrival order per viewer.
    func handle(_ event: InputEvent)
    /// False when the app lacks Accessibility (PostEvent); events are then dropped.
    var isAvailable: Bool { get }
}

