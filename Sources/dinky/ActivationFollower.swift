import AppKit
import DinkyLayout
import DinkyPrivate

// Follows app activation (Cmd-Tab, Dock click) to the display and Space of the app's window when the
// "switch to a Space with open windows" setting is off. Only activations the user asked for are followed.
// macOS also activates apps on its own, and chasing those throws the user off the Space they are on:
// - Arriving on a Space activates whatever is there (Finder on an empty one). The first activation within
//   `arrivalWindow` of a Space change, counted from when the display model sees it land or dinky posts its own,
//   is that one.
// - When the active app quits, hides or loses its last window on the current Space, macOS activates another
//   app. An activation within `goneWindow` of the previous app going away is that one.
// - Opening a document activates the app before its new window exists. An app with no window on the
//   current Space gets `windowGrace` for one to appear there before it is followed.

private let ms: UInt64 = 1_000_000
private let arrivalWindow = 300 * ms
private let goneWindow = 300 * ms
private let overviewExitWindow = 300 * ms
private let windowGrace = 250 * ms
private let pendingFollowWindow = 1_750 * ms
private let appSwitcherWindow = 350 * ms

/// Holds at most one activation that had no normal window yet after `windowGrace`, waiting for a
/// reopened or unminimized window of that app to appear. Any newer activation, Space change,
/// window opening on the current Space, or deadline expiry clears it.
struct PendingActivationFollow: Equatable {
    enum Outcome: Equatable {
        case stay
        case follow(pid: pid_t, name: String)
        case cancel
        case expire
    }

    struct Entry: Equatable {
        let pid: pid_t
        let name: String
        let originSpace: UInt64
        let activation: Int
        let deadline: UInt64
    }

    private(set) var entry: Entry?

    mutating func arm(pid: pid_t, name: String, originSpace: UInt64, activation: Int,
                      now: UInt64, window: UInt64 = pendingFollowWindow) {
        entry = Entry(pid: pid, name: name, originSpace: originSpace, activation: activation,
                      deadline: now &+ window)
    }

    mutating func clear() { entry = nil }

    mutating func handleWindow(_ window: Window, spaceID: UInt64, enabled: Bool,
                               currentActivation: Int, now: UInt64) -> Outcome {
        guard let current = entry else { return .stay }
        guard enabled, currentActivation == current.activation else {
            entry = nil
            return .cancel
        }
        guard now <= current.deadline else {
            entry = nil
            return .expire
        }
        guard window.pid == current.pid, window.isNormal, spaceID != 0 else { return .stay }
        entry = nil
        if spaceID == current.originSpace { return .cancel }
        return .follow(pid: current.pid, name: current.name)
    }

    mutating func expireIfDue(activation: Int, now: UInt64) -> Bool {
        guard let current = entry, current.activation == activation, now >= current.deadline else { return false }
        entry = nil
        return true
    }
}

/// Evaluates `follow` once, refreshing the app's known non-normal windows (and falling back to a full
/// WindowServer scan) when no normal window is found on the first pass.
func resolveFollowWithRefresh<Target>(
    findTarget: () -> Target?,
    refreshKnownNonNormal: () -> Bool,
    reconcileAll: () -> Void
) -> Target? {
    if let target = findTarget() { return target }
    if refreshKnownNonNormal(), let target = findTarget() { return target }
    reconcileAll()
    return findTarget()
}

struct DirectSwitchGate {
    enum Consumption: Equatable { case appSwitcher, dockClick, checkPoint(CGPoint), none }

    let window: UInt64
    private var appSwitcherAt: UInt64 = 0
    private var dockClickAt: UInt64 = 0
    private var pendingClick: (point: CGPoint, at: UInt64)?

    init(window: UInt64 = appSwitcherWindow) { self.window = window }

    mutating func noteAppSwitcherCommit(at now: UInt64) { appSwitcherAt = max(appSwitcherAt, now) }
    mutating func noteLeftMouseUp(at point: CGPoint, time now: UInt64) { pendingClick = (point, now) }
    func hasPendingClick(recordedAt: UInt64) -> Bool { pendingClick?.at == recordedAt }

