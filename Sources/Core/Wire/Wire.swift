import Foundation

// Wire protocol between KumandaServer and the web client
// (see docs/ARCHITECTURE.md, "Wire protocol"). Pure encode/decode, no I/O.
//
// Every message is one binary WebSocket message. The first byte is the type, integers are big-endian,
// pointer coordinates are normalized 0...65535 over the streamed display.

/// Message type bytes.
public enum WireType {
    // server -> client
    public static let config: UInt8 = 0x01
    public static let frame: UInt8 = 0x02
    public static let status: UInt8 = 0x10
    public static let pong: UInt8 = 0x42

    // client -> server
    public static let pointer: UInt8 = 0x20
    public static let wheel: UInt8 = 0x21
    public static let key: UInt8 = 0x22
    public static let text: UInt8 = 0x23
    public static let keyframeRequest: UInt8 = 0x30
    public static let setMaxWidth: UInt8 = 0x31
    public static let stats: UInt8 = 0x40
    public static let ping: UInt8 = 0x41

    /// `0x02` flags bit 0.
    public static let frameFlagKeyframe: UInt8 = 0x01
    /// `0x22` flags bit 0.
    public static let keyFlagDown: UInt8 = 0x01
}

/// WebSocket close codes used by the server.
public enum WireCloseCode {
    /// The link expired or was revoked. The client shows a final message and does not retry.
    public static let linkInvalid: UInt16 = 4001
    /// Forbidden (identity no longer allowed). Final, no retry.
    public static let forbidden: UInt16 = 4003
    /// The server is stopping. The client reconnects with backoff.
    public static let goingAway: UInt16 = 1001
}

public enum WireLimits {
    /// `0x23` text payload cap (UTF-8 bytes).
    public static let maxTextBytes = 4096
    /// `0x22` code length cap. DOM `KeyboardEvent.code` values are short ASCII identifiers.
    public static let maxKeyCodeBytes = 64
    /// Size of the `0x02` header: type, flags, u64 captureMicros.
    public static let frameHeaderBytes = 10
}

public enum WireError: Error, Equatable, Sendable {
    case empty
    case unknownType(UInt8)
    /// The message is shorter than its layout requires.
    case truncated(type: UInt8)
    case invalidUTF8(type: UInt8)
    case invalidKeyCode
    case textTooLong(bytes: Int)
    case invalidJSON(type: UInt8)
}

// MARK: - Status

/// `0x10` status, sent every 2 s and on change.
/// JSON: `{"capture":"<CaptureState>","expiresAt":iso8601|null,"input":bool,"mode":"control|view-only","viewers":n}`.
public struct StatusMessage: Sendable, Equatable {
    public var viewers: Int
    public var capture: CaptureState
    /// The receiving viewer's link mode.
    public var mode: LinkMode
    /// Whether the Mac can inject input at all (`InputSink.isAvailable`, i.e. Accessibility granted).
    /// Independent of `mode`: a view-only viewer still sees the Mac's capability.
    public var input: Bool
    /// The receiving viewer's link expiry; nil for permanent links.
    public var expiresAt: Date?

    public init(viewers: Int, capture: CaptureState, mode: LinkMode, input: Bool, expiresAt: Date?) {
        self.viewers = viewers
        self.capture = capture
        self.mode = mode
        self.input = input
        self.expiresAt = expiresAt
    }
}

// MARK: - Messages

public enum ServerMessage: Sendable, Equatable {
    /// `0x01` JSON `{"codec","width","height","description":"<base64 avcC>"}`.
    case config(StreamConfig)
    /// `0x02` `u8 flags` · `u64 captureMicros` · AVCC payload.
    case frame(isKeyframe: Bool, captureMicros: UInt64, payload: Data)
    /// `0x10` JSON, see `StatusMessage`.
    case status(StatusMessage)
    /// `0x42` `u64 clientT0` (echoed) · `u64 serverMicros`.
    case pong(clientT0: UInt64, serverMicros: UInt64)
}

public enum ClientMessage: Sendable, Equatable {
    /// `0x20` pointer, `0x21` wheel, `0x22` key, `0x23` text.
    case input(InputEvent)
    /// `0x30`, empty.
    case keyframeRequest
    /// `0x31` `u16 maxWidth`; 0 = native.
    case setMaxWidth(UInt16)
    /// `0x40` client stats JSON (opaque to the server; logged at debug level only).
    case stats(Data)
    /// `0x41` `u64 clientT0` (client clock, µs).
    case ping(clientT0: UInt64)
}

