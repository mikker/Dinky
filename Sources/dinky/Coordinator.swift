import AppKit
import DinkyCommands
import DinkyConfig
import DinkyLayout
import DinkyPrivate

/// What the coordinator knows about a window it has classified. `space` is nil off the user Spaces
/// (on a native full-screen Space), where nothing is tiled. In virtual workspace mode, `space` is the
/// logical workspace key (`1...N`), never a native Space ID.
struct Placement {
    let floating: Bool
    var space: UInt64?
}

/// Keep ownership until restoration is observed, even if the move timed out.
struct ParkedWindow: Equatable {
    let identity: Window.Identity
    var sourceDisplayUUID: String
    var savedFrame: CGRect
    var plan: VirtualParking
    var floating: Bool
    var pendingRestore: CGRect?
}

// The serialized owner of layout state: one Workspace per Space, keyed by Space ID, fed by the window and
// display models, applied through the frame applier. Every change marks the trees it touched dirty; `flush` applies the
// dirty trees that are on screen. Main thread only.
final class Coordinator {
    let model: WindowModel
    var enabled = true {
        didSet {
            applier.updateLayoutState(enabled: enabled, overview: MissionControl.shared.active)
            if !enabled { animator.cancel(); cancelDrag(); cancelRefocus() }
            if enabled != oldValue { updateBorders() }
            if enabled, !oldValue {
                enabledSince = Date()
                reconcile()
            }
        }
    }
    /// When tiling last came back on. Windows that first showed while it was off are left where they are, as
    /// windows open before dinky started are.
    private(set) var enabledSince = Date.distantPast

    let displays: DisplayModel
    let virtualWorkspaces: VirtualWorkspaces?
    var parkingJournal: VirtualParkingJournal?
    private(set) var parkedWindows: [WindowID: ParkedWindow] = [:]
    private var lastFocusedByWorkspace: [UInt64: WindowID] = [:]
    private var knownIdentities: [WindowID: Window.Identity] = [:]
    /// Called after a virtual workspace transition commits.
    var onVirtualWorkspaceChange: (() -> Void)?
    /// Injectable seams for testing virtual parking without live AX/WindowServer calls.
    var movePositions: ([FrameJob], @escaping ([WindowID: CGRect]) -> Void) -> Void
    var resizeWindows: ([FrameJob], @escaping ([WindowID: CGRect]) -> Void) -> Void
    /// Waits for frame work already admitted for these apps to finish; false if one is still busy.
    var awaitFrameWork: (Set<pid_t>) -> Bool
    var reconcileWindows: () -> Void
    var refreshWindow: (WindowID) -> Window?
    var readLiveFrame: (WindowID) -> CGRect?
    var readFocusedWindow: () -> WindowID = { dinky_border_focused_window() }
    /// The window `pid`'s app gives the keyboard to, nil when unreadable. See `keyWindowID(of:)`.
    var readKeyWindow: (pid_t) -> WindowID? = { pid in
        NSRunningApplication(processIdentifier: pid).flatMap(keyWindowID(of:))
    }
    var readRefocusInput: () -> RefocusInput = { .current }
    var isLeftMouseDown: () -> Bool = { CGEventSource.buttonState(.combinedSessionState, button: .left) }
    var readWindowInfo: (WindowID) -> DinkyWindowInfo = dinky_window_info
    var readWindowSpaceID: (WindowID) -> UInt64 = dinky_window_space_id
    /// The clock `focus(_:)`'s grace runs on.
    var now: () -> Date = Date.init
    var focusHandler: ((WindowID) -> Void)?
    var focusDesktopHandler: ((Display) -> Void)?
    var applyLayoutHandler: ((UInt64, Layout, [WindowID: pid_t]) -> Void)?
    /// True while a virtual transition or display rescue is mutating frames/journal.
    private var presentingVirtual = false

    private(set) var config: Config
    let applier: FrameApplier
    private lazy var animator = Animator(applier: applier)
    private var borders: BorderManager?
    func isBorderWindow(_ id: WindowID) -> Bool { borders?.isBorder(id) ?? false }
    var workspaces: [UInt64: Workspace] = [:]
    var placements: [WindowID: Placement] = [:]
    var enqueueWindowRule: (Command, UInt32, @escaping () -> Void) -> Void = enqueueRule
    /// Outgoing workspace/display rule moves queued on the main queue and not yet executed. See WindowRules.swift.
    var pendingRuleMoves: [WindowID: Set<UInt64>] = [:]
    var nextRuleMoveToken: UInt64 = 0
    let windowFacts: WindowFactsCache
    var layouts = PendingLayouts()
    /// Counts overlapping full writes so an older completion cannot expose a newer pass's events.
    private var applying: [UInt64: Int] = [:]
    private var frameRecovery: [WindowID: FrameRecovery] = [:]
    /// Windows waiting for their initial Accessibility state to settle. See WindowRules.swift.
    var settlements: [WindowID: ClassificationSettlement] = [:]
    /// Newly shown windows at the exact frame of a tile of their app, held out of the trees for a moment in case
    /// they are a tab switch: by newcomer, the tile's window. See Tabs.swift.
    var heldTabs: [WindowID: WindowID] = [:]
    /// An inactive native tab can lose its Space just before its replacement is reported.
    var departingTabs: [WindowID: DispatchWorkItem] = [:]
    /// Newcomers held once and not confirmed as tabs. They are tiled like any window from then on.
    var notTabs: Set<WindowID> = []
    /// New windows not yet classified, and the display that had focus when they first showed. See Adoption.swift.
    var adoptTargets: [WindowID: String] = [:]
    /// New windows on their way to the focused display, kept out of the trees until they arrive.
    var adopting: Set<WindowID> = []
    /// The tiled window being dragged with the mouse, until the button is released, and its tile when the drag
    /// began: a tile that changes during the drag must not make the drop look like a resize. See Drag.swift.
    var drag: (id: WindowID, start: CGRect)?
    var dragging: WindowID? { drag?.id }
    /// The tile the pointer rests on during that drag.
    var dragHold: DragHold?
    lazy var placeholders = DragPlaceholders()
    /// Called when the focused window changes.
    var onFocusChange: (() -> Void)?
    private(set) var lastFocused: WindowID = 0
    /// The focused display just before `lastFocused` took focus.
    private(set) var displayBeforeFocus: String?
    /// A window dinky just focused, and until when focus reads that disagree are taken as stale.
    private var focusing: (id: WindowID, until: Date)?
    /// A focus loss to no window remains attributable until another window or user input supersedes it.
    private var focusDeparture = FocusDeparture()
    /// Windows last seen minimized, so only the moment a window is minimized counts as it leaving its Space.
    private var minimizedIDs: Set<WindowID> = []
    /// The check that focuses another window after the focused one closed or was minimized. See `scheduleRefocus`.
    private var refocusCheck: DispatchWorkItem?
    private(set) var refocus: FocusRepair?
    /// Trees to place without gliding the next time they are applied: after displays come or go, apps have
    /// moved the windows of Spaces that were not on screen to frames of their own, and a glide from there
    /// would only show the mess.
    private var snap: Set<UInt64> = []
    /// While set, `flush` leaves the trees for later. See `spacesShown`.
    private var holding = false
    /// Trailing debounce for delayed focus syncs across bursts of front-app and reorder events.
    private var delayedFocusWork: DispatchWorkItem?