    mutating func resolvePendingClick(recordedAt: UInt64, hitDock: Bool) {
        guard pendingClick?.at == recordedAt else { return }
        pendingClick = nil
        if hitDock { dockClickAt = max(dockClickAt, recordedAt) }
    }

    /// A Dock click no activation took: macOS activates nothing for the tile of the app already in front, only asks
    /// it to reopen, so nothing else reports it. Taken once; a newer click or an activation since takes it instead.
    mutating func takeUnconsumedDockClick(recordedAt: UInt64) -> Bool {
        guard dockClickAt == recordedAt else { return false }
        dockClickAt = 0
        return true
    }

    mutating func takeForConsume(at now: UInt64) -> Consumption {
        let hadSwitcher = appSwitcherAt > 0 && now >= appSwitcherAt && now - appSwitcherAt < window
        let hadDock = dockClickAt > 0 && now >= dockClickAt && now - dockClickAt < window
        appSwitcherAt = 0
        dockClickAt = 0
        let click = pendingClick
        pendingClick = nil
        if hadSwitcher { return .appSwitcher }
        if hadDock { return .dockClick }
        if let click, now >= click.at, now - click.at < window { return .checkPoint(click.point) }
        return .none
    }
}

private let directSwitchLock = NSLock()
private var directSwitchGate = DirectSwitchGate()

private func pointHitsDock(_ point: CGPoint) -> Bool {
    guard !MissionControl.shared.active, let dockPID = DockPIDCache.shared.current() else { return false }
    return dinky_point_hits_dock(point, dockPID)
}

func noteAppSwitcherCommit() {
    let now = uptime()
    directSwitchLock.withLock { directSwitchGate.noteAppSwitcherCommit(at: now) }
}

func noteLeftMouseUp(at point: CGPoint) {
    let now = uptime()
    directSwitchLock.withLock { directSwitchGate.noteLeftMouseUp(at: point, time: now) }
    DispatchQueue.main.async {
        guard directSwitchLock.withLock({ directSwitchGate.hasPendingClick(recordedAt: now) }) else { return }
        let hit = pointHitsDock(point)
        directSwitchLock.withLock { directSwitchGate.resolvePendingClick(recordedAt: now, hitDock: hit) }
        if hit { onDockClick?(point, now) }
    }
}

/// Called on the main queue with a click the Dock took, and when. Set by the virtual workspace follower.
private var onDockClick: ((CGPoint, UInt64) -> Void)?

/// Whether a Dock click no activation followed was on the tile of the app that was and still is in front: macOS only
/// asks that app to reopen. Finder's own tile counts; the Trash and folders, which open in Finder, have tiles of
/// their own.
func dockClickReopensFront(frontAtClick: pid_t, front: pid_t?, frontURL: URL?, tile: URL?) -> Bool {
    guard let front, front == frontAtClick, let frontURL, let tile else { return false }
    return frontURL.standardizedFileURL.path == tile.standardizedFileURL.path
}

/// The application a Dock tile at `point` stands for, nil for the Trash, a folder, a separator or no tile.
private func dockTileURL(at point: CGPoint) -> URL? {
    guard let dockPID = DockPIDCache.shared.current() else { return nil }
    let dock = AXUIElementCreateApplication(dockPID)
    AXUIElementSetMessagingTimeout(dock, 0.25)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(dock, Float(point.x), Float(point.y), &hit) == .success, let hit else {
        return nil
    }
    var subrole: CFTypeRef?, url: CFTypeRef?
    guard AXUIElementCopyAttributeValue(hit, kAXSubroleAttribute as CFString, &subrole) == .success,
          subrole as? String == "AXApplicationDockItem",
          AXUIElementCopyAttributeValue(hit, kAXURLAttribute as CFString, &url) == .success else { return nil }
    return (url as? URL) ?? (url as? String).flatMap(URL.init(string:))
}

