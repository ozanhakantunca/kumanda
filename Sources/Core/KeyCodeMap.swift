import Foundation

/// Maps DOM `KeyboardEvent.code` (the physical key) to the macOS virtual key code (`kVK_*`, as used by
/// `CGEvent(keyboardEventSource:virtualKey:keyDown:)`). Physical codes keep the Mac's own layout in charge
/// of the produced character, so a Turkish Q keyboard on the Mac stays Turkish.
public enum KeyCodeMap {
    /// The macOS virtual key code for a DOM `code`, or nil if the key has no macOS counterpart.
    public static func macKeyCode(forDOMCode code: String, swapControlAndCommand: Bool = false) -> UInt16? {
        guard let keyCode = table[code] else { return nil }
        return swapControlAndCommand ? swapControlAndCommandKey(keyCode) : keyCode
    }

    // MARK: Modifier keys

    public static let leftCommand: UInt16 = 0x37
    public static let rightCommand: UInt16 = 0x36
    public static let leftShift: UInt16 = 0x38
    public static let rightShift: UInt16 = 0x3C
    public static let leftOption: UInt16 = 0x3A
    public static let rightOption: UInt16 = 0x3D
    public static let leftControl: UInt16 = 0x3B
    public static let rightControl: UInt16 = 0x3E
    public static let capsLock: UInt16 = 0x39
    public static let function: UInt16 = 0x3F

    /// True for the physical modifier keys (including CapsLock and Fn).
    public static func isModifier(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case leftCommand, rightCommand, leftShift, rightShift, leftOption, rightOption,
             leftControl, rightControl, capsLock, function: true
        default: false
        }
    }

    /// The "swap Ctrl and ⌘" option for Windows clients: Ctrl+C on the client becomes ⌘C on the Mac and
    /// the Windows key becomes Control. Other keys are unchanged.
    public static func swapControlAndCommandKey(_ keyCode: UInt16) -> UInt16 {
        switch keyCode {
        case leftControl: leftCommand
        case rightControl: rightCommand
        case leftCommand: leftControl
        case rightCommand: rightControl
        default: keyCode
        }
    }

    // MARK: Table

    /// Every supported DOM code. Verified against `Carbon.HIToolbox/Events.h` (`kVK_*`).
    public static let table: [String: UInt16] = {
        let map: [String: UInt16] = [
            // Letters (kVK_ANSI_*)
            "KeyA": 0x00, "KeyS": 0x01, "KeyD": 0x02, "KeyF": 0x03, "KeyH": 0x04, "KeyG": 0x05,
            "KeyZ": 0x06, "KeyX": 0x07, "KeyC": 0x08, "KeyV": 0x09, "KeyB": 0x0B, "KeyQ": 0x0C,
            "KeyW": 0x0D, "KeyE": 0x0E, "KeyR": 0x0F, "KeyY": 0x10, "KeyT": 0x11, "KeyO": 0x1F,
            "KeyU": 0x20, "KeyI": 0x22, "KeyP": 0x23, "KeyL": 0x25, "KeyJ": 0x26, "KeyK": 0x28,
            "KeyN": 0x2D, "KeyM": 0x2E,
            // Digit row
            "Digit1": 0x12, "Digit2": 0x13, "Digit3": 0x14, "Digit4": 0x15, "Digit6": 0x16,
            "Digit5": 0x17, "Digit9": 0x19, "Digit7": 0x1A, "Digit8": 0x1C, "Digit0": 0x1D,
            // Punctuation. IntlBackslash is the extra ISO key left of Z (the Turkish `<` `>` key) = kVK_ISO_Section.
            "Equal": 0x18, "Minus": 0x1B, "BracketRight": 0x1E, "BracketLeft": 0x21, "Quote": 0x27,
            "Semicolon": 0x29, "Backslash": 0x2A, "Comma": 0x2B, "Slash": 0x2C, "Period": 0x2F,
            "Backquote": 0x32, "IntlBackslash": 0x0A,
            // JIS keys
            "IntlYen": 0x5D, "IntlRo": 0x5E, "KanaMode": 0x68, "Lang1": 0x68, "Lang2": 0x66,
            // Editing and whitespace
            "Enter": 0x24, "Tab": 0x30, "Space": 0x31, "Backspace": 0x33, "Escape": 0x35,
            "Delete": 0x75, "Insert": 0x72, "ContextMenu": 0x6E,
            // Navigation
            "Home": 0x73, "End": 0x77, "PageUp": 0x74, "PageDown": 0x79,
            "ArrowLeft": 0x7B, "ArrowRight": 0x7C, "ArrowDown": 0x7D, "ArrowUp": 0x7E,
            // Modifiers (left/right). Meta is ⌘, Alt is ⌥.
            "ShiftLeft": 0x38, "ShiftRight": 0x3C, "ControlLeft": 0x3B, "ControlRight": 0x3E,
            "AltLeft": 0x3A, "AltRight": 0x3D, "MetaLeft": 0x37, "MetaRight": 0x36,
            "OSLeft": 0x37, "OSRight": 0x36, "CapsLock": 0x39, "Fn": 0x3F,
            // Numpad
            "Numpad0": 0x52, "Numpad1": 0x53, "Numpad2": 0x54, "Numpad3": 0x55, "Numpad4": 0x56,
            "Numpad5": 0x57, "Numpad6": 0x58, "Numpad7": 0x59, "Numpad8": 0x5B, "Numpad9": 0x5C,
            "NumpadDecimal": 0x41, "NumpadMultiply": 0x43, "NumpadAdd": 0x45, "NumLock": 0x47,
            "NumpadDivide": 0x4B, "NumpadEnter": 0x4C, "NumpadSubtract": 0x4E, "NumpadEqual": 0x51,
            "NumpadComma": 0x5F,
            // Function keys F1–F20
            "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76, "F5": 0x60, "F6": 0x61, "F7": 0x62,
            "F8": 0x64, "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F, "F13": 0x69, "F14": 0x6B,
            "F15": 0x71, "F16": 0x6A, "F17": 0x40, "F18": 0x4F, "F19": 0x50, "F20": 0x5A,
            // PC keys that macOS keyboards put on F13–F15
            "PrintScreen": 0x69, "ScrollLock": 0x6B, "Pause": 0x71,
            // Media keys that have a virtual key code
            "AudioVolumeUp": 0x48, "AudioVolumeDown": 0x49, "AudioVolumeMute": 0x4A,
            "VolumeUp": 0x48, "VolumeDown": 0x49, "VolumeMute": 0x4A,
        ]
        return map
    }()
}

/// Modifier state of a client, with the same bit meaning as DOM `shiftKey/ctrlKey/altKey/metaKey`.
public struct KeyModifiers: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
    public static let capsLock = KeyModifiers(rawValue: 1 << 4)

    /// The "swap Ctrl and ⌘" option: control becomes command and the other way round.
    public func swappingControlAndCommand() -> KeyModifiers {
        var result = self
        result.remove([.control, .command])
        if contains(.control) { result.insert(.command) }
        if contains(.command) { result.insert(.control) }
        return result
    }
}
