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
        return gate.accepts(ticket, sameSession: sameSession, activePID: activePID, focused: focused,
                            windows: windows, parked: { parked[$0]?.identity })
    }

    @Test func launcherAfterEmptyWorkspaceArrivalRequiresRawParkedFocus() throws {
        var gate = VirtualActivationGate()
        gate.interrupt(at: 0)
        #expect(gate.activated(direct: false, at: 100_000_000, sinceEnable: 10) == nil) // Finder
        let pendingTicket = gate.activated(direct: false, at: 2_000_000_000, sinceEnable: 12)
        let ticket = try #require(pendingTicket)
        #expect(accepts(gate, ticket))
        #expect(!accepts(gate, ticket, focused: 0))
        #expect(!accepts(gate, ticket, activePID: 99))
        #expect(!accepts(gate, ticket, sibling: document(4)))
        var minimized = document(4)
        minimized.isMinimized = true
        #expect(accepts(gate, ticket, sibling: minimized))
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
}
