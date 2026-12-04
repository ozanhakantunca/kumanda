import AppKit
import CoreGraphics
import Foundation
import KumandaCore

/// Injects viewer input as CGEvents at `.cghidEventTap`. Needs the Accessibility (PostEvent) grant; without
/// it events are dropped (one log line, never any content). Never logs text, key codes or typed characters.
///
/// Threading: `handle` is cheap and returns at once; events are processed in arrival order on one private
/// serial queue, which also owns the pointer/click state and may sleep briefly between typed characters.
public final class EventInputSink: InputSink, @unchecked Sendable {
    private let display: DisplayProvider
    private let swapControlAndCommand: Bool
    private let availability: @Sendable () -> Bool
    private let post: @Sendable (CGEvent) -> Void
    private let uptime: @Sendable () -> TimeInterval
    private let doubleClickInterval: @Sendable () -> TimeInterval
    private let characterDelay: TimeInterval
    private let source = CGEventSource(stateID: .hidSystemState)
    private let queue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.input", qos: .userInteractive)

    // Queue-confined state.
    private var heldButtons: UInt8 = 0
    private var lastPosition: CGPoint?
    private var clicks = ClickCounter()
    private var clickCounts: [MouseButton: Int] = [:]
    private var modifierFlags: CGEventFlags = []
    private var available = false
    private var lastAvailabilityCheck: TimeInterval = -.infinity
    private var loggedDrop = false

    /// Longest text message processed, in characters (the server caps messages at 4 KiB anyway).
    static let maxTextCharacters = 4096

    public convenience init(display: DisplayProvider = .main, swapControlAndCommand: Bool = false) {
        self.init(display: display, swapControlAndCommand: swapControlAndCommand,
                  availability: { Permissions.isGranted(.accessibility) },
                  post: { $0.post(tap: .cghidEventTap) },
                  uptime: { ProcessInfo.processInfo.systemUptime },
                  doubleClickInterval: { NSEvent.doubleClickInterval },
                  characterDelay: 0.002)
    }

    /// Everything injectable, for tests that observe the events instead of posting them.
    init(display: DisplayProvider, swapControlAndCommand: Bool,
         availability: @escaping @Sendable () -> Bool,
         post: @escaping @Sendable (CGEvent) -> Void,
         uptime: @escaping @Sendable () -> TimeInterval,
         doubleClickInterval: @escaping @Sendable () -> TimeInterval,
         characterDelay: TimeInterval) {
        self.display = display
        self.swapControlAndCommand = swapControlAndCommand
        self.availability = availability
        self.post = post
        self.uptime = uptime
        self.doubleClickInterval = doubleClickInterval
        self.characterDelay = characterDelay
    }

    // MARK: InputSink

    public var isAvailable: Bool { availability() }

    public func handle(_ event: InputEvent) {
        queue.async { [self] in process(event) }
    }

    /// For tests: returns once every event handed to `handle` so far has been processed.
    func drain() { queue.sync {} }

    // MARK: Processing (on queue)

    private func process(_ event: InputEvent) {
        guard checkAvailable() else { return }
        switch event {
        case let .pointer(x, y, buttons): pointer(x: x, y: y, buttons: buttons)
        case let .wheel(dx, dy): wheel(dx: dx, dy: dy)
        case let .key(code, down, modifiers): key(code: code, down: down, modifiers: modifiers)
        case let .text(text): type(text)
        }
    }

    /// The Accessibility grant, re-checked at most once a second so a grant made while running is picked up.
    private func checkAvailable() -> Bool {
        let now = uptime()
        if now - lastAvailabilityCheck >= 1 {
            lastAvailabilityCheck = now
            available = availability()
        }
        if available {
            loggedDrop = false
            return true
        }
        if !loggedDrop {
            loggedDrop = true
            DataPlaneLog.input.notice("input dropped: Accessibility permission missing")
        }
        return false
    }

