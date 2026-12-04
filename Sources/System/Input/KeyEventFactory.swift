import CoreGraphics
import Foundation
import KumandaCore

/// Builds (does not post) keyboard CGEvents from Core's key table and modifier set.
enum KeyEventFactory {
    private static let arrowKeys: Set<UInt16> = [0x7B, 0x7C, 0x7D, 0x7E]
    /// Home, End, Page Up, Page Down, Forward Delete: real keyboards report the Fn flag for them.
    private static let fnNavigationKeys: Set<UInt16> = [0x73, 0x77, 0x74, 0x79, 0x75]
    static let returnKey: UInt16 = 0x24

    /// Event flags for a client's modifier state. The Ctrl/⌘ swap applies to the flags here and to the key
    /// code in `makeKeyEvent`. Arrow and navigation keys carry the Fn (and, for arrows, numeric pad) flags
    /// real keyboards set.
    static func flags(for modifiers: KeyModifiers, swapControlAndCommand: Bool, keyCode: UInt16? = nil) -> CGEventFlags {
        let effective = swapControlAndCommand ? modifiers.swappingControlAndCommand() : modifiers
        var flags: CGEventFlags = []
        if effective.contains(.shift) { flags.insert(.maskShift) }
        if effective.contains(.control) { flags.insert(.maskControl) }
        if effective.contains(.option) { flags.insert(.maskAlternate) }
        if effective.contains(.command) { flags.insert(.maskCommand) }
        if effective.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        if let keyCode {
            if arrowKeys.contains(keyCode) { flags.insert(.maskSecondaryFn); flags.insert(.maskNumericPad) }
            if fnNavigationKeys.contains(keyCode) { flags.insert(.maskSecondaryFn) }
        }
        return flags
    }

    /// A key down/up for a DOM `code`. Nil when the key has no macOS counterpart.
    static func makeKeyEvent(code: String, down: Bool, modifiers: KeyModifiers, swapControlAndCommand: Bool, source: CGEventSource?) -> CGEvent? {
        guard let keyCode = KeyCodeMap.macKeyCode(forDOMCode: code, swapControlAndCommand: swapControlAndCommand),
              let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down)
        else { return nil }
        event.flags = flags(for: modifiers, swapControlAndCommand: swapControlAndCommand, keyCode: keyCode)
        return event
    }

    /// One key event that types `character` through its Unicode string, independent of the Mac's layout.
    /// Flags are cleared so a held modifier on the Mac does not turn text into shortcuts.
    static func makeTextEvent(_ character: Character, down: Bool, source: CGEventSource?) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return nil }
        let units = Array(String(character).utf16)
        event.flags = []
        units.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
        return event
    }

    /// Return key down/up (what `\n` in a text message becomes).
    static func makeReturnEvent(down: Bool, source: CGEventSource?) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(returnKey), keyDown: down)
        event?.flags = []
        return event
    }
}
