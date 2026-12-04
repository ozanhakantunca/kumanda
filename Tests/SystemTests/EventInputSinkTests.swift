import CoreGraphics
import Foundation
import KumandaCore
import os
import Testing
@testable import KumandaSystem

/// Observes the CGEvents the sink would post; nothing is posted, so no Accessibility is needed.
private final class Harness: @unchecked Sendable {
    let sink: EventInputSink
    private let posted = OSAllocatedUnfairLock(initialState: [CGEvent]())
    private let clock = OSAllocatedUnfairLock(initialState: 100.0)
    private let allowed = OSAllocatedUnfairLock(initialState: true)

    var events: [CGEvent] { posted.withLock { $0 } }
    var now: Double {
        get { clock.withLock { $0 } }
        set { clock.withLock { $0 = newValue } }
    }
    var accessibilityGranted: Bool {
        get { allowed.withLock { $0 } }
        set { allowed.withLock { $0 = newValue } }
    }

    init(bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 500), swap: Bool = false) {
        let geometry = DisplayGeometry(displayID: 1, bounds: bounds, pixelSize: CGSize(width: bounds.width * 2, height: bounds.height * 2))
        let posted = posted, clock = clock, allowed = allowed
        sink = EventInputSink(
            display: DisplayProvider(fixed: geometry), swapControlAndCommand: swap,
            availability: { allowed.withLock { $0 } },
            post: { event in posted.withLock { $0.append(event) } },
            uptime: { clock.withLock { $0 } },
            doubleClickInterval: { 0.5 },
            characterDelay: 0)
    }

    func send(_ events: InputEvent...) {
        for event in events { sink.handle(event) }
        sink.drain()
    }
}

private func clickState(_ event: CGEvent) -> Int64 { event.getIntegerValueField(.mouseEventClickState) }

@Suite struct EventInputSinkPointerTests {
    @Test func mapsAbsolutePositionsIncludingDisplayOrigin() {
        let h = Harness(bounds: CGRect(x: 1000, y: -100, width: 801, height: 401))
        h.send(.pointer(x: 0, y: 0, buttons: 0), .pointer(x: 65535, y: 65535, buttons: 0))
        #expect(h.events.map(\.type) == [.mouseMoved, .mouseMoved])
        #expect(h.events[0].location == CGPoint(x: 1000, y: -100))
        #expect(h.events[1].location == CGPoint(x: 1800, y: 300))
    }

    @Test func clickDragAndRelease() {
        let h = Harness()
        h.send(.pointer(x: 100, y: 100, buttons: 0),
               .pointer(x: 100, y: 100, buttons: 1),
               .pointer(x: 200, y: 150, buttons: 1),
               .pointer(x: 300, y: 150, buttons: 1),
               .pointer(x: 300, y: 150, buttons: 0))
        #expect(h.events.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        #expect(h.events.dropFirst().allSatisfy { clickState($0) == 1 })
        #expect(h.events[2].getIntegerValueField(.mouseEventDeltaX) != 0)
    }

    @Test func unchangedPositionWithoutButtonChangeIsNotReposted() {
        let h = Harness()
        h.send(.pointer(x: 5, y: 5, buttons: 0), .pointer(x: 5, y: 5, buttons: 0), .pointer(x: 5, y: 5, buttons: 0))
        #expect(h.events.count == 1)
    }

    @Test func rightAndMiddleButtons() {
        let h = Harness()
        h.send(.pointer(x: 10, y: 10, buttons: 2), .pointer(x: 10, y: 10, buttons: 0),
               .pointer(x: 10, y: 10, buttons: 4), .pointer(x: 10, y: 10, buttons: 0))
        #expect(h.events.map(\.type) == [.mouseMoved, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp])
        #expect(h.events[3].getIntegerValueField(.mouseEventButtonNumber) == 2)
    }

    @Test func pressAtANewPositionMovesFirst() {
        let h = Harness()
        h.send(.pointer(x: 0, y: 0, buttons: 0), .pointer(x: 30000, y: 30000, buttons: 1))
        #expect(h.events.map(\.type) == [.mouseMoved, .mouseMoved, .leftMouseDown])
        #expect(h.events[1].location == h.events[2].location)
    }