private func consumeDirectSwitchCommit(at now: UInt64, bundleID: String?) -> Bool {
    switch directSwitchLock.withLock({ directSwitchGate.takeForConsume(at: now) }) {
    case .appSwitcher: return true
    case .dockClick: return bundleID != "com.apple.finder"
    case .checkPoint(let point): return bundleID != "com.apple.finder" && pointHitsDock(point)
    case .none: return false
    }
}

// The last Space seen on each display, updated whenever the display model changes and checked again on every
// activation, since the model may not have caught up with a swipe posted by another process yet.
private var lastSeenSpaceIDs: [String: UInt64] = [:]
private var lastSpaceChangeAt: UInt64 = 0
/// No activation has arrived since the last Space change.
private var arrivalPending = false
/// The app that last quit, hid or lost a window, and when.
private var lastGone: (pid: pid_t, at: UInt64) = (0, 0)
private var activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
/// Counts activations, so a follow waiting for a window knows when a newer activation replaced it.
private var activations = 0
private var pendingFollow = PendingActivationFollow()
private var pendingFollowExpiry: DispatchWorkItem?
/// The last few follows, to notice a loop: dinky and macOS chasing each other's activations between two
/// Spaces. `loopFollows` follows within `loopWindow` pause following for `loopPause`, logged with the trail.
private var recentFollows: [(at: UInt64, text: String)] = []
private var pausedUntil: UInt64 = 0
private let loopFollows = 4
private let loopWindow = 3_000 * ms
private let loopPause = 5_000 * ms

// Records the current Space of every display as the model has it; a difference from the last one recorded
// is a Space change.
private func noteCurrentSpace() {
    let model = AppState.shared.displays
    let seen = Dictionary(model.displays.map { ($0.uuid, $0.currentSpaceID) }, uniquingKeysWith: { a, _ in a })
    guard seen != lastSeenSpaceIDs else { return }
    lastSeenSpaceIDs = seen
    spaceChanged()
}

// Tells the activation follower that this Space change, or this activation on the current Space, is
// dinky's own, so the activation it causes is not followed. The Space it lands on is left for
// `noteCurrentSpace` to see: a switch can take longer than `arrivalWindow` to land (350-700 ms on an Intel Mac
// before macOS 27), and macOS's arrival activation comes after the landing, so the window has to start there.
func noteOwnSwitch() {
    spaceChanged()
}

private func clearPendingFollow() {
    pendingFollowExpiry?.cancel()
    pendingFollowExpiry = nil
    pendingFollow.clear()
}

private func armPendingFollow(pid: pid_t, name: String, originSpace: UInt64, activation: Int) {
    clearPendingFollow()
    let now = uptime()
    pendingFollow.arm(pid: pid, name: name, originSpace: originSpace, activation: activation, now: now)
    schedulePendingFollowPoll(pid: pid, name: name, originSpace: originSpace, activation: activation)
}

/// Polls WindowModel briefly while a pending follow is armed, in case a newly created or unminimized window
/// on a non-visible Space doesn't emit a SkyLight event.
private func schedulePendingFollowPoll(pid: pid_t, name: String, originSpace: UInt64, activation: Int) {
    let pollInterval = 250 * ms
    let work = DispatchWorkItem {
        guard let entry = pendingFollow.entry, entry.activation == activation else { return }
        let now = uptime()
        if pendingFollow.expireIfDue(activation: activation, now: now) {
            pendingFollowExpiry = nil
            log("activate \(name): not followed, no window appeared")
            return
        }
        guard AppState.shared.running, AppState.shared.config.followAppActivation.enabled else {
            clearPendingFollow()
            return
        }
        if let model = AppState.shared.coordinator?.model {
            if !refreshNonNormalWindows(of: pid, in: model) {
                model.reconcile()
            }
        }
        // Re-check: the reconcile above may have already triggered the observer to follow or cancel.
        guard let stillPending = pendingFollow.entry, stillPending.activation == activation else { return }
        schedulePendingFollowPoll(pid: pid, name: name, originSpace: originSpace, activation: activation)
    }
    pendingFollowExpiry = work
    let remaining = pendingFollow.entry.map { entry -> UInt64 in
        let now = uptime()
        return entry.deadline > now ? min(pollInterval, entry.deadline - now) : 0
    } ?? 0
    DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining)), execute: work)
}

