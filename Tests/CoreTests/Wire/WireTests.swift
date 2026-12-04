import Foundation
import Testing
@testable import KumandaCore

@Suite("Wire protocol")
struct WireTests {
    // MARK: Client -> server round trips

    static let clientMessages: [ClientMessage] = [
        .input(.pointer(x: 0, y: 65535, buttons: 0)),
        .input(.pointer(x: 32768, y: 12345, buttons: 5)),
        .input(.wheel(dx: -32768, dy: 32767)),
        .input(.wheel(dx: 0, dy: -120)),
        .input(.key(code: "KeyA", down: true, modifiers: [.shift, .command])),
        .input(.key(code: "MetaLeft", down: false, modifiers: [])),
        .input(.key(code: "ArrowDown", down: true, modifiers: [.control, .option, .capsLock])),
        .input(.text("Merhaba ğüşıöç 🙂\n")),
        .input(.text("")),
        .keyframeRequest,
        .setMaxWidth(0),
        .setMaxWidth(1600),
        .stats(Data(#"{"decoded":12}"#.utf8)),
        .ping(clientT0: 0x0102_0304_0506_0708),
    ]

    @Test("client messages round-trip", arguments: clientMessages)
    func clientRoundTrip(_ message: ClientMessage) throws {
        #expect(try ClientMessage.decode(message.encoded()) == message)
    }

    @Test func clientByteLayouts() {
        #expect(ClientMessage.input(.pointer(x: 0x0102, y: 0x0304, buttons: 1)).encoded() == Data([0x20, 1, 2, 3, 4, 1]))
        #expect(ClientMessage.input(.wheel(dx: -1, dy: 2)).encoded() == Data([0x21, 0xFF, 0xFF, 0, 2]))
        #expect(ClientMessage.input(.key(code: "Tab", down: true, modifiers: .shift)).encoded()
            == Data([0x22, 1, 1, 3]) + Data("Tab".utf8))
        #expect(ClientMessage.input(.text("ğ")).encoded() == Data([0x23, 0xC4, 0x9F]))
        #expect(ClientMessage.keyframeRequest.encoded() == Data([0x30]))
        #expect(ClientMessage.setMaxWidth(1600).encoded() == Data([0x31, 0x06, 0x40]))
        #expect(ClientMessage.ping(clientT0: 1).encoded() == Data([0x41, 0, 0, 0, 0, 0, 0, 0, 1]))
    }

    @Test func trailingBytesAreIgnored() throws {
        #expect(try ClientMessage.decode([0x20, 0, 1, 0, 2, 1, 0xAA, 0xBB]) == .input(.pointer(x: 1, y: 2, buttons: 1)))
        #expect(try ClientMessage.decode([0x30, 0x99]) == .keyframeRequest)
    }

    // MARK: Malformed client input

    @Test func emptyMessage() {
        #expect(throws: WireError.empty) { try ClientMessage.decode([UInt8]()) }
    }

    @Test(arguments: [UInt8(0x00), 0x01, 0x02, 0x10, 0x24, 0x42, 0xFF])
    func unknownClientType(_ type: UInt8) {
        #expect(throws: WireError.unknownType(type)) { try ClientMessage.decode([type, 0, 0, 0, 0, 0, 0, 0, 0]) }
    }

    @Test func truncatedMessages() {
        let cases: [[UInt8]] = [
            [0x20], [0x20, 0, 1, 0, 2],           // pointer needs 5 bytes
            [0x21, 0, 1, 0],                      // wheel needs 4
            [0x22, 1, 0],                         // key header
            [0x22, 1, 0, 5, 0x4B, 0x65],          // key code shorter than len
            [0x31, 0x06],                         // maxWidth
            [0x41, 0, 0, 0, 0, 0, 0, 0],          // ping needs 8
        ]
        for bytes in cases {
            #expect(throws: WireError.truncated(type: bytes[0])) { try ClientMessage.decode(bytes) }
        }
    }

    @Test func invalidKeyCodes() {
        let cases: [[UInt8]] = [
            [0x22, 1, 0, 0],                                        // empty code
            [0x22, 1, 0, 2, 0xC4, 0x9F],                            // non-ASCII
            [0x22, 1, 0, 3, 0x4B, 0x20, 0x41],                      // space
            [0x22, 1, 0, 2, 0x4B, 0x00],                            // NUL
            [0x22, 1, 0, 65] + [UInt8](repeating: 0x41, count: 65), // too long
        ]
        for bytes in cases {
            #expect(throws: WireError.invalidKeyCode) { try ClientMessage.decode(bytes) }
        }
    }

    @Test func textLimits() throws {
        let max = [UInt8](repeating: 0x61, count: WireLimits.maxTextBytes)
        #expect(try ClientMessage.decode([0x23] + max) == .input(.text(String(repeating: "a", count: 4096))))
        #expect(throws: WireError.textTooLong(bytes: 4097)) { try ClientMessage.decode([0x23] + max + [0x61]) }
        #expect(throws: WireError.invalidUTF8(type: 0x23)) { try ClientMessage.decode([0x23, 0xC4]) }
        #expect(throws: WireError.invalidUTF8(type: 0x23)) { try ClientMessage.decode([0x23, 0xFF, 0xFE]) }
    }

    @Test func statsPayloadIsOpaque() throws {
        // 0x40 is accepted whatever it contains; the server only logs it at debug level.
        #expect(try ClientMessage.decode([0x40]) == .stats(Data()))
        #expect(try ClientMessage.decode([0x40, 0xFF, 0x00]) == .stats(Data([0xFF, 0x00])))
    }

    // MARK: Server -> client

    static let config = StreamConfig(codec: "avc1.640032", width: 2560, height: 1440, description: Data([1, 0x64, 0, 0x32, 0xFF]))

    static let serverMessages: [ServerMessage] = [
        .config(config),
        .frame(isKeyframe: true, captureMicros: 1_764_000_000_123_456, payload: Data([0, 0, 0, 2, 0x65, 0x88])),
        .frame(isKeyframe: false, captureMicros: 0, payload: Data()),
        .status(StatusMessage(viewers: 2, capture: .capturing, mode: .control, input: true,
                              expiresAt: Date(timeIntervalSince1970: 1_800_000_000))),
        .status(StatusMessage(viewers: 0, capture: .permissionMissing, mode: .viewOnly, input: false, expiresAt: nil)),
        .pong(clientT0: 42, serverMicros: UInt64.max),
    ]

    @Test("server messages round-trip", arguments: serverMessages)
    func serverRoundTrip(_ message: ServerMessage) throws {
        #expect(try ServerMessage.decode(message.encoded()) == message)
    }

    @Test func frameHeaderLayout() {
        let header = Wire.frameHeader(isKeyframe: true, captureMicros: 0x0102_0304_0506_0708)
        #expect(header == [0x02, 0x01, 1, 2, 3, 4, 5, 6, 7, 8])
        #expect(header.count == WireLimits.frameHeaderBytes)
        #expect(Wire.frameHeader(isKeyframe: false, captureMicros: 0)[1] == 0)
        let full = ServerMessage.frame(isKeyframe: false, captureMicros: 1, payload: Data([9, 9])).encoded()
        #expect(full == Data([0x02, 0, 0, 0, 0, 0, 0, 0, 0, 1, 9, 9]))
    }

    @Test func statusJSONShape() throws {
        let control = ServerMessage.status(StatusMessage(
            viewers: 1, capture: .capturing, mode: .control, input: true,
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000))).encoded()
        #expect(control.first == 0x10)
        #expect(String(decoding: control.dropFirst(), as: UTF8.self)
            == #"{"capture":"capturing","expiresAt":"2027-01-15T08:00:00Z","input":true,"mode":"control","viewers":1}"#)

        let viewOnly = ServerMessage.status(StatusMessage(
            viewers: 3, capture: .permissionMissing, mode: .viewOnly, input: false, expiresAt: nil)).encoded()
        #expect(String(decoding: viewOnly.dropFirst(), as: UTF8.self)
            == #"{"capture":"permission-missing","expiresAt":null,"input":false,"mode":"view-only","viewers":3}"#)
    }

