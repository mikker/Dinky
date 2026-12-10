import CoreGraphics
import DinkyConfig
import DinkyPrivate
import Foundation
import Testing
@testable import dinky

struct PerformanceSafetyTests {
    @Test func appSwitcherTrackerCommitsCmdTabAndCancelsOnEscapeQuitHide() {
        var tracker = AppSwitcherTracker()
        func release(_ flags: CGEventFlags = []) -> Bool { tracker.handleFlagsChanged(flags: flags) }

        tracker.handleKeyDown(keycode: 48, flags: [.maskCommand, .maskControl, .maskAlternate])
        #expect(!tracker.active && !release())

        tracker.handleKeyDown(keycode: 48, flags: .maskCommand)
        #expect(tracker.active && release() && !tracker.active)

        tracker.handleKeyDown(keycode: 48, flags: [.maskCommand, .maskShift])
        #expect(release(.maskShift))

        for cancelKey: Int64 in [53, 12, 4] {
            tracker.handleKeyDown(keycode: 48, flags: .maskCommand)
            tracker.handleKeyDown(keycode: cancelKey, flags: .maskCommand)
            #expect(!tracker.active && !release())
        }

        tracker.handleKeyDown(keycode: 48, flags: .maskCommand)
        tracker.handleKeyDown(keycode: 12, flags: .maskCommand)
        tracker.handleKeyDown(keycode: 48, flags: .maskCommand)
        #expect(release())
    }

    @Test func hotkeyEngineUpdatesTapModeSynchronouslyAndIgnoresStaleMainModeWrites() throws {
        let config = try Config.parse("""
        [mode.main]
        alt-m = 'mode move'

        [mode.move]
        1 = ['move-window-to-workspace 1 --follow', 'mode main']
        esc = 'mode main'
        """)
        var engineRef: HotkeyEngine?
        let engine = HotkeyEngine { commands in
            for line in commands where line.hasPrefix("mode ") {
                engineRef?.setMode(String(line.dropFirst(5)))
            }
        }
        engineRef = engine
        var announced: [String] = []
        engine.onModeChange = { mode, _ in announced.append(mode) }
        engine.load(modes: config.modes, sides: config.modifiers)

        let enterMove = KeyPress(try KeyCombo("alt-m"))
        let pick1 = KeyPress(try KeyCombo("1"))

        #expect(engine.match(pick1) == nil)
        let first = try #require(engine.match(enterMove))
        #expect(first.commands == ["mode move"])
        let second = try #require(engine.match(pick1))
        #expect(second.commands == ["move-window-to-workspace 1 --follow", "mode main"])

        engine.dispatch(first.commands, predicted: first.predicted)
        #expect(engine.match(pick1) == nil)

        engine.dispatch(second.commands, predicted: second.predicted)
        #expect(engine.match(pick1) == nil)
        #expect(announced == ["move", "main"])

        engine.setMode("move")
        #expect(engine.match(pick1)?.commands == ["move-window-to-workspace 1 --follow", "mode main"])

        // Reloading config mid-dispatch (even with a queued second mode key) keeps tapMode & reportedMode in sync.
        var reloadRef: HotkeyEngine?
        let chained = HotkeyEngine { commands in
            for line in commands {
                if line == "reload-config" { reloadRef?.load(modes: config.modes, sides: config.modifiers) }
                else if line.hasPrefix("mode ") { reloadRef?.setMode(String(line.dropFirst(5))) }
            }
        }
        reloadRef = chained
        chained.load(modes: config.modes, sides: config.modifiers)
        let queued = try #require(chained.match(enterMove))
        chained.dispatch(["reload-config", "mode main"], predicted: false)
        chained.dispatch(queued.commands, predicted: queued.predicted)
        #expect(chained.currentMode == "move")
        #expect(chained.match(pick1)?.commands == ["move-window-to-workspace 1 --follow", "mode main"])
    }

    @Test func directSwitchGateHandlesDockClicksCmdTabExpiryAndSingleUseConsumption() {
        var gate = DirectSwitchGate(window: 350)
        func take(_ now: UInt64) -> DirectSwitchGate.Consumption { gate.takeForConsume(at: now) }

        gate.noteLeftMouseUp(at: CGPoint(x: 500, y: 1110), time: 1000)
        #expect(gate.hasPendingClick(recordedAt: 1000))
        gate.resolvePendingClick(recordedAt: 1000, hitDock: true)
        #expect(!gate.hasPendingClick(recordedAt: 1000))
        #expect(take(1050) == .dockClick)
        #expect(take(1060) == .none)

        let pt = CGPoint(x: 500, y: 1110)
        gate.noteLeftMouseUp(at: pt, time: 2000)
        #expect(take(2020) == .checkPoint(pt))
        gate.resolvePendingClick(recordedAt: 2000, hitDock: true)
        #expect(take(2030) == .none)

        gate.noteLeftMouseUp(at: CGPoint(x: 500, y: 500), time: 3000)
        gate.resolvePendingClick(recordedAt: 3000, hitDock: false)
        #expect(take(3020) == .none)

        gate.noteAppSwitcherCommit(at: 4000)
        #expect(take(4100) == .appSwitcher)
        gate.noteAppSwitcherCommit(at: 4500)
        #expect(take(4900) == .none)
    }
}
