import AppKit
import CoreGraphics
import DinkyLayout
import Foundation
import Testing
@testable import dinky

struct RefocusTargetTests {
    @Test func locatesAClosedWindowUsingItsLastFrame() {
        let frames = [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 0, width: 1000, height: 800)]
        let displays = frames.enumerated().map { index, frame in
            Display(uuid: "\(index)", id: 0, frame: frame, visibleArea: frame, isMain: index == 0,
                    spaces: [UInt64(index + 1)], userSpaces: [UInt64(index + 1)], currentSpaceID: UInt64(index + 1))
        }
        let model = DisplayModel(readSnapshot: { displays })
        model.reconcile()
        #expect(model.display(containing: CGRect(x: 1200, y: 100, width: 400, height: 300))?.currentSpaceID == 2)
        #expect(model.display(containing: CGRect(x: -1000, y: 100, width: 400, height: 300)) == nil)
    }

    @Test(arguments: [false, true])
    func repairsOnlyMissingOrStaleKeyboardFocus(removed: Bool) {
        let input = RefocusInput(counts: [1, 2, 3, 4, 5])
        let source = RefocusWindow(id: 9, pid: 42, space: 10, display: "left")
        let repair = FocusRepair(leaving: source, removed: removed, input: input)
        #expect(repair.allows(keyboard: RefocusWindow(id: 0, pid: 0, space: 0, display: nil), input: input))
        #expect(repair.allows(keyboard: source, input: input))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 10, display: "left"), input: input))
        #expect(!repair.allows(keyboard: nil, input: input))
    }

    @Test func removalRepairsOnlyTheSameAppsOtherDisplayRedirect() {
        let input = RefocusInput(counts: [1, 2, 3, 4, 5, 6])
        let repair = FocusRepair(leaving: RefocusWindow(id: 9, pid: 42, space: 10, display: "left"), removed: true, input: input)
        #expect(repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 20, display: "right"), input: input))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 99, space: 20, display: "right"), input: input))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 11, display: "left"), input: input))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 20, display: nil), input: input))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 0, display: "right"), input: input))
        let unknown = FocusRepair(leaving: RefocusWindow(id: 9, pid: 0, space: 10, display: "left"), removed: true, input: input)
        #expect(!unknown.allows(keyboard: RefocusWindow(id: 3, pid: 0, space: 20, display: "right"), input: input))
    }

    @Test func minimizeLeavesTheSameAppsOtherDisplayKeyWindowAlone() {
        let input = RefocusInput(counts: [1, 2, 3, 4, 5, 6])
        let repair = FocusRepair(leaving: RefocusWindow(id: 9, pid: 42, space: 10, display: "left"), removed: false, input: input)
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 20, display: "right"), input: input))
    }

    @Test func aCompletedTabDragCannotAuthorizeARepair() {
        let input = RefocusInput(counts: [1, 2, 3, 4, 5, 6], dragged: true)
        let repair = FocusRepair(leaving: RefocusWindow(id: 9, pid: 42, space: 10, display: "left"), removed: true, input: input)
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 20, display: "right"), input: input))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 0, pid: 0, space: 0, display: nil), input: input))
    }

    @Test(arguments: 0..<8)
    func laterInputSupersedesTheRepair(event: Int) {
        let input = RefocusInput(counts: Array(1...8))
        var changed = input.counts
        changed[event] += 1
        let repair = FocusRepair(leaving: RefocusWindow(id: 9, pid: 42, space: 10, display: "left"), removed: true, input: input)
        #expect(!repair.allows(keyboard: RefocusWindow(id: 0, pid: 0, space: 0, display: nil), input: RefocusInput(counts: changed)))
        #expect(!repair.allows(keyboard: RefocusWindow(id: 3, pid: 42, space: 20, display: "right"), input: RefocusInput(counts: changed)))
    }

    @Test(arguments: [LayoutMode.tiles, .accordion])
    func removalAndStackingUseTheSameSuccessor(mode: LayoutMode) {
        var workspace = Workspace(bounds: CGRect(x: 0, y: 0, width: 1000, height: 800), algorithm: .dwindle(mode))
        for id in [WindowID(1), 2, 3] { workspace.insert(id) }
        workspace.focus(2)
        workspace.remove(2)
        #expect(workspace.focused != nil)
        #expect(workspace.focused != 2)
        #expect(workspace.layout().frames[workspace.focused!] != nil)
        // The coordinator uses this same focus for close, minimize and move-away, rather than another history.
        let successor = workspace.focused
        workspace.focus(successor!)
        #expect(workspace.focused == successor)
    }
}

struct FocusDepartureTests {
    let input = RefocusInput(counts: [1, 2, 3, 4, 5])

    @Test func aLaterDepartureUsesItsNotificationInput() {
        let later = RefocusInput(counts: [4, 3, 4, 4, 5])
        // A tab/pane close or a save sheet did not remove the window. There is no command record to retain.
        #expect(FocusDeparture().hadFocus(3, focused: 3, input: later))
    }