    init(displays: DisplayModel, config: Config, applier: FrameApplier = FrameApplier(),
         windowFacts: WindowFactsCache = WindowFactsCache(), model: WindowModel = WindowModel(),
         virtualWorkspaces: VirtualWorkspaces? = nil, parkingJournal: VirtualParkingJournal? = nil) {
        self.model = model
        self.displays = displays
        self.virtualWorkspaces = virtualWorkspaces
        self.parkingJournal = parkingJournal
        self.config = config
        self.applier = applier
        self.windowFacts = windowFacts
        self.movePositions = { jobs, completion in applier.movePositions(jobs, completion: completion) }
        self.resizeWindows = { jobs, completion in applier.resizeWindows(jobs, completion: completion) }
        self.awaitFrameWork = { pids in applier.waitForFrameWork(pids: pids) }
        self.reconcileWindows = { model.reconcile() }
        self.refreshWindow = { id in
            model.refresh(id)
            return model.windows[id]
        }
        self.readLiveFrame = { id in
            let info = dinky_window_info(id)
            return info.exists ? info.frame : nil
        }
        self.applier.animator = self.animator
        windowFacts.onChange = { [weak self] id in self?.borders?.factsChanged(id) }
    }

    func isParked(_ id: WindowID) -> Bool {
        if parkedWindows[id] != nil { return true }
        guard let parkingJournal, placements[id] == nil, let window = model.windows[id] else { return false }
        return parkingJournal.awaitingRescue(window, displays: displays.displays)
    }

    /// The user activated `pid`'s app (or, delayed, a launcher did and `confirmed` is the parked window that took its
    /// keyboard). macOS gives the keyboard to the app's main window, which can be a parked one, as it is after the
    /// app's shown window was minimized and came back. With a window shown, that one is focused and the workspace
    /// stays; only an app with every window parked brings the workspace of the one with the keyboard, or else of
    /// its main or frontmost one. The keyboard is the app's key window: when its activation is reported the app
    /// may not have ordered that window to the front yet, so the front-to-back order can still show a shown window
    /// in front of the parked one taking the keyboard.
    func followVirtualActivation(pid: pid_t, bundleID: String?, confirmed: Window.Identity? = nil,
                                 main: () -> WindowID, ordered: () -> [WindowID]) {
        let follow = config.followAppActivation
        guard enabled, !presentingVirtual, follow.enabled, follow.follows(bundleID: bundleID),
              let spaces = virtualWorkspaces else { return }

        let visible = spaces.visibleKeys
        let windows = model.windows.values.filter { $0.pid == pid && $0.isNormal && !$0.isMinimized }
        let shown = Set(windows.filter { !isParked($0.id) && spaces.key(for: $0.identity).map(visible.contains) == true }
            .map(\.id))
        let keyboard = readKeyWindow(pid) ?? 0
        if !shown.isEmpty {
            guard !shown.contains(keyboard) else { return }
            if let id = shownActivationTarget(shown, ordered: ordered) { focus(id) }
            return
        }

        var candidates: [WindowID: Window.Identity] = [:]
        for window in windows {
            guard parkedWindows[window.id]?.identity == window.identity,
                  let key = spaces.key(for: window.identity), !visible.contains(key),
                  spaces.display(for: key) != nil else { continue }
            candidates[window.id] = window.identity
        }
        guard !candidates.isEmpty else { return }

        // Never choose by dictionary iteration order.
        let target: Window.Identity?
        if let confirmed {
            guard candidates[confirmed.id] == confirmed else { return }
            target = confirmed
        } else if let focused = candidates[keyboard] {
            target = focused
        } else {
            target = candidates.count == 1 ? candidates.values.first
                : candidates[main()] ?? ordered().lazy.compactMap { candidates[$0] }.first
        }
        guard let target, let key = spaces.key(for: target) else { return }
        let before = spaces.snapshot()
        guard let change = try? spaces.show(Int(key), focusing: target) else { return }
        _ = VirtualCommand.commit(change, before: before, spaces: spaces, present: presentVirtualChange)
    }

    /// Of an activated app's shown windows, the one last focused on the focused display's workspace, then on any
    /// other shown workspace, then its frontmost.
    private func shownActivationTarget(_ shown: Set<WindowID>, ordered: () -> [WindowID]) -> WindowID? {
        guard let virtual = virtualWorkspaces else { return nil }
        let current = displays.focusedDisplay().flatMap { virtual.current(on: $0) }
        let keys = (current.map { [$0] } ?? []) + virtual.visibleKeys.sorted().filter { $0 != current }
        if let remembered = keys.lazy.compactMap({ self.lastFocusedByWorkspace[$0] }).first(where: shown.contains) {
            return remembered
        }
        return ordered().first(where: shown.contains) ?? shown.min()
    }

    /// macOS reported `pid`'s app active. True when dinky asked for that, so it is no activation to follow. One
    /// a newer focus decision superseded after macOS had it (`workspace 5; workspace 3` from an empty workspace
    /// activates workspace 5's app on 3) puts that decision back. A gesture the user made (`direct`) wins.
    func ownActivationLanded(pid: pid_t, direct: Bool) -> Bool {
        guard let claim = applier.claimActivation(pid: pid), !direct else { return false }
        if claim == .superseded { reassertVirtualFocus() }
        return true
    }

    private func reassertVirtualFocus() {
        guard enabled, !presentingVirtual, let virtual = virtualWorkspaces,
              let display = displays.focusedDisplay(), let key = virtual.current(on: display) else { return }
        if let id = bestFocusTarget(on: key) {
            focus(id)
        } else {
            clearVirtualFocus(on: display)
        }
    }

    func setParkedFloating(_ id: WindowID, _ floating: Bool) {
        parkedWindows[id]?.floating = floating
    }

    /// Mode-aware display lookup for a workspace key. Never passes a logical virtual key to DisplayModel.
    func display(forWorkspace key: UInt64) -> Display? {
        if let virtualWorkspaces { return virtualWorkspaces.display(for: key) }
        return displays.display(containingSpace: key)
    }

    /// Mode-aware workspace number for a workspace key.
    func workspaceNumber(for key: UInt64) -> Int? {
        if virtualWorkspaces != nil { return Int(key) }
        return AppState.shared.numbers.number(of: key)
    }

    /// Currently visible workspace keys (logical in virtual mode, physical Space IDs in native mode).
    var visibleWorkspaceKeys: Set<UInt64> {
        if let virtualWorkspaces { return virtualWorkspaces.visibleKeys }
        return Set(displays.displays.map(\.currentSpaceID))
    }

    /// Whether a workspace key (logical in virtual mode, physical Space ID in native mode) is currently shown.
    func isWorkspaceVisible(_ key: UInt64) -> Bool {
        if let virtualWorkspaces { return virtualWorkspaces.visibleKeys.contains(key) }
        return isVisible(key)
    }

