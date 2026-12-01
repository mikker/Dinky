import AppKit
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
//   current Space gets `windowGrace` for one to appear there before it is followed. If no window can be
//   followed yet, wait briefly for the app to finish reopening or restoring one.

private let ms: UInt64 = 1_000_000
private let arrivalWindow = 300 * ms
private let goneWindow = 300 * ms
private let windowGrace = 250 * ms
private let windowRetryInterval = 100 * ms
private let windowWait = 1_000 * ms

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

private func spaceChanged() {
    lastSpaceChangeAt = uptime()
    arrivalPending = true
}

func installActivationFollower() {
    noteCurrentSpace()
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
        let name = app.localizedName ?? "?"
        let follow = AppState.shared.config.followAppActivation
        guard AppState.shared.enabled, follow.enabled else { return }
        guard follow.follows(bundleID: app.bundleIdentifier) else { return log("activate \(name): not followed, excluded by config") }
        guard uptime() >= pausedUntil else { return log("activate \(name): not followed, following is paused") }
        guard !isArrivalActivation() else { return log("activate \(name): not followed, macOS activated it on arrival") }
        activated(app.processIdentifier, name: name, previous: previous)
    }
}

// Remembers the owner of each window that closes, as an app losing a window. Call once, with the coordinator's
// window model.
func noteGoneWindows(in model: WindowModel) {
    model.observe { event in
        guard [.windowClose, .windowDestroy].contains(event.kind) else { return }
        let pid = event.window?.pid ?? event.pid
        if pid != 0 { lastGone = (pid, uptime()) }
    }
}

// Consumes the arrival: only the first activation after a Space change can be the one it causes. Reads the
// displays afresh first, as the activation can arrive before anything told the model about the Space change.
private func isArrivalActivation() -> Bool {
    AppState.shared.displays.reconcile()
    noteCurrentSpace()
    defer { arrivalPending = false }
    return arrivalPending && uptime() - lastSpaceChangeAt < arrivalWindow
}

// Stays if the app has a window on the focused display's current Space: then Cmd-Tab brings that window
// forward. Otherwise waits for one to appear there, then follows the app unless the activation was macOS
// replacing an app that went away, or something else happened meanwhile.
private func activated(_ pid: pid_t, name: String, previous: pid_t) {
    guard let here = AppState.shared.displays.focusedDisplay()?.currentSpaceID else {
        return log("activate \(name): not followed, no focused display")
    }
    guard !windowSpaces(of: pid).contains(here) else { return log("activate \(name): stayed, it has a window here") }
    let activatedAt = uptime()
    let activation = activations
    DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(windowGrace))) {
        if activation != activations {
            log("activate \(name): not followed, another app was activated")
        } else if lastSpaceChangeAt >= activatedAt {
            log("activate \(name): not followed, the Space changed meanwhile")
        } else if windowSpaces(of: pid).contains(here) {
            log("activate \(name): stayed, its new window opened here")
        } else if lastGone.pid == previous, lastGone.at + goneWindow > activatedAt, !hasWindowOnScreen(previous) {
            log("activate \(name): not followed, macOS replaced the app that went away")
        } else if !follow(pid, name: name) {
            waitForRestoredWindow(pid, name: name, here: here, activation: activation, activatedAt: activatedAt)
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
func normalWindows(of pid: pid_t, _ options: CGWindowListOption) -> [UInt32] {
    let known = AppState.shared.coordinator?.model.windows ?? [:]
    let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap { w in
        guard w[kCGWindowOwnerPID as String] as? pid_t == pid, w[kCGWindowLayer as String] as? Int == 0,
              let id = w[kCGWindowNumber as String] as? UInt32, known[id]?.isNormal == true else { return nil }
        return id
    }
}

// Switches to the Space of the app's main window, the one Cmd-Tab brings forward, or else of its frontmost one.
// The window server's order across Spaces is not the order the app last used its windows in, so on its own it can
// pick another Space than the window the app makes key. Once there, brings the window forward.
// Returns false only if there is no target to follow yet.
private func follow(_ pid: pid_t, name: String) -> Bool {
    let model = AppState.shared.displays
    guard uptime() >= pausedUntil else {
        log("activate \(name): not followed, following is paused")
        return true
    }
    let candidates = normalWindows(of: pid, [.optionAll]).compactMap { id in
        let space = dinky_window_space_id(id)
        return model.display(containingSpace: space).map { (id: id, space: space, display: $0) }
    }
    guard let front = candidates.first else { return false }
    let main = mainWindowID(of: pid)
    let (window, space, display) = candidates.first { $0.id == main } ?? front
    guard space != display.currentSpaceID,
          switchSpace(toSpaceID: space, on: display, landed: { bringForward(window, of: pid, name: name) }) else {
        log("activate \(name): not followed, already on Space \(space)")
        return true
    }
    let numbers = AppState.shared.numbers
    let text = "activate \(name): followed workspace \(numbers.label(of: display.currentSpaceID)) -> \(numbers.label(of: space))"
        + " on \(display.name.isEmpty ? "display \(display.id)" : display.name)"
    log(text)
    noteFollow(text)
    return true
}

private func waitForRestoredWindow(_ pid: pid_t, name: String, here: UInt64, activation: Int, activatedAt: UInt64) {
    retryActivationWindow(from: activatedAt, onTimeout: {
        log("activate \(name): not followed, no display has its windows' Spaces \(windowSpaces(of: pid))")
    }) {
        let front = NSWorkspace.shared.frontmostApplication
        let config = AppState.shared.config.followAppActivation
        guard activation == activations, front?.processIdentifier == pid else {
            log("activate \(name): not followed, another app was activated")
            return false
        }
        guard lastSpaceChangeAt < activatedAt else {
            log("activate \(name): not followed, the Space changed meanwhile")
            return false
        }
        guard AppState.shared.enabled, config.enabled, config.follows(bundleID: front?.bundleIdentifier),
              uptime() >= pausedUntil else { return false }
        if windowSpaces(of: pid).contains(here) {
            log("activate \(name): stayed, its new window opened here")
            return false
        }
        return !follow(pid, name: name)
    }
}

// Retry after the initial grace period only if there was no target. A resolved or cancelled lookup stops the search.
func retryActivationWindow(from start: UInt64, clock: @escaping () -> UInt64 = uptime,
                           schedule: @escaping (UInt64, @escaping () -> Void) -> Void = { delay, work in
                               DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delay)), execute: work)
                           }, onTimeout: @escaping () -> Void, check: @escaping () -> Bool) {
    let deadline = start + windowWait
    func scheduleRetry() {
        let now = clock()
        guard now < deadline else { return onTimeout() }
        schedule(min(windowRetryInterval, deadline - now)) {
            // A blocked main thread may run the callback well after its intended deadline.
            guard clock() <= deadline else { return onTimeout() }
            if check() { scheduleRetry() }
        }
    }
    scheduleRetry()
}

// macOS activates an app on the Space a swipe lands on, and on any Space a retargeted switch stopped on, and the
// arrival rule takes the first of those for its own. One of them can leave another app in front of the one the user
// chose: one whose window is on top there, or one picked on a Space passed on the way that also has a window here.
// Focus the window once the display is on its Space.
private func bringForward(_ window: UInt32, of pid: pid_t, name: String) {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier != pid || frontWindowID() != window else { return }
    log("activate \(name): brought its window forward after the switch")
    if let coordinator = AppState.shared.coordinator, coordinator.model.windows[window] != nil {
        coordinator.focus(window)
    } else {
        focusWindow(pid: pid, id: window)
    }
}
