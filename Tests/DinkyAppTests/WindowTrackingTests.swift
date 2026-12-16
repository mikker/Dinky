import AppKit
import DinkyConfig
import DinkyLayout
import Testing
@testable import dinky

/// Established placements only: no model subscriptions, AX reads or live frame writes.
struct WindowTrackingTests {
    enum Departure: CaseIterable {
        case orderedOut, invisible, nonDocument, raisedLevel, minimized

        func apply(to window: inout Window) {
            switch self {
            case .orderedOut: window.isOrderedIn = false
            case .invisible: window.isVisible = false
            case .nonDocument: window.isDocument = false
            case .raisedLevel: window.level = 3
            case .minimized:
                window.isMinimized = true
                window.isVisible = false
            }
        }
    }

    private let sibling: UInt32 = 900_081

    /// The window and `sibling` tiled on workspace `key`; the display shows workspace 1, on native Space 10.
    private func fixture(key: UInt64 = 1) -> (Coordinator, Window) {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = Display(uuid: "test", id: 0, frame: bounds, visibleArea: bounds,
                              isMain: true, spaces: [10], userSpaces: [10], currentSpaceID: 10)
        let displays = DisplayModel(readSnapshot: { [display] })
        displays.reconcile()
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-tracking-\(UUID())")
        var window = Window(identity: .init(id: 900_079, pid: -1, firstSeen: .distantPast),
                            appName: "Editor", bundleID: "com.example.editor", spaceID: 10,
                            isOrderedIn: true, isDocument: true, isVisible: true)
        var workspace = Workspace(bounds: bounds)
        workspace.insert(window.id)
        workspace.insert(sibling)
        workspace.focus(window.id)
        window.frame = workspace.layout().frames[window.id]!
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [display], config: Config(), name: { $0.uuid })
        virtual.admit(window.identity, on: display)
        _ = try? virtual.move(window.identity, to: Int(key), follow: false)
        let model = WindowModel(windows: [window])
        let owner = Coordinator(displays: displays, config: Config(), applier: FrameApplier(supportURL: support),
                                model: model, virtualWorkspaces: virtual)
        // Parking a window on a hidden workspace reads it again; nothing here is live.
        owner.refreshWindow = { [unowned model] in model.windows[$0] }
        owner.workspaces[key] = workspace
        owner.placements[window.id] = Placement(floating: false, space: key)
        owner.placements[sibling] = Placement(floating: false, space: key)
        return (owner, window)
    }

    @Test(arguments: Departure.allCases)
    func departingWindowReleasesItsTile(_ departure: Departure) throws {
        let (owner, original) = fixture()
        let before = try #require(owner.workspaces[1]?.layout().frames[sibling])
        var window = original
        departure.apply(to: &window)
        owner.track(window)
        #expect(owner.placements[window.id]?.space == nil)
        #expect(owner.workspaces[1]?.windows == [sibling])
        #expect(owner.layouts.dirty.contains(1))
        let after = try #require(owner.workspaces[1]?.layout().frames[sibling])
        #expect(after.width > before.width)
    }

    @Test func normalWindowOnHiddenWorkspaceKeepsItsTile() {
        let (owner, window) = fixture(key: 2)
        owner.track(window)
        #expect(owner.placements[window.id]?.space == 2)
        #expect(owner.workspaces[2]?.windows == [window.id, sibling])
        #expect(owner.layouts.dirty.isEmpty)
    }

    @Test func returningWindowAcquiresATileAgain() {
        let (owner, original) = fixture()
        var window = original
        window.isOrderedIn = false
        owner.track(window)
        #expect(owner.workspaces[1]?.windows == [sibling])
        window.isOrderedIn = true
        owner.track(window)
        #expect(owner.placements[window.id]?.space == 1)
        #expect(Set(owner.workspaces[1]?.windows ?? []) == [window.id, sibling])
    }

    private func inactiveTab(_ window: Window) -> Window {
        var hidden = window
        hidden.spaceID = 0
        hidden.isVisible = false
        hidden.isOrderedIn = false
        hidden.isMinimized = true
        return hidden
    }

    @MainActor @Test(arguments: [true, false])
    func newTabKeepsTheLeftTile(oldTabHiddenFirst: Bool) throws {
        let (owner, original) = fixture()
        let right = try #require(owner.workspaces[1]?.layout().frames[sibling])
        let newcomer = Window(identity: .init(id: 900_080, pid: original.pid, firstSeen: Date()),
                              appName: original.appName, bundleID: original.bundleID, frame: original.frame,
                              spaceID: 10, isOrderedIn: true, isDocument: true, isVisible: true)
        owner.placements[newcomer.id] = Placement(floating: false, space: nil)
        let hidden = inactiveTab(original)

        for window in oldTabHiddenFirst ? [hidden, newcomer] : [newcomer, hidden] {
            owner.track(window)
            #expect(owner.workspaces[1]?.layout().frames[sibling] == right)
        }
        #expect(owner.workspaces[1]?.layout().frames[newcomer.id] == original.frame)
        #expect(owner.workspaces[1]?.focused == newcomer.id)
        #expect(owner.placements[original.id]?.space == nil)
        #expect(owner.placements[newcomer.id]?.space == 1)
        #expect(owner.heldTabs.isEmpty)
    }

    @MainActor @Test func hiddenTabWithoutAReplacementReleasesItsTile() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        await withCheckedContinuation { continuation in
            release.notify(queue: .main) { continuation.resume() }
        }
        #expect(owner.placements[original.id]?.space == nil)
        #expect(owner.workspaces[1]?.windows == [sibling])
    }

    @Test func aFloatingWindowNeverAcquiresATile() {
        let (owner, window) = fixture()
        owner.workspaces[1]?.remove(window.id)
        owner.placements[window.id] = Placement(floating: true, space: nil)
        owner.track(window)
        #expect(owner.workspaces[1]?.windows == [sibling])
        #expect(owner.placements[window.id]?.floating == true)
        #expect(owner.placements[window.id]?.space == nil)
    }

    private func waitForRelease(_ release: DispatchWorkItem) async {
        await withCheckedContinuation { continuation in
            release.notify(queue: .main) { continuation.resume() }
        }
    }

    @MainActor @Test func returningOldTabCancelsRemovalAndStillNotifies() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        owner.track(original)
        #expect(release.isCancelled)
        await waitForRelease(release)
        #expect(owner.departingTabs.isEmpty)
        #expect(owner.placements[original.id]?.space == 1)
        #expect(owner.workspaces[1]?.windows == [original.id, sibling])
    }

    @MainActor @Test func replacementSurvivesCanceledDeparture() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        let next = Window(identity: .init(id: 900_080, pid: original.pid, firstSeen: Date()),
                          appName: original.appName, bundleID: original.bundleID,
                          frame: original.frame, spaceID: 10,
                          isOrderedIn: true, isDocument: true, isVisible: true)
        owner.placements[next.id] = Placement(floating: false, space: nil)
        // Previously independent windows can become native tabs too.
        owner.notTabs.insert(next.id)
        owner.track(next)
        await waitForRelease(release)
        #expect(release.isCancelled)
        #expect(owner.placements[next.id]?.space == 1)
        #expect(owner.workspaces[1]?.windows == [next.id, sibling])
    }

    @MainActor @Test func secondDepartureOwnsItsTimer() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let first = try #require(owner.departingTabs[original.id])
        owner.track(original)
        owner.track(inactiveTab(original))
        let second = try #require(owner.departingTabs[original.id])
        #expect(first !== second)
        await waitForRelease(first)
        await waitForRelease(second)
        #expect(owner.departingTabs.isEmpty)
        #expect(owner.placements[original.id]?.space == nil)
        #expect(owner.workspaces[1]?.windows == [sibling])
    }

    @MainActor @Test func destroyedWindowIDReuseSurvivesOldTimer() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        owner.forget(original.id)
        owner.placements[original.id] = Placement(floating: false, space: nil)
        owner.track(original)
        await waitForRelease(release)
        #expect(owner.placements[original.id]?.space == 1)
        #expect(Set(owner.workspaces[1]?.windows ?? []) == [original.id, sibling])
    }

    @MainActor @Test func moveToAnotherWorkspaceCancelsOldRemoval() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        _ = try owner.virtualWorkspaces.move(original.identity, to: 2, follow: false)
        owner.track(original)
        await waitForRelease(release)
        #expect(owner.placements[original.id]?.space == 2)
        #expect(owner.workspaces[2]?.windows == [original.id])
        #expect(owner.workspaces[1]?.windows == [sibling])
    }

    @MainActor @Test func floatAndRetileCancelsOldRemoval() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        #expect(owner.setFloating(original.id, true))
        #expect(owner.setFloating(original.id, false))
        await waitForRelease(release)
        #expect(owner.placements[original.id]?.space == 1)
        #expect(Set(owner.workspaces[1]?.windows ?? []) == [original.id, sibling])
    }

    @MainActor @Test func ordinaryMinimizeWithSpaceReleasesImmediately() {
        let (owner, original) = fixture()
        var minimized = inactiveTab(original)
        minimized.spaceID = 10
        owner.track(minimized)
        #expect(owner.departingTabs.isEmpty)
        #expect(owner.placements[original.id]?.space == nil)
        #expect(owner.workspaces[1]?.windows == [sibling])
    }

    @MainActor @Test func oldOrderedOutWithoutMinimizeStillAcceptsHeldNewcomer() {
        let (owner, original) = fixture()
        let next: UInt32 = 900_080
        owner.placements[next] = Placement(floating: false, space: nil)
        owner.heldTabs[next] = original.id
        var hidden = original
        hidden.isOrderedIn = false
        owner.track(hidden)
        #expect(owner.placements[original.id]?.space == nil)
        #expect(owner.placements[next]?.space == 1)
        #expect(owner.workspaces[1]?.windows == [next, sibling])
    }

    @MainActor @Test func repeatedHiddenEventsDoNotExtendDeadline() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        for _ in 0..<20 { owner.track(inactiveTab(original)) }
        #expect(owner.departingTabs[original.id] === release)
        await waitForRelease(release)
        #expect(owner.workspaces[1]?.windows == [sibling])
    }

    @MainActor @Test func disabledCoordinatorStillCleansModel() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        owner.enabled = false
        await waitForRelease(release)
        #expect(!owner.enabled)
        #expect(owner.departingTabs.isEmpty)
        #expect(owner.placements[original.id]?.space == nil)
        #expect(owner.workspaces[1]?.windows == [sibling])
    }

    @MainActor @Test func configReloadWithReturnedWindowCancelsTimer() async throws {
        let (owner, original) = fixture()
        owner.track(inactiveTab(original))
        let release = try #require(owner.departingTabs[original.id])
        var config = Config()
        config.borders.enabled = false
        config.workspaces += 1 // A window-affecting reload, not the decoration-only fast path.
        owner.update(config: config)
        await waitForRelease(release)
        #expect(release.isCancelled)
        #expect(owner.placements[original.id]?.space == 1)
        #expect(owner.workspaces[1]?.windows == [original.id, sibling])
    }

    @MainActor @Test func ownerDeallocationDoesNotRetainDepartingWork() async throws {
        var (owner, original): (Coordinator?, Window) = fixture()
        owner!.track(inactiveTab(original))
        let release = try #require(owner!.departingTabs[original.id])
        weak var weakOwner = owner
        owner = nil
        #expect(weakOwner == nil)
        await waitForRelease(release)
        #expect(weakOwner == nil)
    }
}
