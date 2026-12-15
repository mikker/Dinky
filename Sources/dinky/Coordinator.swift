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

/// A window moved offscreen while its virtual workspace is hidden.
struct ParkedWindow: Equatable {
    let identity: Window.Identity
    var sourceDisplayUUID: String
    let savedFrame: CGRect
    var plan: VirtualParking
    var floating: Bool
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
                if virtualWorkspaces != nil { reconcileVirtualDisplays() }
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
    var refreshWindow: (WindowID) -> Void
    var readLiveFrame: (WindowID) -> CGRect?
    var readFocusedWindow: () -> WindowID = { dinky_border_focused_window() }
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
    private var refocus: FocusRepair?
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
        self.refreshWindow = { id in model.refresh(id) }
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

    func followVirtualActivation(pid: pid_t, bundleID: String?, main: () -> WindowID, ordered: () -> [WindowID]) {
        let follow = config.followAppActivation
        guard enabled, !presentingVirtual, follow.enabled, follow.follows(bundleID: bundleID),
              let spaces = virtualWorkspaces else { return }

        let windows = model.windows.values.filter { $0.pid == pid && $0.isNormal && !$0.isMinimized }
        var candidates: [WindowID: Window.Identity] = [:]
        for window in windows {
            guard parkedWindows[window.id]?.identity == window.identity,
                  let key = spaces.key(for: window.identity), !spaces.visibleKeys.contains(key),
                  spaces.display(for: key) != nil else { continue }
            candidates[window.id] = window.identity
        }
        guard !candidates.isEmpty else { return }

        // focusedWindow deliberately masks parked IDs. Only a positive focus read should
        // pull us away from a visible sibling; never choose by dictionary iteration order.
        let target: Window.Identity?
        if let focused = candidates[readFocusedWindow()] {
            target = focused
        } else {
            guard !windows.contains(where: { !isParked($0.id) }) else { return }
            target = candidates.count == 1 ? candidates.values.first
                : candidates[main()] ?? ordered().lazy.compactMap { candidates[$0] }.first
        }
        guard let target, let key = spaces.key(for: target) else { return }
        let before = spaces.snapshot()
        guard let change = try? spaces.show(Int(key), focusing: target) else { return }
        _ = VirtualCommand.commit(change, before: before, spaces: spaces, present: presentVirtualChange)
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
            if virtualWorkspaces != nil {
                reconcileVirtualDisplays()
                reconcile()
            } else if Self.onlySwitchedSpaces(from: before, to: known) {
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

    private func handle(_ event: WindowEvent) {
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
        if [.frontApp, .windowReorder, .windowCreate].contains(event.kind) { syncFocus() }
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
        let eligible = dragging == nil && !CGEventSource.buttonState(.combinedSessionState, button: .left)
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
        model.reconcile()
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
        guard let focusing, Date() < focusing.until, model.windows[focusing.id] != nil, !isParked(focusing.id) else { return nil }
        return focusing.id
    }

    var effectiveFocusedWindow: WindowID {
        pendingFocusedWindow ?? focusedWindow
    }

    private var focusOwner: WindowID {
        if let focusing, Date() < focusing.until { return focusing.id }
        return lastFocused
    }

    /// Focuses a window, raising it and activating its app. For a moment after, focus events that still
    /// report the previous window are ignored, so they do not pull the trees back to it.
    func focus(_ id: WindowID) {
        cancelRefocus()
        guard let window = model.windows[id], !isParked(id) else { return }
        focusing = (id, Date() + 0.5)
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
        let deferring = focusing.map { $0.id != id && Date() < $0.until } ?? false
        if id != lastFocused {
            // Before the override goes: a new window can take focus before it shows. See Adoption.swift.
            displayBeforeFocus = displays.focusedDisplay(window: lastFocused)?.uuid
            if !deferring {
                let input = RefocusInput.current
                let previous = dinky_window_info(lastFocused)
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
        let current = RefocusInput.current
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

    /// A focus command takes precedence even when it focuses an empty display and never changes the key window.
    func cancelRefocus() {
        clearRefocus()
        focusDeparture.cancel(focused: lastFocused, input: .current)
    }

    private func clearRefocus() {
        refocusCheck?.cancel()
        refocusCheck = nil
        refocus = nil
    }

    private func keyboardWindow() -> RefocusWindow? {
        guard let id = keyboardWindowID() else { return nil }
        let pid = dinky_window_info(id).pid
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
        let space = dinky_window_space_id(id)
        return RefocusWindow(id: id, pid: pid, space: space,
                             display: isVisible(space) ? displays.display(containingSpace: space)?.uuid : nil)
    }

    /// Use the same successor as move-away and the layout's stacking. AX can still name the closing window when
    /// its WindowServer event arrives, so allow macOS one short settling interval. New input, an unrelated key
    /// window, a focus command or display/Space change invalidates it; this is not a delayed focus command.
    private func scheduleRefocus(_ request: FocusRepair) {
        clearRefocus()
        let id = request.leaving.id, space = request.leaving.space
        guard dragging == nil, !CGEventSource.buttonState(.combinedSessionState, button: .left),
              let successor = workspaces[space]?.focused, successor != id || departingTabs[id] != nil else { return }
        refocus = request
        let check = DispatchWorkItem { [weak self] in
            guard let self, refocus == request else { return }
            refocusCheck = nil
            refocus = nil
            guard enabled, !MissionControl.shared.active, isWorkspaceVisible(space), displays.focusOverride == nil,
                  !CGEventSource.buttonState(.combinedSessionState, button: .left),
                  let target = workspaces[space]?.focused, target != id, !isParked(target),
                  model.windows[target]?.isNormal == true else { return }
            guard request.allows(keyboard: keyboardWindow(), input: .current),
                  let pid = model.windows[target]?.pid,
                  let app = NSRunningApplication(processIdentifier: pid), !app.isHidden, !app.isTerminated else { return }
            print("\(stamp()) focus: \(id) left Space \(space), focused \(target)")
            fflush(stdout)
            focus(target)
        }
        refocusCheck = check
        if let release = departingTabs[id] {
            release.notify(queue: .main, execute: check)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: check)
        }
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

    /// Presents a virtual workspace transition synchronously. On any planning, journaling, or parking
    /// verification failure, unwinds moved windows back to their original frames, clears verified journal
    /// entries, and returns `false` so `VirtualCommand` restores logical state.
    func presentVirtualChange(_ change: VirtualChange, before: VirtualWorkspaces.Snapshot) -> Bool {
        guard let virtual = virtualWorkspaces, enabled else { return false }

        let movedWasFocused: Bool
        if case .stay = change.focus, let m = change.membership {
            movedWasFocused = (effectiveFocusedWindow == m.identity.id || lastFocused == m.identity.id)
        } else {
            movedWasFocused = false
        }

        // Quiesce all in-flight layout work, animations, drags, and pending focus timers.
        applier.invalidateLayoutWork()
        cancelDrag()
        cancelRefocus()
        delayedFocusWork?.cancel()
        delayedFocusWork = nil

        let currentDisplays = displays.displays
        presentingVirtual = true
        defer { presentingVirtual = false }

        // 1. Classify leaving (need parking) and arriving (need unparking) windows.
        var leavingIDs: [WindowID] = []
        var arrivingIDs: [WindowID] = []
        for window in model.windows.values {
            guard let key = virtual.key(for: window.identity) else { continue }
            if !change.newVisible.contains(key) {
                if !isParked(window.id), window.isNormal { leavingIDs.append(window.id) }
            } else if isParked(window.id) {
                arrivingIDs.append(window.id)
            }
        }
        leavingIDs.sort()
        arrivingIDs.sort()

        // 2. Plan, journal, move, and verify every leaving window. Roll back synchronously on any failure.
        struct PlannedPark {
            let window: Window
            let sourceUUID: String
            let originalFrame: CGRect
            let plan: VirtualParking
            let floating: Bool
        }

        var planned: [PlannedPark] = []
        var requests: [VirtualParkingJournal.Request] = []
        if !leavingIDs.isEmpty {
            guard let journal = parkingJournal else { return false }
            for id in leavingIDs {
                refreshWindow(id)
                guard let window = model.windows[id], window.isNormal else { continue }
                let sourceKey: UInt64?
                if change.membership?.identity == window.identity {
                    sourceKey = change.membership?.from
                } else {
                    sourceKey = virtual.key(for: window.identity)
                }
                let sourceUUID = sourceKey.flatMap(virtual.display(for:))?.uuid
                    ?? displays.display(containing: window.frame)?.uuid
                    ?? currentDisplays.first?.uuid ?? ""
                guard let plan = VirtualParking.plan(window.frame, source: sourceUUID, displays: currentDisplays) else {
                    print("\(stamp()) virtual: no safe parking spot for window \(id) at \(window.frame)")
                    return false
                }
                let floating = placements[id]?.floating ?? true
                planned.append(PlannedPark(window: window, sourceUUID: sourceUUID, originalFrame: window.frame,
                                           plan: plan, floating: floating))
                requests.append(VirtualParkingJournal.Request(window: window, source: sourceUUID, plan: plan))
            }

            if !requests.isEmpty {
                do {
                    try journal.record(requests)
                } catch {
                    print("\(stamp()) virtual: parking journal rejected batch: \(error)")
                    return false
                }

                let parkJobs = planned.map { FrameJob(pid: $0.window.pid, id: $0.window.id, frame: $0.plan.frame) }
                let observed = syncMovePositions(parkJobs)
                let allAccepted = planned.allSatisfy { item in
                    let actual = observed[item.window.id]
                    guard let frame = actual, item.plan.accepts(frame, displays: currentDisplays) else {
                        print("\(stamp()) virtual: window \(item.window.id) failed parking at \(item.plan.frame), read \(String(describing: actual))")
                        return false
                    }
                    return true
                }
                if !allAccepted {
                    let unwindJobs = planned.map { FrameJob(pid: $0.window.pid, id: $0.window.id, frame: $0.originalFrame) }
                    _ = syncMovePositions(unwindJobs)
                    _ = try? journal.clearVerified(Set(planned.map(\.window.id)), displays: currentDisplays)
                    return false
                }
                try? journal.confirm(observed)

                for item in planned {
                    let destSource: String
                    if change.membership?.identity == item.window.identity,
                       let destDisplay = virtual.display(for: change.membership!.to) {
                        destSource = destDisplay.uuid
                    } else {
                        destSource = item.sourceUUID
                    }
                    parkedWindows[item.window.id] = ParkedWindow(
                        identity: item.window.identity,
                        sourceDisplayUUID: destSource,
                        savedFrame: item.originalFrame,
                        plan: item.plan,
                        floating: item.floating
                    )
                }
            }
        }

        // 3. Commit tiled/floating membership change.
        if let m = change.membership {
            let id = m.identity.id
            if lastFocusedByWorkspace[m.from] == id { lastFocusedByWorkspace[m.from] = nil }
            if let placement = placements[id], !placement.floating {
                if let oldSpace = placement.space {
                    edit(oldSpace) { $0.remove(id) }
                }
                if let destDisplay = virtual.display(for: m.to) {
                    let destSettings = settings(for: m.to)
                    if destSettings.tiling {
                        ensureWorkspace(for: m.to, on: destDisplay, settings: destSettings)
                        edit(m.to) { $0.insert(id) }
                        placements[id]?.space = m.to
                    } else {
                        placements[id]?.space = nil
                    }
                } else {
                    placements[id]?.space = nil
                }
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
                if let restored = VirtualParking.restore(offsetFrame, source: toDisplay.uuid, displays: currentDisplays) {
                    _ = syncMovePositions([FrameJob(pid: window.pid, id: id, frame: restored)])
                }
            }
        }

        // 4. Unpark / restore arriving windows (keep in parkedWindows until confirmed onscreen).
        struct PlannedRestore {
            let id: WindowID
            let pid: pid_t
            let parked: ParkedWindow
            let targetFrame: CGRect
        }
        var restores: [PlannedRestore] = []
        for id in arrivingIDs {
            guard let parked = parkedWindows[id], let window = model.windows[id] else { continue }
            let destKey = virtual.key(for: window.identity)
            let destUUID = destKey.flatMap(virtual.display(for:))?.uuid ?? parked.sourceDisplayUUID
            let targetFrame: CGRect
            if !parked.floating, let key = placements[id]?.space, let tile = workspaces[key]?.layout().frames[id] {
                targetFrame = VirtualParking.restore(tile, source: destUUID, displays: currentDisplays) ?? tile
            } else {
                targetFrame = VirtualParking.restore(parked.savedFrame, source: destUUID, displays: currentDisplays) ?? parked.savedFrame
            }
            restores.append(PlannedRestore(id: id, pid: window.pid, parked: parked, targetFrame: targetFrame))
        }
        if !restores.isEmpty {
            let restoreJobs = restores.map { FrameJob(pid: $0.pid, id: $0.id, frame: $0.targetFrame) }
            let observed = syncMovePositions(restoreJobs)
            var unparkedIDs: Set<WindowID> = []
            var resizeJobs: [FrameJob] = []
            for item in restores {
                guard let actual = observed[item.id],
                      !Self.isStillParked(actual, for: item.parked, displays: currentDisplays) else { continue }
                parkedWindows[item.id] = nil
                unparkedIDs.insert(item.id)
                if item.parked.floating,
                   abs(item.targetFrame.width - item.parked.savedFrame.width) > 0.5 ||
                   abs(item.targetFrame.height - item.parked.savedFrame.height) > 0.5 {
                    resizeJobs.append(FrameJob(pid: item.pid, id: item.id, frame: item.targetFrame))
                }
            }
            if !resizeJobs.isEmpty {
                _ = syncResizeWindows(resizeJobs)
            }
            if !unparkedIDs.isEmpty {
                _ = try? parkingJournal?.clearVerified(unparkedIDs, displays: currentDisplays)
            }
        }

        // 5. Snap newly visible tiled workspaces so they don't glide from offscreen corners.
        for key in change.newVisible.subtracting(change.oldVisible) where workspaces[key] != nil {
            layouts.dirty.insert(key)
            snap.insert(key)
        }
        if let m = change.membership, change.newVisible.contains(m.to), workspaces[m.to] != nil {
            layouts.dirty.insert(m.to)
            snap.insert(m.to)
        }

        borders?.virtualWorkspacesChanged()

        // 6. Focus transition.
        switch change.focus {
        case .workspace(let key):
            if let target = bestFocusTarget(on: key) {
                focus(target)
            } else {
                clearVirtualFocus(on: virtual.display(for: key))
            }
        case .window(let identity):
            if model.windows[identity.id] != nil, !isParked(identity.id) {
                if let key = placements[identity.id]?.space {
                    edit(key) { $0.focus(identity.id) }
                }
                focus(identity.id)
            } else if let key = virtual.key(for: identity) {
                clearVirtualFocus(on: virtual.display(for: key))
            }
        case .stay:
            if movedWasFocused, let m = change.membership {
                if let successor = bestFocusTarget(on: m.from, excluding: m.identity.id) {
                    focus(successor)
                } else {
                    clearVirtualFocus(on: virtual.display(for: m.from))
                }
            }
        }

        presentingVirtual = false
        flush()
        onVirtualWorkspaceChange?()
        return true
    }

    /// Best visible, non-parked window to focus on virtual workspace `key`.
    func bestFocusTarget(on key: UInt64, excluding excluded: WindowID? = nil) -> WindowID? {
        guard let virtual = virtualWorkspaces else { return workspaces[key]?.focused }
        func eligible(_ id: WindowID) -> Bool {
            guard id != excluded, !isParked(id), let w = model.windows[id], w.isNormal else { return false }
            return virtual.key(for: w.identity) == key
        }
        if let remembered = lastFocusedByWorkspace[key], eligible(remembered) { return remembered }
        if let treeFocused = workspaces[key]?.focused, eligible(treeFocused) { return treeFocused }
        if let firstTiled = workspaces[key]?.windows.first(where: eligible) { return firstTiled }
        return model.windows.values
            .filter { eligible($0.id) }
            .sorted { $0.id < $1.id }
            .first?.id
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

    /// Restores every parked window on disable or quit.
    func restoreAllParkedWindows() {
        guard virtualWorkspaces != nil else { return }
        applier.invalidateLayoutWork()
        cancelDrag()
        cancelRefocus()
        delayedFocusWork?.cancel()
        delayedFocusWork = nil

        let currentDisplays = displays.displays
        presentingVirtual = true
        defer { presentingVirtual = false }

        let toRestore = parkedWindows
        parkedWindows.removeAll()

        var jobs: [FrameJob] = []
        var resizeJobs: [FrameJob] = []
        for (id, parked) in toRestore {
            guard let window = model.windows[id] else { continue }
            let target = VirtualParking.restore(parked.savedFrame, source: parked.sourceDisplayUUID, displays: currentDisplays)
                ?? parked.savedFrame
            jobs.append(FrameJob(pid: window.pid, id: id, frame: target))
            if parked.floating,
               abs(target.width - parked.savedFrame.width) > 0.5 ||
               abs(target.height - parked.savedFrame.height) > 0.5 {
                resizeJobs.append(FrameJob(pid: window.pid, id: id, frame: target))
            }
        }
        if !jobs.isEmpty {
            _ = syncMovePositions(jobs)
            if !resizeJobs.isEmpty { _ = syncResizeWindows(resizeJobs) }
            _ = try? parkingJournal?.clearVerified(Set(jobs.map(\.id)), displays: currentDisplays)
        }
        if let journal = parkingJournal, !journal.entries.isEmpty {
            _ = try? journal.rescue(displays: currentDisplays)
        }
        borders?.virtualWorkspacesChanged()
    }

    /// Handles display reconfiguration, disconnect, config reload, re-enable, or unminimize in virtual mode:
    /// unparks windows whose workspace became visible or was removed, re-parks or rescues any parked window
    /// whose parking spot is no longer accepted by `VirtualParking.accepts`, and parks any unparked normal
    /// window belonging to a hidden virtual workspace.
    func reconcileVirtualDisplays() {
        guard let virtual = virtualWorkspaces else { return }
        let hasUnparkedHidden = enabled && model.windows.values.contains { w in
            !isParked(w.id) && w.isNormal &&
            (virtual.key(for: w.identity).map { !virtual.visibleKeys.contains($0) } ?? false)
        }
        guard !parkedWindows.isEmpty || hasUnparkedHidden else { return }
        let currentDisplays = displays.displays
        applier.invalidateLayoutWork()
        presentingVirtual = true
        defer { presentingVirtual = false }

        for id in Array(parkedWindows.keys).sorted() {
            guard let parked = parkedWindows[id], let window = model.windows[id] else {
                parkedWindows[id] = nil
                continue
            }
            let key = virtual.key(for: window.identity)
            let shouldBeVisible = key == nil || (key.map { virtual.visibleKeys.contains($0) } ?? true)
            let newSourceUUID = key.flatMap(virtual.display(for:))?.uuid
                ?? currentDisplays.first(where: \.isMain)?.uuid
                ?? currentDisplays.first?.uuid ?? parked.sourceDisplayUUID

            if shouldBeVisible {
                let target = VirtualParking.restore(parked.savedFrame, source: newSourceUUID, displays: currentDisplays)
                    ?? parked.savedFrame
                let observed = syncMovePositions([FrameJob(pid: window.pid, id: id, frame: target)])
                if let actual = observed[id], !Self.isStillParked(actual, for: parked, displays: currentDisplays) {
                    parkedWindows[id] = nil
                    if parked.floating,
                       abs(target.width - parked.savedFrame.width) > 0.5 ||
                       abs(target.height - parked.savedFrame.height) > 0.5 {
                        _ = syncResizeWindows([FrameJob(pid: window.pid, id: id, frame: target)])
                    }
                    _ = try? parkingJournal?.clearVerified([id], displays: currentDisplays)
                }
                if let key, workspaces[key] != nil {
                    layouts.dirty.insert(key)
                    snap.insert(key)
                }
                continue
            }

            let liveFrame = readLiveFrame(id) ?? parked.plan.frame
            if parked.plan.accepts(liveFrame, displays: currentDisplays) {
                parkedWindows[id]?.sourceDisplayUUID = newSourceUUID
                continue
            }

            // Parking spot is no longer safe: restore to a visible frame first, then try to re-park cleanly.
            let rescued = VirtualParking.restore(parked.savedFrame, source: newSourceUUID, displays: currentDisplays)
                ?? parked.savedFrame
            _ = syncMovePositions([FrameJob(pid: window.pid, id: id, frame: rescued)])
            _ = try? parkingJournal?.clearVerified([id], displays: currentDisplays)
            refreshWindow(id)

            guard let refreshed = model.windows[id],
                  let newPlan = VirtualParking.plan(refreshed.frame, source: newSourceUUID, displays: currentDisplays),
                  let journal = parkingJournal else {
                parkedWindows[id] = nil
                continue
            }
            do {
                try journal.record([VirtualParkingJournal.Request(window: refreshed, source: newSourceUUID, plan: newPlan)])
            } catch {
                parkedWindows[id] = nil
                continue
            }
            let observed = syncMovePositions([FrameJob(pid: refreshed.pid, id: id, frame: newPlan.frame)])
            if let actual = observed[id], newPlan.accepts(actual, displays: currentDisplays) {
                try? journal.confirm([id: actual])
                parkedWindows[id] = ParkedWindow(
                    identity: refreshed.identity,
                    sourceDisplayUUID: newSourceUUID,
                    savedFrame: parked.savedFrame,
                    plan: newPlan,
                    floating: parked.floating
                )
            } else {
                _ = syncMovePositions([FrameJob(pid: refreshed.pid, id: id, frame: rescued)])
                _ = try? journal.clearVerified([id], displays: currentDisplays)
                parkedWindows[id] = nil
            }
        }

        // Park any unparked normal windows whose virtual workspace is currently hidden.
        if enabled, let journal = parkingJournal {
            let unparkedHidden = model.windows.values
                .filter { w in
                    !isParked(w.id) && w.isNormal &&
                    (virtual.key(for: w.identity).map { !virtual.visibleKeys.contains($0) } ?? false)
                }
                .sorted { $0.id < $1.id }
            for candidate in unparkedHidden {
                let id = candidate.id
                refreshWindow(id)
                guard let window = model.windows[id], window.isNormal,
                      let key = virtual.key(for: window.identity), !virtual.visibleKeys.contains(key) else { continue }
                let sourceUUID = virtual.display(for: key)?.uuid
                    ?? displays.display(containing: window.frame)?.uuid
                    ?? currentDisplays.first(where: \.isMain)?.uuid
                    ?? currentDisplays.first?.uuid ?? ""
                guard let plan = VirtualParking.plan(window.frame, source: sourceUUID, displays: currentDisplays) else { continue }
                do {
                    try journal.record([VirtualParkingJournal.Request(window: window, source: sourceUUID, plan: plan)])
                } catch {
                    continue
                }
                let observed = syncMovePositions([FrameJob(pid: window.pid, id: id, frame: plan.frame)])
                if let actual = observed[id], plan.accepts(actual, displays: currentDisplays) {
                    try? journal.confirm([id: actual])
                    parkedWindows[id] = ParkedWindow(
                        identity: window.identity,
                        sourceDisplayUUID: sourceUUID,
                        savedFrame: window.frame,
                        plan: plan,
                        floating: placements[id]?.floating ?? true
                    )
                } else {
                    _ = syncMovePositions([FrameJob(pid: window.pid, id: id, frame: window.frame)])
                    _ = try? journal.clearVerified([id], displays: currentDisplays)
                }
            }
        }
        borders?.virtualWorkspacesChanged()
    }

    private static func isStillParked(_ actual: CGRect, for parked: ParkedWindow, displays: [Display]) -> Bool {
        if actual == parked.plan.frame { return true }
        if parked.plan.accepts(actual, displays: displays) { return true }
        return !displays.contains { display in
            let hit = display.frame.intersection(actual)
            return hit.width > 2 && hit.height > 2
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
