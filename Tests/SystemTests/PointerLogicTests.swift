import CoreGraphics
import Foundation
import Testing
@testable import KumandaSystem

@Suite struct PointerMappingTests {
    @Test func originAtZero() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        #expect(PointerMapping.point(x: 0, y: 0, in: bounds) == CGPoint(x: 0, y: 0))
        // The far corner is the last point inside the display, not one past it.
        #expect(PointerMapping.point(x: 65535, y: 65535, in: bounds) == CGPoint(x: 1439, y: 899))
        #expect(PointerMapping.point(x: 32768, y: 32768, in: bounds) == CGPoint(x: 720, y: 450))
    }

    @Test func nonZeroPositiveOrigin() {
        // A display to the right of the main one.
        let bounds = CGRect(x: 1440, y: 0, width: 2560, height: 1440)
        #expect(PointerMapping.point(x: 0, y: 0, in: bounds) == CGPoint(x: 1440, y: 0))
        #expect(PointerMapping.point(x: 65535, y: 65535, in: bounds) == CGPoint(x: 1440 + 2559, y: 1439))
        #expect(PointerMapping.point(x: 32768, y: 0, in: bounds) == CGPoint(x: 2720, y: 0))
    }

    @Test func negativeOrigin() {
        // A display to the left of and above the main one.
        let bounds = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        #expect(PointerMapping.point(x: 0, y: 0, in: bounds) == CGPoint(x: -1920, y: -200))
        #expect(PointerMapping.point(x: 65535, y: 65535, in: bounds) == CGPoint(x: -1, y: 879))
        let middle = PointerMapping.point(x: 32768, y: 32768, in: bounds)
        #expect(middle == CGPoint(x: -960, y: 340))
    }

    @Test func staysInsideTheDisplayForEveryInput() {
        let bounds = CGRect(x: -500, y: 300, width: 1337, height: 701)
        for value in stride(from: 0, through: 65535, by: 257) {
            let point = PointerMapping.point(x: UInt16(value), y: UInt16(value), in: bounds)
            #expect(point.x >= bounds.minX && point.x <= bounds.maxX - 1)
            #expect(point.y >= bounds.minY && point.y <= bounds.maxY - 1)
        }
    }

    @Test func degenerateDisplayMapsToItsOrigin() {
        let bounds = CGRect(x: 10, y: 20, width: 1, height: 1)
        #expect(PointerMapping.point(x: 65535, y: 65535, in: bounds) == CGPoint(x: 10, y: 20))
    }

    @Test func fixedDisplayProviderReportsItsGeometry() {
        let geometry = DisplayGeometry(displayID: 7, bounds: CGRect(x: -100, y: 0, width: 800, height: 600), pixelSize: CGSize(width: 1600, height: 1200))
        let provider = DisplayProvider(fixed: geometry)
        #expect(provider.bounds == geometry.bounds)
        #expect(provider.displayID == 7)
        #expect(provider.geometry.isUsable)
        #expect(!DisplayGeometry(displayID: 0, bounds: .zero, pixelSize: .zero).isUsable)
    }

    @Test func mainDisplayProviderResolvesLive() {
        // Runs without a window server grant: only reads display geometry.
        let geometry = DisplayProvider.main.geometry
        #expect(geometry.displayID == CGMainDisplayID())
        #expect(geometry.bounds == CGDisplayBounds(CGMainDisplayID()))
    }
}

@Suite struct PointerPlannerTests {
    @Test func movesAndDragsWithoutButtonChanges() {
        #expect(PointerPlanner.plan(old: 0, new: 0, moved: true) == [.move])
        #expect(PointerPlanner.plan(old: 0, new: 0, moved: false) == [])
        #expect(PointerPlanner.plan(old: 1, new: 1, moved: true) == [.drag(.left)])
        #expect(PointerPlanner.plan(old: 2, new: 2, moved: true) == [.drag(.right)])
        #expect(PointerPlanner.plan(old: 4, new: 4, moved: true) == [.drag(.middle)])
        #expect(PointerPlanner.plan(old: 1, new: 1, moved: false) == [])
    }

    @Test func pressAndRelease() {
        #expect(PointerPlanner.plan(old: 0, new: 1, moved: false) == [.down(.left)])
        #expect(PointerPlanner.plan(old: 1, new: 0, moved: false) == [.up(.left)])
        #expect(PointerPlanner.plan(old: 0, new: 2, moved: false) == [.down(.right)])
        #expect(PointerPlanner.plan(old: 0, new: 4, moved: false) == [.down(.middle)])
        #expect(PointerPlanner.plan(old: 4, new: 0, moved: false) == [.up(.middle)])
    }

