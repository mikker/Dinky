import CoreGraphics
import DinkyCommands
import DinkyConfig
import DinkyLayout
import DinkyPrivate
import Foundation
import Testing
@testable import dinky

@MainActor
struct VirtualCoordinatorTests {
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-vc-\(UUID())")
        var journalURL: URL { directory.appendingPathComponent("virtual-parking.json") }
        var supportURL: URL { directory.appendingPathComponent("support") }

        let displayA = Display(
            uuid: "disp-a",
            id: 1,
            frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
            visibleArea: CGRect(x: 0, y: 24, width: 1200, height: 776),
            isMain: true,
            spaces: [900],
            userSpaces: [900],
            currentSpaceID: 900
        )
        let displayB = Display(
            uuid: "disp-b",
            id: 2,
            frame: CGRect(x: 1200, y: 0, width: 1000, height: 800),
            visibleArea: CGRect(x: 1200, y: 24, width: 1000, height: 776),
            isMain: false,
            spaces: [901],
            userSpaces: [901],
            currentSpaceID: 901
        )

        var currentDisplays: [Display]
        let displayModel: DisplayModel
        let virtualWorkspaces = VirtualWorkspaces()
        let config: Config
        let model: WindowModel
        let journal: VirtualParkingJournal
        let coordinator: Coordinator

        var liveFrames: [WindowID: CGRect] = [:]
        var owners: [WindowID: VirtualParkingJournal.Owner] = [:]
        var moveBatches: [[FrameJob]] = []
        var resizeBatches: [[FrameJob]] = []
        var appliedLayouts: [(key: UInt64, layout: Layout, pids: [WindowID: pid_t])] = []
        var focusedIDs: [WindowID] = []
        var desktopFocusedDisplays: [String] = []
        var virtualChangeCount = 0
        /// Optional override to simulate AX clamp or failure on specific window moves.
        var observedFrameOverride: ((FrameJob) -> CGRect?)?
        var omitReadback: ((FrameJob) -> Bool)?
        var skipObservedIDs: Set<WindowID> = []
        /// Sizes a layout write admitted earlier is still giving windows on their apps' serial queues. Each lands
        /// on whatever reaches that app's queue next: a wait for frame work, or a move or resize queued behind it.
        var inFlightSizes: [WindowID: CGSize] = [:]
        var clock = Date(timeIntervalSinceReferenceDate: 1_000)

        func landInFlight(pids: Set<pid_t>) {
            for (id, size) in inFlightSizes {
                guard let pid = model.windows[id]?.pid, pids.contains(pid) else { continue }
                liveFrames[id]?.size = size
                inFlightSizes[id] = nil
            }
        }

        init(displays: [Display]? = nil, windows: [Window] = [], workspaceCount: Int = 4,
             workspaceDisplays: [Int: [MonitorPattern]] = [:]) throws {
            let initialDisplays = displays ?? [displayA]
            self.currentDisplays = initialDisplays

            var cfg = Config()
            cfg.workspaces = workspaceCount
            cfg.workspaceDisplays = workspaceDisplays
            cfg.borders.enabled = false
            cfg.animations.enabled = false
            self.config = cfg

            var snapshotRef: () -> [Display] = { initialDisplays }
            self.displayModel = DisplayModel(readSnapshot: { snapshotRef() })
            self.displayModel.reconcile()

            self.virtualWorkspaces.configure(displays: initialDisplays, config: cfg, name: { $0.uuid })
            self.model = WindowModel(windows: windows)
            self.model.readWindowInfo = { _ in DinkyWindowInfo() }
            self.model.readWindowSpaceID = { _ in 0 }
            self.model.watchWindows = { _ in }

            for w in windows {
                self.liveFrames[w.id] = w.frame
                self.owners[w.id] = VirtualParkingJournal.Owner(
                    pid: w.pid,
                    bundleID: w.bundleID,
                    launched: Date(timeIntervalSinceReferenceDate: 10)
                )
            }

            var readLive: VirtualParkingJournal.Read = { _ in nil }
            self.journal = try VirtualParkingJournal(
                model: model,
                url: directory.appendingPathComponent("virtual-parking.json"),
                read: { readLive($0) },
                lookup: { _, _ in nil }
            )

            let applier = FrameApplier(supportURL: directory.appendingPathComponent("support"))
            self.coordinator = Coordinator(
                displays: displayModel,
                config: cfg,
                applier: applier,
                model: model,
                virtualWorkspaces: virtualWorkspaces,
                parkingJournal: journal
            )

            // Rebind closures to self after initialization.
            snapshotRef = { [unowned self] in self.currentDisplays }
            readLive = { [unowned self] id in
                guard let owner = self.owners[id], let frame = self.liveFrames[id] else { return nil }
                return (owner, frame)
            }

            coordinator.reconcileWindows = {}
            coordinator.readFocusedWindow = { 0 }
            // The app's key window and the front-to-back read agree unless a test says otherwise.
            coordinator.readKeyWindow = { [unowned self] _ in self.coordinator.readFocusedWindow() }
            coordinator.readRefocusInput = { RefocusInput(counts: Array(1...8)) }
            coordinator.isLeftMouseDown = { false }
            coordinator.readWindowInfo = { _ in DinkyWindowInfo() }
            coordinator.now = { [unowned self] in self.clock }
            coordinator.refreshWindow = { [unowned self] id in
                guard var window = self.model.windows[id], let frame = self.liveFrames[id] else { return nil }
                window.frame = frame
                return window
            }
            coordinator.readLiveFrame = { [unowned self] id in self.liveFrames[id] }
            coordinator.focusHandler = { [weak self] id in self?.focusedIDs.append(id) }
            coordinator.focusDesktopHandler = { [weak self] d in self?.desktopFocusedDisplays.append(d.uuid) }
            coordinator.onVirtualWorkspaceChange = { [weak self] in self?.virtualChangeCount += 1 }
            coordinator.applyLayoutHandler = { [weak self] key, layout, pids in
                self?.appliedLayouts.append((key: key, layout: layout, pids: pids))
            }
            coordinator.awaitFrameWork = { [unowned self] pids in
                self.landInFlight(pids: pids)
                return true
            }
            coordinator.movePositions = { [weak self] jobs, completion in
                guard let self else { completion([:]); return }
                self.landInFlight(pids: Set(jobs.map(\.pid)))
                self.moveBatches.append(jobs)
                var observed: [WindowID: CGRect] = [:]
                for job in jobs {
                    if self.skipObservedIDs.contains(job.id) { continue }
                    guard let current = self.liveFrames[job.id] else { continue }
                    let result = self.observedFrameOverride?(job) ?? CGRect(origin: job.frame.origin, size: current.size)
                    self.liveFrames[job.id] = result
                    if self.omitReadback?(job) != true { observed[job.id] = result }
                }
                completion(observed)
            }
            coordinator.resizeWindows = { [weak self] jobs, completion in
                guard let self else { completion([:]); return }
                self.landInFlight(pids: Set(jobs.map(\.pid)))
                self.resizeBatches.append(jobs)
                var observed: [WindowID: CGRect] = [:]
                for job in jobs {
                    var current = self.liveFrames[job.id] ?? job.frame
                    current.size = job.frame.size
                    self.liveFrames[job.id] = current
                    observed[job.id] = current
                }
                completion(observed)
            }
        }

        func makeWindow(id: WindowID, pid: pid_t = 42, frame: CGRect, spaceID: UInt64 = 900) -> Window {
            Window(
                identity: .init(id: id, pid: pid, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                appName: "App",
                bundleID: "com.example.app",
                frame: frame,
                level: 0,
                spaceID: spaceID,
                isOrderedIn: true,
                isDocument: true,
                isVisible: true,
                isMinimized: false
            )
        }

        func addTiled(_ window: Window, to key: UInt64) {
            if coordinator.workspaces[key] == nil {
                let d = virtualWorkspaces.display(for: key) ?? displayA
                coordinator.workspaces[key] = Workspace(bounds: d.visibleArea)
            }
            coordinator.workspaces[key]?.insert(window.id)
            coordinator.placements[window.id] = Placement(floating: false, space: key)
        }

        func addFloating(_ window: Window) {
            coordinator.placements[window.id] = Placement(floating: true, space: nil)
        }

        func run(_ command: Command, focusedWindow: WindowID = 0, explicitRuleWindow: WindowID? = nil) -> Reply {
            VirtualCommand.run(
                command,
                window: explicitRuleWindow,
                spaces: virtualWorkspaces,
                displays: { self.displayModel.displays },
                focusedDisplay: { self.displayModel.displays.first },
                focusedWindow: { focusedWindow },
                identity: { self.model.windows[$0]?.identity },
                present: coordinator.presentVirtualChange
            ) ?? .error("not routed")
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    @Test func unresolvedRestartWindowIsNotClassifiedOrAdmitted() throws {
        let setup = try Fixture()
        let home = setup.makeWindow(id: 77, frame: CGRect(x: 30, y: 45, width: 500, height: 400))
        let before = try Fixture(windows: [home])
        let plan = try #require(VirtualParking.plan(home.frame, source: before.displayA.uuid,
                                                   displays: before.currentDisplays))
        try before.journal.record([.init(window: home, source: before.displayA.uuid, plan: plan)])
        var stranded = home
        stranded.frame = plan.frame.offsetBy(dx: 0, dy: -24)
        let after = try Fixture(windows: [stranded])
        let journal = try VirtualParkingJournal(model: after.model, url: before.journalURL,
            read: { _ in (before.owners[home.id]!, stranded.frame) }, lookup: { _, _ in nil })
        after.coordinator.parkingJournal = journal
        #expect(try journal.rescue(displays: after.currentDisplays, timeout: 0) == [home.id])
        after.coordinator.track(stranded)
        #expect(after.coordinator.isParked(home.id))
        #expect(after.coordinator.placements[home.id] == nil)
        #expect(after.virtualWorkspaces.key(for: home.identity) == nil)
        #expect(journal.entries[home.id]?.original == home.frame)
        #expect(!journal.awaitingRescue(home, displays: after.currentDisplays))
    }

