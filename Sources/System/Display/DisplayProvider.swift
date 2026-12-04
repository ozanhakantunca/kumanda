import CoreGraphics
import Foundation
import os

/// Where the streamed display is. Origin and size are in global point space (the space `CGEvent`
/// positions use), so the origin can be non-zero or negative when the display is not at the top left.
public struct DisplayGeometry: Sendable, Equatable {
    public var displayID: CGDirectDisplayID
    /// Global point-space bounds (`CGDisplayBounds`).
    public var bounds: CGRect
    /// Native pixel size of the current display mode (2x the point size on a Retina display).
    public var pixelSize: CGSize

    public init(displayID: CGDirectDisplayID, bounds: CGRect, pixelSize: CGSize) {
        self.displayID = displayID
        self.bounds = bounds
        self.pixelSize = pixelSize
    }

    /// False when there is no usable display (headless, asleep, mid-reconfiguration).
    public var isUsable: Bool { bounds.width >= 1 && bounds.height >= 1 && pixelSize.width >= 1 && pixelSize.height >= 1 }
}

/// Which display is streamed and where it is in global point space. Shared by the video source and the
/// input sink so pointer mapping always matches the picture. The geometry is read live on every access,
/// so it can never be stale after a display reconfiguration; `observeChanges` tells the source when to
/// restart capture.
public struct DisplayProvider: Sendable {
    /// The main display (the one with the menu bar), resolved at every use.
    public static let main = DisplayProvider { DisplayProvider.currentMainGeometry() }

    private let resolve: @Sendable () -> DisplayGeometry

    init(resolve: @escaping @Sendable () -> DisplayGeometry) {
        self.resolve = resolve
    }

    /// A fixed geometry, for tests.
    init(fixed geometry: DisplayGeometry) {
        self.resolve = { geometry }
    }

    public var geometry: DisplayGeometry { resolve() }
    public var bounds: CGRect { geometry.bounds }
    public var displayID: CGDirectDisplayID { geometry.displayID }

    /// Calls `handler` (on an unspecified thread) after any display reconfiguration. Hold the returned
    /// token for as long as you want notifications; cancel it or let it deinit to stop.
    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> DisplayChangeToken {
        DisplayReconfigurationMonitor.shared.add(handler)
    }

    static func currentMainGeometry() -> DisplayGeometry {
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        var pixels = bounds.size
        if let mode = CGDisplayCopyDisplayMode(id), mode.pixelWidth > 0, mode.pixelHeight > 0 {
            pixels = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        }
        return DisplayGeometry(displayID: id, bounds: bounds, pixelSize: pixels)
    }
}

final class DisplayChangeToken: @unchecked Sendable {
    private let id: UInt64
    init(id: UInt64) { self.id = id }
    func cancel() { DisplayReconfigurationMonitor.shared.remove(id) }
    deinit { cancel() }
}

/// One process-wide `CGDisplayRegisterReconfigurationCallback`, fanned out to handlers. The callback
/// arrives on the main run loop; handlers must hop to their own queue.
final class DisplayReconfigurationMonitor: @unchecked Sendable {
    static let shared = DisplayReconfigurationMonitor()

    private struct State {
        var nextID: UInt64 = 1
        var handlers: [UInt64: @Sendable () -> Void] = [:]
        var registered = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func add(_ handler: @escaping @Sendable () -> Void) -> DisplayChangeToken {
        let (id, needsRegistration): (UInt64, Bool) = state.withLock { s in
            let id = s.nextID
            s.nextID += 1
            s.handlers[id] = handler
            let first = !s.registered
            s.registered = true
            return (id, first)
        }
        if needsRegistration {
            CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
                // Each reconfiguration reports twice; act on the one after the change is complete.
                guard !flags.contains(.beginConfigurationFlag) else { return }
                DisplayReconfigurationMonitor.shared.fire()
            }, nil)
        }
        return DisplayChangeToken(id: id)
    }

    func remove(_ id: UInt64) {
        state.withLock { $0.handlers[id] = nil }
    }

    private func fire() {
        let handlers = state.withLock { Array($0.handlers.values) }
        for handler in handlers { handler() }
    }
}
