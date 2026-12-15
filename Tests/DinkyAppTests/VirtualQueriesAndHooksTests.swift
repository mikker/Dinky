import DinkyCommands
import DinkyConfig
import DinkyLayout
import Foundation
import Testing
@testable import dinky

@MainActor
struct VirtualQueriesAndHooksTests {
    private let main = Display(
        uuid: "main", id: 1,
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleArea: CGRect(x: 0, y: 25, width: 1440, height: 875),
        isMain: true,
        spaces: [100], userSpaces: [100], currentSpaceID: 100
    )
    private let side = Display(
        uuid: "side", id: 2,
        frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
        visibleArea: CGRect(x: 1440, y: 25, width: 1920, height: 1055),
        isMain: false,
        spaces: [200], userSpaces: [200], currentSpaceID: 200
    )

    private func makeWindow(id: UInt32, pid: pid_t = 100, app: String = "App", spaceID: UInt64 = 100) -> Window {
        var window = Window(
            identity: Window.Identity(id: id, pid: pid, firstSeen: .distantPast),
            appName: app,
            bundleID: "com.example.\(app.lowercased())"
        )
        window.frame = CGRect(x: 10, y: 30, width: 600, height: 400)
        window.spaceID = spaceID
        window.isOrderedIn = true
        window.isDocument = true
        window.isVisible = true
        return window
    }

    private func parseWorkspaceQuery(_ args: String) throws -> WorkspaceQuery {
        let command = try Command.parse("list-workspaces \(args)")
        guard case .listWorkspaces(let query) = command else { fatalError("expected listWorkspaces") }
        return query
    }

    private func parseWindowQuery(_ args: String) throws -> WindowQuery {
        let command = try Command.parse("list-windows \(args)")
        guard case .listWindows(let query) = command else { fatalError("expected listWindows") }
        return query
    }

    private func parseMonitorQuery(_ args: String = "") throws -> MonitorQuery {
        let command = try Command.parse(args.isEmpty ? "list-monitors" : "list-monitors \(args)")
        guard case .listMonitors(let query) = command else { fatalError("expected listMonitors") }
        return query
    }

    private func expectOK(_ reply: Reply, _ expected: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(reply.ok, sourceLocation: sourceLocation)
        #expect(reply.text == expected, sourceLocation: sourceLocation)
    }

    // MARK: - list-workspaces

    @Test func `list-workspaces filters cleanly on a single display in virtual mode`() throws {
        var config = Config()
        config.workspaces = 4
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [main], config: config, name: { $0.uuid })

        let w1 = makeWindow(id: 11, app: "Term")
        let w2 = makeWindow(id: 12, app: "Notes")
        virtual.admit(w1.identity, on: main) // workspace 1 (visible)
        _ = try virtual.show(3)
        virtual.admit(w2.identity, on: main) // workspace 3 (now visible)
        _ = try virtual.show(1) // workspace 1 visible again, workspace 3 hidden with w2

        let source = QuerySource(
            displays: [main],
            focused: main,
            virtual: virtual,
            modelWindows: [w1.id: w1, w2.id: w2],
            layoutOfWorkspace: { $0 == 1 ? "dwindle" : "master" },
            displayName: { $0.uuid == "main" ? "Built-in" : "External" }
        )

        #expect(listWorkspaces(try parseWorkspaceQuery("--all"), in: source) == "1\n2\n3\n4")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --visible yes"), in: source) == "1")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --visible no"), in: source) == "2\n3\n4")
        #expect(listWorkspaces(try parseWorkspaceQuery("--focused"), in: source) == "1")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --empty yes"), in: source) == "2\n4")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --empty no"), in: source) == "1\n3")