    private func activationFixture() throws -> Fixture {
        let frame = CGRect(x: 100, y: 100, width: 500, height: 400)
        let windows = (1...4).map { id in
            Window(identity: .init(id: UInt32(id), pid: id >= 3 ? 99 : 42,
                                   firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                   appName: "Editor", bundleID: "com.editor", frame: frame, level: 0, spaceID: 900,
                   isOrderedIn: true, isDocument: true, isVisible: true)
        }
        let f = try Fixture(windows: windows)
        f.coordinator.readFocusedWindow = { 0 }
        for window in windows {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addFloating(window)
            if window.id == 4 { continue }
            _ = try f.virtualWorkspaces.move(window.identity, to: Int(window.id), follow: false)
        }
        f.coordinator.focus(4) // Workspace 1 remembers another app, not the activation target.
        try #require(f.run(.workspace(.number(3))).ok)
        return f
    }

    @Test func delayedLauncherUsesOnlyConfirmedParkedIdentity() throws {
        let f = try activationFixture()
        let c = f.coordinator
        var gate = VirtualActivationGate()
        let pending = gate.activated(direct: false, at: 0, sinceEnable: 10)
        let ticket = try #require(pending)
        let focused: WindowID = 1
        let target = gate.confirmedTarget(ticket, sameSession: true, activePID: 42, focused: focused,
                                          windows: f.model.windows, parked: { c.parkedWindows[$0]?.identity })
        let confirmed = try #require(target)
        c.readFocusedWindow = { 0 }
        let stale = Window.Identity(id: focused, pid: 42, firstSeen: .distantPast)
        c.followVirtualActivation(pid: 42, bundleID: "com.editor", confirmed: stale,
                                  main: { 2 }, ordered: { [2] })
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
        c.followVirtualActivation(pid: 42, bundleID: "com.editor", confirmed: confirmed,
                                  main: { 2 }, ordered: { [2] })
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 1)
        #expect(f.focusedIDs.last == 1)
    }

