import CoreGraphics
import DinkyConfig
import Testing
@testable import dinky

struct SpaceDragHotkeyTests {
    @Test func taggedReleasesNeverCountAsClicks() throws {
        let gate = SpaceDragGesture.Gate()
        let engine = HotkeyEngine(gesture: gate) { _ in }
        #expect(!engine.isTapOperational)
        var clicks: [CGPoint] = []
        engine.onLeftMouseUp = { clicks.append($0) }
        let point = CGPoint(x: 34, y: 56)
        let mouse = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                         mouseCursorPosition: point, mouseButton: .left))
        mouse.setIntegerValueField(.eventSourceUserData, value: 0x44494E4B44524147)
        for reset in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            #expect(engine.handle(.leftMouseDown, mouse) != nil)
            #expect(TileDragInput(hotkeys: engine, buttonDown: true) == .spaceDrag)
            #expect(TileDragInput(hotkeys: engine, buttonDown: false) == .spaceDrag)
            try gate.begin()
            #expect(engine.handle(reset, mouse) != nil)
            #expect(throws: SpaceDragGesture.Failure.self) { try gate.check() }
            gate.end()
            #expect(TileDragInput(hotkeys: engine, buttonDown: true) == .spaceDrag)
            #expect(engine.handle(.leftMouseUp, mouse) != nil)
        }
        #expect(engine.handle(.leftMouseDown, mouse) != nil)
        #expect(engine.handle(.leftMouseUp, mouse) != nil)
        #expect(TileDragInput(hotkeys: engine, buttonDown: false) == .released)
        #expect(clicks.isEmpty)

        #expect(engine.handle(.leftMouseDown, mouse) != nil)
        let ordinary = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                            mouseCursorPosition: point, mouseButton: .left))
        ordinary.setIntegerValueField(.eventSourceUserData, value: 42)
        try gate.begin()
        #expect(engine.handle(.leftMouseDown, ordinary) != nil)
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.check() }
        gate.end()
        #expect(engine.handle(.leftMouseUp, ordinary) != nil)
        #expect(TileDragInput(hotkeys: engine, buttonDown: true) == .spaceDrag)
        #expect(engine.handle(.leftMouseUp, mouse) != nil)
        #expect(clicks.isEmpty)
        #expect(engine.handle(.leftMouseUp, ordinary) != nil)
        #expect(clicks == [point])
    }

    @Test func missedTaggedDownStillIsolatesLocalHoldUntilRelease() throws {
        let gate = SpaceDragGesture.Gate()
        let engine = HotkeyEngine(gesture: gate) { _ in }
        let event = try #require(CGEvent(source: nil))
        try gate.begin()
        defer { gate.end() }
        try gate.press(down: {}, up: { _ in })
        #expect(engine.handle(.tapDisabledByTimeout, event) != nil)
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.check() }
        #expect(TileDragInput(hotkeys: engine, buttonDown: true) == .spaceDrag)
        gate.release(at: .zero)
        #expect(!engine.spaceDragHeld)
    }

    @Test func holdBeginningDuringButtonQueryIsIgnoredAndLostReleaseExpires() throws {
        var now = ContinuousClock.now
        let engine = HotkeyEngine(now: { now }) { _ in }
        let mouse = try #require(CGEvent(source: nil))
        mouse.setIntegerValueField(.eventSourceUserData, value: 0x44494E4B44524147)
        let input = TileDragInput(hotkeys: engine, buttonDown: engine.handle(.leftMouseDown, mouse) != nil)
        #expect(input == .spaceDrag)
        now += .seconds(5)
        #expect(engine.handle(.tapDisabledByTimeout, mouse) != nil)
        #expect(engine.spaceDragHeld)
        now += .seconds(2)
        #expect(TileDragInput(hotkeys: engine, buttonDown: true) == .pressed)
    }

    @Test func interruptedShortcutOutlivesTaggedUpWithoutExtendingClickIsolation() throws {
        var now = ContinuousClock.now
        let gate = SpaceDragGesture.Gate(now: { now })
        let engine = HotkeyEngine(now: { now }, gesture: gate) { _ in }
        let config = try Config.parse("""
        [mode.main]
        ctrl-right = 'workspace next'
        """)
        engine.load(modes: config.modes, sides: config.modifiers)
        let mouse = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 124, keyDown: true))
        key.flags = .maskControl
        var clicks = 0
        engine.onLeftMouseUp = { _ in clicks += 1 }

        for interrupt in [true, false] {
            try gate.begin()
            mouse.setIntegerValueField(.eventSourceUserData, value: 0x44494E4B44524147)
            try gate.press(down: {}, up: { _ in })
            _ = engine.handle(.leftMouseDown, mouse)
            if interrupt {
                #expect(throws: SpaceDragGesture.Failure.self) {
                    try gate.sendShortcut {
                        gate.cancel()
                        try gate.check()
                    }
                }
            } else {
                try gate.sendShortcut {}
            }
            gate.release(at: .zero)
            _ = engine.handle(.leftMouseUp, mouse)
            #expect(TileDragInput(hotkeys: engine, buttonDown: false) == .released)
            #expect((engine.match(key) == nil) == interrupt)
            gate.end()
            if interrupt {
                #expect(clicks == 0)
                let ordinary = try #require(CGEvent(source: nil))
                ordinary.setIntegerValueField(.eventSourceUserData, value: 42)
                #expect(engine.handle(.leftMouseUp, ordinary) != nil)
                #expect(clicks == 1)
                now += .milliseconds(300)
                #expect(engine.handle(.keyDown, key) != nil)
                now += .milliseconds(250)
                #expect(engine.match(key) != nil)
            }
        }
    }

    @Test func onlyTaggedHoldsPassNativeSpaceShortcuts() throws {
        let config = try Config.parse("""
        [mode.main]
        ctrl-left = 'workspace prev'
        ctrl-right = 'workspace next'

        [mode.move]
        ctrl-left = 'mode main'
        ctrl-right = 'mode main'
        ctrl-shift-left = 'workspace prev'
        ctrl-alt-left = 'workspace prev'
        ctrl-cmd-left = 'workspace prev'
        ctrl-up = 'workspace prev'
        left = 'workspace prev'
        """)
        let engine = HotkeyEngine { _ in }
        engine.load(modes: config.modes, sides: config.modifiers)

        // Feed the tap directly; never post input to the session.
        let mouse = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true))
        func passes(_ code: Int64, _ flags: CGEventFlags = .maskControl) -> Bool {
            key.setIntegerValueField(.keyboardEventKeycode, value: code)
            key.flags = flags
            return engine.handle(.keyDown, key) != nil
        }

        #expect(!passes(123))
        #expect(engine.handle(.leftMouseDown, mouse) != nil)
        #expect(!passes(124))
        #expect(engine.handle(.leftMouseUp, mouse) != nil)

        mouse.setIntegerValueField(.eventSourceUserData, value: 0x44494E4B44524147)
        #expect(engine.handle(.leftMouseDown, mouse) != nil)
        #expect(passes(123))
        #expect(passes(124, [.maskControl, .maskSecondaryFn, .maskNumericPad]))
        #expect(engine.handle(.keyUp, key) != nil)
        #expect(engine.handle(.tapDisabledByUserInput, mouse) != nil)
        let ordinary = try #require(CGEvent(source: nil))
        ordinary.setIntegerValueField(.eventSourceUserData, value: 42)
        #expect(engine.handle(.leftMouseDown, ordinary) != nil)
        #expect(engine.handle(.leftMouseUp, ordinary) != nil)
        #expect(engine.spaceDragHeld)
        engine.setMode("move")
        #expect(passes(123))
        #expect(passes(124))
        // A swallowed mode binding would have predicted main before these keys.
        #expect(!passes(123, [.maskControl, .maskShift]))
        #expect(!passes(123, [.maskControl, .maskAlternate]))
        #expect(!passes(123, [.maskControl, .maskCommand]))
        #expect(!passes(123, []))
        #expect(!passes(126))
        #expect(engine.handle(.leftMouseUp, mouse) != nil)
        #expect(!passes(123))
    }
}