        // Minimized or non-normal windows do not count as occupying a workspace.
        var minimized = makeWindow(id: 13, app: "Minimized")
        minimized.isMinimized = true
        minimized.isVisible = false
        _ = try virtual.show(4)
        virtual.admit(minimized.identity, on: main) // workspace 4
        _ = try virtual.show(1)
        let withMinimized = QuerySource(
            displays: [main],
            focused: main,
            virtual: virtual,
            modelWindows: [w1.id: w1, w2.id: w2, minimized.id: minimized]
        )
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --empty yes"), in: withMinimized) == "2\n4")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --empty no"), in: withMinimized) == "1\n3")

        let formatted = listWorkspaces(
            try parseWorkspaceQuery("--all --format %{workspace}:%{workspace-is-visible}:%{workspace-is-focused}:%{monitor-id}:%{monitor-name}:%{workspace-layout}"),
            in: source
        )
        #expect(formatted == """
        1:true:true:1:Built-in:dwindle
        2:false:false:1:Built-in:master
        3:false:false:1:Built-in:master
        4:false:false:1:Built-in:master
        """)
    }

    @Test func `list-workspaces respects monitor, focused, visible, and empty filters across two displays`() throws {
        var config = Config()
        config.workspaces = 5
        config.workspaceDisplays = [2: [.secondary], 5: [.secondary]]
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [main, side], config: config, name: { $0.uuid })
        // main owns [1, 3, 4] (active: 1), side owns [2, 5] (active: 2)

        let w1 = makeWindow(id: 21, app: "Code", spaceID: 100)
        let w2 = makeWindow(id: 22, app: "Browser", spaceID: 200)
        virtual.admit(w1.identity, on: main) // ws 1
        virtual.admit(w2.identity, on: side) // ws 2
        _ = try virtual.move(w2.identity, to: 5, follow: false) // ws 5 now occupied, ws 2 empty

        let source = QuerySource(
            displays: [main, side],
            focused: side,
            virtual: virtual,
            modelWindows: [w1.id: w1, w2.id: w2],
            displayName: { $0.uuid == "main" ? "Main" : "Side" }
        )

        #expect(listWorkspaces(try parseWorkspaceQuery("--all"), in: source) == "1\n2\n3\n4\n5")
        #expect(listWorkspaces(try parseWorkspaceQuery("--focused"), in: source) == "2")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --visible yes"), in: source) == "1\n2")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --visible no"), in: source) == "3\n4\n5")
        #expect(listWorkspaces(try parseWorkspaceQuery("--monitor 1"), in: source) == "1\n3\n4")
        #expect(listWorkspaces(try parseWorkspaceQuery("--monitor 2"), in: source) == "2\n5")
        #expect(listWorkspaces(try parseWorkspaceQuery("--monitor 2 --empty no"), in: source) == "5")
        #expect(listWorkspaces(try parseWorkspaceQuery("--monitor 2 --empty yes"), in: source) == "2")
        #expect(listWorkspaces(try parseWorkspaceQuery("--all --empty no"), in: source) == "1\n5")

        // Only ws 2 is focused because side is focused; ws 1 is visible on main but not focused.
        let formatted = listWorkspaces(
            try parseWorkspaceQuery("--all --visible yes --format %{workspace}:%{workspace-is-visible}:%{workspace-is-focused}:%{monitor-id}:%{monitor-name}"),
            in: source
        )
        #expect(formatted == """
        1:true:false:1:Main
        2:true:true:2:Side
        """)
    }

    // MARK: - list-windows & list-monitors

    @Test func `list-windows reports logical workspace for tiled and floating windows, visible and parked`() throws {
        var config = Config()
        config.workspaces = 4
        config.workspaceDisplays = [2: [.secondary], 4: [.secondary]]
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [main, side], config: config, name: { $0.uuid })
        // main owns [1, 3] (active: 1), side owns [2, 4] (active: 2)

        let tiledVisible = makeWindow(id: 31, pid: 201, app: "Term", spaceID: 100)
        let floatingVisible = makeWindow(id: 32, pid: 202, app: "Calc", spaceID: 100)
        let tiledParked = makeWindow(id: 33, pid: 203, app: "Editor", spaceID: 100)
        let floatingParked = makeWindow(id: 34, pid: 204, app: "Music", spaceID: 200)

        virtual.admit(tiledVisible.identity, on: main) // ws 1 (visible, focused)
        virtual.admit(floatingVisible.identity, on: main) // ws 1 (visible, focused)
        virtual.admit(tiledParked.identity, on: main)
        _ = try virtual.move(tiledParked.identity, to: 3, follow: false) // ws 3 (hidden/parked on main)
        virtual.admit(floatingParked.identity, on: side)
        _ = try virtual.move(floatingParked.identity, to: 4, follow: false) // ws 4 (hidden/parked on side)

        let allWindows = [tiledVisible, floatingVisible, tiledParked, floatingParked]
        let infos = allWindows.map { w in
            (WindowInfo(id: w.id, pid: w.pid, app: w.appName ?? "", frame: w.frame), w.spaceID)
        }
        let layouts: [UInt32: String] = [31: "h_tiles", 32: "floating", 33: "v_tiles", 34: "floating"]

        let source = QuerySource(
            displays: [main, side],
            focused: main,
            virtual: virtual,
            modelWindows: Dictionary(uniqueKeysWithValues: allWindows.map { ($0.id, $0) }),
            focusedWindow: { 32 },
            readWindows: { focused in
                guard let focused else { return infos }
                return infos.filter { $0.0.id == focused }
            },
            layoutOfWindow: { layouts[$0] ?? "floating" },
            appInfo: { _, fallback in (fallback, "com.example.\(fallback.lowercased())") },
            displayName: { $0.uuid == "main" ? "Main" : "Side" }
        )

        let fmt = "--format %{window-id}:%{workspace}:%{workspace-is-visible}:%{workspace-is-focused}:%{window-layout}:%{window-is-floating}:%{monitor-id}"
        expectOK(listWindows(try parseWindowQuery("--all \(fmt)"), in: source), """
        31:1:true:true:h_tiles:false:1
        32:1:true:true:floating:true:1
        33:3:false:false:v_tiles:false:1
        34:4:false:false:floating:true:2
        """)

        expectOK(listWindows(try parseWindowQuery("--all --workspace focused --format %{window-id}"), in: source), "31\n32")
        expectOK(listWindows(try parseWindowQuery("--all --workspace visible --format %{window-id}"), in: source), "31\n32")
        expectOK(listWindows(try parseWindowQuery("--all --workspace 3 --format %{window-id}"), in: source), "33")
        expectOK(listWindows(try parseWindowQuery("--all --workspace 4 --format %{window-id}"), in: source), "34")
        expectOK(listWindows(try parseWindowQuery("--monitor 2 --format %{window-id}"), in: source), "34")
        expectOK(listWindows(try parseWindowQuery("--focused --format %{window-id}:%{workspace}:%{window-is-floating}"), in: source), "32:1:true")

        // Switch side to workspace 4 so floatingParked becomes visible (but not focused, since main is focused).
        _ = try virtual.show(4)
        expectOK(listWindows(try parseWindowQuery("--all --workspace visible --format %{window-id}:%{workspace}:%{workspace-is-focused}"), in: source), """
        31:1:true
        32:1:true
        34:4:false
        """)
        expectOK(listWindows(try parseWindowQuery("--all --workspace focused --format %{window-id}"), in: source), "31\n32")
    }

    @Test func `list-monitors works in virtual mode without WorkspaceNumbers`() throws {
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [main, side], config: Config(), name: { $0.uuid })

        let source = QuerySource(
            displays: [main, side],
            focused: side,
            numbers: [:],
            virtual: virtual,
            displayName: { $0.uuid == "main" ? "Main" : "Side" }
        )

        #expect(listMonitors(try parseMonitorQuery("--format %{monitor-id}:%{monitor-name}:%{monitor-is-main}"), in: source) == """
        1:Main:true
        2:Side:false
        """)
        #expect(listMonitors(try parseMonitorQuery("--focused yes --format %{monitor-id}"), in: source) == "2")
        #expect(listMonitors(try parseMonitorQuery("--focused no --format %{monitor-id}"), in: source) == "1")
    }

    // MARK: - DebugState

    @Test func `debugState adds virtual diagnostics while keeping physical space and native mode intact`() throws {
        var config = Config()
        config.workspaces = 4
        config.workspaceDisplays = [2: [.secondary]]
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [main, side], config: config, name: { $0.uuid })

        let w1 = makeWindow(id: 41, app: "Term", spaceID: 100)
        virtual.admit(w1.identity, on: main)
        _ = try virtual.show(3) // main: active 3, previous 1; w1 remains on logical workspace 1

        let displayModel = DisplayModel(readSnapshot: { [main, side] })
        displayModel.reconcile()
        let coordinator = Coordinator(displays: displayModel, config: config, model: WindowModel(windows: [w1]))
        // Logical workspace key 1 (not a native Space ID) in trees and placements.
        coordinator.workspaces[1] = Workspace(bounds: main.visibleArea)
        coordinator.placements[w1.id] = Placement(floating: false, space: 1)

        let virtualJSON = coordinator.debugState(
            displays: displayModel,
            numbers: [:],
            virtual: virtual,
            liveWindow: { _ in ([10, 30, 600, 400], 100) }
        )
        let virtualObj = try #require(JSONSerialization.jsonObject(with: Data(virtualJSON.utf8)) as? [String: Any])
        #expect(virtualObj["virtual-mode"] as? Bool == true)

        let summary = try #require(virtualObj["virtual-workspaces"] as? [String: Any])
        #expect(summary["visible"] as? [Int] == [2, 3])
        #expect(summary["active"] as? [String: Int] == ["main": 3, "side": 2])
        #expect(summary["previous"] as? [String: Int] == ["main": 1])
        #expect(summary["homes"] as? [String: String] == ["1": "main", "2": "side", "3": "main", "4": "main"])

        // Trees and placements resolve display via virtual.display(for:), not DisplayModel.display(containingSpace:).
        let trees = try #require(virtualObj["trees"] as? [[String: Any]])
        #expect(trees.first?["display"] as? String == "main")
        let placements = try #require(virtualObj["placements"] as? [[String: Any]])
        #expect(placements.first?["display"] as? String == "main")

        // Physical space and live-space remain intact alongside logical virtual-workspace.
        let windows = try #require(virtualObj["windows"] as? [[String: Any]])
        let firstWindow = try #require(windows.first)
        #expect(firstWindow["space"] as? Int == 100)
        #expect(firstWindow["live-space"] as? Int == 100)
        #expect(firstWindow["virtual-workspace"] as? Int == 1)

        // Native mode omits virtual fields completely.
        let nativeJSON = coordinator.debugState(
            displays: displayModel,
            numbers: [1: 100, 2: 200],
            virtual: nil,
            liveWindow: { _ in ([10, 30, 600, 400], 100) }
        )
        let nativeObj = try #require(JSONSerialization.jsonObject(with: Data(nativeJSON.utf8)) as? [String: Any])
        #expect(nativeObj["virtual-mode"] == nil)
        #expect(nativeObj["virtual-workspaces"] == nil)
        let nativeWindows = try #require(nativeObj["windows"] as? [[String: Any]])
        #expect(nativeWindows.first?["virtual-workspace"] == nil)
    }

    // MARK: - WorkspaceHooks & WorkspaceHookState

    @Test func `WorkspaceHooks emits transitions on virtual switch and move-with-follow while suppressing physical Space changes`() throws {
        var snapshot = [
            Display(uuid: "main", id: 1, frame: .zero, visibleArea: .zero, isMain: true,
                    spaces: [10, 20, 30], userSpaces: [10, 20, 30], currentSpaceID: 10),
            Display(uuid: "side", id: 2, frame: .zero, visibleArea: .zero, isMain: false,
                    spaces: [40, 50], userSpaces: [40, 50], currentSpaceID: 40),
        ]
        var config = Config()
        config.workspaces = 5
        config.workspaceDisplays = [2: [.secondary], 5: [.secondary]]

        let model = DisplayModel(readSnapshot: { snapshot })
        model.reconcile()

        let virtual = VirtualWorkspaces()
        virtual.configure(displays: model.displays, config: config, name: { $0.uuid })

        let numbers = WorkspaceNumbering()
        numbers.binding = [1: 10, 2: 20, 3: 30, 4: 40, 5: 50]
        let switcher = SpaceSwitcher(
            currentSpace: { _ in snapshot[0].currentSpaceID },
            spaceIDs: { _ in snapshot[0].userSpaces },
            swipe: { _, _, _ in true },
            clock: { 0 },
            pollAutomatically: false,
            batchMovement: false
        )

        var emitted: [String] = []
        let hooks = WorkspaceHooks(model: model, numbers: numbers, switcher: switcher, virtual: virtual) { new, old, i in
            emitted.append("\(i):\(old)->\(new)")
        }

        // Physical activeSpaceDidChange / DisplayModel.reconcile must NOT fire or overwrite virtual hook state.
        snapshot[0] = Display(uuid: "main", id: 1, frame: .zero, visibleArea: .zero, isMain: true,
                              spaces: [10, 20, 30], userSpaces: [10, 20, 30], currentSpaceID: 20)
        model.reconcile()
        #expect(emitted.isEmpty)

        // Virtual switch on main: 1 -> 3
        _ = try virtual.show(3)
        hooks.virtualWorkspaceDidChange()
        #expect(emitted == ["0:1->3"])

        // Switching to the already-active workspace does not double-fire.
        _ = try virtual.show(3)
        hooks.virtualWorkspaceDidChange()
        #expect(emitted == ["0:1->3"])

        // Another physical Space change does not double-fire or corrupt previous state.
        snapshot[0] = Display(uuid: "main", id: 1, frame: .zero, visibleArea: .zero, isMain: true,
                              spaces: [10, 20, 30], userSpaces: [10, 20, 30], currentSpaceID: 30)
        model.reconcile()
        #expect(emitted == ["0:1->3"])

        // Move without follow does not change visible workspace.
        let win = Window.Identity(id: 99, pid: 10, firstSeen: .distantPast)
        virtual.admit(win, on: snapshot[0]) // on ws 3
        _ = try virtual.move(win, to: 4, follow: false)
        hooks.virtualWorkspaceDidChange()
        #expect(emitted == ["0:1->3"])

        // Move with follow across displays: side switches 2 -> 5.
        _ = try virtual.move(win, to: 5, follow: true)
        hooks.virtualWorkspaceDidChange()
        #expect(emitted == ["0:1->3", "1:2->5"])

        // Disconnect side display and reconnect it: virtualDisplaysDidChange prunes and re-seeds without spurious hooks.
        snapshot = [snapshot[0]]
        model.reconcile()
        virtual.configure(displays: model.displays, config: config, name: { $0.uuid })
        hooks.virtualDisplaysDidChange()
        #expect(emitted == ["0:1->3", "1:2->5"])

        // Switch main back to 1 to confirm hook state is still intact after topology change.
        _ = try virtual.show(1)
        hooks.virtualWorkspaceDidChange()
        #expect(emitted == ["0:1->3", "1:2->5", "0:3->1"])
    }
}
