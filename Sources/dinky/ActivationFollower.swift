import AppKit
import DinkyLayout
import DinkyPrivate

// Follows app activation (Cmd-Tab, Dock click, a launcher) to the workspace of the app's window. Only
// activations the user asked for are followed: a gesture (Cmd-Tab, a Dock click) at once; any other activation
// only once its grace confirms the activation left the keyboard on one of the app's parked windows. macOS also
// activates apps on its own, as after the active app quits or hides, and chasing those would throw the user off
// the workspace they are on. The coordinator decides which window and workspace an activation calls for.

private let ms: UInt64 = 1_000_000
private let arrivalWindow = 300 * ms
private let windowGrace = 250 * ms
private let appSwitcherWindow = 350 * ms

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

// Caches the Dock PID so polling does not hit LaunchServices on every tick.
// Verified with kill(pid, 0) (~0.5 us); Dock.app is LSUIElement so NSWorkspace exit/launch notices do not fire for it.
final class DockPIDCache: @unchecked Sendable {
    static let shared = DockPIDCache()
    private let lock = NSLock()
    private let isAlive: (pid_t) -> Bool
    private let lookup: () -> pid_t?
    private var pid: pid_t?

    init(isAlive: @escaping (pid_t) -> Bool = { kill($0, 0) == 0 || errno == EPERM },
         lookup: @escaping () -> pid_t? = {
             NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
         }) {
        self.isAlive = isAlive
        self.lookup = lookup
    }

    func current() -> pid_t? {
        if let cached = lock.withLock({ pid }), isAlive(cached) { return cached }
        let found = lookup()
        lock.withLock { pid = found }
        return found
    }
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
              let key = coordinator.virtualWorkspaces.current(on: display),
              coordinator.bestFocusTarget(on: key) == nil else { return nil }
        return coordinator.parkedWindows[coordinator.readKeyWindow(app.processIdentifier) ?? 0]?.identity
    }
    guard let ticket = virtualGate.activated(direct: direct, at: now, sinceEnable: -enabledSince.timeIntervalSinceNow,
                                             emptyWorkspaceFocus: emptyWorkspaceFocus),
          AppState.shared.running, app.isActive, !MissionControl.shared.active,
          follow.enabled, follow.follows(bundleID: app.bundleIdentifier) else { return }
    let pid = app.processIdentifier
    func present(confirmed: Window.Identity? = nil) {
        let before = coordinator.virtualWorkspaces.visibleKeys
        coordinator.followVirtualActivation(pid: pid, bundleID: app.bundleIdentifier, confirmed: confirmed,
                                            main: { mainWindowID(of: pid) },
                                            ordered: { normalWindows(of: pid, [.optionAll]) })
        // Activation follows present directly, bypassing the workspace command hook.
        if coordinator.virtualWorkspaces.visibleKeys != before { virtualGate.interrupt(at: uptime()) }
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
    installVirtualActivationFollower()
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