    @Test func doubleAndTripleClickCounts() {
        let h = Harness()
        h.send(.pointer(x: 100, y: 100, buttons: 0))
        for step in 0..<3 {
            h.now = 100 + Double(step) * 0.2
            h.send(.pointer(x: 100, y: 100, buttons: 1), .pointer(x: 100, y: 100, buttons: 0))
        }
        let states = h.events.dropFirst().map(clickState)
        #expect(states == [1, 1, 2, 2, 3, 3]) // down/up pairs carry the count of their press
        // After the interval, a new press starts over.
        h.now = 105
        h.send(.pointer(x: 100, y: 100, buttons: 1), .pointer(x: 100, y: 100, buttons: 0))
        #expect(h.events.suffix(2).map(clickState) == [1, 1])
    }

    @Test func aFarAwaySecondPressIsNotADoubleClick() {
        let h = Harness()
        h.send(.pointer(x: 100, y: 100, buttons: 1), .pointer(x: 100, y: 100, buttons: 0))
        h.now += 0.1
        h.send(.pointer(x: 40000, y: 40000, buttons: 1))
        #expect(h.events.filter { $0.type == .leftMouseDown }.map(clickState) == [1, 1])
    }

    @Test func eventsAreDroppedWithoutAccessibilityAndResumeAfterAGrant() {
        let h = Harness()
        h.accessibilityGranted = false
        #expect(!h.sink.isAvailable)
        h.send(.pointer(x: 1, y: 1, buttons: 1), .key(code: "KeyA", down: true, modifiers: []), .text("hi"), .wheel(dx: 0, dy: 10))
        #expect(h.events.isEmpty)

        h.accessibilityGranted = true
        #expect(h.sink.isAvailable)
        h.now += 1.5 // the grant is re-checked at most once a second
        h.send(.key(code: "KeyA", down: true, modifiers: []))
        #expect(h.events.count == 1)
    }
}

@Suite struct EventInputSinkWheelTests {
    @Test func wheelUsesPixelUnitsAndTheDOMSignConvention() {
        let h = Harness()
        h.send(.wheel(dx: 0, dy: 120), .wheel(dx: -30, dy: 0))
        #expect(h.events.map(\.type) == [.scrollWheel, .scrollWheel])
        // DOM +dy scrolls down; CGEvent's positive wheel value scrolls up, so the value is negated.
        #expect(h.events[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -120)
        #expect(h.events[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 0)
        #expect(h.events[1].getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 30)
        #expect(h.events[0].getIntegerValueField(.scrollWheelEventIsContinuous) == 1)
    }
}

@Suite struct EventInputSinkKeyTests {
    private func keyCode(_ event: CGEvent) -> Int64 { event.getIntegerValueField(.keyboardEventKeycode) }

    @Test func keyEventsCarryKeyCodeDownStateAndModifierFlags() {
        let h = Harness()
        h.send(.key(code: "KeyC", down: true, modifiers: [.command, .shift]), .key(code: "KeyC", down: false, modifiers: [.command, .shift]))
        #expect(h.events.map(\.type) == [.keyDown, .keyUp])
        #expect(h.events.allSatisfy { keyCode($0) == 8 })
        #expect(h.events[0].flags.contains(.maskCommand))
        #expect(h.events[0].flags.contains(.maskShift))
        #expect(!h.events[0].flags.contains(.maskControl))
    }

    @Test func allModifierFlags() {
        let flags = KeyEventFactory.flags(for: [.shift, .control, .option, .command, .capsLock], swapControlAndCommand: false)
        #expect(flags == [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskAlphaShift])
        #expect(KeyEventFactory.flags(for: [], swapControlAndCommand: false).isEmpty)
    }

