import CoreGraphics
import DinkyConfig
import DinkyLayout
import Foundation
import Testing
@testable import dinky

@MainActor
struct CrossMonitorDragTests {
    private let displayA = Display(
        uuid: "disp-a",
        id: 1,
        frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
        visibleArea: CGRect(x: 0, y: 0, width: 1200, height: 800),
        isMain: true,
        spaces: [10],
        userSpaces: [10],
        currentSpaceID: 10
    )
    private let displayB = Display(
        uuid: "disp-b",
        id: 2,
        frame: CGRect(x: 1200, y: 0, width: 1000, height: 800),
        visibleArea: CGRect(x: 1200, y: 0, width: 1000, height: 800),
        isMain: false,
        spaces: [20],
        userSpaces: [20],
        currentSpaceID: 20
    )

    private func makeWindow(id: WindowID, spaceID: UInt64, frame: CGRect) -> Window {
        Window(
            identity: .init(id: id, pid: -1, firstSeen: .distantPast),
            appName: "Editor",
            bundleID: "com.example.editor",
            frame: frame,
            spaceID: spaceID,
            isOrderedIn: true,
            isDocument: true,
            isVisible: true
        )
    }

    private func fixture(
        workspaceDisplays: [Int: [MonitorPattern]] = [1: [.main], 2: [.main], 3: [.secondary], 4: [.secondary]],
        untiledWorkspaces: Set<Int> = [],
        initialWinAFrame: CGRect? = nil
    ) -> (coordinator: Coordinator, virtual: VirtualWorkspaces, winA: WindowID, siblingA: WindowID, winB: WindowID, start: CGRect) {
        let displays = DisplayModel(readSnapshot: { [displayA, displayB] })
        displays.reconcile()

        var cfg = Config()
        cfg.workspaces = 4
        cfg.workspaceDisplays = workspaceDisplays
        for ws in untiledWorkspaces {
            cfg.workspaceLayouts[ws] = WorkspaceSettings(tiling: false, layout: cfg.defaultLayout)
        }
        cfg.borders.enabled = false
        cfg.animations.enabled = false
        cfg.drag.placeholders = false

        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [displayA, displayB], config: cfg)

        let winA: WindowID = 301
        let siblingA: WindowID = 302
        let winB: WindowID = 401

        var ws1 = Workspace(bounds: displayA.frame)
        ws1.insert(winA)
        ws1.insert(siblingA)
        ws1.focus(winA)

        var ws3 = Workspace(bounds: displayB.frame)
        ws3.insert(winB)
        ws3.focus(winB)

        let start = ws1.layout().frames[winA]!
        let wA = makeWindow(id: winA, spaceID: 10, frame: initialWinAFrame ?? start)
        let sA = makeWindow(id: siblingA, spaceID: 10, frame: ws1.layout().frames[siblingA]!)
        let wB = makeWindow(id: winB, spaceID: 20, frame: ws3.layout().frames[winB]!)

        virtual.admit(wA.identity, on: displayA)
        virtual.admit(sA.identity, on: displayA)
        if virtual.current(on: displayB) != nil {
            virtual.admit(wB.identity, on: displayB)
        }