    @Test func theFocusedWindowHadFocus() {
        #expect(FocusDeparture().hadFocus(3, focused: 3, input: input))
    }

    @Test func aLossToNoWindowRemainsOwnedWithoutATimeout() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 0, input: input)
        #expect(loss.hadFocus(3, focused: 0, input: input))
    }

    @Test func aWindowTheUserHadLeftDidNotHaveFocus() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 5, input: input)
        #expect(!loss.hadFocus(3, focused: 5, input: input))
    }

    @Test func aDepartureCanRedirectBeforeTheCloseNotification() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 5, input: input, departed: true)
        #expect(loss.hadFocus(3, focused: 5, input: input))
        #expect(!loss.hadFocus(3, focused: 5, input: RefocusInput(counts: [2, 2, 3, 4, 5])))
    }

    @Test func explicitFocusCancelsEvenBeforeTheCloseAndFocusEventsArrive() {
        var loss = FocusDeparture()
        loss.cancel(leaving: 3, input: input)
        #expect(!loss.hadFocus(3, focused: 3, input: input))
        loss.changed(from: 3, to: 5, input: input, departed: true)
        #expect(!loss.hadFocus(3, focused: 5, input: input))
    }

    @Test func focusingTheSameWindowDoesNotSuppressItsNextCloseCommand() {
        var loss = FocusDeparture()
        loss.cancel(leaving: 3, input: input)
        let close = RefocusInput(counts: [2, 2, 3, 4, 5])
        #expect(loss.hadFocus(3, focused: 3, input: close))
    }

    @Test func aCommandThatKeepsFocusDoesNotHideALaterCloseWithNoInputBetween() {
        // Before any focus change, as when the workspace has no other window.
        var close = FocusDeparture()
        close.cancel(input: input)
        #expect(close.hadFocus(3, focused: 3, input: input))
        // After macOS redirected the keyboard to a parked window, which reads as none.
        var redirect = FocusDeparture()
        redirect.cancel(input: input)
        redirect.changed(from: 3, to: 0, input: input, departed: true)
        #expect(redirect.hadFocus(3, focused: 0, input: input))
    }

    @Test func aFocusThatNeverLandedClaimsNothingOnceFocusSettles() {
        var departure = FocusDeparture()
        departure.cancel(leaving: 3, input: input)
        #expect(!departure.hadFocus(3, focused: 3, input: input))
        departure.settled(on: 3)
        #expect(departure.hadFocus(3, focused: 3, input: input))
    }

    @Test func settlingOnNoWindowKeepsTheClaim() {
        var departure = FocusDeparture()
        departure.cancel(leaving: 3, input: input)
        departure.changed(from: 3, to: 0, input: input, departed: true)
        departure.settled(on: 0)
        #expect(!departure.hadFocus(3, focused: 0, input: input))
    }

    @Test func aCommandSupersedesALossAlreadyObserved() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 0, input: input)
        loss.cancel(input: input)
        #expect(!loss.hadFocus(3, focused: 0, input: input))
    }

    @Test func anotherWindowEndsOwnershipEvenIfItAlsoLosesFocus() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 0, input: input)
        loss.changed(from: 0, to: 5, input: input)
        loss.changed(from: 5, to: 0, input: input)
        #expect(!loss.hadFocus(3, focused: 0, input: input))
        #expect(loss.hadFocus(5, focused: 0, input: input))
    }

    @Test func inputEndsOwnershipEvenWhenItLeavesNoKeyWindow() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 0, input: input)
        #expect(!loss.hadFocus(3, focused: 0, input: RefocusInput(counts: [2, 2, 3, 4, 5])))
    }

    @Test func reusedIDsDoNotInheritOwnership() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 0, input: input)
        loss.forget(3)
        #expect(!loss.hadFocus(3, focused: 0, input: input))
    }

    @Test func noWindowDoesNotReplaceTheOwner() {
        var loss = FocusDeparture()
        loss.changed(from: 3, to: 0, input: input)
        loss.changed(from: 0, to: 0, input: input)
        #expect(loss.hadFocus(3, focused: 0, input: input))
    }
}

struct KeyboardWindowResolutionTests {
    @Test func finderDesktopScrollAreaCountsAsNoKeyWindow() {
        #expect(resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: "com.apple.finder") { kAXScrollAreaRole } == 0)
        #expect(resolveKeyboardWindowID(.noWindow, bundleID: "com.apple.finder") == 0)
        #expect(resolveKeyboardWindowID(.noWindow, bundleID: "com.apple.TextEdit") == 0)
    }

