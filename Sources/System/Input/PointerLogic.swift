import CoreGraphics
import Foundation

/// Pure pointer logic: coordinate mapping, button-mask -> event sequence, click counting.
/// Kept free of CGEvent so it can be tested without any system state.
enum PointerMapping {
    /// Maps a normalized 0...65535 position onto `bounds` (global point space). The last coordinate maps to
    /// the last point inside the display (`origin + size - 1`), so the far edge is reachable and never lands
    /// on a neighbouring display. The result is rounded to whole points. Works for non-zero and negative origins.
    static func point(x: UInt16, y: UInt16, in bounds: CGRect) -> CGPoint {
        let spanX = max(bounds.width - 1, 0)
        let spanY = max(bounds.height - 1, 0)
        return CGPoint(
            x: (bounds.origin.x + Double(x) / 65535.0 * spanX).rounded(),
            y: (bounds.origin.y + Double(y) / 65535.0 * spanY).rounded())
    }
}

enum MouseButton: Int, CaseIterable, Sendable {
    case left, right, middle

    /// DOM `MouseEvent.buttons` bit.
    var mask: UInt8 {
        switch self {
        case .left: 1
        case .right: 2
        case .middle: 4
        }
    }
}

/// One mouse event to post, derived from a change of the pressed-button mask.
enum MouseAction: Equatable, Sendable {
    case move
    case drag(MouseButton)
    case down(MouseButton)
    case up(MouseButton)
}

enum PointerPlanner {
    static let buttonMask: UInt8 = 0b111

    /// The events that turn the previous button mask into the new one.
    /// - Releases come before presses when both happen in one message.
    /// - If the pointer also moved, a move (no button held before) or drag (a button was held) is posted
    ///   first, so a press or release lands at the right place.
    /// - With no button change: a drag while any button is held, a plain move otherwise, and nothing at all
    ///   if the pointer did not move.
    static func plan(old: UInt8, new: UInt8, moved: Bool) -> [MouseAction] {
        let old = old & buttonMask
        let new = new & buttonMask
        var actions: [MouseAction] = []
        if old == new {
            guard moved else { return [] }
            if let held = primaryButton(of: new) { actions.append(.drag(held)) } else { actions.append(.move) }
            return actions
        }
        if moved {
            if let held = primaryButton(of: old) { actions.append(.drag(held)) } else { actions.append(.move) }
        }
        for button in MouseButton.allCases where old & button.mask != 0 && new & button.mask == 0 {
            actions.append(.up(button))
        }
        for button in MouseButton.allCases where old & button.mask == 0 && new & button.mask != 0 {
            actions.append(.down(button))
        }
        return actions
    }

    /// The button that names a drag: left, then right, then middle.
    static func primaryButton(of mask: UInt8) -> MouseButton? {
        MouseButton.allCases.first { mask & $0.mask != 0 }
    }
}

/// Click counts for double and triple clicks, with an injectable clock (the caller passes `now`).
/// A press continues a sequence when it is the same button, within the double-click interval of the previous
/// press and within a small distance of it.
struct ClickCounter {
    /// Maximum distance in points, per axis, between presses of one sequence.
    var maxDistance: Double = 6
    private var last: (button: MouseButton, point: CGPoint, time: TimeInterval, count: Int)?

    init(maxDistance: Double = 6) { self.maxDistance = maxDistance }

    /// Registers a press and returns its click count (1 = single, 2 = double, 3 = triple, ...).
    mutating func registerDown(button: MouseButton, at point: CGPoint, now: TimeInterval, interval: TimeInterval) -> Int {
        var count = 1
        if let last, last.button == button, now - last.time < interval, now >= last.time,
           abs(point.x - last.point.x) <= maxDistance, abs(point.y - last.point.y) <= maxDistance {
            count = last.count + 1
        }
        last = (button, point, now, count)
        return count
    }
}
