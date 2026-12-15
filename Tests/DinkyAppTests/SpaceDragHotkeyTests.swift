import CoreGraphics
import DinkyConfig
import Testing
@testable import dinky

struct SpaceDragHotkeyTests {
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