    /// Workspace 5 holds TextEdit; 2 and 3 are empty, and 3 is shown. Focusing a window asks macOS to activate its
    /// app at once, as the applier does once its raise is done, without the activation landing yet.
    private func staleActivationFixture() throws -> (Fixture, Window) {
        let edit = Window(identity: .init(id: 647, pid: 99, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                          appName: "TextEdit", bundleID: "com.apple.TextEdit",
                          frame: CGRect(x: 100, y: 100, width: 500, height: 400), level: 0, spaceID: 900,
                          isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [edit], workspaceCount: 5)
        f.virtualWorkspaces.admit(edit.identity, on: f.displayA)
        f.addFloating(edit)
        _ = try f.virtualWorkspaces.move(edit.identity, to: 5, follow: false)
        try #require(f.run(.workspace(.number(3))).ok)
        let c = f.coordinator
        c.applier.activateApp = { _ in }
        c.focusHandler = { [unowned f] id in
            f.focusedIDs.append(id)
            f.coordinator.applier.activate(pid: f.model.windows[id]!.pid)
        }
        return (f, edit)
    }

    /// What the follower does when macOS reports `pid` active with `focused` keyboard-focused.
    private func land(_ f: Fixture, pid: pid_t, focused: WindowID) {
        let c = f.coordinator
        c.readFocusedWindow = { focused }
        guard !c.ownActivationLanded(pid: pid, direct: false) else { return }
        var gate = VirtualActivationGate()
        guard let ticket = gate.activated(direct: false, at: 0, sinceEnable: 10),
              let confirmed = gate.confirmedTarget(ticket, sameSession: true, activePID: pid, focused: focused,
                                                   windows: f.model.windows, parked: { c.parkedWindows[$0]?.identity })
        else { return }
        c.followVirtualActivation(pid: pid, bundleID: f.model.windows[focused]?.bundleID, confirmed: confirmed,
                                  main: { focused }, ordered: { [focused] })
    }

    /// Fuzz seed 7 step 147: `workspace 2; workspace 5; workspace 3` from an empty workspace. Switching to 3
    /// superseded the focus of TextEdit after macOS had its activation, and Finder was still in front, so the
    /// desktop was left alone; TextEdit's activation then landed and was followed back to 5.
    @Test func supersededOwnActivationIsNotFollowedAndPutsTheDesktopBack() throws {
        let (f, edit) = try staleActivationFixture()
        for n in [2, 5, 3] { try #require(f.run(.workspace(.number(n))).ok) }
        try #require(f.focusedIDs.last == edit.id && f.coordinator.isParked(edit.id))
        let desktops = f.desktopFocusedDisplays.count
        land(f, pid: edit.pid, focused: edit.id)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
        #expect(f.desktopFocusedDisplays.count == desktops + 1)
        #expect(f.focusedIDs.last == edit.id && f.focusedIDs.count == 1)
    }

    /// Quick launch: an activation dinky did not ask for, on an empty workspace, still follows the app's parked
    /// window. A claimed activation of the same app before it does not swallow it.
    @Test func launcherActivationOnEmptyWorkspaceStillFollows() throws {
        let (f, edit) = try staleActivationFixture()
        for n in [2, 5, 3] { try #require(f.run(.workspace(.number(n))).ok) }
        land(f, pid: edit.pid, focused: edit.id)
        try #require(f.virtualWorkspaces.current(on: f.displayA) == 3)
        land(f, pid: edit.pid, focused: edit.id)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 5)
        #expect(f.focusedIDs.last == edit.id)
    }

    @Test func ownActivationsAreClaimedOnceAndExpire() {
        var own = OwnActivations()
        own.issue(7, generation: 1, at: 0)
        #expect(own.claim(7, generation: 1, at: 10) == .current)
        #expect(own.claim(7, generation: 1, at: 10) == nil)
        own.issue(7, generation: 1, at: 0)
        own.issue(8, generation: 1, at: 0)
        #expect(own.claim(7, generation: 2, at: 10) == .superseded)
        #expect(own.claim(8, generation: 1, at: OwnActivations.lifetime) == nil)
    }

    enum ActivationPath: CaseIterable { case cmdTab, dock, launcher }

    /// What the follower does when the user activates `pid` by `path` with `focused` holding its keyboard: Cmd-Tab
    /// and a Dock click are gestures and present at once; a launcher's activation waits for its grace and is
    /// followed only on the gate's confirmation. `stacked` is the app's front window by WindowServer order, when
    /// the app has not yet ordered its key window to the front.
    private func activate(_ f: Fixture, pid: pid_t, via path: ActivationPath, focused: WindowID,
                          stacked: WindowID? = nil) {
        let c = f.coordinator
        c.readFocusedWindow = { stacked ?? focused }
        c.readKeyWindow = { _ in focused }
        var switches = DirectSwitchGate()
        switch path {
        case .cmdTab: switches.noteAppSwitcherCommit(at: 1_000)
        case .dock:
            switches.noteLeftMouseUp(at: CGPoint(x: 600, y: 790), time: 1_000)
            switches.resolvePendingClick(recordedAt: 1_000, hitDock: true)
        case .launcher: break
        }
        let direct = switches.takeForConsume(at: 2_000) != .none
        #expect(direct == (path != .launcher))
        guard !c.ownActivationLanded(pid: pid, direct: direct) else { return }
        var gate = VirtualActivationGate()
        guard let ticket = gate.activated(direct: direct, at: 2_000, sinceEnable: 10) else { return }
        let windows = f.model.windows
        if direct {
            return c.followVirtualActivation(pid: pid, bundleID: "com.apple.TextEdit",
                                             main: { focused }, ordered: { [focused] + windows.keys.sorted() })
        }
        guard let confirmed = gate.confirmedTarget(ticket, sameSession: true, activePID: pid,
                                                   focused: c.readKeyWindow(pid) ?? 0,
                                                   windows: windows, parked: { c.parkedWindows[$0]?.identity })
        else { return }
        c.followVirtualActivation(pid: pid, bundleID: "com.apple.TextEdit", confirmed: confirmed,
                                  main: { focused }, ordered: { [focused] + windows.keys.sorted() })
    }

    /// TextEdit's doc A is on workspace 1, shown, and doc B on workspace 3. Another app's window on 1 holds focus.
    private func shownSiblingFixture() throws -> (f: Fixture, a: Window, b: Window) {
        func window(_ id: WindowID, pid: pid_t, app: String, bundle: String) -> Window {
            Window(identity: .init(id: id, pid: pid, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                   appName: app, bundleID: bundle, frame: CGRect(x: 100, y: 100, width: 500, height: 400),
                   level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        }
        let a = window(10, pid: 77, app: "TextEdit", bundle: "com.apple.TextEdit")
        let b = window(11, pid: 77, app: "TextEdit", bundle: "com.apple.TextEdit")
        let other = window(12, pid: 88, app: "Finder", bundle: "com.apple.finder")
        let f = try Fixture(windows: [a, b, other])
        for w in [a, b, other] {
            f.virtualWorkspaces.admit(w.identity, on: f.displayA)
            f.addFloating(w)
        }
        _ = try f.virtualWorkspaces.move(b.identity, to: 3, follow: false)
        try #require(f.run(.workspace(.number(3))).ok)
        try #require(f.run(.workspace(.number(1))).ok)
        f.coordinator.focus(a.id)
        f.coordinator.focus(other.id)
        try #require(f.coordinator.isParked(b.id) && !f.coordinator.isParked(a.id))
        return (f, a, b)
    }

    /// Fuzz seeds 42 (Cmd-Tab), 555 (Dock) and 8 (`open -a`): with TextEdit's A shown here and parked B its main
    /// window, activating TextEdit stayed here and left the keyboard on B. It must stay and focus A, whatever the
    /// keyboard reads as when a gesture lands.
    @Test(arguments: [(ActivationPath.cmdTab, true), (.cmdTab, false), (.dock, true), (.dock, false), (.launcher, true)])
    func activatingAnAppWithAWindowShownHereFocusesItAndNeverAParkedOne(path: ActivationPath,
                                                                         keyboardOnParked: Bool) throws {
        let (f, a, b) = try shownSiblingFixture()
        let focused = f.focusedIDs.count
        activate(f, pid: a.pid, via: path, focused: keyboardOnParked ? b.id : 0)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 1)
        #expect(f.coordinator.isParked(b.id))
        #expect(f.focusedIDs.count == focused + 1)
        #expect(f.focusedIDs.last == a.id)
    }

    /// Real desktop, macOS 27.3 (fuzz seeds 1 step 85 and 42 step 47): TextEdit's B is the only window on
    /// workspace 3, shown, and A is parked on 1. Minimizing B makes A TextEdit's key window, and dinky gives the
    /// empty workspace to Finder. B is unminimized with Finder still in front; TextEdit orders B in front of A but
    /// A stays its key window. Activating TextEdit then gives A the keyboard, and only once TextEdit handles the
    /// activation does it order A to the front: when the activation is reported, the front-to-back order still
    /// shows B. Taking that for the keyboard left it on parked A. It must stay and focus B.
    @Test(arguments: ActivationPath.allCases)
    func activatingAnAppAfterItsOnlyShownWindowCameBackFromTheDockFocusesThatWindow(path: ActivationPath) throws {
        let (f, a, b) = try shownSiblingFixture()
        let c = f.coordinator
        f.addTiled(b, to: 3)
        try #require(f.run(.workspace(.number(3))).ok)
        c.readFocusedWindow = { b.id }
        c.focus(b.id)
        try #require(c.isParked(a.id) && !c.isParked(b.id))

        // Minimized: A takes TextEdit's keyboard, which reads as no window here, and dinky activates Finder.
        var minimized = b
        minimized.isMinimized = true
        minimized.isOrderedIn = false
        minimized.spaceID = 0
        c.readFocusedWindow = { a.id }
        c.handle(WindowEvent(kind: .windowUpdate, change: .updated, window: minimized, pid: b.pid,
                             spaceID: 0, time: Date()))
        c.applier.activateApp = { _ in }
        c.applier.activate(pid: 88)
        c.readFocusedWindow = { 0 }
        c.handle(WindowEvent(kind: .frontApp, change: .none, window: nil, pid: 88, spaceID: 0, time: Date()))
        try #require(c.ownActivationLanded(pid: 88, direct: false))

        // Unminimized behind Finder.
        c.handle(WindowEvent(kind: .windowUpdate, change: .updated, window: b, pid: b.pid,
                             spaceID: 900, time: Date()))
        try #require(c.placements[b.id]?.space == 3 && !c.isParked(b.id))

        let focused = f.focusedIDs.count
        activate(f, pid: a.pid, via: path, focused: a.id, stacked: b.id)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
        #expect(c.isParked(a.id))
        #expect(f.focusedIDs.count == focused + 1)
        #expect(f.focusedIDs.last == b.id)
    }

    /// The shown window already holding the keyboard is left alone.
    @Test(arguments: ActivationPath.allCases)
    func activatingAnAppWhoseShownWindowHasTheKeyboardChangesNothing(path: ActivationPath) throws {
        let (f, a, _) = try shownSiblingFixture()
        let focused = f.focusedIDs.count
        activate(f, pid: a.pid, via: path, focused: a.id)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 1)
        #expect(f.focusedIDs.count == focused)
    }

    /// All its windows parked: activating it switches to the workspace of its most recent one and focuses it.
    @Test(arguments: ActivationPath.allCases)
    func activatingAnAppWithEveryWindowParkedFollowsTheOneWithTheKeyboard(path: ActivationPath) throws {
        let (f, a, b) = try shownSiblingFixture()
        try #require(f.run(.workspace(.number(2))).ok)
        activate(f, pid: a.pid, via: path, focused: b.id)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
        #expect(f.focusedIDs.last == b.id)
    }

    @Test func timedOutTileRestoreRetriesOnlyFromAttemptedPositionAndOriginalSize() throws {
        let w = try Fixture().makeWindow(id: 1, frame: CGRect(x: 60, y: 90, width: 500, height: 400))
        let f = try Fixture(windows: [w])
        f.virtualWorkspaces.admit(w.identity, on: f.displayA)
        f.addTiled(w, to: 1)
        try #require(f.run(.workspace(.number(2))).ok)
        f.coordinator.workspaces[1] = Workspace(bounds: f.displayA.visibleArea.insetBy(dx: 100, dy: 100))
        f.addTiled(w, to: 1)
        f.omitReadback = { _ in true }
        try #require(f.run(.workspace(.number(1))).ok)
        let attempted = try #require(f.moveBatches.last?.first?.frame)
        let landed = CGRect(origin: attempted.origin, size: w.frame.size)
        try #require(landed != w.frame && landed != attempted && f.liveFrames[1] == landed)
        f.omitReadback = nil
        for unrelated in [attempted, landed.offsetBy(dx: 10, dy: 0)] {
            f.liveFrames[1] = unrelated
            #expect(!f.run(.workspace(.number(2))).ok)
            #expect(f.liveFrames[1] == unrelated)
        }
        f.liveFrames[1] = landed
        try #require(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.parkedWindows[1]?.savedFrame == w.frame)
        #expect(f.journal.entries[1]?.original == w.frame)
        #expect(f.run(.workspace(.number(1))).ok)
        #expect(f.journal.entries.isEmpty)
    }

    /// #146: a switch's moves back are reported only after it returns, so borders drawn at its end came from the
    /// parking corner. Each arriving window is read again once it is back.
    @Test func arrivingWindowsAreReadAgainOnceBack() throws {
        let w = try Fixture().makeWindow(id: 1, frame: CGRect(x: 60, y: 90, width: 500, height: 400))
        let f = try Fixture(windows: [w])
        f.virtualWorkspaces.admit(w.identity, on: f.displayA)
        f.addTiled(w, to: 1)
        try #require(f.run(.workspace(.number(2))).ok)
        let parked = try #require(f.liveFrames[1])
        var reads: [CGRect?] = []
        let refresh = f.coordinator.refreshWindow
        f.coordinator.refreshWindow = { id in
            if id == 1 { reads.append(f.liveFrames[id]) }
            return refresh(id)
        }
        try #require(f.run(.workspace(.number(1))).ok)
        let back = try #require(f.liveFrames[1])
        #expect(back != parked)
        #expect(reads.last == back)
    }

    /// Fuzz seeds 1337 and 2024: a switch's layout resize was still running when the next switch parked the
    /// window, so parking planned the old size and read back the new one, failed, and rolled the switch back.
    @Test(arguments: [(CGSize(width: 456, height: 284), CGSize(width: 456, height: 600)),
                      (CGSize(width: 914, height: 600), CGSize(width: 456, height: 284))])
    func parkingPlansTheSizeAnInFlightResizeLeaves(from: CGSize, to: CGSize) throws {
        let probe = try Fixture()
        let w = probe.makeWindow(id: 1, frame: CGRect(origin: CGPoint(x: 60, y: 90), size: from))
        let other = probe.makeWindow(id: 2, pid: 43, frame: CGRect(x: 300, y: 200, width: 400, height: 300))
        let f = try Fixture(windows: [w, other])
        for window in [w, other] {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addTiled(window, to: 1)
        }
        f.inFlightSizes[w.id] = to
        try #require(f.run(.workspace(.number(2))).ok)
        let settled = CGRect(origin: w.frame.origin, size: to)
        let parked = try #require(f.coordinator.parkedWindows[w.id])
        #expect(parked.plan.frame.size == to)
        #expect(parked.savedFrame == settled)
        #expect(f.journal.entries[w.id]?.original == settled)
        #expect(f.liveFrames[w.id].map { parked.plan.accepts($0, displays: f.currentDisplays) } == true)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 2)
        #expect(f.run(.workspace(.number(1))).ok)
        #expect(!f.coordinator.isParked(w.id))
        #expect(f.journal.entries.isEmpty)
    }

    /// MBP VM, rapid switches: the window's size changed after parking planned it, so the move read back another
    /// size: a resize landing late, either way, or an app adjusting its own size by 2pt. Only the origin was
    /// written, and the corner shows exactly, so the window is parked, and goes home, at the size it has.
    @Test(arguments: [(CGSize(width: 456, height: 601), CGSize(width: 944, height: 601)),
                      (CGSize(width: 944, height: 600), CGSize(width: 456, height: 600)),
                      (CGSize(width: 914, height: 600), CGSize(width: 914, height: 602))])
    func parkingAdoptsTheSizeItReadsBack(planned: CGSize, landed: CGSize) throws {
        let probe = try Fixture()
        let w = probe.makeWindow(id: 1, frame: CGRect(origin: CGPoint(x: 60, y: 90), size: planned))
        let other = probe.makeWindow(id: 2, pid: 43, frame: CGRect(x: 300, y: 200, width: 400, height: 300))
        let f = try Fixture(windows: [w, other])
        for window in [w, other] {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addTiled(window, to: 1)
        }
        // Lands with the parking move, after the plan, as AppKit clamps a titled window's Y.
        var landing: CGSize? = landed
        f.observedFrameOverride = { job in
            guard job.id == w.id, let size = landing else { return nil }
            landing = nil
            return CGRect(origin: CGPoint(x: job.frame.minX, y: job.frame.minY - 30), size: size)
        }
        try #require(f.run(.workspace(.number(2))).ok)
        let parked = try #require(f.coordinator.parkedWindows[w.id])
        let live = try #require(f.liveFrames[w.id])
        let home = CGRect(origin: w.frame.origin, size: landed)
        #expect(live.size == landed)
        #expect(parked.plan.frame.size == landed)
        #expect(parked.plan.accepts(live, displays: f.currentDisplays))
        #expect(parked.savedFrame == home)
        #expect(f.journal.entries[w.id]?.original == home)
        #expect(f.journal.entries[w.id]?.parked == live)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 2)
        #expect(f.run(.workspace(.number(1))).ok)
        #expect(!f.coordinator.isParked(w.id))
        #expect(f.liveFrames[w.id].map { VirtualParking.isMeaningfullyOnScreen($0, displays: f.currentDisplays) } == true)
        #expect(f.journal.entries.isEmpty)
    }

    @Test func followingMovesPresentBeforeTheFirstRestoreIsConfirmed() throws {
        let probe = try Fixture()
        let a = probe.makeWindow(id: 1, frame: CGRect(x: 60, y: 90, width: 500, height: 400))
        let b = probe.makeWindow(id: 2, frame: CGRect(x: 200, y: 150, width: 500, height: 400))
        let f = try Fixture(windows: [a, b])
        for window in [a, b] {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addTiled(window, to: 1)
        }
        try #require(f.run(.moveWindowToWorkspace(.number(2), follow: false), focusedWindow: b.id).ok)
        // The arrival's restore lands after its readback timed out, as a busy app's can.
        f.omitReadback = { $0.id == b.id }
        try #require(f.run(.moveWindowToWorkspace(.number(2), follow: true), focusedWindow: a.id).ok)
        f.omitReadback = nil
        #expect(f.run(.moveWindowToWorkspace(.number(3), follow: true), focusedWindow: a.id).ok)
        #expect(f.coordinator.isParked(b.id))
        #expect(f.journal.entries[b.id]?.original == b.frame)
    }

    @Test func activationPrefersRawParkedFocusThenMainThenWindowOrder() throws {
        let f = try activationFixture()
        let c = f.coordinator
        func activate(main: WindowID) {
            c.followVirtualActivation(pid: 42, bundleID: "com.editor", main: { main }, ordered: { [3, 1, 2] })
        }
        c.readFocusedWindow = { 1 }
        #expect(c.focusedWindow == 0)
        activate(main: 2)
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 1)
        #expect(f.focusedIDs.last == 1)
        c.readFocusedWindow = { 0 }
        activate(main: 2) // A visible sibling beats a speculative main window.
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 1)
        try #require(f.run(.workspace(.number(3))).ok)
        activate(main: 2)
        #expect(f.focusedIDs.last == 2)
        try #require(f.run(.workspace(.number(3))).ok)
        activate(main: 3) // Stale hints for another pid cannot win.
        #expect(f.focusedIDs.last == 1)
        #expect(f.virtualWorkspaces.previous(on: f.displayA) == 3)
    }