    /// `beforeTiling` runs once the model has read every window, whether or not it is subscribed to events, and
    /// before anything is tiled: the last moment the frames it holds are the ones dinky found.
    func start(beforeTiling: () -> Void) {
        model.observe { [weak self] event in self?.handle(event) }
        animator.onArrive = { [weak self] ids in self?.borders?.arrived(ids) }
        var known = displays.displays
        displays.observe { [weak self] displays in
            guard let self else { return }
            // Minimizing can change the Dock's visible area without changing the display or Space.
            if known.map(\.uuid) != displays.displays.map(\.uuid)
                || known.map(\.frame) != displays.displays.map(\.frame)
                || known.map(\.currentSpaceID) != displays.displays.map(\.currentSpaceID) { cancelRefocus() }
            borders?.spacesChanged(displays.displays)
            let before = known
            known = displays.displays
            if Set(known.map(\.uuid)) != Set(before.map(\.uuid)) { snap.formUnion(workspaces.keys) }
            if virtualWorkspaces == nil, Self.onlySwitchedSpaces(from: before, to: known) {
                spacesShown(before: before)
            } else {
                reconcile()
            }
        }
        // A hidden app's windows can read as shown when their hide event arrives; re-read them once it is hidden.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.reconcile() }
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.applier.forget(pid: app.processIdentifier)
        }
        let started = model.start()
        beforeTiling()
        guard started else {
            fputs("coordinator: no WindowServer events\n", stderr)
            return
        }
        update(config: config)
        reconcile()
    }

    /// Returns whether the caller must also arrange native Spaces. A decoration-only reload must do neither.
    @discardableResult
    func update(config: Config) -> Bool {
        let updatesWindows = config.requiresWindowUpdate(comparedTo: self.config)
        self.config = config
        if !config.borders.rules.isEmpty {
            for window in model.windows.values where window.isDocument { windowFacts.refresh(window) }
        }
        animator.setDuration(ms: config.animations.durationMs)
        updateBorders()
        guard updatesWindows else { return false }
        configureWorkspaces()
        // A workspace switched to/from floating must release/acquire its existing windows too.
        for window in model.windows.values { track(window) }
        fitToDisplays()
        layouts.dirty.formUnion(workspaces.keys)
        flush()
        return true
    }

    /// Borders are drawn while dinky is enabled and the config has them on. Otherwise their windows are released,
    /// and nothing follows windows as they move.
    private func updateBorders() {
        if enabled, config.borders.enabled {
            borders = borders ?? BorderManager(config: config.borders, model: model, displays: displays.displays,
                                               isAnimating: { [unowned self] id in animator.isAnimating(id) },
                                               isExcluded: { [unowned self] id in self.isParked(id) },
                                               styleFor: { [windowFacts] window, config in windowFacts.borderStyle(window, config: config) })
            borders?.update(config: config.borders)
        } else {
            borders = nil
        }
    }

    // MARK: Events

    func handle(_ event: WindowEvent) {
        if presentingVirtual {
            if event.change == .removed, let window = event.window {
                forget(window.id, identity: window.identity)
            }
            return
        }
        // Detected here, not in the border manager, so hover focus stands down even with borders off.
        if (event.window == nil || event.window?.bundleID == "com.apple.WindowManager"),
           MissionControl.shared.update(from: model) {
            overviewChanged()
            borders?.missionControlChanged()
        }
        borders?.handle(event)
        if let window = event.window {
            let parked = isParked(window.id)
            let departure = parked ? nil : focusRepair(by: window, removed: event.change == .removed)
            if event.change == .removed {
                forget(window.id, identity: window.identity)
            } else if !parked {
                track(window)
            }
            if event.change != .removed, !parked, window.isDocument, !config.borders.rules.isEmpty,
               [.windowCreate, .windowTitle, .windowUpdate].contains(event.kind) {
                windowFacts.refresh(window)
            }
            if let departure { scheduleRefocus(departure) }
            if !parked, [.windowMove, .windowResize].contains(event.kind) {
                noteFrameChange(of: window.id)
                recoverFrame(of: window.id)
            }
        }
        if Self.mayMoveFocus(event) { syncFocus() }
        if [.frontApp, .windowReorder].contains(event.kind) {
            delayedFocusWork?.cancel()
            // The front window settles a few ms after the event, as the border manager also knows: Cmd-` or a click
            // between one app's windows can report the previous window still in front.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.delayedFocusWork = nil
                self.syncFocus()
                self.flush()
            }
            delayedFocusWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20), execute: work)
        }
        flush()
    }

    /// Whether the front app's front document window can be another after `event`: the app changed, or a window
    /// was ordered, created, shown, hidden or changed level. A new window can be shown by an update, with no
    /// reorder. A move, resize or title cannot change it, and a removal is left to its departure (`focusRepair`).
    private static func mayMoveFocus(_ event: WindowEvent) -> Bool {
        switch event.kind {
        case .frontApp: true
        case .windowReorder, .windowCreate, .windowUpdate, .windowUnhide, .windowHide, .windowLevel:
            event.change != .removed
        default: false
        }
    }

    /// Keep tracking trees, but let macOS alone present their windows. Entry invalidates queued writes and
    /// raises too; exit writes the final dirty trees once, without replaying their interrupted animations.
    private func overviewChanged() {
        applier.updateLayoutState(enabled: enabled, overview: MissionControl.shared.active)
        if MissionControl.shared.active {
            animator.cancel()
            cancelDrag()
            layouts.pause(Set(workspaces.keys))
        } else {
            syncFocus()
            snap.formUnion(layouts.resume())
        }
    }

    /// Apps can move themselves after the write and its retry have finished. Correct that event, not a timer.
    private func recoverFrame(of id: WindowID) {
        guard enabled, !MissionControl.shared.active, !isParked(id),
              let placement = placements[id], !placement.floating, let key = placement.space,
              isWorkspaceVisible(key), let tile = workspaces[key]?.layout().frames[id] else { return }
        let eligible = dragging == nil && !isLeftMouseDown()
            && !animator.isAnimating(id) && applying[key, default: 0] == 0
        let frame = model.windows[id]?.frame ?? dinky_window_frame(id)
        let resting = !frame.isNull && animator.isResting(id, at: frame, for: tile)
        if frameRecovery[id, default: FrameRecovery()].shouldReapply(tile: tile, resting: resting, eligible: eligible) {
            layouts.dirty.insert(key)
            snap.insert(key)
        }
    }

    /// Re-reads every window and display, moves windows to the trees of the Spaces they are on now
    /// (so a window dragged to another Space stays there), and re-applies every tree on screen. The model
    /// publishes every window it re-reads, so `handle` tracks and forgets them. Empty trees of Spaces that
    /// no longer exist are dropped.
    func reconcile() {
        configureWorkspaces()
        if virtualWorkspaces != nil { reconcileVirtualDisplays() }
        reconcileWindows()
        fitToDisplays()
        workspaces = workspaces.filter { display(forWorkspace: $0.key) != nil || !$0.value.windows.isEmpty }
        syncFocus()
        layouts.dirty.formUnion(workspaces.keys)
        flush()
    }

    /// Whether the displays differ only in the Space each shows: the same displays, frames and Spaces.
    private static func onlySwitchedSpaces(from before: [Display], to now: [Display]) -> Bool {
        before.count == now.count && zip(before, now).allSatisfy { a, b in
            a.uuid == b.uuid && a.id == b.id && a.frame == b.frame && a.isMain == b.isMain
                && a.spaces == b.spaces && a.userSpaces == b.userSpaces
        }
    }

    /// Brings the trees of the Spaces just switched to up to date, and nothing else. What can change unseen while a
    /// Space is hidden is re-read: its windows the model missed or never classified (AX only reaches windows on a
    /// Space on screen), windows the model places on another Space, and windows its tree holds that have left or
    /// closed. A tree is written only when it changed while hidden, or when a window is not resting on its tile (an
    /// app moved it), and then at once: a glide on arrival would only show the mess.
    private func spacesShown(before: [Display]) {
        let wasShown = Set(before.map(\.currentSpaceID))
        let shown = displays.displays.map(\.currentSpaceID).filter { !wasShown.contains($0) }
        // Each re-read publishes, and its event would flush: the trees wait until all are caught up, so each is
        // written once, and without gliding.
        let wasHolding = holding
        holding = true
        for key in shown {
            let here = dinky_space_window_ids(key, false).map(\.uint32Value)
            // A minimized/hidden window can still have the right model Space but no tile. Re-read it on arrival.
            let stale = here.filter { id in placements[id].map { $0.floating || $0.space == key } != true }
                + (workspaces[key]?.windows ?? []).filter { !here.contains($0) }
            model.reconcile(stale)
        }
        holding = wasHolding
        // The visible area moves with the Dock and the menu bar, which arrives as a display change that is no Space
        // switch, as well as with the Space shown.
        fitToDisplays()
        for key in shown {
            guard var workspace = workspaces[key] else { continue }
            workspace.minimumSizes = minimumSizes(in: workspace)
            let resting = workspace.layout().frames.allSatisfy { id, tile in
                let frame = dinky_window_frame(id)
                return !frame.isNull && animator.isResting(id, at: frame, for: tile)
            }
            if layouts.dirty.contains(key) || !resting {
                layouts.dirty.insert(key)
                snap.insert(key)
            }
        }
        syncFocus()
        flush()
    }

    /// Forgets every minimum size learned and re-applies every tree, so windows are asked for their tiles again.
    func clearMinimumSizes() {
        applier.forgetMinimums()
        layouts.dirty.formUnion(workspaces.keys)
        flush()
    }

    /// Bounds and gaps of every tree from the display its Space is on now, which can have moved, resized or become
    /// main, or be another display, as when macOS moves a disconnected display's Spaces. A tree whose Space is on
    /// no display is left as it is; one whose layout this changes is marked dirty.
    private func fitToDisplays() {
        let autohides = dockAutohides()
        for key in workspaces.keys {
            guard let workspace = workspaces[key], let display = display(forWorkspace: key) else { continue }
            let bounds = tilingArea(frame: display.frame, visible: display.visibleArea, dockAutohides: autohides)
            let gaps = self.gaps(on: display)
            let walls = self.walls(of: display)
            guard workspace.bounds != bounds || workspace.gaps != gaps || workspace.walls != walls else { continue }
            edit(key) {
                $0.bounds = bounds
                $0.gaps = gaps
                $0.walls = walls
            }
        }
    }

    /// The sides of a display with another display right against them, which a scrolled-out window must not
    /// hang over.
    private func walls(of display: Display) -> Set<Direction> {
        let frame = display.frame
        var walls: Set<Direction> = []
        for other in displays.displays where other.uuid != display.uuid
            && min(other.frame.maxY, frame.maxY) > max(other.frame.minY, frame.minY) {
            if abs(other.frame.maxX - frame.minX) < 1 { walls.insert(.left) }
            if abs(other.frame.minX - frame.maxX) < 1 { walls.insert(.right) }
        }
        return walls
    }

    /// Carries a Space's tree to another Space, before its windows are moved there, so they arrive in the layout
    /// they had. Kept when the other Space already has a tree with windows.
    func moveTree(from: UInt64, to: UInt64) {
        guard from != to, let display = display(forWorkspace: to), workspaces[to]?.windows.isEmpty != false,
              var tree = workspaces.removeValue(forKey: from) else { return }
        tree.bounds = area(of: display)
        tree.gaps = gaps(on: display)
        tree.walls = walls(of: display)
        workspaces[to] = tree
        for (id, placement) in placements where placement.space == from { placements[id]!.space = to }
    }

    /// Resolve layout settings by a Space's current numbered position and display, which can change when Spaces
    /// are reordered or displays come and go.
    private func configureWorkspaces() {
        for key in workspaces.keys {
            workspaces[key]!.accordionPadding = CGFloat(config.accordion.padding)
            workspaces[key]!.autoOrientAccordions = config.accordion.orientation == .auto
            workspaces[key]!.columnWidth = config.scrolling.columnWidth
            workspaces[key]!.masterSize = config.master.size
            workspaces[key]!.setMasterSide(config.master.layoutSide)
            workspaces[key]!.fullscreenWidth = fullscreenWidth(for: key)
            workspaces[key]!.loneWindowWidth = loneWindowWidth(for: key)
            workspaces[key]!.setAlgorithm(workspaces[key]!.chosenAlgorithm ?? settings(for: key).algorithm)
        }
    }

    /// An auto-hidden Dock reserves no space, even when macOS reports its shown strip.
    private func area(of display: Display) -> CGRect {
        tilingArea(frame: display.frame, visible: display.visibleArea, dockAutohides: dockAutohides())
    }

    private func gaps(on display: Display) -> DinkyLayout.Gaps {
        DinkyLayout.Gaps(config.gaps(for: displays.monitor(display)))
    }

    /// The settings of the workspace, by its current number, on the display it is on now.
    func settings(for space: UInt64) -> WorkspaceSettings {
        config.settings(forWorkspace: workspaceNumber(for: space),
                        on: display(forWorkspace: space).map(displays.monitor))
    }

    /// The fullscreen share follows the workspace's current number and display.
    private func fullscreenWidth(for space: UInt64) -> Double {
        config.fullscreenWidth(forWorkspace: workspaceNumber(for: space),
                               on: display(forWorkspace: space).map(displays.monitor))
    }

    private func loneWindowWidth(for space: UInt64) -> Double {
        config.loneWindowWidth(forWorkspace: workspaceNumber(for: space),
                               on: display(forWorkspace: space).map(displays.monitor))
    }

    /// Classifies a window the first time it is on screen, then keeps it in the tree of its current workspace
    /// while it is shown.
    func track(_ window: Window) {
        guard !isParked(window.id) else { return }
        knownIdentities[window.id] = window.identity
        if placements[window.id] == nil {
            // AX only lists windows on a Space that is on screen; the rest are classified when theirs is. Off, new
            // windows are not classified at all: that runs `[[rules]]` and moves them to the focused display.
            // Turning tiling back on reconciles, which tracks them then.
            guard enabled, window.isNormal, isVisible(window.spaceID) else { return }
            // Once, on the first classification attempt, not again on its retries.
            if settlements[window.id] == nil { noteFirstShowing(window) }
            let settlement = settlements[window.id]
            guard let classification = classify(window) else { return }
            placements[window.id] = Placement(floating: settlement?.floating ?? classification.floating, space: nil)
            if virtualWorkspaces == nil, !classification.runsRules, adopt(window) { return }
        }
        if let virtualWorkspaces, window.isNormal, virtualWorkspaces.key(for: window.identity) == nil,
           let homeDisplay = displays.display(containingSpace: window.spaceID) ?? displays.display(containing: window.frame) {
            virtualWorkspaces.admit(window.identity, on: homeDisplay)
        }
        if !adopting.contains(window.id), !placements[window.id]!.floating {
            let old = placements[window.id]!.space
            if let old, window.isMinimized || !window.isOrderedIn {
                if takeOverTile(of: window.id, in: old) { return }
                if window.spaceID == 0, window.isMinimized, !window.isOrderedIn {
                    holdDepartingTab(window.id)
                    return
                }
            }
            departingTabs.removeValue(forKey: window.id)?.cancel()
            let new = window.isNormal ? key(of: window) : nil
            if old != new, heldTabs[window.id] == nil {
                if let old { edit(old) { $0.remove(window.id) } }
                // A window coming from another Space's tree is moving, not switching tabs: tabs share a Space.
                if let new, old == nil, holdAsTab(window, in: new) { return }
                if let new { edit(new) { $0.insert(window.id) } }
                placements[window.id]!.space = new
            }
        }
        // An unminimized window on a hidden virtual workspace must be parked immediately.
        if let virtualWorkspaces, enabled, !presentingVirtual, window.isNormal,
           let logicalKey = virtualWorkspaces.key(for: window.identity),
           !virtualWorkspaces.visibleKeys.contains(logicalKey) {
            reconcileVirtualDisplays()
        }
    }

    func forget(_ id: WindowID, identity: Window.Identity? = nil) {
        let removedIdentity = identity ?? knownIdentities[id] ?? parkedWindows[id]?.identity ?? model.windows[id]?.identity
        knownIdentities[id] = nil
        parkedWindows[id] = nil
        _ = try? parkingJournal?.pruneGone([id])
        for (key, focused) in lastFocusedByWorkspace where focused == id {
            lastFocusedByWorkspace[key] = nil
        }
        if let removedIdentity { virtualWorkspaces?.forget(removedIdentity) }
        windowFacts.forget(id)
        settlements[id] = nil
        pendingRuleMoves[id] = nil
        adoptTargets[id] = nil
        adopting.remove(id)
        applier.forget(id)
        animator.forget(id)
        frameRecovery[id] = nil
        departingTabs.removeValue(forKey: id)?.cancel()
        heldTabs[id] = nil
        notTabs.remove(id)
        minimizedIDs.remove(id)
        focusDeparture.forget(id)
        guard let placement = placements.removeValue(forKey: id), let space = placement.space,
              !takeOverTile(of: id, in: space) else { return }
        edit(space) { $0.remove(id) }
    }

    /// The front app's frontmost document window on a current Space. Never reports a parked window.
    var focusedWindow: WindowID {
        let id = readFocusedWindow()
        return isParked(id) ? 0 : id
    }

    var pendingFocusedWindow: WindowID? {
        guard let focusing, now() < focusing.until, model.windows[focusing.id] != nil, !isParked(focusing.id) else { return nil }
        return focusing.id
    }

    var effectiveFocusedWindow: WindowID {
        pendingFocusedWindow ?? focusedWindow
    }

    private var focusOwner: WindowID {
        if let focusing, now() < focusing.until { return focusing.id }
        return lastFocused
    }

    /// Focuses a window, raising it and activating its app. For a moment after, focus events that still
    /// report the previous window are ignored, so they do not pull the trees back to it.
    func focus(_ id: WindowID) {
        let window = isParked(id) ? nil : model.windows[id]
        cancelRefocus(movingFocus: window != nil && id != lastFocused)
        guard let window else { return }
        focusing = (id, now() + 0.5)
        displays.focusOverride = nil
        if let virtualWorkspaces, let key = virtualWorkspaces.key(for: window.identity) {
            lastFocusedByWorkspace[key] = id
        }
        if virtualWorkspaces == nil, displays.display(ofWindow: id) != nil {
            noteOwnSwitch()
        }
        if let focusHandler {
            focusHandler(id)
        } else {
            applier.focus(pid: window.pid, id: id)
        }
    }

    /// Follows focus into the trees, so new windows land beside the focused one and accordions show it.
    private func syncFocus() {
        let id = focusedWindow
        let deferring = focusing.map { $0.id != id && now() < $0.until } ?? false
        if id != lastFocused {
            // Before the override goes: a new window can take focus before it shows. See Adoption.swift.
            displayBeforeFocus = displays.focusedDisplay(window: lastFocused)?.uuid
            if !deferring {
                let input = readRefocusInput()
                let previous = readWindowInfo(lastFocused)
                focusDeparture.changed(from: lastFocused, to: id, input: input,
                                       departed: !previous.exists || previous.isMinimized)
                if let refocus, !refocus.allows(keyboard: keyboardWindow(), input: input) { clearRefocus() }
            }
            lastFocused = id
            // Only a window takes focus from a display focused without one, not an app with no window here.
            if id != 0, !isParked(id) { displays.focusOverride = nil }
            onFocusChange?()
        }
        if deferring { return }
        focusing = nil
        focusDeparture.settled(on: id)
        guard !isParked(id) else { return }
        if let virtualWorkspaces, id != 0, let window = model.windows[id],
           let key = virtualWorkspaces.key(for: window.identity) {
            lastFocusedByWorkspace[key] = id
        }
        guard let key = placements[id]?.space, workspaces[key]?.focused != id else { return }
        edit(key) { $0.focus(id) }
    }

    // MARK: Focus after a window leaves

    /// Capture ownership and input before tracking can block on AX or remove the window's placement.
    private func focusRepair(by window: Window, removed: Bool) -> FocusRepair? {
        let minimized = !removed && window.isMinimized && minimizedIDs.insert(window.id).inserted
        if removed || !window.isMinimized { minimizedIDs.remove(window.id) }
        defer { if removed || minimized { focusDeparture.forget(window.id) } }
        guard removed || minimized else { return nil }
        let current = readRefocusInput()
        guard let placement = placements[window.id],
              focusDeparture.hadFocus(window.id, focused: focusOwner, input: current) else { return nil }
        let space: UInt64?
        if let virtualWorkspaces {
            space = placement.space ?? virtualWorkspaces.key(for: window.identity)
        } else {
            space = placement.space ?? (window.spaceID != 0 ? window.spaceID : nil)
                ?? displays.display(containing: window.frame)?.currentSpaceID
        }
        guard let space else { return nil }
        return FocusRepair(leaving: RefocusWindow(id: window.id, pid: window.pid, space: space,
                                                  display: display(forWorkspace: space)?.uuid), removed: removed, input: current)
    }

    /// A focus command, Space switch or workspace change takes precedence over a pending repair, even when it focuses
    /// an empty display and never changes the key window. Only one `movingFocus` off the focused window also owns that
    /// window's departure: one that leaves it focused must not hide its later close from repair.
    func cancelRefocus(movingFocus: Bool = false) {
        clearRefocus()
        focusDeparture.cancel(leaving: movingFocus ? lastFocused : 0, input: readRefocusInput())
    }

    private func clearRefocus() {
        refocusCheck?.cancel()
        refocusCheck = nil
        refocus = nil
    }

    private func keyboardWindow() -> RefocusWindow? {
        guard let id = keyboardWindowID() else { return nil }
        let pid = readWindowInfo(id).pid
        if let virtualWorkspaces, id != 0 {
            if let window = model.windows[id], let key = virtualWorkspaces.key(for: window.identity) {
                return RefocusWindow(id: id, pid: pid, space: key,
                                     display: virtualWorkspaces.display(for: key)?.uuid,
                                     parked: isParked(id) || !virtualWorkspaces.visibleKeys.contains(key))
            }
            if let parked = parkedWindows[id], let key = virtualWorkspaces.key(for: parked.identity) {
                return RefocusWindow(id: id, pid: pid, space: key,
                                     display: virtualWorkspaces.display(for: key)?.uuid,
                                     parked: true)
            }
        }
        let space = readWindowSpaceID(id)
        return RefocusWindow(id: id, pid: pid, space: space,
                             display: isVisible(space) ? displays.display(containingSpace: space)?.uuid : nil)
    }

    /// Use the same successor as move-away and the layout's stacking. AX can still name the closing window when
    /// its WindowServer event arrives, so allow macOS one short settling interval. New input, an unrelated key
    /// window, a focus command or display/Space change invalidates it; this is not a delayed focus command.
    private func scheduleRefocus(_ request: FocusRepair) {
        clearRefocus()
        let id = request.leaving.id, space = request.leaving.space
        guard dragging == nil, !isLeftMouseDown() else { return }
        refocus = request
        let check = DispatchWorkItem { [weak self] in
            guard let self, refocus == request else { return }
            refocusCheck = nil
            refocus = nil
            guard enabled, !MissionControl.shared.active, isWorkspaceVisible(space), displays.focusOverride == nil,
                  !isLeftMouseDown(),
                  let target = refocusTarget(leaving: id, space: space),
                  request.allows(keyboard: keyboardWindow(), input: readRefocusInput()) else { return }
            switch target {
            case .window(let target):
                guard let pid = model.windows[target]?.pid, let app = NSRunningApplication(processIdentifier: pid),
                      !app.isHidden, !app.isTerminated else { return }
                print("\(stamp()) focus: \(id) left Space \(space), focused \(target)")
                fflush(stdout)
                focus(target)
            case .desktop(let display):
                print("\(stamp()) focus: \(id) left workspace \(space) empty, focusing its desktop")
                fflush(stdout)
                clearVirtualFocus(on: display)
            }
        }
        refocusCheck = check
        if let release = departingTabs[id] {
            release.notify(queue: .main, execute: check)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: check)
        }
    }

    enum RefocusTarget: Equatable {
        case window(WindowID)
        case desktop(Display)
    }

    /// Where focus belongs once `id` has left the visible workspace `space`. A virtual workspace resolves it as
    /// switching to it does: with no window left, its desktop, since macOS otherwise hands the key window to the
    /// app's parked window on another workspace. Native Spaces leave an empty one to macOS.
    func refocusTarget(leaving id: WindowID, space: UInt64) -> RefocusTarget? {
        if let virtualWorkspaces {
            guard let target = bestFocusTarget(on: space, excluding: id) else {
                return virtualWorkspaces.display(for: space).map { .desktop($0) }
            }
            return .window(target)
        }
        guard let target = workspaces[space]?.focused, target != id, !isParked(target),
              model.windows[target]?.isNormal == true else { return nil }
        return .window(target)
    }

    /// The tree of a user Space (or logical virtual workspace), created on first use. Nil for full-screen Spaces.
    func key(of window: Window) -> UInt64? {
        if let virtualWorkspaces {
            guard let logicalKey = virtualWorkspaces.key(for: window.identity),
                  let display = virtualWorkspaces.display(for: logicalKey) else { return nil }
            let settings = settings(for: logicalKey)
            guard settings.tiling else { return nil }
            ensureWorkspace(for: logicalKey, on: display, settings: settings)
            return logicalKey
        }
        guard let display = displays.display(containingSpace: window.spaceID),
              display.userSpaces.contains(window.spaceID) else { return nil }
        let settings = settings(for: window.spaceID)
        guard settings.tiling else { return nil }
        let key = window.spaceID
        ensureWorkspace(for: key, on: display, settings: settings)
        return key
    }

    private func ensureWorkspace(for key: UInt64, on display: Display, settings: WorkspaceSettings) {
        guard workspaces[key] == nil else { return }
        workspaces[key] = Workspace(bounds: area(of: display), gaps: gaps(on: display),
                                    accordionPadding: CGFloat(config.accordion.padding),
                                    autoOrientAccordions: config.accordion.orientation == .auto,
                                    algorithm: settings.algorithm)
        workspaces[key]!.columnWidth = config.scrolling.columnWidth
        workspaces[key]!.masterSize = config.master.size
        workspaces[key]!.setMasterSide(config.master.layoutSide)
        workspaces[key]!.fullscreenWidth = fullscreenWidth(for: key)
        workspaces[key]!.loneWindowWidth = loneWindowWidth(for: key)
        workspaces[key]!.walls = walls(of: display)
    }

    /// Runs `change` on a tree and marks it dirty if its layout changed. Returns what `change` returned.
    @discardableResult
    func edit<T>(_ key: UInt64, _ change: (inout Workspace) -> T) -> T? {
        guard var workspace = workspaces[key] else { return nil }
        let before = workspace.layout()
        let result = change(&workspace)
        workspaces[key] = workspace
        if workspace.layout() != before { layouts.dirty.insert(key) }
        return result
    }

    // MARK: Applying

    func flush() {
        guard !holding, !presentingVirtual else { return }
        // A tree on a hidden workspace waits for it to be shown.
        let keys = layouts.take(visible: visibleWorkspaceKeys, existing: Set(workspaces.keys))
        guard enabled else { return }
        for key in keys { apply(key) }
    }

    /// Whether the physical Space is a display's current one.
    func isVisible(_ space: UInt64) -> Bool {
        displays.displays.contains { $0.currentSpaceID == space }
    }

    /// Writes the tree's frames around the minimum sizes windows have shown, then lets the applier raise
    /// overlapping windows (accordion, fullscreen) into the tree's stacking, with its focused window on top.
    /// Nothing is activated: the tree follows macOS's focus (`syncFocus`) and commands that choose a window
    /// focus it themselves, so a pass, which may have started before the latest focus change, must not.
    /// Minimum sizes found in a pass are laid out around all at once, when that moves anything.
    private func apply(_ key: UInt64) {
        guard var workspace = workspaces[key] else { return }
        workspace.minimumSizes = minimumSizes(in: workspace)
        workspaces[key] = workspace
        // A window being dragged stays under the pointer: neither written back to its tile nor raised. With no
        // front, the applier raises nothing of its app, which would take focus from it.
        var layout = workspace.layout().excluding(dragging)
        if virtualWorkspaces != nil {
            for id in layout.order where isParked(id) { layout = layout.excluding(id) }
        }
        let front = (workspace.focused == dragging || workspace.focused.map(isParked) == true) ? nil : workspace.focused
        let pids = Dictionary(uniqueKeysWithValues: layout.order.compactMap { id -> (WindowID, pid_t)? in
            guard !isParked(id) else { return nil }
            return model.windows[id].map { (id, $0.pid) }
        })
        if let applyLayoutHandler {
            _ = snap.remove(key)
            applyLayoutHandler(key, layout, pids)
            return
        }
        let write = { [weak self] in
            guard let self, self.enabled, let permit = self.applier.permit else { return }
            applying[key, default: 0] += 1
            applier.apply(layout, pids: pids, front: front) { [weak self] results in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let remaining = self.applying[key, default: 0] - 1
                    self.applying[key] = remaining > 0 ? remaining : nil
                    guard self.enabled, self.applier.allows(permit) else { return }
                    for result in results {
                        if let got = result.got, self.animator.isResting(result.job.id, at: got, for: result.job.frame) {
                            self.frameRecovery[result.job.id] = nil
                        }
                    }
                    self.animator.noteLanded(results)
                    self.edit(key) { $0.minimumSizes = self.minimumSizes(in: $0) }
                    self.flush()
                    // A refusal is told from an app catching up by a later pass, which probes it: run that pass
                    // soon rather than on the next event, so a real minimum is laid out around at once.
                    if !self.applier.unconfirmedMinimums.isDisjoint(with: layout.order) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                            self?.layouts.dirty.insert(key)
                            self?.flush()
                        }
                    }
                }
            }
        }
        // Taken whether this pass glides or not, so a snap never outlives the pass it was meant for.
        let snapped = snap.remove(key) != nil
        guard animates, !snapped else { return write() }
        // Stacking first, so the window coming to the front of an accordion slides in on top.
        applier.raiseIntoOrder(layout, pids: pids, front: front)
        let starts = Dictionary(uniqueKeysWithValues: layout.order.compactMap { id in model.windows[id].map { (id, $0.frame) } })
        animator.animate(key, from: starts, to: layout.frames, pids: pids, then: write)
    }

    /// Whether passes glide windows to their tiles.
    private var animates: Bool {
        config.animations.enabled && config.animations.durationMs > 0
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Whether dinky is gliding the window to its tile right now.
    func isAnimating(_ id: WindowID) -> Bool { animator.isAnimating(id) }

    /// The windows dinky is gliding to their tiles right now.
    var animatingWindows: [WindowID] { animator.animating }

    private func minimumSizes(in workspace: Workspace) -> [WindowID: CGSize] {
        var sizes: [WindowID: CGSize] = [:]
        for id in workspace.windows { sizes[id] = applier.minimumSize(of: id, app: model.windows[id]?.bundleID) }
        return sizes
    }

    // MARK: Virtual Workspaces

    private func stopVirtualLayoutWork() {
        applier.invalidateLayoutWork()
        cancelDrag()
        cancelRefocus()
        delayedFocusWork?.cancel()
        delayedFocusWork = nil
    }

    func presentVirtualChange(_ change: VirtualChange) -> Bool {
        guard let virtual = virtualWorkspaces, enabled else { return false }
        // Resolve the departing focus before parking masks it. Membership already points
        // at the destination, so the moved window cannot be its own successor.
        var target = change.focus
        if case .stay = target, let move = change.membership,
           effectiveFocusedWindow == move.identity.id || lastFocused == move.identity.id {
            target = .workspace(move.from)
        }

        stopVirtualLayoutWork()
        guard applyVirtualChange(change, focus: target, in: virtual) else { return false }
        // Events go unhandled while presenting, and raising a window that was already its app's front one, as a
        // launcher's follow does, sends none afterwards.
        syncFocus()
        flush()
        onVirtualWorkspaceChange?()
        return true
    }

    private func applyVirtualChange(_ change: VirtualChange, focus: VirtualChange.Focus, in virtual: VirtualWorkspaces) -> Bool {
        presentingVirtual = true
        defer { presentingVirtual = false }
        guard parkHidden(hiddenWindows(in: virtual, includePending: true), in: virtual, moving: change.membership) else { return false }

        if let move = change.membership { applyMembership(move, in: virtual) }
        let arrivals = parkedWindows.keys.sorted().compactMap { id -> FrameJob? in
            guard let parked = parkedWindows[id], let key = virtual.key(for: parked.identity),
                  change.newVisible.contains(key) else { return nil }
            let source = virtual.display(for: key)?.uuid ?? parked.sourceDisplayUUID
            let tile = placements[id]?.space.flatMap { workspaces[$0]?.layout().frames[id] }
            return restoreJob(for: parked, source: source, tile: tile)
        }
        restoreParked(arrivals)

        var newlyVisible = change.newVisible.subtracting(change.oldVisible)
        if let move = change.membership, change.newVisible.contains(move.to) { newlyVisible.insert(move.to) }
        for key in newlyVisible { snapWorkspace(key) }
        borders?.virtualWorkspacesChanged()
        applyVirtualFocus(focus, in: virtual)
        return true
    }

    private func snapWorkspace(_ key: UInt64) {
        guard workspaces[key] != nil else { return }
        layouts.dirty.insert(key)
        snap.insert(key)
    }

    private func applyMembership(_ m: VirtualChange.Membership, in virtual: VirtualWorkspaces) {
        let id = m.identity.id
        if let home = virtual.display(for: m.to) { parkedWindows[id]?.sourceDisplayUUID = home.uuid }
        if lastFocusedByWorkspace[m.from] == id { lastFocusedByWorkspace[m.from] = nil }
        if let placement = placements[id], !placement.floating {
            if let oldSpace = placement.space {
                edit(oldSpace) { $0.remove(id) }
            }
            let destination = settings(for: m.to)
            guard destination.tiling, let display = virtual.display(for: m.to) else {
                placements[id]?.space = nil
                return
            }
            ensureWorkspace(for: m.to, on: display, settings: destination)
            edit(m.to) { $0.insert(id) }
            placements[id]?.space = m.to
        } else if placements[id]?.floating == true, !isParked(id),
                  let fromDisplay = virtual.display(for: m.from),
                  let toDisplay = virtual.display(for: m.to),
                  fromDisplay.uuid != toDisplay.uuid,
                  let window = model.windows[id] {
            let offsetFrame = CGRect(
                x: toDisplay.frame.minX + max(0, window.frame.minX - fromDisplay.frame.minX),
                y: toDisplay.frame.minY + max(0, window.frame.minY - fromDisplay.frame.minY),
                width: window.frame.width,
                height: window.frame.height
            )
            if let restored = VirtualParking.restore(offsetFrame, source: toDisplay.uuid, displays: displays.displays) {
                _ = syncMovePositions([FrameJob(pid: window.pid, id: id, frame: restored)])
            }
        }
    }

    private func applyVirtualFocus(_ target: VirtualChange.Focus, in virtual: VirtualWorkspaces) {
        switch target {
        case .stay: return
        case .workspace(let key):
            if let id = bestFocusTarget(on: key) {
                focus(id)
            } else {
                clearVirtualFocus(on: virtual.display(for: key))
            }
        case .window(let identity):
            let id = identity.id
            guard model.windows[id]?.identity == identity, !isParked(id) else {
                if let key = virtual.key(for: identity) { clearVirtualFocus(on: virtual.display(for: key)) }
                return
            }
            if let key = placements[id]?.space { edit(key) { $0.focus(id) } }
            focus(id)
        }
    }

    /// Best visible, non-parked window to focus on virtual workspace `key`.
    func bestFocusTarget(on key: UInt64, excluding leaving: WindowID? = nil) -> WindowID? {
        guard let virtual = virtualWorkspaces else { return workspaces[key]?.focused }
        func eligible(_ id: WindowID) -> Bool {
            guard id != leaving, !isParked(id), let w = model.windows[id], w.isNormal else { return false }
            return virtual.key(for: w.identity) == key
        }
        if let remembered = lastFocusedByWorkspace[key], eligible(remembered) { return remembered }
        if let treeFocused = workspaces[key]?.focused, eligible(treeFocused) { return treeFocused }
        if let firstTiled = workspaces[key]?.windows.first(where: eligible) { return firstTiled }
        return model.windows.values
            .filter { eligible($0.id) }
            .min { $0.id < $1.id }?.id
    }

    private func clearVirtualFocus(on display: Display?) {
        focusing = nil
        if let display {
            if let focusDesktopHandler {
                focusDesktopHandler(display)
            } else {
                focusDesktop(of: display)
            }
            displays.focusOverride = display.uuid
        }
        borders?.virtualWorkspacesChanged()
    }

    private func hiddenWindows(in virtual: VirtualWorkspaces, includePending: Bool = false) -> [WindowID] {
        let visible = virtual.visibleKeys
        return model.windows.values.compactMap { window in
            guard window.isNormal, let key = virtual.key(for: window.identity),
                  !visible.contains(key) else { return nil }
            if includePending, parkedWindows[window.id]?.pendingRestore != nil { return window.id }
            guard !isParked(window.id) else { return nil }
            return window.id
        }.sorted()
    }

    private func parkHidden(_ ids: [WindowID], in virtual: VirtualWorkspaces,
                            moving move: VirtualChange.Membership? = nil) -> Bool {
        let screens = displays.displays
        let visible = virtual.visibleKeys
        // A layout write admitted before the switch can still be resizing these windows on their apps' queues,
        // where the parking move would queue behind it and read back its size. Plan from what it leaves.
        let pids = Set(ids.compactMap { model.windows[$0]?.pid })
        if !awaitFrameWork(pids) {
            print("\(stamp()) virtual: frame work for pids \(pids.sorted()) still running, parking against current frames")
        }
        var requests: [VirtualParkingJournal.Request] = []
        for id in ids {
            if let parked = parkedWindows[id], let attempted = parked.pendingRestore {
                // The restore may have landed at a new tile before readback timed out.
                guard let window = refreshWindow(id), window.identity == parked.identity else { return false }
                if parked.plan.accepts(window.frame, displays: screens) {
                    parkedWindows[id]?.pendingRestore = nil
                    continue
                }
                guard window.frame == attempted || window.frame == parked.savedFrame else { return false }
                requests.append(.init(window: window, source: parked.sourceDisplayUUID, plan: parked.plan,
                                      attemptedRestore: attempted))
                continue
            }
            guard let window = refreshWindow(id), window.isNormal,
                  let key = virtual.key(for: window.identity), !visible.contains(key) else { continue }
            let origin = move.flatMap { $0.identity == window.identity ? $0.from : nil } ?? key
            let source = virtual.display(for: origin)?.uuid ?? displays.display(containing: window.frame)?.uuid
                ?? screens.first(where: \.isMain)?.uuid ?? screens.first?.uuid ?? ""
            guard let plan = VirtualParking.plan(window.frame, source: source, displays: screens) else {
                print("\(stamp()) virtual: no safe parking spot for window \(id) at \(window.frame)")
                return false
            }
            requests.append(.init(window: window, source: source, plan: plan))
        }
        return park(requests)
    }

    /// Commands park atomically; reconciliation submits independent one-window batches.
    private func park(_ requests: [VirtualParkingJournal.Request]) -> Bool {
        guard !requests.isEmpty else { return true }
        guard let journal = parkingJournal else { return false }
        do {
            try journal.record(requests)
        } catch {
            print("\(stamp()) virtual: parking journal rejected batch: \(error)")
            return false
        }
        let screens = displays.displays
        let observed = syncMovePositions(requests.map { FrameJob(pid: $0.window.pid, id: $0.window.id, frame: $0.plan.frame) })
        // Own the entire batch until each move back is verified, even on rollback.
        // The destination membership is speculative until parking succeeds.
        for request in requests {
            let window = request.window
            if request.attemptedRestore != nil {
                parkedWindows[window.id]?.pendingRestore = nil
                continue
            }
            parkedWindows[window.id] = ParkedWindow(identity: window.identity, sourceDisplayUUID: request.source,
                                                    savedFrame: window.frame, plan: request.plan,
                                                    floating: placements[window.id]?.floating ?? true)
        }
        for request in requests {
            let id = request.window.id
            guard let actual = observed[id], request.plan.accepts(actual, displays: screens) else {
                print("\(stamp()) virtual: window \(id) failed parking at \(request.plan.frame), read \(String(describing: observed[id]))")
                restoreParked(requests.map { FrameJob(pid: $0.window.pid, id: $0.window.id, frame: $0.window.frame) })
                borders?.virtualWorkspacesChanged()
                return false
            }
        }
        // The move set only the origin. The size the window was planned at came from another read, and its app,
        // or a resize still landing, may have changed it since: it is parked, and goes home, at the size it has.
        for request in requests {
            let id = request.window.id
            guard let size = observed[id]?.size, var parked = parkedWindows[id] else { continue }
            parked.plan = parked.plan.resized(to: size)
            parked.savedFrame.size = size
            parkedWindows[id] = parked
        }
        try? journal.confirm(observed)
        return true
    }

    private func restoreJob(for parked: ParkedWindow, source: String, tile: CGRect? = nil) -> FrameJob? {
        let id = parked.identity.id
        guard let window = model.windows[id], window.identity == parked.identity else { return nil }
        let frame = parked.floating ? parked.savedFrame : tile ?? parked.savedFrame
        let target = VirtualParking.restore(frame, source: source, displays: displays.displays) ?? frame
        return FrameJob(pid: window.pid, id: id, frame: target)
    }

    /// Never resize a window still in the corner: that changes the frame rescue must recognize.
    private func restoreParked(_ jobs: [FrameJob]) {
        guard !jobs.isEmpty else { return }
        let screens = displays.displays
        let observed = syncMovePositions(jobs)
        var restored: Set<WindowID> = []
        var resize: [FrameJob] = []
        for job in jobs {
            // AX moves only the origin. The tile's size is applied later by layout.
            guard let parked = parkedWindows[job.id] else { continue }
            parkedWindows[job.id]?.pendingRestore = CGRect(origin: job.frame.origin, size: parked.plan.frame.size)
            guard let actual = observed[job.id],
                  actual != parked.plan.frame, !parked.plan.accepts(actual, displays: screens),
                  VirtualParking.isMeaningfullyOnScreen(actual, displays: screens) else { continue }
            parkedWindows[job.id] = nil
            restored.insert(job.id)
            if parked.floating, abs(job.frame.width - parked.savedFrame.width) > 0.5 ||
                abs(job.frame.height - parked.savedFrame.height) > 0.5 {
                resize.append(job)
            }
        }
        _ = syncResizeWindows(resize)
        if !restored.isEmpty { _ = try? parkingJournal?.clearVerified(restored, displays: screens) }
    }

    func restoreAllParkedWindows() {
        guard virtualWorkspaces != nil else { return }
        stopVirtualLayoutWork()
        presentingVirtual = true
        defer { presentingVirtual = false }
        restoreParked(parkedWindows.values.compactMap { restoreJob(for: $0, source: $0.sourceDisplayUUID) })
        if let journal = parkingJournal, !journal.entries.isEmpty,
           let unresolved = try? journal.rescue(displays: displays.displays) {
            parkedWindows = parkedWindows.filter { unresolved.contains($0.key) }
        }
        borders?.virtualWorkspacesChanged()
    }

    func reconcileVirtualDisplays() {
        guard let virtual = virtualWorkspaces else { return }
        let hidden = enabled ? hiddenWindows(in: virtual) : []
        guard !parkedWindows.isEmpty || !hidden.isEmpty else { return }
        let screens = displays.displays
        applier.invalidateLayoutWork()
        presentingVirtual = true
        defer { presentingVirtual = false }

        var verifiedHidden: Set<WindowID> = []
        for id in parkedWindows.keys.sorted() {
            guard let parked = parkedWindows[id], model.windows[id]?.identity == parked.identity else {
                parkedWindows[id] = nil
                continue
            }
            let key = virtual.key(for: parked.identity)
            let source = key.flatMap(virtual.display(for:))?.uuid ?? screens.first(where: \.isMain)?.uuid
                ?? screens.first?.uuid ?? parked.sourceDisplayUUID
            guard let job = restoreJob(for: parked, source: source) else { continue }
            guard enabled, let key, !virtual.visibleKeys.contains(key) else {
                restoreParked([job])
                if let key { snapWorkspace(key) }
                continue
            }
            guard let actual = readLiveFrame(id) else { continue }
            if parked.plan.accepts(actual, displays: screens) {
                if parked.pendingRestore != nil { verifiedHidden.insert(id) }
                parkedWindows[id]?.pendingRestore = nil
                parkedWindows[id]?.sourceDisplayUUID = source
                continue
            }
            // Preserve the original home across display loss. Don't replace an unresolved rescue.
            restoreParked([job])
            guard parkedWindows[id] == nil else { continue }
            if parkHidden([id], in: virtual), let replacement = parkedWindows[id], replacement.identity == parked.identity {
                var updated = parked
                updated.pendingRestore = nil
                updated.plan = replacement.plan
                updated.sourceDisplayUUID = replacement.sourceDisplayUUID
                parkedWindows[id] = updated
                verifiedHidden.insert(id)
            }
        }
        for id in hidden {
            if parkHidden([id], in: virtual) { verifiedHidden.insert(id) }
        }
        borders?.virtualWorkspacesChanged()

        // Parking masks focusedWindow. Include retained windows verified after a failed disable restore.
        guard !verifiedHidden.isEmpty else { return }
        let focused = readFocusedWindow()
        if verifiedHidden.contains(focused), let parked = parkedWindows[focused],
           let key = virtual.key(for: parked.identity), let display = virtual.display(for: key),
           let visible = virtual.current(on: display) {
            applyVirtualFocus(.workspace(visible), in: virtual)
        }
    }

    private func syncMovePositions(_ jobs: [FrameJob]) -> [WindowID: CGRect] {
        syncFrameBatch(jobs, run: movePositions)
    }

    private func syncResizeWindows(_ jobs: [FrameJob]) -> [WindowID: CGRect] {
        syncFrameBatch(jobs, run: resizeWindows)
    }

    private func syncFrameBatch(_ jobs: [FrameJob],
                                run: ([FrameJob], @escaping ([WindowID: CGRect]) -> Void) -> Void) -> [WindowID: CGRect] {
        guard !jobs.isEmpty else { return [:] }
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: [WindowID: CGRect] = [:]
        run(jobs) { observed in
            lock.withLock { result = observed }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2.5)
        return lock.withLock { result }
    }
}