    @Test func realWindowsAndUnreadableReadsArePreservedWithoutExtraRoleLookups() {
        #expect(resolveKeyboardWindowID(.window(267), bundleID: "com.apple.finder") == 267)
        #expect(resolveKeyboardWindowID(.window(42), bundleID: "com.apple.TextEdit") == 42)
        #expect(resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: "com.apple.finder") { kAXWindowRole } == nil)
        #expect(resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: "com.apple.finder") { nil } == nil)

        var skippedLookups = 0
        let countLookup: () -> String? = {
            skippedLookups += 1
            return kAXScrollAreaRole
        }
        // Non-.illegalArgument AX failures on Finder and any failure on other apps stay unknown without probing AXRole.
        #expect(resolveKeyboardWindowID(.windowIDFailed(.cannotComplete), bundleID: "com.apple.finder", readRole: countLookup) == nil)
        #expect(resolveKeyboardWindowID(.windowIDFailed(.invalidUIElement), bundleID: "com.apple.finder", readRole: countLookup) == nil)
        #expect(resolveKeyboardWindowID(.windowIDFailed(.failure), bundleID: "com.apple.finder", readRole: countLookup) == nil)
        #expect(resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: "com.apple.TextEdit", readRole: countLookup) == nil)
        #expect(resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: nil, readRole: countLookup) == nil)
        #expect(resolveKeyboardWindowID(.unavailable, bundleID: "com.apple.finder", readRole: countLookup) == nil)
        #expect(resolveKeyboardWindowID(.unavailable, bundleID: "com.apple.TextEdit", readRole: countLookup) == nil)
        #expect(skippedLookups == 0)
    }

    @Test func focusRepairRepairsFinderDesktopButNotRealFinderWindowsOrNewClicks() {
        let input = RefocusInput(counts: [1, 2, 3, 4, 5, 6, 7, 8])
        let repair = FocusRepair(leaving: RefocusWindow(id: 9, pid: 42, space: 10, display: "main"), removed: true, input: input)

        // Quitting TextEdit leaves Finder's desktop active: no key window -> repair allowed.
        let desktopID = resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: "com.apple.finder") { kAXScrollAreaRole }
        #expect(desktopID == 0)
        #expect(repair.allows(keyboard: RefocusWindow(id: desktopID!, pid: 0, space: 0, display: nil), input: input))

        // Real Finder key window -> repair denied.
        let finderWindowID = resolveKeyboardWindowID(.window(267), bundleID: "com.apple.finder")
        #expect(finderWindowID == 267)
        #expect(!repair.allows(keyboard: RefocusWindow(id: finderWindowID!, pid: 100, space: 10, display: "main"), input: input))

        // Intentional click on the desktop after departure -> repair denied.
        var clicked = input.counts
        clicked[1] += 1 // leftMouseDown
        #expect(!repair.allows(keyboard: RefocusWindow(id: desktopID!, pid: 0, space: 0, display: nil), input: RefocusInput(counts: clicked)))

        // Unreadable AX read on another app -> repair denied (nil).
        let unreadable = resolveKeyboardWindowID(.windowIDFailed(.illegalArgument), bundleID: "com.apple.Safari") { kAXScrollAreaRole }
        #expect(unreadable == nil)
        #expect(!repair.allows(keyboard: nil, input: input))
    }
}

struct RefocusInputTests {
    /// Readings by event type: counts and seconds since the last event, as `CGEventSource` reports them.
    private func input(_ readings: [CGEventType: RefocusInput.Reading]) -> RefocusInput {
        RefocusInput { readings[$0] ?? (0, 504.2343) }
    }

    @Test func eventTypesThatNeverOccurredDoNotOrderADrag() {
        // Observed in a VM where nothing was clicked, typed or dragged since boot: every type reports uptime,
        // and the drag, sampled first, reads a few hundred nanoseconds older than the others.
        let input = input([.leftMouseDragged: (0, 504.234289542), .keyDown: (0, 504.23428975),
                           .leftMouseDown: (0, 504.234289792)])
        #expect(!input.dragged)
        #expect(input.counts == Array(repeating: 0, count: RefocusInput.watched.count))
    }

    @Test func aDragAfterTheLastKeyAndClickIsADrag() {
        #expect(input([.leftMouseDragged: (3, 0.5), .keyDown: (9, 4), .leftMouseDown: (2, 1)]).dragged)
        // Neither typed nor clicked since boot: only the drag happened.
        #expect(input([.leftMouseDragged: (3, 0.5), .keyDown: (0, 500), .leftMouseDown: (0, 500)]).dragged)
    }

    @Test func aKeyOrClickAfterTheDragIsNotADrag() {
        #expect(!input([.leftMouseDragged: (3, 2), .keyDown: (9, 0.1), .leftMouseDown: (2, 5)]).dragged)
        #expect(!input([.leftMouseDragged: (3, 2), .keyDown: (0, 500), .leftMouseDown: (2, 0.1)]).dragged)
        #expect(!input([.leftMouseDragged: (0, 500), .keyDown: (9, 4), .leftMouseDown: (2, 1)]).dragged)
    }

    @Test func countsFollowTheWatchedEventTypes() {
        let readings = Dictionary(uniqueKeysWithValues: RefocusInput.watched.enumerated().map { ($1, (UInt32($0 + 1), 1.0)) })
        #expect(input(readings).counts == Array(1...8))
    }
}
