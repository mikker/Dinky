import CoreGraphics
import Testing
@testable import dinky

struct MoveMouseAndFocusedDisplayTests {
    @Test func lazyCenterSkipsCursorAlreadyInsideArea() {
        let area = CGRect(x: 100, y: 200, width: 1000, height: 600)
        #expect(Dispatcher.lazyCenterWarpDestination(in: area, cursor: CGPoint(x: 100, y: 200)) == nil)
        #expect(Dispatcher.lazyCenterWarpDestination(in: area, cursor: CGPoint(x: 500, y: 400)) == nil)
    }

    @Test func lazyCenterWarpsToAreaMidpointWhenCursorOutsideOrUnavailable() {
        let area = CGRect(x: 100, y: 200, width: 1000, height: 600)
        let center = CGPoint(x: 600, y: 500)
        #expect(Dispatcher.lazyCenterWarpDestination(in: area, cursor: CGPoint(x: 99, y: 200)) == center)
        #expect(Dispatcher.lazyCenterWarpDestination(in: area, cursor: CGPoint(x: 1100, y: 500)) == center)
        #expect(Dispatcher.lazyCenterWarpDestination(in: area, cursor: nil) == center)
    }

    @Test func focusedDisplayHookReportsTransitionsBetweenConnectedDisplays() {
        var state = FocusedDisplayHookState(current: "A")
        let displays = ["A", "B", "C"]

        #expect(state.update(to: "A", displays: displays) == nil)
        let first = state.update(to: "B", displays: displays)
        #expect(first?.current == 2)
        #expect(first?.previous == 1)
        #expect(state.update(to: "B", displays: displays) == nil)

        let second = state.update(to: "C", displays: displays)
        #expect(second?.current == 3)
        #expect(second?.previous == 2)
    }

    @Test func focusedDisplayHookSeedsSilentlyAndSkipsDisconnectedPreviousDisplay() {
        var state = FocusedDisplayHookState()
        #expect(state.update(to: "A", displays: ["A", "B"]) == nil)
        #expect(state.current == "A")

        // Previous display A disconnects; focus lands on B without firing focused-display-changed.
        #expect(state.update(to: "B", displays: ["B"]) == nil)
        #expect(state.current == "B")

        // A reconnects and focus moves back to A; both are now connected, so the transition fires.
        let back = state.update(to: "A", displays: ["A", "B"])
        #expect(back?.current == 1)
        #expect(back?.previous == 2)
    }

    @Test func focusedDisplayHookIgnoresNilAndUnlistedCurrent() {
        var state = FocusedDisplayHookState(current: "A")
        #expect(state.update(to: nil, displays: ["A", "B"]) == nil)
        #expect(state.current == "A")

        // Unlisted UUID updates current without emitting; next move from it does not emit either.
        #expect(state.update(to: "ghost", displays: ["A", "B"]) == nil)
        #expect(state.current == "ghost")
        #expect(state.update(to: "B", displays: ["A", "B"]) == nil)
        #expect(state.current == "B")
    }

    @Test func displayModelNotifiesOnlyWhenFocusOverrideChanges() {
        let model = DisplayModel(readSnapshot: { [] })
        var changes = 0
        model.onFocusOverrideChange = { changes += 1 }

        model.focusOverride = nil
        #expect(changes == 0)

        model.focusOverride = "B"
        #expect(changes == 1)

        model.focusOverride = "B"
        #expect(changes == 1)

        model.focusOverride = nil
        #expect(changes == 2)
    }
}