    @Test func activationRespectsDisabledAndExcludedApps() throws {
        let f = try activationFixture()
        var config = f.config
        config.followAppActivation.enabled = false
        f.coordinator.update(config: config)
        f.coordinator.followVirtualActivation(pid: 42, bundleID: "com.editor", main: { 2 }, ordered: { [] })
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
        config.followAppActivation.enabled = true
        config.followAppActivation.excludeApps = ["com.editor"]
        f.coordinator.update(config: config)
        f.coordinator.followVirtualActivation(pid: 42, bundleID: "com.editor", main: { 2 }, ordered: { [] })
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
    }

    @Test func activationDoesNotGuessOrCommitFailedPresentation() throws {
        let f = try activationFixture()
        let before = f.virtualWorkspaces.snapshot()
        let count = f.virtualChangeCount
        f.coordinator.followVirtualActivation(pid: 42, bundleID: nil, main: { 0 }, ordered: { [] })
        #expect(f.virtualWorkspaces.snapshot() == before)
        f.observedFrameOverride = { _ in CGRect(x: 100, y: 100, width: 500, height: 400) }
        f.coordinator.followVirtualActivation(pid: 42, bundleID: nil, main: { 2 }, ordered: { [] })
        #expect(f.virtualWorkspaces.snapshot() == before)
        #expect(f.virtualChangeCount == count)
        #expect(f.coordinator.isParked(2))
    }