    @Test func swapAppliesToKeyCodesAndFlags() {
        let h = Harness(swap: true)
        // Ctrl+C on a Windows client becomes ⌘C.
        h.send(.key(code: "ControlLeft", down: true, modifiers: [.control]),
               .key(code: "KeyC", down: true, modifiers: [.control]),
               .key(code: "MetaLeft", down: true, modifiers: [.command]))
        #expect(keyCode(h.events[0]) == Int64(KeyCodeMap.leftCommand))
        #expect(h.events[0].flags.contains(.maskCommand) && !h.events[0].flags.contains(.maskControl))
        #expect(keyCode(h.events[1]) == 8)
        #expect(h.events[1].flags.contains(.maskCommand) && !h.events[1].flags.contains(.maskControl))
        // The Windows key becomes Control.
        #expect(keyCode(h.events[2]) == Int64(KeyCodeMap.leftControl))
        #expect(h.events[2].flags.contains(.maskControl) && !h.events[2].flags.contains(.maskCommand))
    }

    @Test func noSwapByDefault() {
        let h = Harness()
        h.send(.key(code: "ControlLeft", down: true, modifiers: [.control]))
        #expect(keyCode(h.events[0]) == Int64(KeyCodeMap.leftControl))
        #expect(h.events[0].flags.contains(.maskControl))
    }

    @Test func arrowAndNavigationKeysCarryFnFlags() {
        let h = Harness()
        h.send(.key(code: "ArrowUp", down: true, modifiers: []), .key(code: "Home", down: true, modifiers: []), .key(code: "KeyA", down: true, modifiers: []))
        #expect(h.events[0].flags.contains(.maskSecondaryFn) && h.events[0].flags.contains(.maskNumericPad))
        #expect(h.events[1].flags.contains(.maskSecondaryFn) && !h.events[1].flags.contains(.maskNumericPad))
        #expect(!h.events[2].flags.contains(.maskSecondaryFn))
    }

    @Test func unmappedKeysAreIgnored() {
        let h = Harness()
        h.send(.key(code: "NoSuchKey", down: true, modifiers: []))
        #expect(h.events.isEmpty)
    }

    @Test func heldModifiersApplyToPointerAndWheelEvents() {
        let h = Harness()
        h.send(.key(code: "MetaLeft", down: true, modifiers: [.command]),
               .pointer(x: 10, y: 10, buttons: 1), .wheel(dx: 0, dy: 5),
               .pointer(x: 10, y: 10, buttons: 0),
               .key(code: "MetaLeft", down: false, modifiers: []),
               .pointer(x: 10, y: 10, buttons: 1))
        let down = h.events.filter { $0.type == .leftMouseDown }
        #expect(down.count == 2)
        #expect(down[0].flags.contains(.maskCommand))
        #expect(!down[1].flags.contains(.maskCommand))
        #expect(h.events.first { $0.type == .scrollWheel }?.flags.contains(.maskCommand) == true)
    }
}

@Suite struct EventInputSinkTextTests {
    private func string(of event: CGEvent) -> String {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &buffer)
        return String(utf16CodeUnits: buffer, count: length)
    }

    @Test func oneDownUpPairPerCharacterIncludingNonASCII() {
        let h = Harness()
        h.send(.text("aş😀"))
        #expect(h.events.map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp, .keyDown, .keyUp])
        #expect(h.events.map(string(of:)) == ["a", "a", "ş", "ş", "😀", "😀"])
        #expect(h.events.allSatisfy { $0.flags.isEmpty })
    }

    @Test func newlineBecomesReturn() {
        let h = Harness()
        h.send(.text("a\nb"))
        #expect(h.events.count == 6)
        #expect(h.events[2].getIntegerValueField(.keyboardEventKeycode) == Int64(KeyEventFactory.returnKey))
        #expect(h.events[2].type == .keyDown && h.events[3].type == .keyUp)
        #expect(string(of: h.events[4]) == "b")
    }

    @Test func crlfIsOneReturn() {
        let h = Harness()
        h.send(.text("\r\n"))
        #expect(h.events.count == 2)
        #expect(h.events[0].getIntegerValueField(.keyboardEventKeycode) == Int64(KeyEventFactory.returnKey))
    }

    @Test func overlongTextIsCapped() {
        let h = Harness()
        h.send(.text(String(repeating: "x", count: EventInputSink.maxTextCharacters + 500)))
        #expect(h.events.count == EventInputSink.maxTextCharacters * 2)
    }
}