private func spaceChanged() {
    lastSpaceChangeAt = uptime()
    arrivalPending = true
    clearPendingFollow()
}

// NSWorkspace doesn't distinguish a launcher from macOS choosing a replacement app.
// Invalidate even a queued activation when a switch or close arrives out of order.
struct VirtualActivationGate {
    private var generation = 0
    private var quietUntil: UInt64 = 0
    private var arrivalUntil: UInt64 = 0
    private var arrivalFocus: Window.Identity?

    mutating func switched(at now: UInt64) {
        generation += 1
        arrivalUntil = now + arrivalWindow
    }

    mutating func interrupt(at now: UInt64) {
        generation += 1
        quietUntil = now + arrivalWindow
    }

    mutating func activated(direct: Bool, at now: UInt64, sinceEnable: TimeInterval,
                            emptyWorkspaceFocus: () -> Window.Identity? = { nil }) -> Int? {
        generation += 1
        arrivalFocus = nil
        if direct { return generation }
        guard now >= quietUntil, sinceEnable >= Double(arrivalWindow) / 1e9 else { return nil }
        // An empty desktop has no window to reclaim focus. Require the same parked
        // identity now and after grace, and never decide during the arrival itself.
        if now < arrivalUntil {
            guard now + windowGrace >= arrivalUntil, let focused = emptyWorkspaceFocus() else { return nil }
            arrivalFocus = focused
        }
        return generation
    }

    /// The parked window of the activated app still holding the keyboard after the grace: the activation left it
    /// there. Which window that calls for, one shown here or this one's workspace, is the coordinator's to decide.
    func confirmedTarget(_ ticket: Int, sameSession: Bool, activePID: pid_t, focused: WindowID,
                         windows: [WindowID: Window], parked: (WindowID) -> Window.Identity?) -> Window.Identity? {
        guard ticket == generation, sameSession, let target = windows[focused],
              arrivalFocus == nil || arrivalFocus == target.identity,
              target.pid == activePID, target.isNormal, !target.isMinimized,
              parked(focused) == target.identity else { return nil }
        return target.identity
    }
}

private var virtualGate = VirtualActivationGate()

private func installVirtualActivationFollower() {
    let center = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification] {
        center.addObserver(forName: name, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular else { return }
            virtualGate.interrupt(at: uptime())
        }
    }
    // App.start installs the follower immediately before creating the coordinator.
    DispatchQueue.main.async {
        AppState.shared.coordinator?.model.observe { event in
            if event.change == .removed, event.window?.isNormal == true {
                virtualGate.interrupt(at: uptime())
            }
        }
    }
    center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let coordinator = AppState.shared.coordinator else { return }
        let now = uptime()
        let direct = consumeDirectSwitchCommit(at: now, bundleID: app.bundleIdentifier)
        if coordinator.ownActivationLanded(pid: app.processIdentifier, direct: direct) { return }
        followVirtualActivation(of: app, direct: direct, at: now, coordinator: coordinator)
    }
    // A click on the Dock tile of the app in front is as much the user's as one on any other, but activates
    // nothing. Once an activation would have taken it, it is that app's.
    onDockClick = { point, clickedAt in
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(appSwitcherWindow))) {
            guard directSwitchLock.withLock({ directSwitchGate.takeUnconsumedDockClick(recordedAt: clickedAt) }),
                  let coordinator = AppState.shared.coordinator,
                  let app = NSWorkspace.shared.frontmostApplication,
                  dockClickReopensFront(frontAtClick: front.processIdentifier, front: app.processIdentifier,
                                        frontURL: app.bundleURL, tile: dockTileURL(at: point)) else { return }
            print("\(stamp()) activate \(app.localizedName ?? "?"): Dock click on the app in front")
            fflush(stdout)
            followVirtualActivation(of: app, direct: true, at: uptime(), coordinator: coordinator)
        }
    }
}

