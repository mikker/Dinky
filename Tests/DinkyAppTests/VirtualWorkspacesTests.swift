import DinkyConfig
import Foundation
import Testing
@testable import dinky

@MainActor
struct VirtualWorkspacesTests {
    private let main = Display(uuid: "a", id: 1, frame: .zero, visibleArea: .zero, isMain: true,
                               spaces: [90], userSpaces: [90], currentSpaceID: 90)
    private let other = Display(uuid: "b", id: 2, frame: .zero, visibleArea: .zero, isMain: false,
                                spaces: [], userSpaces: [], currentSpaceID: 0)
    private let window = Window.Identity(id: 5, pid: 10, firstSeen: .distantPast)
    private let spaces = VirtualWorkspaces()
    private var config = Config()

    init() {
        config.workspaces = 6
        config.workspaceDisplays = [2: [.secondary], 6: [.name("b")]]
        spaces.configure(displays: [other, main], config: config, name: { $0.uuid })
    }

    @Test func `Neighbors skip other displays and never wrap`() throws {
        #expect(spaces.visibleKeys == [1, 2])
        #expect(spaces.workspaces(on: main) == [1, 3, 4, 5])
        #expect(try spaces.resolve(.next, relativeTo: 1) == 3)
        #expect(try spaces.resolve(.prev, relativeTo: 6) == 2)
        #expect(try spaces.resolve(.number(6), relativeTo: nil) == 6)
        #expect(throws: VirtualWorkspaces.Failure.self) { try spaces.resolve(.next, relativeTo: 6) }
        #expect(throws: VirtualWorkspaces.Failure.self) { try spaces.resolve(.prev, relativeTo: 2) }
    }

    @Test func `Showing twice preserves history and admission uses the full identity`() throws {
        #expect(spaces.admit(window, on: main) == 1)
        let change = try spaces.show(5)
        #expect(change == VirtualChange(oldVisible: [1, 2], newVisible: [5, 2], membership: nil, focus: .workspace(5)))
        _ = try spaces.show(5)
        #expect(spaces.previous(on: main) == 1)
        #expect(spaces.previous(on: other) == nil)
        #expect(spaces.admit(window, on: other) == 1)
        let reused = Window.Identity(id: window.id, pid: window.pid, firstSeen: .now)
        #expect(spaces.admit(reused, on: main) == 5)
        spaces.forget(window)
        #expect(spaces.key(for: window) == nil)
        #expect(spaces.key(for: reused) == 5)
    }

    @Test func `Moves can skip workspaces and follow across displays with rollback`() throws {
        spaces.admit(window, on: main)
        let sent = try spaces.move(window, to: 5, follow: false)
        #expect(sent.membership == .init(identity: window, from: 1, to: 5))
        #expect(sent.focus == .stay)
        #expect(sent.oldVisible == sent.newVisible)
        #expect(spaces.key(for: window) == 5)
        let before = spaces.snapshot()
        let followed = try spaces.move(window, to: 6, follow: true)
        #expect(followed.oldVisible == [1, 2])
        #expect(followed.newVisible == [1, 6])
        #expect(followed.focus == .window(window))
        #expect(spaces.previous(on: other) == 2)
        #expect(spaces.key(for: window) == 6)
        spaces.restore(before)
        #expect(spaces.visibleKeys == [1, 2])
        #expect(spaces.previous(on: other) == nil)
        #expect(spaces.key(for: window) == 5)
    }

    @Test func `Invalid requests leave state untouched`() {
        let before = spaces.snapshot()
        #expect(throws: VirtualWorkspaces.Failure.self) { try spaces.move(window, to: 5, follow: true) }
        #expect(throws: VirtualWorkspaces.Failure.self) { try spaces.show(-1) }
        #expect(spaces.snapshot() == before)
        spaces.admit(window, on: other)
        #expect(throws: VirtualWorkspaces.Failure.self) { try spaces.move(window, to: 7, follow: true) }
        #expect(spaces.key(for: window) == 2)
        #expect(spaces.visibleKeys == [1, 2])
    }

    @Test func `Membership follows homes while history stays local`() throws {
        _ = try spaces.show(4)
        _ = try spaces.show(6)
        spaces.admit(window, on: other)
        spaces.configure(displays: [main], config: config, name: { $0.uuid })
        #expect(spaces.visibleKeys == [4])
        #expect(spaces.previous(on: main) == 1)
        #expect(spaces.previous(on: other) == nil)
        #expect(spaces.display(for: 6) == main)
        spaces.configure(displays: [], config: config)
        #expect(spaces.visibleKeys.isEmpty)
        spaces.configure(displays: [main, other], config: config, name: { $0.uuid })
        #expect(spaces.key(for: window) == 6)
        #expect(spaces.display(for: 6) == other)
        var reduced = config
        reduced.workspaces = 1
        spaces.configure(displays: [main, other], config: reduced, name: { $0.uuid })
        #expect(spaces.key(for: window) == nil)
        #expect(spaces.admit(window, on: other) == nil)
        #expect(spaces.admit(window, on: main) == 1)
    }
}
