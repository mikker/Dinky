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
        var hit: CGWindowID = 7
        var cancelled = false
        var onSleep: () -> Void = {}
        var duringScript: (Int?, () throws -> Void) throws -> Void = { _, _ in }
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
                display: { self.log.append("display"); return self.screen },
                identifier: { _ in "Main" }, current: { id in
                    #expect(id == "Main")
                    return self.screen.currentSpaceID
                }, hit: { p in
                    #expect(p == self.point)
                    self.log.append("hit")
                    return self.hit
                }, check: {
                    if self.cancelled { throw SpaceDragGesture.Failure("cancelled") }
                }, memberships: { self.spaces },
                buttonsDown: { self.busy }, modifiersDown: { self.time < self.modifiersUntil },
                cursor: { self.mouse }, warp: { p in
                    self.log.append(p == .zero ? "restore" : "warp")
                    self.mouse = p
                    return true
                }, press: { self.log.append("down") }, release: { p in
                    #expect(p == self.mouse)
                    self.log.append("up")
                    self.onRelease()
                }, systemEvents: { key, poll in
                    try self.duringScript(key, poll)
                    guard let key else { self.log.append("permission"); return }
                    self.log.append(String(key))
                    try self.onKey()
                }, now: { self.time }, sleep: { self.time += $0; self.onSleep() }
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
        #expect(rig.log == ["permission", "warp", "check", "display", "hit", "down",
                            to == 90 ? "123" : "124", "up", "display", "restore"])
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

    @Test func displacementSeenOnlyAtReleaseStillForfeitsRestoration() {
        let rig = Rig()
        rig.onKey = { [unowned rig] in
            rig.mouse.x += 1
            throw SpaceDragGesture.Failure("timeout")
        }
        rig.onRelease = { [unowned rig] in rig.mouse = rig.point }
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(rig.log.last == "up")
    }

    @Test func rejectsAnotherDisplayAtTheSamePoint() {
        let rig = Rig()
        rig.onKey = { [unowned rig] in rig.screen.currentSpaceID = 10 }
        rig.onRelease = { [unowned rig] in
            rig.screen.uuid = "B"
            rig.spaces = [10]
        }
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(rig.log.suffix(3) == ["up", "display", "restore"])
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

    @Test func rejectsOcclusionAfterValidation() {
        let rig = Rig()
        rig.hit = 8
        #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
        #expect(rig.log == ["permission", "warp", "check", "display", "hit", "restore"])
    }

    @Test(arguments: [true, false]) func interruptsScript(cancel: Bool) {
        for preflight in [true, false] {
            let rig = Rig()
            rig.duringScript = { [unowned rig] key, poll in
                guard (key == nil) == preflight else { return }
                if cancel { rig.cancelled = true } else { rig.mouse.x += 1 }
                defer { if !cancel { rig.mouse.x -= 1 } } // Returning cannot reclaim the pointer.
                try poll()
                Issue.record("Script continued after interruption")
            }
            #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
            #expect(rig.log.filter { $0 == "up" }.count == (preflight ? 0 : 1))
            #expect(rig.log.contains("restore") == (!preflight && cancel))
        }
    }

    @Test(arguments: [true, false]) func interruptsEachHeldWait(cancel: Bool) {
        for phase in ["down", "switch", "settle"] {
            let rig = Rig()
            rig.onKey = { [unowned rig] in
                if phase == "settle" { rig.screen.currentSpaceID = 10 }
            }
            rig.onSleep = { [unowned rig] in
                guard rig.log.last == (phase == "down" ? "down" : "124") else { return }
                if cancel { rig.cancelled = true } else { rig.mouse.x += 1 }
            }
            #expect(throws: SpaceDragGesture.Failure.self) { try rig.run() }
            #expect(rig.time < (phase == "down" ? 0.03 : 0.14))
            #expect(rig.log.filter { $0 == "up" }.count == 1)
            #expect(rig.log.contains("restore") == cancel)
        }
    }

    @Test func cancellationBetweenLastPollAndPressPreventsBothEvents() throws {
        let gate = SpaceDragGesture.Gate()
        try gate.begin()
        try gate.check()
        gate.cancel()
        #expect(throws: SpaceDragGesture.Failure.self) {
            try gate.press(down: { Issue.record("Stale down") }, up: { _ in Issue.record("Unpaired up") })
        }
        gate.end()
    }

    @Test func shutdownReleasesWhileWorkerIsBlocked() throws {
        let gate = SpaceDragGesture.Gate()
        let resume = DispatchSemaphore(value: 0)
        try gate.begin()
        var log: [String] = []
        try gate.press(down: { log.append("down") }, up: { log.append($0 == nil ? "fallback" : "worker") })
        DispatchQueue.global().async {
            _ = resume.wait(timeout: .now() + 2)
            gate.release(at: .zero)
            gate.end()
        }
        #expect(gate.shutdown(until: .now()) == .timedOut)
        #expect(log == ["down", "fallback"])
        resume.signal()
        #expect(gate.shutdown(until: .now() + 1) == .success)
        #expect(log == ["down", "fallback"])
    }

    @Test func workerReleaseWinsBeforeBlockedCleanup() throws {
        let gate = SpaceDragGesture.Gate()
        try gate.begin()
        var positions: [CGPoint?] = []
        try gate.press(down: {}, up: { positions.append($0) })
        gate.release(at: .zero)
        #expect(gate.shutdown(until: .now()) == .timedOut)
        gate.end()
        #expect(positions == [CGPoint.zero])
    }

    @Test func cancellationAllowsReuseButShutdownClosesAdmission() throws {
        let gate = SpaceDragGesture.Gate()
        try gate.begin()
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.begin() }
        gate.cancel()
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.check() }
        gate.end()
        try gate.begin()
        try gate.check()
        #expect(gate.shutdown(until: .now()) == .timedOut)
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.check() }
        gate.end()
        #expect(gate.shutdown(until: .now()) == .success)
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.begin() }
    }
}