/// Follows `app`'s activation, by a gesture (`direct`) at once, else once its grace confirms the keyboard is on
/// one of its parked windows.
private func followVirtualActivation(of app: NSRunningApplication, direct: Bool, at now: UInt64,
                                     coordinator: Coordinator) {
    let enabledSince = coordinator.enabledSince
    let follow = coordinator.config.followAppActivation
    func emptyWorkspaceFocus() -> Window.Identity? {
        guard let display = coordinator.displays.focusedDisplay(),
              let key = coordinator.virtualWorkspaces?.current(on: display),
              coordinator.bestFocusTarget(on: key) == nil else { return nil }
        return coordinator.parkedWindows[coordinator.readKeyWindow(app.processIdentifier) ?? 0]?.identity
    }
    guard let ticket = virtualGate.activated(direct: direct, at: now, sinceEnable: -enabledSince.timeIntervalSinceNow,
                                             emptyWorkspaceFocus: emptyWorkspaceFocus),
          AppState.shared.running, app.isActive, !MissionControl.shared.active,
          follow.enabled, follow.follows(bundleID: app.bundleIdentifier) else { return }
    let pid = app.processIdentifier
    func present(confirmed: Window.Identity? = nil) {
        let before = coordinator.visibleWorkspaceKeys
        coordinator.followVirtualActivation(pid: pid, bundleID: app.bundleIdentifier, confirmed: confirmed,
                                            main: { mainWindowID(of: pid) },
                                            ordered: { normalWindows(of: pid, [.optionAll]) })
        // Activation follows present directly, bypassing the workspace command hook.
        if coordinator.visibleWorkspaceKeys != before { virtualGate.interrupt(at: uptime()) }
    }
    if direct { return present() }

    // Allow a newly opened document to take focus here. Without a gesture, never infer intent from main-window or
    // stacking order, only the app's key window: the one the activation gave the keyboard.
    let overview = MissionControl.shared.generation
    DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(windowGrace))) {
        guard AppState.shared.running, app.isActive, !MissionControl.shared.active,
              MissionControl.shared.generation == overview else { return }
        let focused = coordinator.readKeyWindow(pid) ?? 0
        guard let identity = virtualGate.confirmedTarget(
            ticket, sameSession: coordinator.enabledSince == enabledSince, activePID: pid, focused: focused,
            windows: coordinator.model.windows, parked: { coordinator.parkedWindows[$0]?.identity }
        ) else { return }
        present(confirmed: identity)
    }
}

// An explicit workspace command supersedes any gesture or delayed activation.
func discardDirectSwitchCommit() {
    virtualGate.switched(at: uptime())
    directSwitchLock.withLock { directSwitchGate = DirectSwitchGate() }
}