    @Test func pointerMovingWithTheChangePostsAMoveFirst() {
        #expect(PointerPlanner.plan(old: 0, new: 1, moved: true) == [.move, .down(.left)])
        #expect(PointerPlanner.plan(old: 1, new: 0, moved: true) == [.drag(.left), .up(.left)])
    }

    @Test func releasesComeBeforePressesInOneMessage() {
        #expect(PointerPlanner.plan(old: 1, new: 2, moved: false) == [.up(.left), .down(.right)])
        #expect(PointerPlanner.plan(old: 1, new: 3, moved: false) == [.down(.right)])
        #expect(PointerPlanner.plan(old: 3, new: 1, moved: false) == [.up(.right)])
        #expect(PointerPlanner.plan(old: 0, new: 7, moved: false) == [.down(.left), .down(.right), .down(.middle)])
        #expect(PointerPlanner.plan(old: 7, new: 0, moved: false) == [.up(.left), .up(.right), .up(.middle)])
    }

    @Test func dragNamesTheFirstHeldButton() {
        #expect(PointerPlanner.plan(old: 3, new: 3, moved: true) == [.drag(.left)])
        #expect(PointerPlanner.plan(old: 6, new: 6, moved: true) == [.drag(.right)])
    }

    @Test func unknownButtonBitsAreIgnored() {
        #expect(PointerPlanner.plan(old: 0, new: 0b1000, moved: false) == [])
        #expect(PointerPlanner.plan(old: 0, new: 0b1001, moved: false) == [.down(.left)])
    }

    @Test func aFullClickDragSequence() {
        var held: UInt8 = 0
        var all: [MouseAction] = []
        for (buttons, moved) in [(UInt8(0), true), (1, false), (1, true), (1, true), (0, false)] {
            all += PointerPlanner.plan(old: held, new: buttons, moved: moved)
            held = buttons
        }
        #expect(all == [.move, .down(.left), .drag(.left), .drag(.left), .up(.left)])
    }
}

@Suite struct ClickCounterTests {
    private let interval = 0.5

    @Test func countsDoubleAndTripleClicks() {
        var counter = ClickCounter()
        let p = CGPoint(x: 100, y: 100)
        #expect(counter.registerDown(button: .left, at: p, now: 10.0, interval: interval) == 1)
        #expect(counter.registerDown(button: .left, at: p, now: 10.3, interval: interval) == 2)
        #expect(counter.registerDown(button: .left, at: p, now: 10.6, interval: interval) == 3)
    }

    @Test func slowClicksStartOver() {
        var counter = ClickCounter()
        let p = CGPoint(x: 100, y: 100)
        #expect(counter.registerDown(button: .left, at: p, now: 10.0, interval: interval) == 1)
        #expect(counter.registerDown(button: .left, at: p, now: 10.5, interval: interval) == 1) // exactly the interval: too slow
        #expect(counter.registerDown(button: .left, at: p, now: 11.5, interval: interval) == 1)
    }

    @Test func distanceThreshold() {
        var counter = ClickCounter()
        #expect(counter.registerDown(button: .left, at: CGPoint(x: 100, y: 100), now: 1.0, interval: interval) == 1)
        #expect(counter.registerDown(button: .left, at: CGPoint(x: 106, y: 94), now: 1.1, interval: interval) == 2)  // within 6 pt
        #expect(counter.registerDown(button: .left, at: CGPoint(x: 120, y: 94), now: 1.2, interval: interval) == 1)  // too far
    }

    @Test func differentButtonsDoNotChain() {
        var counter = ClickCounter()
        let p = CGPoint(x: 5, y: 5)
        #expect(counter.registerDown(button: .left, at: p, now: 1.0, interval: interval) == 1)
        #expect(counter.registerDown(button: .right, at: p, now: 1.1, interval: interval) == 1)
        #expect(counter.registerDown(button: .right, at: p, now: 1.2, interval: interval) == 2)
        #expect(counter.registerDown(button: .left, at: p, now: 1.3, interval: interval) == 1)
    }

    @Test func intervalIsReadPerClick() {
        var counter = ClickCounter()
        let p = CGPoint.zero
        _ = counter.registerDown(button: .left, at: p, now: 0, interval: 0.2)
        #expect(counter.registerDown(button: .left, at: p, now: 0.3, interval: 0.2) == 1)
        #expect(counter.registerDown(button: .left, at: p, now: 0.6, interval: 0.4) == 2)
    }

    @Test func aClockGoingBackwardsDoesNotCountAsAClickSequence() {
        var counter = ClickCounter()
        _ = counter.registerDown(button: .left, at: .zero, now: 10, interval: 0.5)
        #expect(counter.registerDown(button: .left, at: .zero, now: 9.9, interval: 0.5) == 1)
    }
}
