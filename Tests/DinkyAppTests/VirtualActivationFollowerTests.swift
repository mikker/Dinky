import DinkyLayout
import Foundation
import Testing
@testable import dinky

struct VirtualActivationFollowerTests {
    private func document(_ id: WindowID) -> Window {
        Window(identity: .init(id: id, pid: 42, firstSeen: .distantPast), appName: "TextEdit",
               bundleID: "com.apple.TextEdit", isOrderedIn: true, isDocument: true, isVisible: true)
    }

    private func accepts(_ gate: VirtualActivationGate, _ ticket: Int, focused: WindowID = 2,
                         sameSession: Bool = true, activePID: pid_t = 42, sibling: Window? = nil) -> Bool {
        let parked = [1: document(1), 2: document(2), 3: document(3)] as [WindowID: Window]
        var windows = parked
        if let sibling { windows[sibling.id] = sibling }
        return gate.confirmedTarget(ticket, sameSession: sameSession, activePID: activePID, focused: focused,
                                    windows: windows, parked: { parked[$0]?.identity }) != nil
    }

    @Test func sustainedParkedFocusAfterEmptySwitch() throws {
        var gate = VirtualActivationGate()
        gate.switched(at: 0)
        let focused = document(2).identity
        #expect(gate.activated(direct: false, at: 10_000_000, sinceEnable: 10) { focused } == nil)
        #expect(gate.activated(direct: false, at: 150_000_000, sinceEnable: 10) == nil)
        let pending = gate.activated(direct: false, at: 200_000_000, sinceEnable: 10) { focused }
        let ticket = try #require(pending)
        #expect(accepts(gate, ticket))
        #expect(!accepts(gate, ticket, focused: 0))
        #expect(!accepts(gate, ticket, focused: 1))
        gate.switched(at: 220_000_000)
        #expect(!accepts(gate, ticket))
        gate.interrupt(at: 230_000_000) // replacement activation after a close
        #expect(gate.activated(direct: false, at: 420_000_000, sinceEnable: 10) { focused } == nil)
    }

    @Test func launcherAfterEmptyWorkspaceArrivalRequiresRawParkedFocus() throws {
        var gate = VirtualActivationGate()
        gate.switched(at: 0)
        #expect(gate.activated(direct: false, at: 100_000_000, sinceEnable: 10) == nil) // Finder
        let pendingTicket = gate.activated(direct: false, at: 2_000_000_000, sinceEnable: 12)
        let ticket = try #require(pendingTicket)
        #expect(accepts(gate, ticket))
        #expect(!accepts(gate, ticket, focused: 0))
        #expect(!accepts(gate, ticket, activePID: 99))
        // A shown sibling no longer vetoes: the keyboard is still on a parked window, which the coordinator
        // moves to the sibling (fuzz seed 8, `open -a`).
        #expect(accepts(gate, ticket, sibling: document(4)))
    }

    @Test func switchCloseOrFollowCancelsQueuedActivationAndSuppressesEchoes() throws {
        var gate = VirtualActivationGate()
        let pendingTicket = gate.activated(direct: false, at: 0, sinceEnable: 10)
        let ticket = try #require(pendingTicket)
        gate.interrupt(at: 50_000_000)
        #expect(!accepts(gate, ticket))
        for now: UInt64 in [70_000_000, 120_000_000, 230_000_000] {
            #expect(gate.activated(direct: false, at: now, sinceEnable: 10) == nil)
        }
        #expect(gate.activated(direct: true, at: 240_000_000, sinceEnable: 10) != nil)
    }

    @Test func resumeAndNewerActivationsInvalidateLauncher() throws {
        var gate = VirtualActivationGate()
        let pendingTicket = gate.activated(direct: false, at: 0, sinceEnable: 10)
        let ticket = try #require(pendingTicket)
        #expect(!accepts(gate, ticket, sameSession: false))
        #expect(gate.activated(direct: false, at: 100_000_000, sinceEnable: 0.05) == nil)
        let pendingNext = gate.activated(direct: false, at: 900_000_000, sinceEnable: 0.85)
        let next = try #require(pendingNext)
        _ = gate.activated(direct: false, at: 910_000_000, sinceEnable: 0.86)
        #expect(!accepts(gate, next))
    }

