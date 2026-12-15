import DinkyPrivate
import Foundation
import Testing
@testable import dinky

struct SpaceDragGestureTests {
    private final class Rig {
        let screen = DinkyDisplay()
        let point = CGPoint(x: 50, y: 60)
        var mouse = CGPoint.zero
        var spaces: [UInt64] = [40]
        var time = 0.0
        var modifiersUntil = 0.0
        var busy = false
        var log: [String] = []
        var onKey: () throws -> Void = {}
        var onRelease: () -> Void = {}

        init() {
            screen.uuid = "A"
            screen.currentSpaceID = 40
            screen.spaces = [90, 40, 10, 20].map { id in
                let space = DinkySpace()
                space.spaceID = UInt64(id)
                space.type = .user
                return space
            }
        }

        func run(to: UInt64 = 10, safe: Bool = true) throws {
            let session = SpaceDragGesture.Session(
                display: { self.screen }, memberships: { self.spaces },
                buttonsDown: { self.busy }, modifiersDown: { self.time < self.modifiersUntil },
                cursor: { self.mouse }, warp: { p in
                    self.log.append(p == .zero ? "restore" : "warp")
                    self.mouse = p
                    return true
                }, press: { self.log.append("down") }, release: { p in
                    #expect(p == self.mouse)
                    self.log.append("up")
                    self.onRelease()
                }, systemEvents: { key in
                    guard let key else { self.log.append("permission"); return }
                    self.log.append(String(key))
                    try self.onKey()
                }, now: { self.time }, sleep: { self.time += $0 }
            )
            try session.run(window: 7, from: 40, to: to, point: point) { p, w in
                self.log.append("check")
                return safe && p == self.mouse && w == 7
            }
        }
    }

    @Test(arguments: [UInt64(90), 10]) func followsLiveOrder(to: UInt64) throws {
        let rig = Rig()
        rig.modifiersUntil = 0.3
        rig.onKey = { [unowned rig] in rig.screen.currentSpaceID = to }
        rig.onRelease = { [unowned rig] in rig.spaces = [to] }
        try rig.run(to: to)
        #expect(rig.log == ["permission", "warp", "check", "down", to == 90 ? "123" : "124", "up", "restore"])
    }

    @Test func refusesUnsafeStarts() {
        let rig = Rig()
        rig.busy = true
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        rig.busy = false
        rig.modifiersUntil = 2
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(rig.time < 1.1 && rig.log.isEmpty)
        rig.modifiersUntil = 0
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run(safe: false) }
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run(to: 90_000) }
        rig.screen.spaces[2].type = .fullscreen
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run(to: 20) }
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        rig.screen.spaces[2].type = .user
        rig.screen.currentSpaceID = 10
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        rig.screen.currentSpaceID = 40
        rig.spaces = [40, 10]
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(!rig.log.contains("down") && rig.mouse == .zero)
    }

    @Test func releasesWithoutStealingMovedPointerOnKeyFailure() {
        let rig = Rig()
        rig.onKey = { [unowned rig] in
            rig.mouse = CGPoint(x: 400, y: 80)
            throw SpaceDragGesture.Failure("timeout")
        }
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(rig.log.suffix(3) == ["down", "124", "up"])
        #expect(rig.mouse.x == 400)
    }

    @Test func rejectsAnotherDisplayAtTheSamePoint() {
        let rig = Rig()
        rig.onKey = { [unowned rig] in rig.screen.currentSpaceID = 10 }
        rig.onRelease = { [unowned rig] in
            rig.screen.uuid = "B"
            rig.spaces = [10]
        }
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(rig.log.suffix(2) == ["up", "restore"])
    }

    @Test func requiresExactArrivalAndBoundsWaits() {
        for (current, spaces): (UInt64, [UInt64]) in [(40, [10]), (90, [90]), (10, [40]), (10, [10, 40])] {
            let rig = Rig()
            rig.onKey = { [unowned rig] in
                rig.screen.currentSpaceID = current
                rig.spaces = spaces
            }
            #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
            #expect(rig.log.suffix(2) == ["up", "restore"])
            #expect(rig.time < 1.5)
        }
    }
}