    @Test func keyLookupNeverUsesLogicalKeyAsPhysicalSpace() throws {
        // Physical Space ID is 900; logical keys are 1...4. DisplayModel has NO Space 1..4.
        let w1 = Window(
            identity: .init(id: 101, pid: 42, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
            appName: "Editor", bundleID: "com.example.editor",
            frame: CGRect(x: 10, y: 30, width: 600, height: 700),
            level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true
        )
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        #expect(f.displayModel.display(containingSpace: 1) == nil)
        #expect(f.virtualWorkspaces.display(for: 1)?.uuid == f.displayA.uuid)
        #expect(f.virtualWorkspaces.display(for: 2)?.uuid == f.displayA.uuid)
        #expect(f.virtualWorkspaces.visibleKeys == [1])
        #expect(f.virtualWorkspaces.visibleKeys.contains(1))
        #expect(!f.virtualWorkspaces.visibleKeys.contains(2))

        // Tracking a pre-placed tiled window admits it to logical key 1 (not Space 900).
        f.coordinator.placements[w1.id] = Placement(floating: false, space: nil)
        f.coordinator.track(w1)
        #expect(f.virtualWorkspaces.key(for: w1.identity) == 1)
        #expect(f.coordinator.placements[w1.id]?.space == 1)
        #expect(f.coordinator.workspaces[1]?.windows == [w1.id])
        #expect(f.coordinator.workspaces[900] == nil)
        #expect(f.coordinator.workspace(on: f.displayA)?.windows == [w1.id])
    }

    @Test func switchHidesAndRestoresTiledAndFloatingPreservingTreeAndFrames() throws {
        let tiledFrame1 = CGRect(x: 0, y: 24, width: 600, height: 776)
        let tiledFrame2 = CGRect(x: 600, y: 24, width: 600, height: 776)
        let floatingFrame = CGRect(x: 200, y: 150, width: 420, height: 310)

        let t1 = Window(identity: .init(id: 1, pid: 10, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: tiledFrame1,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let t2 = Window(identity: .init(id: 2, pid: 10, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: tiledFrame2,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let fl = Window(identity: .init(id: 3, pid: 11, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "B", bundleID: "com.b", frame: floatingFrame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)

        let f = try Fixture(windows: [t1, t2, fl], workspaceCount: 4)
        f.virtualWorkspaces.admit(t1.identity, on: f.displayA)
        f.virtualWorkspaces.admit(t2.identity, on: f.displayA)
        f.virtualWorkspaces.admit(fl.identity, on: f.displayA)
        f.addTiled(t1, to: 1)
        f.addTiled(t2, to: 1)
        f.addFloating(fl)
        f.coordinator.edit(1) { $0.resize(t1.id, to: CGSize(width: 750, height: 776), moving: [.right]) }
        let expectedLayout = try #require(f.coordinator.workspaces[1]?.layout())
        f.coordinator.focus(t2.id)
        f.focusedIDs.removeAll()

        // Switch 1 -> 2 (empty workspace).
        let replyTo2 = f.run(.workspace(.number(2)))
        #expect(replyTo2.ok)
        #expect(f.virtualChangeCount == 1)
        #expect(f.coordinator.isParked(t1.id))
        #expect(f.coordinator.isParked(t2.id))
        #expect(f.coordinator.isParked(fl.id))
        // Tiled tree for workspace 1 is preserved intact while hidden!
        #expect(f.coordinator.workspaces[1]?.windows == [t1.id, t2.id])
        #expect(f.coordinator.workspaces[1]?.layout() == expectedLayout)
        // Floating window preserved its pre-park frame.
        #expect(f.coordinator.parkedWindows[fl.id]?.savedFrame == floatingFrame)
        // Journal recorded all three parked windows.
        #expect(Set(f.journal.entries.keys) == [t1.id, t2.id, fl.id])
        // Workspace 2 is empty: desktop focused and focusOverride set.
        #expect(f.desktopFocusedDisplays == [f.displayA.uuid])
        #expect(f.displayModel.focusOverride == f.displayA.uuid)

        // Switch back 2 -> 1.
        let replyTo1 = f.run(.workspace(.number(1)))
        #expect(replyTo1.ok)
        #expect(f.virtualChangeCount == 2)
        #expect(!f.coordinator.isParked(t1.id))
        #expect(!f.coordinator.isParked(t2.id))
        #expect(!f.coordinator.isParked(fl.id))
        // Floating window restored to its exact pre-park frame!
        #expect(f.liveFrames[fl.id] == floatingFrame)
        // Tiled tree structure & ratios still intact!
        #expect(f.coordinator.workspaces[1]?.layout() == expectedLayout)
        // Journal entries cleared upon verified restoration.
        #expect(f.journal.entries.isEmpty)
        // Last-focused window on workspace 1 (t2) is refocused!
        #expect(f.focusedIDs.last == t2.id)
    }

    @Test func moveWithoutFollowParksMovedWindowAndRefocusesSourceWorkspace() throws {
        let w1 = Window(identity: .init(id: 10, pid: 20, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "Term", bundleID: "com.term",
                        frame: CGRect(x: 0, y: 24, width: 600, height: 776),
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let w2 = Window(identity: .init(id: 11, pid: 20, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "Term", bundleID: "com.term",
                        frame: CGRect(x: 600, y: 24, width: 600, height: 776),
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)

        let f = try Fixture(windows: [w1, w2], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.virtualWorkspaces.admit(w2.identity, on: f.displayA)
        f.addTiled(w1, to: 1)
        f.addTiled(w2, to: 1)
        f.coordinator.focus(w1.id)
        f.focusedIDs.removeAll()

        let reply = f.run(.moveWindowToWorkspace(.number(2), follow: false), focusedWindow: w1.id)
        #expect(reply.ok)
        #expect(f.virtualWorkspaces.visibleKeys == [1])
        #expect(f.virtualWorkspaces.key(for: w1.identity) == 2)
        #expect(f.coordinator.isParked(w1.id))
        #expect(!f.coordinator.isParked(w2.id))
        // Membership moved in tiling trees: w1 left workspace 1 and entered workspace 2.
        #expect(f.coordinator.workspaces[1]?.windows == [w2.id])
        #expect(f.coordinator.workspaces[2]?.windows == [w1.id])
        #expect(f.coordinator.placements[w1.id]?.space == 2)
        // Same-app sibling w2 on source workspace 1 was explicitly refocused!
        #expect(f.focusedIDs == [w2.id])
    }

    @Test func moveWithFollowSwitchesActiveWorkspaceAndFocusesMovedWindow() throws {
        let w1 = Window(identity: .init(id: 20, pid: 30, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "Code", bundleID: "com.code",
                        frame: CGRect(x: 0, y: 24, width: 600, height: 776),
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let w2 = Window(identity: .init(id: 21, pid: 31, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "Notes", bundleID: "com.notes",
                        frame: CGRect(x: 600, y: 24, width: 600, height: 776),
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)

        let f = try Fixture(windows: [w1, w2], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.virtualWorkspaces.admit(w2.identity, on: f.displayA)
        f.addTiled(w1, to: 1)
        f.addTiled(w2, to: 1)
        f.coordinator.focus(w1.id)
        f.focusedIDs.removeAll()

        let reply = f.run(.moveWindowToWorkspace(.number(2), follow: true), focusedWindow: w1.id)
        #expect(reply.ok)
        #expect(f.virtualWorkspaces.visibleKeys == [2])
        #expect(!f.coordinator.isParked(w1.id))
        #expect(f.coordinator.isParked(w2.id))
        #expect(f.coordinator.workspaces[1]?.windows == [w2.id])
        #expect(f.coordinator.workspaces[2]?.windows == [w1.id])
        #expect(f.coordinator.workspaces[2]?.focused == w1.id)
        #expect(f.focusedIDs == [w1.id])
    }

    @Test func nextAndPreviousWithDirectlyLaunchedApp() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 38, y: 42, width: 800, height: 600)
        let window = Window(identity: .init(id: 4012, pid: pid, firstSeen: Date()),
                            appName: "Dev", bundleID: "dev", frame: frame,
                            level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [window])
        f.virtualWorkspaces.admit(window.identity, on: f.displayA)
        f.addFloating(window)
        f.owners[window.id] = VirtualParkingJournal.Owner.resolve(pid: pid, bundleID: "dev", launchDate: nil)

        #expect(f.run(.workspace(.next)).ok)
        #expect(f.coordinator.isParked(window.id))
        #expect(f.journal.entries[window.id]?.original == frame)
        #expect(f.run(.workspace(.prev)).ok)
        #expect(f.liveFrames[window.id] == frame)
        #expect(f.journal.entries.isEmpty)
    }

    @Test func rollbackOnParkingReadbackFailureUnwindsAndRestoresLogicalState() throws {
        let frame1 = CGRect(x: 0, y: 24, width: 600, height: 776)
        let frame2 = CGRect(x: 600, y: 24, width: 600, height: 776)
        let w1 = Window(identity: .init(id: 30, pid: 40, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame1,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let w2 = Window(identity: .init(id: 31, pid: 41, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "B", bundleID: "com.b", frame: frame2,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)

        let f = try Fixture(windows: [w1, w2], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.virtualWorkspaces.admit(w2.identity, on: f.displayA)
        f.addTiled(w1, to: 1)
        f.addTiled(w2, to: 1)

        // Simulate w2 refusing to park (readback stays on-screen, failing VirtualParking.accepts).
        f.observedFrameOverride = { job in
            job.id == w2.id ? frame2 : job.frame
        }
        let before = f.virtualWorkspaces.snapshot()
        let reply = f.run(.workspace(.number(2)))
        #expect(!reply.ok)
        // VirtualWorkspaces rolled back to before.
        #expect(f.virtualWorkspaces.snapshot() == before)
        // Neither window is marked parked.
        #expect(!f.coordinator.isParked(w1.id))
        #expect(!f.coordinator.isParked(w2.id))
        // w1 was unwound back to its original frame!
        #expect(f.liveFrames[w1.id] == frame1)
        #expect(f.liveFrames[w2.id] == frame2)
        // Journal was cleared of verified unwound entries.
        #expect(f.journal.entries.isEmpty)
        // Hook callback did NOT fire on rollback.
        #expect(f.virtualChangeCount == 0)
    }

    @Test(arguments: [true, false])
    func retryAfterUnobservedUndoVerifiesParking(missingFrame: Bool) throws {
        let setup = try Fixture()
        let a = setup.makeWindow(id: 1, frame: CGRect(x: 50, y: 80, width: 500, height: 400))
        let b = setup.makeWindow(id: 2, frame: CGRect(x: 650, y: 80, width: 500, height: 400))
        let f = try Fixture(windows: [a, b])
        let c = f.coordinator
        for window in [a, b] { f.virtualWorkspaces.admit(window.identity, on: f.displayA) }
        f.addFloating(a)
        f.addFloating(b)
        f.observedFrameOverride = { $0.id == b.id ? b.frame : nil }
        f.omitReadback = { $0.id == a.id && $0.frame == a.frame }
        try #require(!f.run(.workspace(.number(2))).ok)
        try #require(f.liveFrames[a.id] == a.frame)
        try #require(c.isParked(a.id))

        f.observedFrameOverride = nil
        f.omitReadback = nil
        if missingFrame {
            let refresh = c.refreshWindow
            c.refreshWindow = { $0 == a.id ? nil : refresh($0) }
            #expect(!f.run(.workspace(.number(2))).ok)
            #expect(f.journal.entries[a.id]?.original == a.frame)
            c.refreshWindow = refresh
        }
        try #require(f.run(.workspace(.number(2))).ok)
        let parked = try #require(c.parkedWindows[a.id])
        let actual = try #require(f.liveFrames[a.id])
        #expect(parked.plan.accepts(actual, displays: f.currentDisplays))
        #expect(parked.savedFrame == a.frame)
        #expect(f.journal.entries[a.id]?.original == a.frame)
        #expect(f.run(.workspace(.number(1))).ok)
        #expect(f.liveFrames[a.id] == a.frame)
        #expect(f.journal.entries.isEmpty)
    }

    @Test(arguments: [true, false])
    func refusedUndoStaysExcludedUntilReconciliation(floating: Bool) throws {
        let setup = try Fixture()
        let a = setup.makeWindow(id: 1, frame: CGRect(x: 50, y: 80, width: 500, height: 400))
        let b = setup.makeWindow(id: 2, frame: CGRect(x: 650, y: 80, width: 500, height: 400))
        let f = try Fixture(windows: [a, b])
        let c = f.coordinator
        for window in [a, b] { f.virtualWorkspaces.admit(window.identity, on: f.displayA) }
        if floating { f.addFloating(a) } else { f.addTiled(a, to: 1) }
        f.addTiled(b, to: 1)
        c.readFocusedWindow = { a.id }
        let before = f.virtualWorkspaces.snapshot()
        f.observedFrameOverride = { [unowned f] job in
            if job.id == b.id { return b.frame }
            return job.frame == a.frame ? f.liveFrames[a.id] : nil
        }
        #expect(!f.run(.workspace(.number(2))).ok)
        #expect(f.virtualWorkspaces.snapshot() == before)
        #expect(f.virtualChangeCount == 0)
        #expect(c.parkedWindows[a.id]?.savedFrame == a.frame)
        #expect(f.journal.entries[a.id]?.original == a.frame)
        #expect(!c.isParked(b.id))
        #expect(f.journal.entries[b.id] == nil)
        #expect(c.focusedWindow == 0)
        #expect(c.bestFocusTarget(on: 1) == b.id)
        c.layouts.dirty.insert(1)
        c.flush()
        let applied = try #require(f.appliedLayouts.last)
        #expect(applied.layout.order == [b.id])
        #expect(applied.pids[a.id] == nil)

        f.observedFrameOverride = nil
        c.reconcile()
        #expect(f.liveFrames[a.id] == a.frame)
        #expect(!c.isParked(a.id))
        #expect(f.journal.entries.isEmpty)
    }

    @Test func rollbackOnUnplannableParkingReturnsFalseWithoutMoving() throws {
        // Window smaller than parking corner (2pt) cannot be planned (`VirtualParking.plan == nil`).
        let tinyFrame = CGRect(x: 100, y: 100, width: 2, height: 2)
        let tiny = Window(identity: .init(id: 35, pid: 45, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                          appName: "Tiny", bundleID: "com.tiny", frame: tinyFrame,
                          level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [tiny], workspaceCount: 4)
        f.virtualWorkspaces.admit(tiny.identity, on: f.displayA)
        f.addFloating(tiny)

        let before = f.virtualWorkspaces.snapshot()
        let reply = f.run(.workspace(.number(2)))
        #expect(!reply.ok)
        #expect(f.virtualWorkspaces.snapshot() == before)
        #expect(f.moveBatches.isEmpty)
        #expect(f.journal.entries.isEmpty)
        #expect(f.virtualChangeCount == 0)
    }

    @Test func parkedWindowsExcludedFromFlushAndIgnoredOnSpuriousWindowUpdates() throws {
        let w1 = Window(identity: .init(id: 40, pid: 50, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a",
                        frame: CGRect(x: 0, y: 24, width: 1200, height: 776),
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addTiled(w1, to: 1)

        // Switch 1 -> 2 so w1 is parked and workspace 1 is hidden.
        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))

        // Mark workspace 1 dirty and flush: workspace 1 is NOT visible, so it must stay dirty (not flushed).
        f.appliedLayouts.removeAll()
        f.coordinator.layouts.dirty.insert(1)
        f.coordinator.flush()
        #expect(f.coordinator.layouts.dirty.contains(1))
        #expect(f.appliedLayouts.isEmpty)

        // Spurious windowMove / windowUpdate (e.g. minimized/moved frame) on parked w1 must not mutate tree.
        var drifted = w1
        drifted.frame = CGRect(x: 1198, y: 798, width: 1200, height: 776)
        drifted.isOrderedIn = false
        f.coordinator.track(drifted)
        #expect(f.coordinator.workspaces[1]?.windows == [w1.id])
        #expect(f.coordinator.placements[w1.id]?.space == 1)
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.appliedLayouts.isEmpty)
    }

    @Test func restoreAllParkedWindowsUnparksAndClearsJournal() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let w1 = Window(identity: .init(id: 50, pid: 60, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addFloating(w1)

        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.journal.entries.count == 1)

        f.coordinator.restoreAllParkedWindows()
        #expect(!f.coordinator.isParked(w1.id))
        #expect(f.liveFrames[w1.id] == frame)
        #expect(f.journal.entries.isEmpty)
    }

    @Test func displayDisconnectReParksOrRescuesParkedWindowsSafely() throws {
        let frameOnB = CGRect(x: 1300, y: 100, width: 500, height: 400)
        let wB = Window(identity: .init(id: 60, pid: 70, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "B", bundleID: "com.b", frame: frameOnB,
                        level: 0, spaceID: 901, isOrderedIn: true, isDocument: true, isVisible: true)

        let f = try Fixture(
            displays: [Display(uuid: "disp-a", id: 1, frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                               visibleArea: CGRect(x: 0, y: 24, width: 1200, height: 776), isMain: true,
                               spaces: [900], userSpaces: [900], currentSpaceID: 900),
                       Display(uuid: "disp-b", id: 2, frame: CGRect(x: 1200, y: 0, width: 1000, height: 800),
                               visibleArea: CGRect(x: 1200, y: 24, width: 1000, height: 776), isMain: false,
                               spaces: [901], userSpaces: [901], currentSpaceID: 901)],
            windows: [wB],
            workspaceCount: 4,
            workspaceDisplays: [2: [.secondary], 4: [.secondary]]
        )
        // Admit wB on display B (active workspace 2), then switch display B to workspace 4 so wB is parked on display B.
        f.virtualWorkspaces.admit(wB.identity, on: f.displayB)
        f.addFloating(wB)
        #expect(f.run(.workspace(.number(4))).ok)
        #expect(f.coordinator.isParked(wB.id))
        #expect(f.coordinator.parkedWindows[wB.id]?.plan.displayUUID == f.displayB.uuid)

        // Disconnect display B: workspace 2 moves home to display A (still hidden because display A shows workspace 1).
        f.currentDisplays = [f.displayA]
        f.displayModel.reconcile()
        f.virtualWorkspaces.configure(displays: f.currentDisplays, config: f.config, name: { $0.uuid })

        // A missing readback must not replace the original home with the old corner.
        var expected = try #require(f.coordinator.parkedWindows[wB.id])
        let restored = try #require(VirtualParking.restore(frameOnB, source: f.displayA.uuid, displays: f.currentDisplays))
        expected.pendingRestore = CGRect(origin: restored.origin, size: frameOnB.size)
        f.skipObservedIDs = [wB.id]
        f.coordinator.reconcileVirtualDisplays()
        #expect(f.coordinator.parkedWindows[wB.id] == expected)
        #expect(f.journal.entries[wB.id]?.original == frameOnB)

        f.skipObservedIDs = []
        f.coordinator.reconcileVirtualDisplays()

        // Because wB's old parking spot on display B is no longer accepted, it was either safely re-parked on display A
        // or rescued onto display A — never stranded on gone display B!
        if let parked = f.coordinator.parkedWindows[wB.id] {
            #expect(parked.plan.displayUUID == f.displayA.uuid)
            #expect(parked.plan.accepts(f.liveFrames[wB.id]!, displays: [f.displayA]))
        } else {
            #expect(f.displayA.frame.contains(f.liveFrames[wB.id]!))
        }
    }

    @Test func reEnableAndDisplayDisconnectReParkUnparkedHiddenWindows() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let w1 = Window(identity: .init(id: 70, pid: 80, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addFloating(w1)

        // Switch 1 -> 2 so w1 is parked on hidden workspace 1.
        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))

        // Disable restores all parked windows (parkedWindows is now empty).
        f.coordinator.enabled = false
        f.coordinator.restoreAllParkedWindows()
        #expect(!f.coordinator.isParked(w1.id))
        #expect(f.liveFrames[w1.id] == frame)
        #expect(f.journal.entries.isEmpty)

        f.coordinator.readFocusedWindow = { w1.id }
        f.desktopFocusedDisplays.removeAll()
        f.coordinator.enabled = true
        #expect(f.desktopFocusedDisplays == [f.displayA.uuid])
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.journal.entries[w1.id] != nil)
    }

    @Test(arguments: [1, 2, 3], [true, false])
    func reEnableRedirectsOnlyParkedFocus(rawFocus: WindowID, retained: Bool) throws {
        let setup = try Fixture()
        let a = setup.makeWindow(id: 1, frame: CGRect(x: 50, y: 80, width: 500, height: 400))
        let b = setup.makeWindow(id: 2, frame: CGRect(x: 650, y: 80, width: 500, height: 400))
        let f = try Fixture(windows: [a, b])
        let c = f.coordinator
        for window in [a, b] {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addFloating(window)
        }
        try #require(f.run(.targetWindow(b.id, .moveWindowToWorkspace(.number(2), follow: false))).ok)
        c.enabled = false
        if retained { f.skipObservedIDs = [b.id] }
        c.restoreAllParkedWindows()
        #expect(c.isParked(b.id) == retained)
        let moved = b.frame.offsetBy(dx: -40, dy: 20)
        if !retained {
            #expect(f.liveFrames[b.id] == b.frame)
            f.liveFrames[b.id] = moved
        }
        c.readFocusedWindow = { rawFocus }
        f.focusedIDs.removeAll()
        c.enabled = true
        #expect(c.parkedWindows[b.id]?.savedFrame == (retained ? b.frame : moved))
        #expect(f.focusedIDs == (rawFocus == b.id ? [a.id] : []))
        #expect(f.desktopFocusedDisplays.isEmpty)
    }

    @Test func unminimizingHiddenWorkspaceWindowReParksImmediately() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let w1 = Window(identity: .init(id: 71, pid: 81, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true, isMinimized: false)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        _ = try f.virtualWorkspaces.move(w1.identity, to: 2, follow: false)
        f.addFloating(w1)
        // Workspace 2 is hidden, w1 was minimized so not parked yet.
        #expect(!f.coordinator.isParked(w1.id))

        // Unminimized window becomes normal and arrives in track(_:): must be parked immediately.
        f.coordinator.track(w1)
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.journal.entries[w1.id] != nil)
    }

    @Test func movingParkedTiledWindowToVisibleWorkspaceUnparksAndClearsJournal() throws {
        let frame = CGRect(x: 0, y: 24, width: 1200, height: 776)
        let w1 = Window(identity: .init(id: 72, pid: 82, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addTiled(w1, to: 1)

        // Park w1 on workspace 1 by switching to workspace 2.
        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.journal.entries[w1.id] != nil)

        // Move parked w1 directly onto currently visible workspace 2 via --window-id.
        let reply = f.run(.targetWindow(w1.id, .moveWindowToWorkspace(.number(2), follow: false)))
        #expect(reply.ok)
        #expect(!f.coordinator.isParked(w1.id))
        #expect(f.coordinator.placements[w1.id]?.space == 2)
        #expect(f.coordinator.workspaces[2]?.windows == [w1.id])
        #expect(f.journal.entries.isEmpty)
    }

    @Test func failedUnparkKeepsWindowParkedAndDoesNotFocusIt() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let w1 = Window(identity: .init(id: 73, pid: 83, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addFloating(w1)

        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))

        // Simulate hung app timing out on unpark (no observed frame returned).
        f.skipObservedIDs = [w1.id]
        f.focusedIDs.removeAll()
        #expect(f.run(.workspace(.number(1))).ok)
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.focusedIDs.isEmpty)
        #expect(f.journal.entries[w1.id] != nil)
    }

    @Test(arguments: [true, false])
    func oversizedFloatingRestoreRequiresVerifiedMoveBeforeResize(disabling: Bool) throws {
        let bigFrame = CGRect(x: 100, y: 100, width: 1500, height: 1000)
        let w1 = Window(identity: .init(id: 74, pid: 84, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "Big", bundleID: "com.big", frame: bigFrame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addFloating(w1)

        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))

        f.resizeBatches.removeAll()
        f.skipObservedIDs = [w1.id]
        if disabling {
            f.coordinator.enabled = false
            f.coordinator.restoreAllParkedWindows()
        } else {
            #expect(f.run(.workspace(.number(1))).ok)
        }
        #expect(f.resizeBatches.isEmpty)
        #expect(f.journal.entries[w1.id]?.original == bigFrame)

        #expect(f.coordinator.parkedWindows[w1.id]?.savedFrame == bigFrame)
        f.skipObservedIDs = []
        if disabling {
            f.coordinator.enabled = true
            #expect(f.coordinator.parkedWindows[w1.id]?.savedFrame == bigFrame)
        } else {
            f.coordinator.reconcileVirtualDisplays()
        }
        #expect(f.run(.workspace(.number(1))).ok)
        #expect(!f.coordinator.isParked(w1.id))
        #expect(f.resizeBatches.count == 1)
        #expect(f.resizeBatches.first?.first?.id == w1.id)
        #expect(f.liveFrames[w1.id] == f.displayA.visibleArea)
        #expect(f.journal.entries.isEmpty)
    }

    @Test func setFloatingOnParkedWindowUpdatesParkedStateAndTreeWithoutFlushing() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let w1 = Window(identity: .init(id: 75, pid: 85, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addFloating(w1)

        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.parkedWindows[w1.id]?.floating == true)

        f.appliedLayouts.removeAll()
        // Toggle parked floating window -> tiled.
        #expect(f.coordinator.setFloating(w1.id, false))
        #expect(f.coordinator.parkedWindows[w1.id]?.floating == false)
        #expect(f.coordinator.placements[w1.id]?.floating == false)
        #expect(f.coordinator.placements[w1.id]?.space == 1)
        #expect(f.coordinator.workspaces[1]?.windows == [w1.id])
        #expect(f.appliedLayouts.isEmpty)

        // Toggle parked tiled window -> floating.
        #expect(f.coordinator.setFloating(w1.id, true))
        #expect(f.coordinator.parkedWindows[w1.id]?.floating == true)
        #expect(f.coordinator.placements[w1.id]?.floating == true)
        #expect(f.coordinator.placements[w1.id]?.space == nil)
        #expect(f.coordinator.workspaces[1]?.windows.isEmpty == true)
        #expect(f.appliedLayouts.isEmpty)
    }

    @Test func focusedWindowReturnsZeroWhenParked() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let w1 = Window(identity: .init(id: 76, pid: 86, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                        appName: "A", bundleID: "com.a", frame: frame,
                        level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [w1], workspaceCount: 4)
        f.virtualWorkspaces.admit(w1.identity, on: f.displayA)
        f.addFloating(w1)
        f.coordinator.readFocusedWindow = { w1.id }

        #expect(f.coordinator.focusedWindow == w1.id)
        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(w1.id))
        #expect(f.coordinator.focusedWindow == 0)
    }

    @Test func hasSiblingOnFocusedWorkspaceUsesVirtualKeyAndExcludesParked() throws {
        let frame = CGRect(x: 100, y: 120, width: 500, height: 400)
        let existing = Window(identity: .init(id: 77, pid: 87, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                              appName: "IDE", bundleID: "com.ide", frame: frame,
                              level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let newcomer = Window(identity: .init(id: 78, pid: 87, firstSeen: Date(timeIntervalSinceReferenceDate: 101)),
                              appName: "IDE", bundleID: "com.ide", frame: frame,
                              level: 0, spaceID: 900, isOrderedIn: true, isDocument: true, isVisible: true)
        let f = try Fixture(windows: [existing, newcomer], workspaceCount: 4)
        f.virtualWorkspaces.admit(existing.identity, on: f.displayA)
        f.addTiled(existing, to: 1)

        // On workspace 1 (visible), existing is a sibling on the focused virtual workspace.
        #expect(f.coordinator.hasSiblingOnFocusedWorkspace(of: newcomer))

        // Switch to workspace 2: existing is now parked on hidden workspace 1, so NOT a sibling on focused workspace 2.
        #expect(f.run(.workspace(.number(2))).ok)
        #expect(f.coordinator.isParked(existing.id))
        #expect(!f.coordinator.hasSiblingOnFocusedWorkspace(of: newcomer))
    }

    @Test func focusRepairAllowsParkedRedirectOnSameDisplay() {
        let input = RefocusInput(counts: [1, 2, 3, 4, 5, 6, 7, 8])
        let leaving = RefocusWindow(id: 9, pid: 42, space: 1, display: "disp-a")
        let repair = FocusRepair(leaving: leaving, removed: true, input: input)
        let parkedRedirect = RefocusWindow(id: 3, pid: 42, space: 2, display: "disp-a", parked: true)
        #expect(repair.allows(keyboard: parkedRedirect, input: input))
    }

    /// Three same-app documents on workspace 1, the last `moved` of them moved to workspace 3, which is shown.
    private func refocusFixture(moved: Int) throws -> (Fixture, [Window]) {
        let frame = CGRect(x: 100, y: 100, width: 500, height: 400)
        let windows = (1...3).map { id in
            Window(identity: .init(id: UInt32(360 + id), pid: 42, firstSeen: Date(timeIntervalSinceReferenceDate: 100)),
                   appName: "TextEdit", bundleID: "com.apple.TextEdit", frame: frame, level: 0, spaceID: 900,
                   isOrderedIn: true, isDocument: true, isVisible: true)
        }
        let f = try Fixture(windows: windows)
        for window in windows {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addTiled(window, to: 1)
        }
        for window in windows.suffix(moved) {
            try #require(f.run(.moveWindowToWorkspace(.number(3), follow: false), focusedWindow: window.id).ok)
        }
        try #require(f.run(.workspace(.number(3))).ok)
        return (f, windows)
    }

    @Test func closingTheLastWindowOfAWorkspaceRefocusesItsDesktop() throws {
        let (f, windows) = try refocusFixture(moved: 1)
        let closing = windows[2]
        f.coordinator.forget(closing.id, identity: closing.identity)
        #expect(f.coordinator.workspaces[3]?.windows.isEmpty ?? true)
        #expect(f.coordinator.isParked(windows[0].id))
        // Never a parked same-app window on workspace 1, and never a workspace switch.
        #expect(f.coordinator.refocusTarget(leaving: closing.id, space: 3) == .desktop(f.displayA))
        #expect(f.virtualWorkspaces.current(on: f.displayA) == 3)
    }

    @Test func closingAWindowRefocusesItsWorkspaceSuccessor() throws {
        let (f, windows) = try refocusFixture(moved: 2)
        let closing = windows[2]
        f.coordinator.forget(closing.id, identity: closing.identity)
        #expect(f.coordinator.refocusTarget(leaving: closing.id, space: 3) == .window(windows[1].id))
    }

    @Test func minimizingTheLastWindowOfAWorkspaceRefocusesItsDesktop() throws {
        let (f, windows) = try refocusFixture(moved: 1)
        let minimized = windows[2]
        f.coordinator.focus(minimized.id) // Remembered as the workspace's last focus while still in the model.
        #expect(f.coordinator.refocusTarget(leaving: minimized.id, space: 3) == .desktop(f.displayA))
    }

    /// Documents A and B on workspace 1, optionally a sibling moved to workspace 2, and B focused. Their ids are far
    /// above WindowServer's, so live reads report them gone, as after a close. No input arrives throughout.
    private func departureFixture(sibling: Bool) throws -> (Fixture, a: Window, b: Window, sibling: Window?) {
        let input = RefocusInput(counts: Array(1...8))
        let frame = CGRect(x: 100, y: 100, width: 500, height: 400)
        let setup = try Fixture()
        let a = setup.makeWindow(id: 3_900_001, frame: frame)
        let b = setup.makeWindow(id: 3_900_002, frame: frame)
        let s = sibling ? setup.makeWindow(id: 3_900_003, frame: frame) : nil
        let windows = [a, b] + (s.map { [$0] } ?? [])
        let f = try Fixture(windows: windows)
        f.coordinator.readRefocusInput = { input }
        f.model.observe { [unowned f] event in f.coordinator.handle(event) }
        for window in windows {
            f.virtualWorkspaces.admit(window.identity, on: f.displayA)
            f.addTiled(window, to: 1)
        }
        if let s { try #require(f.run(.moveWindowToWorkspace(.number(2), follow: false), focusedWindow: s.id).ok) }
        f.coordinator.readFocusedWindow = { b.id }
        f.coordinator.reconcile()
        try #require(f.coordinator.lastFocused == b.id)
        return (f, a, b, s)
    }

    /// `move-window-to-workspace 2 --window-id B --follow`, then macOS confirms B still has the keyboard.
    private func followFocusedWindow(_ f: Fixture, a: Window, b: Window) throws {
        try #require(f.run(.moveWindowToWorkspace(.number(2), follow: true), focusedWindow: b.id).ok)
        try #require(f.virtualWorkspaces.current(on: f.displayA) == 2)
        try #require(f.coordinator.isParked(a.id))
        f.coordinator.reconcile()
        try #require(f.coordinator.lastFocused == b.id)
    }

    @Test func aCommandThatKeepsFocusStillRepairsItsWindowsLaterCloseToASibling() throws {
        let (f, a, b, sibling) = try departureFixture(sibling: true)
        try followFocusedWindow(f, a: a, b: b)
        // Closed later by a script: macOS hands the keyboard to parked A, which reads as no window here.
        f.coordinator.readFocusedWindow = { a.id }
        f.coordinator.reconcile()
        #expect(f.coordinator.lastFocused == 0)
        f.model.refresh(b.id, kind: .windowDestroy)
        #expect(f.coordinator.refocus?.leaving.id == b.id)
        #expect(f.coordinator.refocus?.leaving.space == 2)
        #expect(f.coordinator.refocusTarget(leaving: b.id, space: 2) == .window(sibling!.id))
    }

    @Test func aCommandThatKeepsFocusStillRepairsItsWindowsLaterCloseOnAnEmptyWorkspace() throws {
        let (f, a, b, _) = try departureFixture(sibling: false)
        try followFocusedWindow(f, a: a, b: b)
        // The close arrives before any focus change.
        f.model.refresh(b.id, kind: .windowDestroy)
        #expect(f.coordinator.refocus?.leaving.id == b.id)
        #expect(f.coordinator.refocusTarget(leaving: b.id, space: 2) == .desktop(f.displayA))
    }

    @Test(arguments: [false, true])
    func aFocusCommandStillClaimsADepartureAlreadyUnderWay(focusObservedFirst: Bool) throws {
        let (f, a, b, _) = try departureFixture(sibling: false)
        // B is already closing when the user focuses A, on the same input.
        f.coordinator.focus(a.id)
        if focusObservedFirst {
            f.coordinator.readFocusedWindow = { a.id }
            f.coordinator.reconcile()
            try #require(f.coordinator.lastFocused == a.id)
        }
        f.model.refresh(b.id, kind: .windowDestroy)
        #expect(f.coordinator.refocus == nil)
    }

    @Test func aLeftMouseButtonDownDefersSchedulingFocusRepair() throws {
        let (f, a, b, _) = try departureFixture(sibling: false)
        try followFocusedWindow(f, a: a, b: b)
        f.coordinator.isLeftMouseDown = { true }
        f.model.refresh(b.id, kind: .windowDestroy)
        #expect(f.coordinator.refocus == nil)
    }

    @Test func aFocusThatNeverLandsDoesNotClaimItsWindowsLaterClose() throws {
        let (f, a, b, _) = try departureFixture(sibling: false)
        var time = Date()
        f.coordinator.now = { time }
        // A refuses the keyboard: B still has it once the focus's grace is over.
        f.coordinator.focus(a.id)
        time += 1
        f.coordinator.reconcile()
        try #require(f.coordinator.lastFocused == b.id)
        // Closed later by a script, with no input since the focus.
        f.model.refresh(b.id, kind: .windowDestroy)
        #expect(f.coordinator.refocus?.leaving.id == b.id)
        #expect(f.coordinator.refocusTarget(leaving: b.id, space: 1) == .window(a.id))
    }

    /// An app's document W parked on workspace 3, workspace 2 shown and empty, and a document N not yet created.
    /// The app is active and macOS gave the keyboard to W, which reads as no window. Ids far above WindowServer's,
    /// so live reads report them gone, as after a close. No input arrives throughout.
    private func launcherFixture() throws -> (Fixture, w: Window, n: Window) {
        let input = RefocusInput(counts: Array(1...8))
        let frame = CGRect(x: 100, y: 100, width: 500, height: 400)
        let setup = try Fixture()
        let w = setup.makeWindow(id: 3_910_001, frame: frame)
        // Not W's frame, which would make N read as W's new tab.
        var n = setup.makeWindow(id: 3_910_002, frame: frame.offsetBy(dx: 40, dy: 30))
        n.isOrderedIn = false
        let f = try Fixture(windows: [w, n])
        f.coordinator.readRefocusInput = { input }
        f.model.observe { [unowned f] event in f.coordinator.handle(event) }
        f.virtualWorkspaces.admit(w.identity, on: f.displayA)
        f.addTiled(w, to: 1)
        try #require(f.run(.moveWindowToWorkspace(.number(3), follow: false), focusedWindow: w.id).ok)
        try #require(f.run(.workspace(.number(2))).ok)
        try #require(f.coordinator.isParked(w.id))
        f.coordinator.readFocusedWindow = { w.id }
        f.coordinator.reconcile()
        try #require(f.coordinator.lastFocused == 0)
        return (f, w, n)
    }

    /// The launcher's delayed activation follow, confirmed on parked W.
    private func launcherFollows(_ f: Fixture, to w: Window) throws {
        f.coordinator.followVirtualActivation(pid: w.pid, bundleID: w.bundleID, confirmed: w.identity,
                                              main: { 0 }, ordered: { [] })
        try #require(f.virtualWorkspaces.current(on: f.displayA) == 3)
        try #require(!f.coordinator.isParked(w.id))
        try #require(f.focusedIDs.last == w.id)
    }

    @Test func aFollowOntoTheWindowAlreadyHoldingTheKeyboardRecordsItAsFocused() throws {
        let (f, w, _) = try launcherFixture()
        // W was already its app's front window, so its arrival brings no reorder or front-app event.
        try launcherFollows(f, to: w)
        #expect(f.coordinator.lastFocused == w.id)
    }

    /// Fuzz seed 7: `open -a` with the shown workspace empty. The app's reopen creates N before showing it, the
    /// follow brings W's workspace, then N is shown there with the keyboard, and a script closes it.
    @Test(arguments: [false, true])
    func aLaunchersNewWindowShownAfterTheFollowRepairsFocusWhenClosed(followObserved: Bool) throws {
        let (f, w, n) = try launcherFixture()
        f.coordinator.handle(WindowEvent(kind: .windowCreate, change: .added, window: n, pid: n.pid,
                                         spaceID: 900, time: Date()))
        try #require(f.coordinator.placements[n.id] == nil)
        try launcherFollows(f, to: w)
        if followObserved {
            f.coordinator.handle(WindowEvent(kind: .frontApp, change: .none, window: nil, pid: w.pid,
                                             spaceID: 0, time: Date()))
            try #require(f.coordinator.lastFocused == w.id)
        }
        // WindowServer reports N being shown as an update, not a reorder. Classified as it shows.
        var shown = n
        shown.isOrderedIn = true
        f.coordinator.placements[n.id] = Placement(floating: false, space: nil)
        f.coordinator.readFocusedWindow = { n.id }
        f.coordinator.handle(WindowEvent(kind: .windowUpdate, change: .updated, window: shown, pid: n.pid,
                                         spaceID: 0, time: Date()))
        try #require(f.coordinator.placements[n.id]?.space == 3)
        #expect(f.coordinator.lastFocused == n.id)
        // Closed: macOS hands the keyboard to a parked window, which reads as none.
        f.coordinator.readFocusedWindow = { 0 }
        f.model.refresh(n.id, kind: .windowDestroy)
        #expect(f.coordinator.refocus?.leaving.id == n.id)
        #expect(f.coordinator.refocus?.leaving.space == 3)
        #expect(f.coordinator.refocusTarget(leaving: n.id, space: 3) == .window(w.id))
    }

    /// Fuzz seed 17: `layout accordion --window-id` for a window that is not focused laid the accordion out with
    /// that window on top, and once macOS's focus was synced back to the tree, laid it out again, idle.
    @Test func aLayoutCommandForAnotherWindowKeepsTheFocusedOne() throws {
        let f = try Fixture()
        let a = f.makeWindow(id: 1, frame: CGRect(x: 0, y: 24, width: 600, height: 776))
        let b = f.makeWindow(id: 2, frame: CGRect(x: 600, y: 24, width: 600, height: 776))
        f.addTiled(a, to: 1)
        f.addTiled(b, to: 1)
        f.coordinator.edit(1) { $0.focus(b.id) }
        f.appliedLayouts.removeAll()

        f.coordinator.command(on: a.id) { $0.setLayout(.accordion, nil, of: a.id) }

        #expect(f.coordinator.layoutName(of: a.id).hasSuffix("accordion"))
        #expect(f.coordinator.workspaces[1]?.focused == b.id)
        let applied = try #require(f.appliedLayouts.last)
        #expect(applied.layout.order.first == b.id, "the focused window stays on top of the accordion")
        #expect(applied.layout == f.coordinator.workspaces[1]?.layout())
    }

    @Test func aKeyThatIsNoWorkspaceHasNoRefocusTarget() {
        let display = Display(uuid: "main", id: 1, frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                              visibleArea: CGRect(x: 0, y: 24, width: 1200, height: 776), isMain: true,
                              spaces: [900], userSpaces: [900], currentSpaceID: 900)
        let displays = DisplayModel(readSnapshot: { [display] })
        displays.reconcile()
        let coordinator = Coordinator(displays: displays, config: Config(),
                                      applier: FrameApplier(supportURL: FileManager.default.temporaryDirectory
                                          .appendingPathComponent("dinky-refocus-\(UUID())")))
        // 900 is the display's native Space, never a workspace number.
        coordinator.workspaces[900] = Workspace(bounds: display.visibleArea)
        #expect(coordinator.refocusTarget(leaving: 7, space: 900) == nil)
    }
}
