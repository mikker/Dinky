import AppKit
import DinkyConfig
import DinkyLayout
import DinkyPrivate

// Focus follows mouse: a window the pointer comes to rest on takes focus. A listen-only tap sees mouse
// moves; at most every 50 ms the pointer is looked at, and only real movement counts, so windows moving
// under a still pointer (a retile, a Space switch) never take focus. The window must stay under the pointer
// for `delay-ms` before it is focused. Only windows dinky tracks count; panels, menus, the Dock and the
// desktop never do. After a Space change, a config load and an app activation hover did not cause (Cmd-Tab,
// a Dock click), hover parks until the pointer leaves the window it rests on: a hand on the mouse twitches, and
// that would focus the window being left and undo the activation. Leaving is judged against the windows as
// they are now, the one under the pointer against the one at the spot where it parked, so windows sliding or
// retiling under a still pointer never count. Main thread only.
final class HoverFocus {
    private var config = FocusFollowsMouse()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var evaluationPending = false
    private var lastEvaluatedAt: UInt64 = 0
    private var lastPoint = CGPoint(x: -1, y: -1)
    /// Where the last move event put the pointer. Read from the event: asking the system right away in
    /// the callback can still answer with the position before the move.
    private var latestPoint = CGPoint(x: -1, y: -1)
    /// Where the pointer rested at the last Space change, config load, cursor warp or activation hover did not
    /// cause. Hover is off until the pointer is over another window than the one at this spot.
    private var parkedAt: CGPoint?
    /// The app hover last activated itself, and when, so that activation does not park hover.
    private var ownActivation: (pid: pid_t, at: UInt64)?
    private var lastSpaces: [UInt64] = []
    private var dwell: DispatchWorkItem?
    private var observing = false
    /// While dinky lacks access, the tap stays down whatever the config says.
    private var suspended = false

    private let throttle: UInt64 = 50_000_000
    /// How long after hover's own activation the activation notification may arrive.
    private let ownActivationWindow: UInt64 = 300_000_000
    private let minimumMove: CGFloat = 2

