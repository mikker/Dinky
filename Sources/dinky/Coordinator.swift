import AppKit
import DinkyCommands
import DinkyConfig
import DinkyLayout
import DinkyPrivate

/// What the coordinator knows about a window it has classified. `space` is nil off the user Spaces
/// (on a native full-screen Space), where nothing is tiled.
struct Placement {
    let floating: Bool
    var space: UInt64?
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
         windowFacts: WindowFactsCache = WindowFactsCache(), model: WindowModel = WindowModel()) {
        self.model = model
        self.displays = displays
        self.config = config
        self.applier = applier
        self.windowFacts = windowFacts
        windowFacts.onChange = { [weak self] id in self?.borders?.factsChanged(id) }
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
            // Switching Space is not worth re-reading every window and re-applying every tree.
            if Self.onlySwitchedSpaces(from: before, to: known) { spacesShown(before: before) } else { reconcile() }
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
        let updatesBorders = config.borders != self.config.borders
        self.config = config
        guard updatesWindows || updatesBorders else { return false }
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
                                               styleFor: { [windowFacts] window, config in windowFacts.borderStyle(window, config: config) })
            borders?.update(config: config.borders)
        } else {
            borders = nil
        }
    }

    // MARK: Events

    private func handle(_ event: WindowEvent) {
        // Detected here, not in the border manager, so hover focus stands down even with borders off.
        if (event.window == nil || event.window?.bundleID == "com.apple.WindowManager"),
           MissionControl.shared.update(from: model) {
            overviewChanged()
            borders?.missionControlChanged()
        }
        borders?.handle(event)
        if let window = event.window {
            let departure = focusRepair(by: window, removed: event.change == .removed)
            event.change == .removed ? forget(window.id) : track(window)
            if event.change != .removed, window.isDocument, !config.borders.rules.isEmpty,
               [.windowCreate, .windowTitle, .windowUpdate].contains(event.kind) {
                windowFacts.refresh(window)
            }
            if let departure { scheduleRefocus(departure) }
            if [.windowMove, .windowResize].contains(event.kind) {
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
        guard enabled, !MissionControl.shared.active,
              let placement = placements[id], !placement.floating, let key = placement.space,
              isVisible(key), let tile = workspaces[key]?.layout().frames[id] else { return }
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
        workspaces = workspaces.filter { displays.display(containingSpace: $0.key) != nil || !$0.value.windows.isEmpty }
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
            guard let workspace = workspaces[key], let display = displays.display(containingSpace: key) else { continue }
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
        guard from != to, let display = displays.display(containingSpace: to), workspaces[to]?.windows.isEmpty != false,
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

    /// The settings of the Space's workspace, by its current number, on the display it is on now.
    func settings(for space: UInt64) -> WorkspaceSettings {
        config.settings(forWorkspace: AppState.shared.numbers.number(of: space),
                        on: displays.display(containingSpace: space).map(displays.monitor))
    }

    /// The fullscreen share follows the Space's current workspace number and display.
    private func fullscreenWidth(for space: UInt64) -> Double {
        config.fullscreenWidth(forWorkspace: AppState.shared.numbers.number(of: space),
                               on: displays.display(containingSpace: space).map(displays.monitor))
    }

    private func loneWindowWidth(for space: UInt64) -> Double {
        config.loneWindowWidth(forWorkspace: AppState.shared.numbers.number(of: space),
                               on: displays.display(containingSpace: space).map(displays.monitor))
    }

    /// Classifies a window the first time it is on screen, then keeps it in the tree of its current Space
    /// while it is shown.
    func track(_ window: Window) {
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
            if !classification.runsRules, adopt(window) { return }
        }
        guard !adopting.contains(window.id), !placements[window.id]!.floating else { return }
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
        guard old != new, heldTabs[window.id] == nil else { return }
        if let old { edit(old) { $0.remove(window.id) } }
        // A window coming from another Space's tree is moving, not switching tabs: tabs share a Space.
        if let new, old == nil, holdAsTab(window, in: new) { return }
        if let new { edit(new) { $0.insert(window.id) } }
        placements[window.id]!.space = new
    }

    func forget(_ id: WindowID) {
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

    /// The front app's frontmost document window on a current Space.
    var focusedWindow: WindowID { dinky_border_focused_window() }

    var pendingFocusedWindow: WindowID? {
        guard let focusing, Date() < focusing.until, model.windows[focusing.id] != nil else { return nil }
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
        guard let window = model.windows[id] else { return }
        focusing = (id, Date() + 0.5)
        displays.focusOverride = nil
        if displays.display(ofWindow: id) != nil {
            noteOwnSwitch()
        }
        applier.focus(pid: window.pid, id: id)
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
            if id != 0 { displays.focusOverride = nil }
            onFocusChange?()
        }
        if deferring { return }
        focusing = nil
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
              focusDeparture.hadFocus(window.id, focused: focusOwner, input: current),
              let space = placement.space ?? (window.spaceID != 0 ? window.spaceID : nil)
                ?? displays.display(containing: window.frame)?.currentSpaceID else { return nil }
        return FocusRepair(leaving: RefocusWindow(id: window.id, pid: window.pid, space: space,
                                                  display: displays.display(containingSpace: space)?.uuid), removed: removed, input: current)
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
        let space = dinky_window_space_id(id)
        return RefocusWindow(id: id, pid: dinky_window_info(id).pid, space: space,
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
            guard enabled, !MissionControl.shared.active, isVisible(space), displays.focusOverride == nil,
                  !CGEventSource.buttonState(.combinedSessionState, button: .left),
                  let target = workspaces[space]?.focused, target != id,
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

    /// The tree of a user Space, numbered workspace or not, created on first use. Nil for full-screen Spaces.
    private func key(of window: Window) -> UInt64? {
        guard let display = displays.display(containingSpace: window.spaceID),
              display.userSpaces.contains(window.spaceID) else { return nil }
        let settings = settings(for: window.spaceID)
        guard settings.tiling else { return nil }
        let key = window.spaceID
        if workspaces[key] == nil {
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
        return key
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
        guard !holding else { return }
        // A tree on a hidden Space waits for it to be shown; `spacesShown` writes it then.
        let keys = layouts.take(visible: Set(displays.displays.map(\.currentSpaceID)), existing: Set(workspaces.keys))
        guard enabled else { return }
        for key in keys { apply(key) }
    }

    /// Whether the Space is a display's current one.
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
        let layout = workspace.layout().excluding(dragging)
        let front = workspace.focused == dragging ? nil : workspace.focused
        let pids = Dictionary(uniqueKeysWithValues: layout.order.compactMap { id in model.windows[id].map { (id, $0.pid) } })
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
}