func installActivationFollower() {
    AppState.shared.hotkeys.onAppSwitcherCommit = { noteAppSwitcherCommit() }
    AppState.shared.hotkeys.onLeftMouseUp = { point in noteLeftMouseUp(at: point) }
    if AppState.shared.virtualWorkspaces != nil {
        installVirtualActivationFollower()
        return
    }
    noteCurrentSpace()
    MissionControl.shared.observe { active in if active { clearPendingFollow() } }
    AppState.shared.displays.observe { _ in noteCurrentSpace() }
    let center = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification] {
        center.addObserver(forName: name, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            lastGone = (app.processIdentifier, uptime())
        }
    }
    center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let previous = activePID
        activePID = app.processIdentifier
        activations += 1
        clearPendingFollow()
        let name = app.localizedName ?? "?"
        let follow = AppState.shared.config.followAppActivation
        guard AppState.shared.running, follow.enabled else { return }
        let isDirectSwitch = consumeDirectSwitchCommit(at: uptime(), bundleID: app.bundleIdentifier)
        guard follow.follows(bundleID: app.bundleIdentifier) else { return log("activate \(name): not followed, excluded by config") }
        guard uptime() >= pausedUntil else { return log("activate \(name): not followed, following is paused") }
        guard !MissionControl.shared.isTransitioning(settleWindow: isDirectSwitch ? 0 : overviewExitWindow) else {
            return log("activate \(name): not followed, Mission Control is active")
        }
        guard !isArrivalActivation() else { return log("activate \(name): not followed, macOS activated it on arrival") }
        activated(app.processIdentifier, name: name, previous: previous, isDirectSwitch: isDirectSwitch)
    }
}

// Observes the coordinator's window model for closing windows (for `lastGone`) and for late-appearing
// windows of a pending activation follow. Call once, with the coordinator's window model.
func noteGoneWindows(in model: WindowModel) {
    model.observe { event in
        if [.windowClose, .windowDestroy].contains(event.kind) {
            let pid = event.window?.pid ?? event.pid
            if pid != 0 { lastGone = (pid, uptime()) }
        }
        guard event.change != .removed, let window = event.window, pendingFollow.entry != nil else { return }
        let enabled = AppState.shared.running && AppState.shared.config.followAppActivation.enabled
        let spaceID = window.spaceID != 0 ? window.spaceID : dinky_window_space_id(window.id)
        switch pendingFollow.handleWindow(window, spaceID: spaceID, enabled: enabled,
                                          currentActivation: activations, now: uptime()) {
        case .stay:
            break
        case .cancel, .expire:
            clearPendingFollow()
        case .follow(let pid, let name):
            clearPendingFollow()
            follow(pid, name: name)
        }
    }
}

// Consumes the arrival: only the first activation after a Space change can be the one it causes. Reads the
// displays afresh first, as the activation can arrive before anything told the model about the Space change.
private func isArrivalActivation() -> Bool {
    AppState.shared.displays.reconcile()
    noteCurrentSpace()
    if SpaceSwitcher.shared.switching { SpaceSwitcher.shared.poll() }
    defer { arrivalPending = false }
    return arrivalPending && uptime() - lastSpaceChangeAt < arrivalWindow
}

// Stays if the app has a window on the focused display's current Space: then Cmd-Tab brings that window
// forward. Explicit Cmd-Tab commits and non-Finder Dock clicks follow immediately when the model already
// sees a normal window; Finder Dock clicks (Trash/folders), hidden apps and other opens keep `windowGrace`.
private func activated(_ pid: pid_t, name: String, previous: pid_t, isDirectSwitch: Bool) {
    guard let here = AppState.shared.displays.focusedDisplay()?.currentSpaceID else {
        return log("activate \(name): not followed, no focused display")
    }
    guard !hasWindow(of: pid, onSpace: here) else { return log("activate \(name): stayed, it has a window here") }
    let activatedAt = uptime()
    let replacedGone = lastGone.pid == previous && lastGone.at + goneWindow > activatedAt
    if isDirectSwitch, !replacedGone, canDirectFollow(pid) {
        follow(pid, name: name)
        return
    }
    let activation = activations
    let overviewGeneration = MissionControl.shared.generation
    DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(windowGrace))) {
        if activation != activations {
            log("activate \(name): not followed, another app was activated")
        } else if MissionControl.shared.active || MissionControl.shared.generation != overviewGeneration {
            log("activate \(name): not followed, Mission Control is active")
        } else if lastSpaceChangeAt >= activatedAt {
            log("activate \(name): not followed, the Space changed meanwhile")
        } else if hasWindow(of: pid, onSpace: here) {
            log("activate \(name): stayed, its new window opened here")
        } else if lastGone.pid == previous, lastGone.at + goneWindow > activatedAt, !hasWindowOnScreen(previous) {
            log("activate \(name): not followed, macOS replaced the app that went away")
        } else {
            follow(pid, name: name, pending: (originSpace: here, activation: activation))
        }
    }
}