// MARK: - Encoding

extension ServerMessage {
    public func encoded() -> Data {
        switch self {
        case .config(let config):
            var d = Data([WireType.config])
            d.append(Wire.configJSON(config))
            return d
        case .frame(let isKeyframe, let captureMicros, let payload):
            var d = Data(Wire.frameHeader(isKeyframe: isKeyframe, captureMicros: captureMicros))
            d.append(payload)
            return d
        case .status(let status):
            var d = Data([WireType.status])
            d.append(Wire.statusJSON(status))
            return d
        case .pong(let t0, let server):
            var d = Data([WireType.pong])
            d.appendBigEndian(t0)
            d.appendBigEndian(server)
            return d
        }
    }
}

extension ClientMessage {
    public func encoded() -> Data {
        switch self {
        case .input(.pointer(let x, let y, let buttons)):
            var d = Data([WireType.pointer])
            d.appendBigEndian(x)
            d.appendBigEndian(y)
            d.append(buttons)
            return d
        case .input(.wheel(let dx, let dy)):
            var d = Data([WireType.wheel])
            d.appendBigEndian(UInt16(bitPattern: dx))
            d.appendBigEndian(UInt16(bitPattern: dy))
            return d
        case .input(.key(let code, let down, let modifiers)):
            let bytes = Array(code.utf8.prefix(255))
            var d = Data([WireType.key, down ? WireType.keyFlagDown : 0, modifiers.rawValue, UInt8(bytes.count)])
            d.append(contentsOf: bytes)
            return d
        case .input(.text(let text)):
            var d = Data([WireType.text])
            d.append(contentsOf: Array(text.utf8))
            return d
        case .keyframeRequest:
            return Data([WireType.keyframeRequest])
        case .setMaxWidth(let width):
            var d = Data([WireType.setMaxWidth])
            d.appendBigEndian(width)
            return d
        case .stats(let json):
            var d = Data([WireType.stats])
            d.append(json)
            return d
        case .ping(let t0):
            var d = Data([WireType.ping])
            d.appendBigEndian(t0)
            return d
        }
    }
}

/// Building blocks the server uses on the hot path (one header per frame, shared by every viewer).
public enum Wire {
    /// The 10-byte `0x02` header; the AVCC payload follows it unchanged.
    public static func frameHeader(isKeyframe: Bool, captureMicros: UInt64) -> [UInt8] {
        var h: [UInt8] = [WireType.frame, isKeyframe ? WireType.frameFlagKeyframe : 0]
        h.reserveCapacity(WireLimits.frameHeaderBytes)
        for shift in stride(from: 56, through: 0, by: -8) { h.append(UInt8(truncatingIfNeeded: captureMicros >> UInt64(shift))) }
        return h
    }