        let model = WindowModel(windows: [wA, sA, wB])
        model.watchWindows = { _ in }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-vdrag-\(UUID())")
        let coordinator = Coordinator(displays: displays, config: cfg, applier: FrameApplier(supportURL: support),
                                      model: model, virtualWorkspaces: virtual)
        coordinator.workspaces[1] = ws1
        coordinator.placements[winA] = Placement(floating: false, space: 1)
        coordinator.placements[siblingA] = Placement(floating: false, space: 1)
        if let keyB = virtual.current(on: displayB), !untiledWorkspaces.contains(Int(keyB)) {
            coordinator.workspaces[keyB] = ws3
            coordinator.placements[winB] = Placement(floating: false, space: keyB)
        }
        coordinator.applyLayoutHandler = { _, _, _ in }
        coordinator.focusHandler = { _ in }
        return (coordinator, virtual, winA, siblingA, winB, start)
    }

    @Test func dragAcrossMonitorsMovesWorkspaceMembershipAndTiles() throws {
        let droppedFrame = CGRect(x: 1350, y: 120, width: 600, height: 800)
        let (coordinator, virtual, winA, siblingA, winB, start) = fixture(initialWinAFrame: droppedFrame)
        let wA = try #require(coordinator.model.windows[winA])

        var applied: [UInt64] = []
        var virtualChanged = 0
        coordinator.applyLayoutHandler = { key, _, _ in applied.append(key) }
        coordinator.onVirtualWorkspaceChange = { virtualChanged += 1 }
        coordinator.readPointer = { CGPoint(x: 1500, y: 140) }

        coordinator.dropped(winA, from: start)

        #expect(virtual.key(for: wA.identity) == 3)
        #expect(coordinator.placements[winA]?.space == 3)
        #expect(coordinator.workspaces[1]?.windows == [siblingA])
        #expect(Set(coordinator.workspaces[3]?.windows ?? []) == [winB, winA])
        #expect(applied.contains(1))
        #expect(applied.contains(3))
        #expect(virtualChanged == 1)
    }

    @Test func armedHoldSplitsTheTileOnTheOtherMonitor() throws {
        let droppedFrame = CGRect(x: 1250, y: 120, width: 600, height: 800)
        let (coordinator, virtual, winA, _, winB, start) = fixture(initialWinAFrame: droppedFrame)
        let wA = try #require(coordinator.model.windows[winA])
        let pointer = CGPoint(x: 1250, y: 400)
        coordinator.readPointer = { pointer }
        coordinator.dragHold = DragHold(target: winB, at: pointer, armed: true)

        coordinator.dropped(winA, from: start)

        #expect(virtual.key(for: wA.identity) == 3)
        let frames = try #require(coordinator.workspaces[3]?.layout().frames)
        let a = try #require(frames[winA]), b = try #require(frames[winB])
        #expect(a.maxX <= b.minX)
        #expect(a.minY == b.minY)
    }

    @Test func dragOntoUntiledMonitorWorkspaceLeavesWindowUntiled() throws {
        let droppedFrame = CGRect(x: 1350, y: 120, width: 600, height: 800)
        let (coordinator, virtual, winA, siblingA, _, start) = fixture(
            untiledWorkspaces: [3],
            initialWinAFrame: droppedFrame
        )
        let wA = try #require(coordinator.model.windows[winA])

        var applied: [UInt64] = []
        coordinator.applyLayoutHandler = { key, _, _ in applied.append(key) }
        coordinator.readPointer = { CGPoint(x: 1500, y: 140) }

        coordinator.dropped(winA, from: start)

        #expect(virtual.key(for: wA.identity) == 3)
        #expect(coordinator.placements[winA]?.space == nil)
        #expect(coordinator.workspaces[1]?.windows == [siblingA])
        #expect(applied == [1])
    }

    @Test func dragOntoMonitorWithoutAssignedWorkspaceReturnsToOrigin() throws {
        let droppedFrame = CGRect(x: 1350, y: 120, width: 600, height: 800)
        let (coordinator, virtual, winA, _, _, start) = fixture(
            workspaceDisplays: [1: [.main], 2: [.main], 3: [.main], 4: [.main]],
            initialWinAFrame: droppedFrame
        )
        let wA = try #require(coordinator.model.windows[winA])

        var applied: [UInt64] = []
        coordinator.applyLayoutHandler = { key, _, _ in applied.append(key) }
        coordinator.readPointer = { CGPoint(x: 1500, y: 140) }

        coordinator.dropped(winA, from: start)

        #expect(virtual.key(for: wA.identity) == 1)
        #expect(coordinator.placements[winA]?.space == 1)
        #expect(coordinator.workspaces[1]?.contains(winA) == true)
        #expect(applied == [1])
    }

    @Test func resizingNearMonitorBorderStaysOnOriginMonitor() throws {
        let resizedFrame = CGRect(x: 0, y: 0, width: 640, height: 800)
        let (coordinator, virtual, winA, _, _, start) = fixture(initialWinAFrame: resizedFrame)
        let wA = try #require(coordinator.model.windows[winA])

        // Only the right edge moved (a resize), even though the pointer strayed onto display B.
        coordinator.readPointer = { CGPoint(x: 1205, y: 200) }

        coordinator.dropped(winA, from: start)

        #expect(virtual.key(for: wA.identity) == 1)
        #expect(coordinator.placements[winA]?.space == 1)
        #expect(coordinator.workspaces[1]?.contains(winA) == true)
    }
}