private func log(_ message: String) {
    print("\(stamp()) \(message)")
    fflush(stdout)
}

// Remembers a follow, and pauses following when they come too fast to be the user's doing.
private func noteFollow(_ text: String) {
    let now = uptime()
    recentFollows = recentFollows.filter { now - $0.at < loopWindow } + [(now, text)]
    guard recentFollows.count >= loopFollows else { return }
    pausedUntil = now + loopPause
    let trail = recentFollows.map { String(format: "%.0f ms ago: %@", Double(now - $0.at) / 1_000_000, $0.text) }
    fputs("\(stamp()) activate: \(recentFollows.count) follows in \(loopWindow / (1_000 * ms)) s look like a loop; "
        + "not following for \(loopPause / (1_000 * ms)) s\n  " + trail.joined(separator: "\n  ") + "\n", stderr)
    recentFollows = []
}

private func canDirectFollow(_ pid: pid_t) -> Bool {
    guard dockSetting("workspaces-auto-swoosh") == false,
          let windows = AppState.shared.coordinator?.model.windows.values else { return false }
    var hasNormal = false
    for w in windows where w.pid == pid {
        if w.isMinimized { return false }
        if w.isNormal { hasNormal = true }
    }
    return hasNormal
}

// Fast membership check avoiding CGWindowListCopyWindowInfo(.optionAll) (2.5-6.5 ms) when the coordinator is up.
private func hasWindow(of pid: pid_t, onSpace space: UInt64) -> Bool {
    if let windows = AppState.shared.coordinator?.model.windows {
        for window in windows.values where window.pid == pid && window.isNormal {
            if dinky_window_space_id(window.id) == space { return true }
        }
        return false
    }
    return windowSpaces(of: pid).contains(space)
}

// The Spaces of the app's normal windows, front to back: the first one is its frontmost window's.
private func windowSpaces(of pid: pid_t) -> [UInt64] {
    normalWindows(of: pid, [.optionAll]).map { dinky_window_space_id($0) }
}

// Whether the app shows a normal window on a current Space; a hidden app does not.
private func hasWindowOnScreen(_ pid: pid_t) -> Bool {
    !normalWindows(of: pid, [.optionOnScreenOnly]).isEmpty
}

// Only the windows the window model tracks as normal count, so an app's hidden helper windows, which can sit
// on any Space, don't. The window server's list supplies the front-to-back order.
func normalWindowCandidates(of pid: pid_t, in known: [UInt32: Window]) -> Set<NSNumber> {
    Set(known.values.compactMap { $0.pid == pid && $0.isNormal ? NSNumber(value: $0.id) : nil })
}

func normalWindows(of pid: pid_t, _ options: CGWindowListOption) -> [UInt32] {
    let known = AppState.shared.coordinator?.model.windows ?? [:]
    // The full list can contain hundreds of helper windows. On-screen lists are already small.
    let candidates = options == .optionAll ? normalWindowCandidates(of: pid, in: known) : nil
    let info = dinky_copy_window_info(options, candidates) as? [NSDictionary] ?? []

    return info.compactMap { w in
        guard w[kCGWindowOwnerPID] as? pid_t == pid, w[kCGWindowLayer] as? Int == 0,
              let id = w[kCGWindowNumber] as? UInt32, known[id]?.isNormal == true else { return nil }
        return id
    }
}