    /// Starts or stops the tap for this config. Called at startup and on every config load.
    func update(config: FocusFollowsMouse) {
        self.config = config
        if !observing {
            observing = true
            AppState.shared.displays.observe { [weak self] _ in self?.noteSpaces() }
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                              object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.activated(app.processIdentifier)
            }
        }
        lastSpaces = currentSpaces()
        park()
        if config.enabled, !suspended { start() } else { stop() }
    }

    /// Takes the tap down while dinky lacks access, and creates a fresh one once it has it again.
    func setSuspended(_ on: Bool) {
        guard on != suspended else { return }
        suspended = on
        cancel()
        if on { stop() } else if config.enabled { start() }
    }

    private func start() {
        guard tap == nil else { return }
        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: hoverCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            fputs("focus-follows-mouse: could not create event tap (Accessibility?)\n", stderr)
            return
        }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
    }

    private func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFMachPortInvalidate(tap)
        (self.tap, source) = (nil, nil)
    }

    fileprivate func handle(_ type: CGEventType, at location: CGPoint) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard type == .mouseMoved, tap != nil else { return }
        latestPoint = location
        // Trailing throttle: the last move of a burst is always evaluated, at most every 50 ms.
        guard !evaluationPending else { return }
        evaluationPending = true
        let wait = max(0, Int64(lastEvaluatedAt + throttle) - Int64(uptime()))
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [weak self] in self?.evaluate() }
    }

    private func evaluate() {
        evaluationPending = false
        lastEvaluatedAt = uptime()
        let point = latestPoint
        guard hypot(point.x - lastPoint.x, point.y - lastPoint.y) >= minimumMove else { return }
        lastPoint = point
        noteSpaces()
        let windows = OnScreenWindows()
        let under = windows.window(at: point)
        if let parked = parkedAt {
            guard under != windows.window(at: parked) else { return cancel() }
            parkedAt = nil
        }
        guard let candidate = under, candidate != AppState.shared.coordinator?.effectiveFocusedWindow,
              let id = hoverable(candidate) else { return cancel() }
        let spaces = currentSpaces()
        let work = DispatchWorkItem { [weak self] in self?.fire(id, spaces) }
        dwell?.cancel()
        dwell = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(config.delayMs), execute: work)
    }

    private func fire(_ id: WindowID, _ spaces: [UInt64]) {
        dwell = nil
        guard let point = CGEvent(source: nil)?.location, currentSpaces() == spaces,
              let coordinator = AppState.shared.coordinator, id != coordinator.effectiveFocusedWindow,
              hoverable(OnScreenWindows().window(at: point)) == id else { return }
        ownActivation = (coordinator.model.windows[id]?.pid ?? 0, uptime())
        coordinator.focus(id)
    }

    /// An activation that is not hover's own cancels any hover and parks it.
    private func activated(_ pid: pid_t) {
        if let own = ownActivation, own.pid == pid, uptime() - own.at < ownActivationWindow {
            ownActivation = nil
            return
        }
        park()
    }

    /// The window under the pointer, if it is tracked and hover may focus it now.
    private func hoverable(_ under: WindowID?) -> WindowID? {
        let state = AppState.shared
        guard state.running, !MissionControl.shared.active,
              !CGEventSource.buttonState(.combinedSessionState, button: .left),
              let coordinator = state.coordinator, let id = under, coordinator.placements[id] != nil,
              !coordinator.isParked(id),
              !SpaceSwitcher.shared.switching else { return nil }
        // A dialog, sheet or alert has keyboard focus when the front app's focused window is one dinky has not
        // placed although it is on a current Space. Hover leaves it alone: focusing another window would bury
        // the dialog behind its app. An unplaced window on another Space (the front app's window after a
        // Cmd-Tab that was not followed, or on a Space dinky has not seen yet) is no dialog.
        let front = frontWindowID()
        if front != 0, coordinator.placements[front] == nil,
           coordinator.model.windows[front].map({ coordinator.isVisible($0.spaceID) }) ?? true { return nil }
        // An accordion child other than the front one only peeks out; with `accordion-edges = false` it stays put.
        if !config.accordionEdges, let container = coordinator.container(of: id), container.mode == .accordion,
           container.children[container.activeIndex] != .window(id) { return nil }
        // A column scrolled partly or wholly out of view would scroll the strip under the pointer; a click does that.
        if !coordinator.isInView(id) { return nil }
        return id
    }

    /// Every display's current Space, read fresh.
    private func currentSpaces() -> [UInt64] {
        AppState.shared.displays.displays.map { dinky_current_space_id($0.uuid as CFString) }
    }

    /// A Space change since the last look cancels any hover and parks it.
    private func noteSpaces() {
        let spaces = currentSpaces()
        guard spaces != lastSpaces else { return }
        lastSpaces = spaces
        park()
    }

    /// Parks hover after a virtual workspace transition so a still cursor over an arriving window does not steal focus.
    func noteVirtualSwitch() {
        park()
    }

    /// Parks hover at `point` after dinky warps the cursor (`move-mouse`), so a twitch after a warp onto
    /// another window does not immediately steal focus back from the window that was just focused.
    func noteWarp(to point: CGPoint) {
        park(at: point)
    }

    private func park(at point: CGPoint? = nil) {
        cancel()
        parkedAt = point ?? CGEvent(source: nil)?.location
    }

    private func cancel() {
        dwell?.cancel()
        dwell = nil
    }
}

/// The windows on screen, read once per look. Nil everywhere while a menu is open anywhere, a modal panel
/// is up or dinky shows a window of its own, such as the update dialog: focusing another window would close
/// or bury them. dinky's border windows are looked through; the Dock and Notification Center keep
/// transparent windows over the whole screen at higher levels and are passed over.
private struct OnScreenWindows {
    let blocked: Bool
    /// Other apps' visible windows at normal, floating and modal levels, front to back.
    let candidates: [(id: WindowID, rect: CGRect)]

    init() {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary] ?? []
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let modalLevel = Int(CGWindowLevelForKey(.modalPanelWindow))
        let levels = 0...modalLevel
        let own = getpid()
        var blocked = false
        var candidates: [(id: WindowID, rect: CGRect)] = []
        for w in info {
            let layer = w[kCGWindowLayer] as? Int
            if layer == menuLevel || layer == modalLevel { blocked = true }
            guard let layer, levels.contains(layer) else { continue }
            let id = w[kCGWindowNumber] as? UInt32
            if w[kCGWindowOwnerPID] as? pid_t == own {
                // dinky is an accessory app, so a dialog of its own never makes it the front app: the front
                // app's focused window stays a tile, and only the window list shows the dialog.
                if AppState.shared.coordinator?.isBorderWindow(id ?? 0) != true { blocked = true }
                continue
            }
            guard let id, (w[kCGWindowAlpha] as? Double ?? 0) > 0,
                  let bounds = w[kCGWindowBounds] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            candidates.append((id, rect))
        }
        self.blocked = blocked
        self.candidates = candidates
    }

    /// The frontmost candidate at the point, unless hover is blocked.
    func window(at point: CGPoint) -> WindowID? {
        blocked ? nil : candidates.first { $0.rect.contains(point) }?.id
    }
}

private func hoverCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                           refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let refcon { Unmanaged<HoverFocus>.fromOpaque(refcon).takeUnretainedValue().handle(type, at: event.location) }
    return Unmanaged.passUnretained(event)
}
