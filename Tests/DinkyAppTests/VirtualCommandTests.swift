import DinkyCommands
import DinkyConfig
import Foundation
import Testing
@testable import dinky

@MainActor
struct VirtualCommandTests {
    let main = Display(uuid: "a", id: 1, frame: .zero, visibleArea: .zero, isMain: true,
                       spaces: [90], userSpaces: [90], currentSpaceID: 90)
    let other = Display(uuid: "b", id: 2, frame: .zero, visibleArea: .zero, isMain: false,
                        spaces: [91], userSpaces: [91], currentSpaceID: 91)
    let member = Window.Identity(id: 5, pid: 10, firstSeen: .distantPast)
    let spaces = VirtualWorkspaces()

    init() {
        var config = Config()
        config.workspaces = 6
        config.workspaceDisplays = [2: [.secondary], 6: [.secondary]]
        spaces.configure(displays: [main, other], config: config, name: { $0.uuid })
        spaces.admit(member, on: other)
    }

    func run(_ action: Command, rule: UInt32? = nil, present: VirtualCommand.Present? = { _, _ in true }) -> Reply {
        VirtualCommand.run(action, window: rule, spaces: spaces, displays: { [main, other] },
                           focusedDisplay: { main }, focusedWindow: { 0 },
                           identity: { $0 == member.id ? member : nil }, present: present) ?? .error("not routed")
    }

    @Test func optInOnly() {
        #expect(AppState().virtualWorkspaces == nil)
        #expect(AppState(environment: ["DINKY_VIRTUAL_WORKSPACES": "true"]).virtualWorkspaces == nil)
        let app = AppState(environment: ["DINKY_VIRTUAL_WORKSPACES": "1"])
        #expect(app.virtualWorkspaces != nil)
        #expect(app.numbers.binding.isEmpty)
        #expect(!app.recover().ok)
    }

    @Test func switchesAndHistory() {
        #expect(!run(.workspaceBackAndForth).ok)
        #expect(run(.workspace(.next)).ok)
        #expect(spaces.current(on: main) == 3)
        #expect(run(.workspaceBackAndForth).ok)
        #expect(spaces.current(on: main) == 1)
        #expect(!run(.workspace(.prev)).ok)
        #expect(run(.workspace(.number(5))).ok)
        #expect(spaces.visibleKeys == [5, 2])
    }

    @Test func explicitMoveSkipsDragAndUsesWindowOrigin() throws {
        let command = try Command.parse("move-window-to-workspace next --window-id 5 --follow")
        let before = spaces.snapshot()
        var replies: [Bool] = []
        Dispatcher.routeExplicit(command, on: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0), virtual: true,
                                 run: { action in
            run(action) { change, snapshot in
                #expect(snapshot == before)
                #expect(change.membership == .init(identity: member, from: 2, to: 6))
                #expect(change.focus == .window(member))
                #expect(spaces.visibleKeys == [1, 6])
                return true
            }
        }, drag: { _, _, _, _ in Issue.record("unexpected drag") }, completion: { replies.append($0.ok) })
        #expect(replies == [true])
        #expect(run(.targetWindow(5, .moveWindowToDisplay(.next, follow: false))).ok)
        #expect(spaces.key(for: member) == 1)
    }

    @Test func ruleOverrideUsesFocusedDisplayAndDoesNotFollow() {
        let reply = run(.moveWindowToWorkspace(.next, follow: false), rule: 5) { change, _ in
            #expect(change.focus == .stay)
            return true
        }
        #expect(reply.ok)
        #expect(spaces.key(for: member) == 3)
        #expect(spaces.visibleKeys == [1, 2])
    }

    @Test func failedPresentationRestoresMembershipHistoryAndVisibility() {
        let before = spaces.snapshot()
        #expect(!run(.workspace(.number(4)), present: nil).ok)
        #expect(!run(.targetWindow(8, .moveWindowToWorkspace(.next, follow: true))).ok)
        let reply = run(.moveWindowToWorkspace(.number(5), follow: true), rule: 5) { _, _ in
            #expect(spaces.key(for: member) == 5)
            return false
        }
        #expect(!reply.ok)
        #expect(spaces.snapshot() == before)
    }
}