private func resolveTarget(of pid: pid_t, in displays: DisplayModel) -> (window: UInt32?, space: UInt64, display: Display)? {
    if let known = AppState.shared.coordinator?.model.windows {
        let matching = known.values.compactMap { w -> (id: UInt32, space: UInt64)? in
            guard w.pid == pid && w.isNormal else { return nil }
            let sid = dinky_window_space_id(w.id)
            return displays.display(containingSpace: sid) != nil ? (w.id, sid) : nil
        }
        if let first = matching.first, matching.allSatisfy({ $0.space == first.space }),
           let display = displays.display(containingSpace: first.space) {
            return (matching.count == 1 ? first.id : nil, first.space, display)
        }
    }
    let windows = normalWindows(of: pid, [.optionAll])
    let main = mainWindowID(of: pid)
    let candidates = windows.contains(main) ? [main] + windows : windows
    return candidates.lazy.compactMap { wid -> (UInt32?, UInt64, Display)? in
        let sid = dinky_window_space_id(wid)
        return displays.display(containingSpace: sid).map { (wid, sid, $0) }
    }.first
}

private func refreshNonNormalWindows(of pid: pid_t, in model: WindowModel) -> Bool {
    let staleIDs = model.windows.values.compactMap { $0.pid == pid && !$0.isNormal ? $0.id : nil }
    guard !staleIDs.isEmpty else { return false }
    model.reconcile(staleIDs)
    return true
}

private func follow(_ pid: pid_t, name: String, pending: (originSpace: UInt64, activation: Int)? = nil) {
    let displays = AppState.shared.displays
    guard !MissionControl.shared.active else { return log("activate \(name): not followed, Mission Control is active") }
    guard uptime() >= pausedUntil else { return log("activate \(name): not followed, following is paused") }

    let windowModel = AppState.shared.coordinator?.model
    let resolved = resolveFollowWithRefresh(
        findTarget: { resolveTarget(of: pid, in: displays) },
        refreshKnownNonNormal: { windowModel.map { refreshNonNormalWindows(of: pid, in: $0) } ?? false },
        reconcileAll: { windowModel?.reconcile() }
    )

    if let pending, hasWindow(of: pid, onSpace: pending.originSpace) {
        return log("activate \(name): stayed, its new window opened here")
    }

    guard let (targetWindow, space, display) = resolved else {
        if let pending, windowModel != nil {
            armPendingFollow(pid: pid, name: name, originSpace: pending.originSpace, activation: pending.activation)
            return
        }
        return log("activate \(name): not followed, no display has its windows' Spaces \(windowSpaces(of: pid))")
    }
    guard space != display.currentSpaceID,
          switchSpace(toSpaceID: space, on: display, landed: { bringForward(targetWindow, of: pid, onSpace: space, name: name) }) else {
        return log("activate \(name): not followed, already on Space \(space)")
    }
    let numbers = AppState.shared.numbers
    let text = "activate \(name): followed workspace \(numbers.label(of: display.currentSpaceID)) -> \(numbers.label(of: space))"
        + " on \(display.name.isEmpty ? "display \(display.id)" : display.name)"
    log(text)
    noteFollow(text)
}

private func bringForward(_ window: UInt32?, of pid: pid_t, onSpace space: UInt64, name: String) {
    let frontIsTarget = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    let target: UInt32?
    if let window {
        if frontIsTarget {
            let focused = dinky_border_focused_window()
            if focused == window || (focused == 0 && frontWindowID() == window) { return }
        }
        target = window
    } else {
        guard !frontIsTarget else { return }
        let main = mainWindowID(of: pid)
        target = (main != 0 && dinky_window_space_id(main) == space) ? main
            : AppState.shared.coordinator?.workspaces[space]?.focused.flatMap { id in
                AppState.shared.coordinator?.model.windows[id]?.pid == pid ? id : nil
            } ?? normalWindows(of: pid, [.optionOnScreenOnly]).first
    }
    guard let target else {
        NSRunningApplication(processIdentifier: pid)?.activate()
        return
    }
    log("activate \(name): brought its window forward after the switch")
    if let coordinator = AppState.shared.coordinator, coordinator.model.windows[target] != nil {
        coordinator.focus(target)
    } else {
        focusWindow(pid: pid, id: target)
    }
}