    private func pointer(x: UInt16, y: UInt16, buttons: UInt8) {
        let geometry = display.geometry
        guard geometry.isUsable else { return }
        let point = PointerMapping.point(x: x, y: y, in: geometry.bounds)
        let moved = lastPosition != point
        let actions = PointerPlanner.plan(old: heldButtons, new: buttons, moved: moved)
        let previous = lastPosition ?? point
        for action in actions {
            guard let event = makeMouseEvent(action, at: point, previous: previous) else { continue }
            post(event)
        }
        heldButtons = buttons & PointerPlanner.buttonMask
        lastPosition = point
    }

    private func makeMouseEvent(_ action: MouseAction, at point: CGPoint, previous: CGPoint) -> CGEvent? {
        let type: CGEventType
        let button: MouseButton
        var clickState = 0
        switch action {
        case .move:
            type = .mouseMoved
            button = .left
        case let .drag(held):
            type = Self.draggedType(held)
            button = held
            clickState = clickCounts[held] ?? 1
        case let .down(pressed):
            type = Self.downType(pressed)
            button = pressed
            clickState = clicks.registerDown(button: pressed, at: point, now: uptime(), interval: doubleClickInterval())
            clickCounts[pressed] = clickState
        case let .up(released):
            type = Self.upType(released)
            button = released
            clickState = clickCounts[released] ?? 1
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: Self.cgButton(button)) else { return nil }
        if clickState > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        if case .move = action {} else { event.flags = modifierFlags } // ⌘-click, ⇧-click, ...
        if type == .mouseMoved || action.isDrag {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x - previous.x))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y - previous.y))
        }
        return event
    }

    private func wheel(dx: Int16, dy: Int16) {
        // DOM: +dy scrolls down. CGEvent: positive wheel values scroll up, so both axes are negated.
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: -Int32(dy), wheel2: -Int32(dx), wheel3: 0) else { return }
        event.flags = modifierFlags
        post(event)
    }

    private func key(code: String, down: Bool, modifiers: KeyModifiers) {
        guard let event = KeyEventFactory.makeKeyEvent(code: code, down: down, modifiers: modifiers,
                                                       swapControlAndCommand: swapControlAndCommand, source: source) else {
            DataPlaneLog.input.debug("key ignored: no macOS key for this code")
            return
        }
        // Remember the held modifiers for pointer and wheel events (without the Fn / numpad bits).
        modifierFlags = event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskAlphaShift])
        post(event)
    }

    private func type(_ text: String) {
        var typed = 0
        for character in text {
            guard typed < Self.maxTextCharacters else { break }
            typed += 1
            for down in [true, false] {
                let event: CGEvent?
                if character == "\n" || character == "\r" || character == "\r\n" {
                    event = KeyEventFactory.makeReturnEvent(down: down, source: source)
                } else {
                    event = KeyEventFactory.makeTextEvent(character, down: down, source: source)
                }
                if let event { post(event) }
            }
            // Some apps (Electron) drop characters posted back to back.
            if characterDelay > 0 { Thread.sleep(forTimeInterval: characterDelay) }
        }
    }

    // MARK: Event type tables

    private static func cgButton(_ button: MouseButton) -> CGMouseButton {
        switch button {
        case .left: .left
        case .right: .right
        case .middle: .center
        }
    }

    private static func downType(_ button: MouseButton) -> CGEventType {
        switch button {
        case .left: .leftMouseDown
        case .right: .rightMouseDown
        case .middle: .otherMouseDown
        }
    }

    private static func upType(_ button: MouseButton) -> CGEventType {
        switch button {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        case .middle: .otherMouseUp
        }
    }

    private static func draggedType(_ button: MouseButton) -> CGEventType {
        switch button {
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        case .middle: .otherMouseDragged
        }
    }
}

private extension MouseAction {
    var isDrag: Bool {
        if case .drag = self { return true }
        return false
    }
}
