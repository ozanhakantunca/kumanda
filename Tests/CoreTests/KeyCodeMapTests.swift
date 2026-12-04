import Testing
@testable import KumandaCore

@Suite struct KeyCodeMapTests {
    private func code(_ dom: String) -> UInt16? { KeyCodeMap.macKeyCode(forDOMCode: dom) }

    @Test func spotChecks() {
        #expect(code("KeyA") == 0x00) // kVK_ANSI_A
        #expect(code("KeyQ") == 0x0C)
        #expect(code("KeyZ") == 0x06)
        #expect(code("IntlBackslash") == 0x0A) // kVK_ISO_Section: the Turkish `<` key
        #expect(code("ArrowLeft") == 0x7B)
        #expect(code("ArrowRight") == 0x7C)
        #expect(code("ArrowDown") == 0x7D)
        #expect(code("ArrowUp") == 0x7E)
        #expect(code("MetaLeft") == 0x37)
        #expect(code("MetaRight") == 0x36)
        #expect(code("Numpad0") == 0x52)
        #expect(code("Numpad9") == 0x5C)
        #expect(code("Enter") == 0x24)
        #expect(code("Space") == 0x31)
        #expect(code("Tab") == 0x30)
        #expect(code("Escape") == 0x35)
        #expect(code("Backspace") == 0x33) // kVK_Delete
        #expect(code("Delete") == 0x75) // kVK_ForwardDelete
        #expect(code("CapsLock") == 0x39)
        #expect(code("ContextMenu") == 0x6E)
        #expect(code("Digit1") == 0x12)
        #expect(code("Digit0") == 0x1D)
        #expect(code("Backquote") == 0x32)
    }

    @Test func fullCoverage() {
        for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZ" { #expect(code("Key\(letter)") != nil, "Key\(letter)") }
        for digit in 0...9 { #expect(code("Digit\(digit)") != nil, "Digit\(digit)"); #expect(code("Numpad\(digit)") != nil, "Numpad\(digit)") }
        for number in 1...20 { #expect(code("F\(number)") != nil, "F\(number)") }
        for name in ["Minus", "Equal", "BracketLeft", "BracketRight", "Backslash", "Semicolon", "Quote", "Comma", "Period", "Slash", "Backquote", "IntlBackslash",
                     "Home", "End", "PageUp", "PageDown", "Insert", "Delete", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
                     "NumpadAdd", "NumpadSubtract", "NumpadMultiply", "NumpadDivide", "NumpadDecimal", "NumpadEnter", "NumpadEqual",
                     "ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight", "MetaLeft", "MetaRight",
                     "CapsLock", "Escape", "Backspace", "Enter", "Tab", "Space", "ContextMenu"] {
            #expect(code(name) != nil, "\(name)")
        }
    }

    @Test func letterCodesAreTheAnsiLayoutPositions() {
        // Physical positions of the home row and the top row on an ANSI keyboard.
        let expected: [String: UInt16] = [
            "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9,
            "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17,
        ]
        for (key, value) in expected { #expect(code(key) == value, "\(key)") }
    }

    @Test func functionKeysAreOrdered() {
        let f: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A]
        for (index, expected) in f.enumerated() { #expect(code("F\(index + 1)") == expected, "F\(index + 1)") }
    }

    @Test func noTwoDistinctPhysicalKeysShareACodeByAccident() {
        // Aliases are intentional (OSLeft = MetaLeft, Lang1 = KanaMode, PrintScreen = F13, volume names, ...).
        let intentionalAliases: Set<String> = [
            "OSLeft", "OSRight", "KanaMode", "Lang1", "PrintScreen", "ScrollLock", "Pause",
            "VolumeUp", "VolumeDown", "VolumeMute", "MetaLeft", "MetaRight", "AudioVolumeUp", "AudioVolumeDown", "AudioVolumeMute",
            "F13", "F14", "F15",
        ]
        var seen: [UInt16: String] = [:]
        for (name, value) in KeyCodeMap.table.sorted(by: { $0.key < $1.key }) where !intentionalAliases.contains(name) {
            if let other = seen[value] { Issue.record("\(name) and \(other) both map to \(value)") }
            seen[value] = name
        }
    }

    @Test func unknownCodeIsNil() {
        #expect(code("") == nil)
        #expect(code("keya") == nil)
        #expect(code("Unidentified") == nil)
        #expect(code("F21") == nil)
    }

    @Test func swapControlAndCommand() {
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "ControlLeft", swapControlAndCommand: true) == KeyCodeMap.leftCommand)
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "ControlRight", swapControlAndCommand: true) == KeyCodeMap.rightCommand)
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "MetaLeft", swapControlAndCommand: true) == KeyCodeMap.leftControl)
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "MetaRight", swapControlAndCommand: true) == KeyCodeMap.rightControl)
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "KeyA", swapControlAndCommand: true) == 0x00)
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "AltLeft", swapControlAndCommand: true) == KeyCodeMap.leftOption)
        #expect(KeyCodeMap.macKeyCode(forDOMCode: "ControlLeft") == KeyCodeMap.leftControl)
        for key: UInt16 in [KeyCodeMap.leftControl, KeyCodeMap.rightControl, KeyCodeMap.leftCommand, KeyCodeMap.rightCommand] {
            #expect(KeyCodeMap.swapControlAndCommandKey(KeyCodeMap.swapControlAndCommandKey(key)) == key)
        }
    }

    @Test func modifierFlagSwap() {
        #expect(KeyModifiers([.control]).swappingControlAndCommand() == [.command])
        #expect(KeyModifiers([.command]).swappingControlAndCommand() == [.control])
        #expect(KeyModifiers([.control, .command]).swappingControlAndCommand() == [.control, .command])
        #expect(KeyModifiers([.control, .shift]).swappingControlAndCommand() == [.command, .shift])
        #expect(KeyModifiers([.option, .capsLock]).swappingControlAndCommand() == [.option, .capsLock])
    }

    @Test func modifierPredicate() {
        for name in ["ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight", "MetaLeft", "MetaRight", "CapsLock", "Fn"] {
            #expect(KeyCodeMap.isModifier(code(name)!), "\(name)")
        }
        #expect(!KeyCodeMap.isModifier(code("KeyA")!))
        #expect(!KeyCodeMap.isModifier(code("Space")!))
    }
}