    @Test func configJSONShape() throws {
        let data = ServerMessage.config(Self.config).encoded()
        #expect(data.first == 0x01)
        let obj = try #require(try JSONSerialization.jsonObject(with: data.dropFirst()) as? [String: Any])
        #expect(obj["codec"] as? String == "avc1.640032")
        #expect(obj["width"] as? Int == 2560)
        #expect(obj["height"] as? Int == 1440)
        #expect(obj["description"] as? String == Data([1, 0x64, 0, 0x32, 0xFF]).base64EncodedString())
        #expect(obj.count == 4)
    }

    @Test func malformedServerMessages() {
        #expect(throws: WireError.empty) { try ServerMessage.decode([UInt8]()) }
        #expect(throws: WireError.unknownType(0x20)) { try ServerMessage.decode([0x20]) }
        #expect(throws: WireError.truncated(type: 0x02)) { try ServerMessage.decode([0x02, 1, 0, 0]) }
        #expect(throws: WireError.truncated(type: 0x42)) { try ServerMessage.decode([0x42, 0, 0, 0, 0, 0, 0, 0, 1]) }
        #expect(throws: WireError.invalidJSON(type: 0x01)) { try ServerMessage.decode([0x01] + Array("{".utf8)) }
        #expect(throws: WireError.invalidJSON(type: 0x01)) {
            try ServerMessage.decode([0x01] + Array(#"{"codec":"x","width":1,"height":1,"description":"%%"}"#.utf8))
        }
        #expect(throws: WireError.invalidJSON(type: 0x10)) {
            try ServerMessage.decode([0x10] + Array(#"{"viewers":1,"capture":"bogus","mode":"control","input":true,"expiresAt":null}"#.utf8))
        }
        #expect(throws: WireError.invalidJSON(type: 0x10)) {
            try ServerMessage.decode([0x10] + Array(#"{"viewers":1,"capture":"idle","mode":"control","input":true}"#.utf8))
        }
        #expect(throws: WireError.invalidJSON(type: 0x10)) {
            try ServerMessage.decode([0x10] + Array(#"{"viewers":1,"capture":"idle","mode":"control","input":true,"expiresAt":"yesterday"}"#.utf8))
        }
    }

    @Test func closeCodes() {
        #expect(WireCloseCode.linkInvalid == 4001)
        #expect(WireCloseCode.forbidden == 4003)
        #expect(WireCloseCode.goingAway == 1001)
    }

    @Test func fuzzNeverCrashes() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let n = Int.random(in: 0...24, using: &rng)
            let bytes = (0..<n).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
            _ = try? ClientMessage.decode(bytes)
            _ = try? ServerMessage.decode(bytes)
        }
    }
}