    /// Fuzz Bug B: on an empty workspace TextEdit kept the keyboard on its parked doc, as Finder has a (parked)
    /// window too. Neither may keep it: with Finder's windows all on the one physical Space, only dinky holds no
    /// window.
    @Test func anEmptyWorkspaceNeverLeavesTheKeyboardOnAParkedWindow() {
        typealias D = VirtualDesktopFocus
        #expect(D.decide(front: .other, keyboard: 11, shownHere: false, finderHasWindow: true) == .none)
        #expect(D.decide(front: .other, keyboard: 0, shownHere: false, finderHasWindow: true) == .none)
        #expect(D.decide(front: .other, keyboard: nil, shownHere: false, finderHasWindow: true) == .none)
        #expect(D.decide(front: .finder, keyboard: 12, shownHere: false, finderHasWindow: true) == .none)
        #expect(D.decide(front: .other, keyboard: 11, shownHere: false, finderHasWindow: false) == .finder)
        // Finder's desktop, dinky, or a window shown here already have it right; an unreadable Finder is left be.
        #expect(D.decide(front: .finder, keyboard: 0, shownHere: false, finderHasWindow: true) == .stay)
        #expect(D.decide(front: .finder, keyboard: nil, shownHere: false, finderHasWindow: true) == .stay)
        #expect(D.decide(front: .dinky, keyboard: 0, shownHere: false, finderHasWindow: true) == .stay)
        #expect(D.decide(front: .other, keyboard: 11, shownHere: true, finderHasWindow: true) == .stay)
    }

    /// Fuzz Bug B: a Dock click on the tile of the app already in front activates nothing, so no activation consumed
    /// it. Once its window passes it is taken, once, and only when it was that app's tile.
    @Test func aDockClickNoActivationTookReopensTheFrontApp() {
        var gate = DirectSwitchGate()
        func take(_ recordedAt: UInt64) -> Bool { gate.takeUnconsumedDockClick(recordedAt: recordedAt) }
        func consume(_ now: UInt64) -> DirectSwitchGate.Consumption { gate.takeForConsume(at: now) }
        gate.noteLeftMouseUp(at: CGPoint(x: 600, y: 790), time: 1_000)
        gate.resolvePendingClick(recordedAt: 1_000, hitDock: true)
        #expect(take(1_000))
        #expect(!take(1_000))

        // An activation took it: the ordinary path followed.
        gate.noteLeftMouseUp(at: CGPoint(x: 600, y: 790), time: 2_000)
        gate.resolvePendingClick(recordedAt: 2_000, hitDock: true)
        #expect(consume(2_100) == .dockClick)
        #expect(!take(2_000))

        // Not on the Dock, or superseded by a newer click.
        gate.noteLeftMouseUp(at: CGPoint(x: 10, y: 10), time: 3_000)
        gate.resolvePendingClick(recordedAt: 3_000, hitDock: false)
        #expect(!take(3_000))
        gate.noteLeftMouseUp(at: CGPoint(x: 600, y: 790), time: 4_000)
        gate.resolvePendingClick(recordedAt: 4_000, hitDock: true)
        gate.noteLeftMouseUp(at: CGPoint(x: 620, y: 790), time: 4_100)
        gate.resolvePendingClick(recordedAt: 4_100, hitDock: true)
        #expect(!take(4_000))
        #expect(take(4_100))

        let edit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        func reopens(front: pid_t? = 7, url: URL? = edit, tile: URL?) -> Bool {
            dockClickReopensFront(frontAtClick: 7, front: front, frontURL: url, tile: tile)
        }
        #expect(reopens(tile: URL(fileURLWithPath: "/System/Applications/TextEdit.app/")))
        #expect(!reopens(tile: nil)) // the Dock's background, a separator or a stack
        #expect(!reopens(tile: URL(fileURLWithPath: "/System/Applications/Notes.app")))
        #expect(!reopens(front: 8, tile: edit)) // another app came to the front meanwhile
        // Finder's own tile counts; the Trash's and a folder's, which activate Finder too, do not.
        #expect(reopens(url: finder, tile: finder))
        #expect(!reopens(url: finder, tile: URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")))
    }
}
