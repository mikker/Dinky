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
        1 = ['workspace 1', 'mode main']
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
        #expect(second.commands == ["workspace 1", "mode main"])

        engine.dispatch(first.commands, predicted: first.predicted)
        #expect(engine.match(pick1) == nil)

        engine.dispatch(second.commands, predicted: second.predicted)
        #expect(engine.match(pick1) == nil)
        #expect(announced == ["move", "main"])

        engine.setMode("move")
        #expect(engine.match(pick1)?.commands == ["workspace 1", "mode main"])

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
        #expect(chained.match(pick1)?.commands == ["workspace 1", "mode main"])
    }

    @Test func predictsOnlyModesBeforePotentiallyDeferredMoves() throws {
        let config = try Config.parse("""
        [mode.main]
        1 = ['move-window-to-workspace 1 --follow', 'mode move']
        2 = ['mode move', 'move-window-to-workspace next --window-id 42', 'mode main']
        [mode.move]
        3 = 'workspace 3'
        """)
        weak var target: HotkeyEngine?
        let engine = HotkeyEngine { commands in
            if commands.first == "mode move" { target?.setMode("move") }
            // The move and its continuation are still pending.
        }
        target = engine
        engine.load(modes: config.modes, sides: config.modifiers)
        let probe = KeyPress(try KeyCombo("3"))
        let first = try #require(engine.match(KeyPress(try KeyCombo("1"))))
        #expect(!first.predicted)
        #expect(engine.match(probe) == nil)
        engine.dispatch(first.commands, predicted: first.predicted)
        #expect(engine.match(probe) == nil)
        engine.setMode("move")
        #expect(engine.match(probe) != nil)

        engine.setMode("main")
        let second = try #require(engine.match(KeyPress(try KeyCombo("2"))))
        #expect(second.predicted)
        #expect(engine.match(probe) != nil)
        engine.dispatch(second.commands, predicted: second.predicted)
        #expect(engine.match(probe) != nil)
        engine.setMode("main")
        #expect(engine.match(probe) == nil)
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

    @Test func dockPIDCacheSynchronizesReadsAndRefreshesOnlyWhenDead() {
        let lock = NSLock()
        var alivePID: pid_t = 100
        var lookups = 0
        let cache = DockPIDCache(
            isAlive: { pid in lock.withLock { pid == alivePID } },
            lookup: { lock.withLock { lookups += 1; return alivePID } }
        )

        #expect(cache.current() == 100)
        #expect(cache.current() == 100)
        #expect(lock.withLock { lookups } == 1)

        // Concurrent reads against a live PID never re-enter lookup.
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            #expect(cache.current() == 100)
        }
        #expect(lock.withLock { lookups } == 1)

        // When the cached PID dies, lookup refreshes it.
        lock.withLock { alivePID = 200 }
        #expect(cache.current() == 200)
        #expect(lock.withLock { lookups } == 2)
    }

    @Test func hotkeyEngineMatchesEventAtomicallyWithSidesAndModes() throws {
        let config = try Config.parse("""
        [mode.main]
        alt-m = 'mode move'

        [mode.move]
        1 = 'mode main'
        """)
        let engine = HotkeyEngine { _ in }
        engine.load(modes: config.modes, sides: config.modifiers)

        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 46, keyDown: true))
        event.flags = .maskAlternate
        let matched = try #require(engine.match(event))
        #expect(matched.commands == ["mode move"])
        #expect(matched.predicted)
    }

    @Test func normalWindowCandidatesFiltersByPIDAndIsNormal() {
        let now = Date()
        func make(_ id: UInt32, pid: pid_t, normal: Bool) -> Window {
            Window(identity: Window.Identity(id: id, pid: pid, firstSeen: now),
                   appName: "App", bundleID: "com.example.app",
                   frame: CGRect(x: 0, y: 0, width: 200, height: 200),
                   level: normal ? 0 : 3, spaceID: 1,
                   isOrderedIn: true, isDocument: true, isVisible: true, isMinimized: false,
                   cornerRadius: 0)
        }
        let known: [UInt32: Window] = [
            1: make(1, pid: 10, normal: true),
            2: make(2, pid: 10, normal: false),
            3: make(3, pid: 20, normal: true),
            4: make(4, pid: 10, normal: true),
        ]
        #expect(normalWindowCandidates(of: 10, in: known) == [NSNumber(value: 1), NSNumber(value: 4)])
        #expect(normalWindowCandidates(of: 20, in: known) == [NSNumber(value: 3)])
        #expect(normalWindowCandidates(of: 30, in: known).isEmpty)
    }
}