    static func configJSON(_ c: StreamConfig) -> Data {
        let object: [String: Any] = [
            "codec": c.codec,
            "width": c.width,
            "height": c.height,
            "description": c.description.base64EncodedString(),
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func statusJSON(_ s: StatusMessage) -> Data {
        let object: [String: Any] = [
            "viewers": s.viewers,
            "capture": s.capture.rawValue,
            "mode": s.mode.rawValue,
            "input": s.input,
            "expiresAt": s.expiresAt.map { iso8601.string(from: $0) as Any } ?? NSNull(),
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    // ISO8601DateFormatter is thread-safe for formatting/parsing once configured.
    nonisolated(unsafe) static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    nonisolated(unsafe) static let iso8601Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

// MARK: - Decoding

extension ClientMessage {
    /// Decodes one client message. Trailing bytes after a fixed layout are ignored (room for additions).
    public static func decode<Bytes: Collection>(_ bytes: Bytes) throws -> ClientMessage where Bytes.Element == UInt8 {
        var r = WireReader(Array(bytes))
        guard let type = r.u8() else { throw WireError.empty }
        switch type {
        case WireType.pointer:
            guard let x = r.u16(), let y = r.u16(), let b = r.u8() else { throw WireError.truncated(type: type) }
            return .input(.pointer(x: x, y: y, buttons: b))
        case WireType.wheel:
            guard let dx = r.u16(), let dy = r.u16() else { throw WireError.truncated(type: type) }
            return .input(.wheel(dx: Int16(bitPattern: dx), dy: Int16(bitPattern: dy)))
        case WireType.key:
            guard let flags = r.u8(), let mods = r.u8(), let len = r.u8() else { throw WireError.truncated(type: type) }
            guard let codeBytes = r.take(Int(len)) else { throw WireError.truncated(type: type) }
            guard !codeBytes.isEmpty, codeBytes.count <= WireLimits.maxKeyCodeBytes,
                  codeBytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { throw WireError.invalidKeyCode }
            let code = String(decoding: codeBytes, as: UTF8.self)
            return .input(.key(code: code, down: flags & WireType.keyFlagDown != 0, modifiers: KeyModifiers(rawValue: mods)))
        case WireType.text:
            let rest = r.rest()
            guard rest.count <= WireLimits.maxTextBytes else { throw WireError.textTooLong(bytes: rest.count) }
            guard let text = String(bytes: rest, encoding: .utf8) else { throw WireError.invalidUTF8(type: type) }
            return .input(.text(text))
        case WireType.keyframeRequest:
            return .keyframeRequest
        case WireType.setMaxWidth:
            guard let w = r.u16() else { throw WireError.truncated(type: type) }
            return .setMaxWidth(w)
        case WireType.stats:
            return .stats(Data(r.rest()))
        case WireType.ping:
            guard let t0 = r.u64() else { throw WireError.truncated(type: type) }
            return .ping(clientT0: t0)
        default:
            throw WireError.unknownType(type)
        }
    }
}

extension ServerMessage {
    /// Decodes one server message (used by tests and tools; the browser has its own decoder).
    public static func decode<Bytes: Collection>(_ bytes: Bytes) throws -> ServerMessage where Bytes.Element == UInt8 {
        var r = WireReader(Array(bytes))
        guard let type = r.u8() else { throw WireError.empty }
        switch type {
        case WireType.config:
            guard let obj = try? JSONSerialization.jsonObject(with: Data(r.rest())) as? [String: Any],
                  let codec = obj["codec"] as? String,
                  let width = obj["width"] as? Int, let height = obj["height"] as? Int,
                  let b64 = obj["description"] as? String, let description = Data(base64Encoded: b64)
            else { throw WireError.invalidJSON(type: type) }
            return .config(StreamConfig(codec: codec, width: width, height: height, description: description))
        case WireType.frame:
            guard let flags = r.u8(), let micros = r.u64() else { throw WireError.truncated(type: type) }
            return .frame(isKeyframe: flags & WireType.frameFlagKeyframe != 0, captureMicros: micros, payload: Data(r.rest()))
        case WireType.status:
            guard let obj = try? JSONSerialization.jsonObject(with: Data(r.rest())) as? [String: Any],
                  let viewers = obj["viewers"] as? Int,
                  let capture = (obj["capture"] as? String).flatMap(CaptureState.init(rawValue:)),
                  let mode = (obj["mode"] as? String).flatMap(LinkMode.init(rawValue:)),
                  let input = obj["input"] as? Bool,
                  let rawExpiry = obj["expiresAt"]
            else { throw WireError.invalidJSON(type: type) }
            var expiresAt: Date?
            if let s = rawExpiry as? String {
                guard let d = Wire.iso8601.date(from: s) ?? Wire.iso8601Fractional.date(from: s) else {
                    throw WireError.invalidJSON(type: type)
                }
                expiresAt = d
            } else if !(rawExpiry is NSNull) {
                throw WireError.invalidJSON(type: type)
            }
            return .status(StatusMessage(viewers: viewers, capture: capture, mode: mode, input: input, expiresAt: expiresAt))
        case WireType.pong:
            guard let t0 = r.u64(), let server = r.u64() else { throw WireError.truncated(type: type) }
            return .pong(clientT0: t0, serverMicros: server)
        default:
            throw WireError.unknownType(type)
        }
    }
}

// MARK: - Byte helpers

fileprivate struct WireReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func u8() -> UInt8? {
        guard offset < bytes.count else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() -> UInt16? {
        guard let b = take(2) else { return nil }
        return UInt16(b[b.startIndex]) << 8 | UInt16(b[b.startIndex + 1])
    }

    mutating func u64() -> UInt64? {
        guard let b = take(8) else { return nil }
        return b.reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
        guard n >= 0, bytes.count - offset >= n else { return nil }
        defer { offset += n }
        return bytes[offset..<offset + n]
    }

    mutating func rest() -> ArraySlice<UInt8> {
        defer { offset = bytes.count }
        return bytes[offset...]
    }
}

fileprivate extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
