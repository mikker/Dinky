import AppKit
import DinkyCommands
import DinkyConfig
import DinkyLayout
import DinkyPrivate

// Runs commands from bindings, the CLI and the menu against what exists today. Main thread only.
// Workspaces are numbered across displays; relative workspace targets stay within one display.
enum Dispatcher {
    /// CLI and bindings only. Complete exactly once on main, inline for synchronous commands.
    /// Hooks and rules use run directly and must never start asynchronous work.
    static func runExplicit(_ line: String, completion: @escaping (Reply) -> Void) {
        do {
            routeExplicit(try Command.parse(line), on: ProcessInfo.processInfo.operatingSystemVersion,
                          virtual: AppState.shared.virtualWorkspaces != nil, run: { run($0) }, drag: explicitMove, completion: completion)
        } catch {
            completion(.error(error.description))
        }
    }

    static func routeExplicit(_ command: Command, on os: OperatingSystemVersion, virtual: Bool = false,
                              run: (Command) -> Reply,
                              drag: (WorkspaceTarget, Bool, WindowID?, @escaping (Reply) -> Void) -> Void,
                              completion: @escaping (Reply) -> Void) {
        if !virtual, WorkspaceMove.requiresDrag(on: os) {
            switch command {
            case .moveWindowToWorkspace(let target, let follow):
                return drag(target, follow, nil, completion)
            case .targetWindow(let id, .moveWindowToWorkspace(let target, let follow)):
                return drag(target, follow, id, completion)
            default: break
            }
        }
        completion(run(command))
    }

    /// Only suspend this binding, not subsequent key presses. Resolve each line when it runs.
    static func runBinding(_ lines: [String],
                           dispatch: @escaping (String, @escaping (Reply) -> Void) -> Void = runExplicit,
                           onError: @escaping (String, String) -> Void) {
        var remaining = lines.makeIterator()
        func drain() {
            // Keep synchronous sequences inline (including mode changes) without growing the stack.
            while let line = remaining.next() {
                var inline = true
                var finished = false
                dispatch(line) { reply in
                    finished = true
                    if !reply.ok { onError(line, reply.text) }
                    if !inline { drain() }
                }
                inline = false
                if !finished { return }
            }
        }
        drain()
    }

    /// `env` is added to the environment of an `exec-and-forget`, for hooks.
    static func run(_ line: String, env: [String: String] = [:]) -> Reply {
        do {
            return run(try Command.parse(line), env: env)
        } catch {
            return .error(error.description)
        }
    }

    private static func virtualIdentity(_ id: WindowID) -> Window.Identity? {
        guard let window = AppState.shared.coordinator?.model.windows[id], !window.isMinimized else { return nil }
        return window.identity
    }

    private static func validateTarget(_ id: WindowID) -> Reply? {
        if let spaces = AppState.shared.virtualWorkspaces {
            guard let member = virtualIdentity(id), spaces.key(for: member) != nil else {
                return .error("window \(id) is not on a virtual workspace")
            }
            return nil
        }
        guard windowList(restrictedTo: [NSNumber(value: id)]).contains(where: { $0.id == id }),
              !dinky_window_info(id).isMinimized,
              AppState.shared.coordinator?.isFloating(id) != nil,
              AppState.shared.numbers.number(of: dinky_window_space_id(id)) != nil else {
            return .error("window \(id) is not a managed window on a numbered workspace; see `dinky list-windows --all`")
        }
        return nil
    }

    /// `window` stands in for the focused window in commands that act on one. Rules supply it directly;
    /// --window-id uses the same path after validating that the window can be targeted.
    static func run(_ command: Command, window: WindowID? = nil, env: [String: String] = [:]) -> Reply {
        let app = AppState.shared
        if let spaces = app.virtualWorkspaces,
           let reply = VirtualCommand.run(command, window: window, spaces: spaces,
                                          displays: { app.displays.displays }, focusedDisplay: { app.displays.focusedDisplay() },
                                          focusedWindow: focusedWindowID, identity: virtualIdentity,
                                          present: app.running ? app.presentVirtualChange : nil) {
            return reply
        }
        switch command {
        case .targetWindow(let id, let command):
            if let error = validateTarget(id) { return error }
            // Only an explicit ID changes relative workspace semantics. Rules already supply an implicit
            // window override and retain their focused-display targets.
            if case .moveWindowToWorkspace(let target, let follow) = command {
                do {
                    let n = try resolve(target, relativeTo: dinky_window_space_id(id))
                    return run(.moveWindowToWorkspace(.number(n), follow: follow), window: id, env: env)
                } catch {
                    return error.reply
                }
            }
            return run(command, window: id, env: env)
        case .workspace(let target):
            return switchWorkspace(target)
        case .workspaceBackAndForth:
            let model = AppState.shared.displays
            guard let display = model.focusedDisplay(), let previous = model.previousSpace(on: display),
                  let n = AppState.shared.numbers.number(of: previous) else {
                return .error("no previous workspace")
            }
            return switchWorkspace(.number(n))
        case .moveWindowToWorkspace(let target, let follow):
            return moveWindowToWorkspace(target, follow: follow, window: window ?? focusedWindowID())
        case .moveWindowToDisplay(let target, let follow):
            return moveWindowToDisplay(target, follow: follow, window: window ?? focusedWindowID())
        case .focus(let direction, let boundaries, let action):
            return focus(direction, boundaries: boundaries, action: action)
        case .focusMonitor(let target):
            return focusMonitor(target)
        case .focusMonitorNumber(let n):
            return focusMonitor(number: n)
        case .moveMouse(let target):
            return moveMouse(target)
        case .layout(let names):
            return layout(names, window: window)
        case .workspaceLayout(let names):
            return workspaceLayout(names, window: window)
        case .move(let direction):
            return tree("move \(direction)") { $0.move(direction) }
        case .joinWith(let direction):
            return tree("join-with \(direction)") { $0.join(direction) }
        case .resize(let dimension, let delta):
            let axis: Orientation? = switch dimension {
            case .smart: nil
            case .width: .horizontal
            case .height: .vertical
            }
            return tree("resize \(dimension.rawValue) \(delta)") { $0.resize(by: CGFloat(delta), along: axis) }
        case .fullscreen:
            return tree("fullscreen") { $0.toggleFullscreen(); return true }
        case .flattenWorkspaceTree:
            return tree("flatten-workspace-tree") { $0.flatten(); return true }
        case .balanceSizes:
            return tree("balance-sizes") { $0.balanceSizes(); return true }
        case .swapWithMaster:
            return tree("swap-with-master") { $0.swapWithMaster() }
        case .retile:
            guard let coordinator = AppState.shared.coordinator else { return .error("tiling is not running") }
            coordinator.reconcile()
            return .ok("retiled")
        case .clearMinimumSizes:
            guard let coordinator = AppState.shared.coordinator else { return .error("tiling is not running") }
            coordinator.clearMinimumSizes()
            return .ok("cleared minimum sizes")
        case .mode(let name):
            guard AppState.shared.config.modes[name] != nil else { return .error("no mode '\(name)' in the config") }
            AppState.shared.hotkeys.setMode(name)
            return .ok("mode \(name)")
        case .reloadConfig:
            if let error = AppState.shared.loadConfig() { return .error("config: \(error)") }
            return .ok("reloaded \(Config.userConfigURL.path)")
        case .enable(let toggle):
            let on = toggle == .toggle ? !AppState.shared.enabled : toggle == .on
            AppState.shared.setEnabled(on)
            return .ok(on ? "enabled" : "disabled")
        case .listWindows(let query):
            return listWindows(query)
        case .listWorkspaces(let query):
            return .ok(listWorkspaces(query))
        case .listMonitors(let query):
            return .ok(listMonitors(query))
        case .listModes(let current):
            let state = AppState.shared
            if current { return .ok(state.hotkeys.currentMode) }
            let names = state.config.modes.keys.sorted()
            return .ok((names.filter { $0 == "main" } + names.filter { $0 != "main" }).joined(separator: "\n"))
        case .debugState:
            guard let coordinator = AppState.shared.coordinator else { return .ok(debugStateBeforeTiling(access: Access.current())) }
            return .ok(coordinator.debugState(access: Access.current()))
        case .execAndForget(let shell):
            exec(["/bin/sh", "-c", shell], env: env)
            return .ok("")
        }
    }

    // MARK: Workspaces

    private struct Refusal: Error {
        let reply: Reply
        init(_ text: String) { reply = .error(text) }
    }

    /// Relative targets step from an explicitly selected window's Space, or from the focused display's current or
    /// pending workspace so rapid requests add up. Neither wraps nor crosses displays.
    private static func resolve(_ target: WorkspaceTarget, relativeTo space: UInt64? = nil) throws(Refusal) -> Int {
        let model = AppState.shared.displays
        let numbers = AppState.shared.numbers
        switch target {
        case .number(let n):
            if model.displays.isEmpty { model.reconcile() }
            guard (1...numbers.count).contains(n) else { throw Refusal("no workspace \(n), there are \(numbers.count)") }
            return n
        case .prev, .next:
            model.reconcile()
            let display = space.flatMap { model.display(containingSpace: $0) } ?? model.focusedDisplay()
            guard let display, let current = numbers.number(of: space ?? targetSpaceID(on: display)) else {
                throw Refusal("not on a numbered workspace")
            }
            let here = numbers.workspaces(on: display)
            guard let at = here.firstIndex(of: current) else { throw Refusal("not on a numbered workspace") }
            let i = at + (target == .next ? 1 : -1)
            guard here.indices.contains(i) else { throw Refusal("no \(target == .next ? "next" : "previous") workspace on this display") }
            return here[i]
        }
    }

    private static func switchWorkspace(_ target: WorkspaceTarget) -> Reply {
        do {
            return show(try resolve(target))
        } catch {
            return error.reply
        }
    }

    /// Puts workspace `n` on screen on its display and gives that display focus. `landed` runs once it shows, in
    /// place of focusing the workspace's window.
    private static func show(_ n: Int, landed: (() -> Void)? = nil) -> Reply {
        let model = AppState.shared.displays
        guard let space = AppState.shared.numbers.space(of: n), let display = model.display(containingSpace: space) else {
            return .error("workspace \(n) has no Space; see `dinky doctor`")
        }
        // On screen and staying there; a switch still on its way is not, and takes `arrive` for when it lands.
        let currentSpace = dinky_current_space_id(display.uuid as CFString)
        let showing = currentSpace == space && (SpaceSwitcher.shared.destination(on: display.uuid) ?? currentSpace) == space
        let elsewhere = model.focusedDisplay()?.uuid != display.uuid
        if showing, !elsewhere, landed == nil { return .ok("already on workspace \(n)") }
        // Arriving on a Space, macOS activates an app, which can be one whose window is on another Space when the
        // workspace has no window of the app that had focus. Focus moves to this Space.
        let arrive = landed ?? {
            model.reconcile()
            guard let shown = model.displays.first(where: { $0.uuid == display.uuid }) else { return }
            if !elsewhere {
                let focused = dinky_border_focused_window()
                if focused != 0 {
                    if dinky_window_space_id(focused) == shown.currentSpaceID { return }
                } else if dinky_window_space_id(frontWindowID()) == shown.currentSpaceID {
                    return
                }
            }
            _ = focus(shown, window: AppState.shared.coordinator?.workspace(on: shown)?.focused)
        }
        if showing {
            arrive()
            return .ok("workspace \(n)")
        }
        guard switchSpace(toSpaceID: space, on: display, landed: arrive) else { return .error("switch to workspace \(n) failed") }
        return .ok("workspace \(n)")
    }

    private static func explicitMove(_ target: WorkspaceTarget, follow: Bool, id: WindowID?,
                                     completion: @escaping (Reply) -> Void) {
        let switcher = SpaceSwitcher.shared
        guard !switcher.movingWindow, !WorkspaceMove.Worker.shared.busy,
              !SpaceDragGesture.gate.busy, !SpaceDragGesture.gate.isolatingShortcut else {
            return completion(.error("Workspace move in progress."))
        }
        if let id, let error = validateTarget(id) { return completion(error) }
        let wid = id ?? focusedWindowID()
        let n: Int
        do {
            n = try resolve(target, relativeTo: id.map { dinky_window_space_id($0) })
        } catch {
            return completion(error.reply)
        }
        let app = AppState.shared
        guard let space = app.numbers.space(of: n), let display = app.displays.display(containingSpace: space) else {
            return completion(.error("workspace \(n) has no Space; see `dinky doctor`"))
        }
        guard wid != 0 else { return completion(.error("no focused window")) }
        let source = dinky_window_space_id(wid)
        if source == space {
            guard follow else { return completion(.ok("window \(wid) is already on workspace \(n)")) }
            _ = show(n) { app.coordinator?.focus(wid) }
            return completion(.ok("moved window \(wid) to workspace \(n)"))
        }
        guard let window = app.coordinator?.model.windows[wid], window.spaceID == source,
              app.coordinator?.effectiveFocusedWindow == wid, app.coordinator?.focusedWindow == wid else {
            return completion(.error("Focus a window managed by dinky before moving it."))
        }
        guard WorkspaceMove.adjacent(source, space, on: display) else {
            return completion(.error("Choose a desktop immediately next to the current one on the same display."))
        }
        let move = WorkspaceMove(window: window.identity, source: source, target: space, uuid: display.uuid,
                                 number: n, follow: follow)
        guard !app.swiping, !app.hotkeys.spaceDragHeld else {
            return completion(.error("Space drag in progress."))
        }
        guard move.eligible() else {
            return completion(.error("Cannot drag window \(wid). Check that dinky is enabled and the window is visible on only the current desktop."))
        }
        guard switcher.beginMove() else { return completion(.error("Space switch in progress.")) }
        move.start { reply in
            switcher.endMove()
            completion(reply)
        }
    }

    private static func moveWindowToWorkspace(_ target: WorkspaceTarget, follow: Bool, window wid: WindowID) -> Reply {
        let n: Int
        do {
            n = try resolve(target)
        } catch {
            return error.reply
        }
        guard let space = AppState.shared.numbers.space(of: n),
              let to = AppState.shared.displays.display(containingSpace: space) else {
            return .error("workspace \(n) has no Space; see `dinky doctor`")
        }
        return moveWindow(wid, to: space, on: to, workspace: n, follow: follow)
    }

    private static func moveWindow(_ wid: WindowID, to space: UInt64, on to: Display, workspace n: Int, follow: Bool) -> Reply {
        if let reply = relocate(wid, to: space, on: to, destination: "workspace \(n)", follow: follow) { return reply }
        // macOS activates another app when the Space left behind loses the active app's window, so focus the
        // moved window once its workspace shows.
        if follow { _ = show(n) { AppState.shared.coordinator?.focus(wid) } }
        return .ok("moved window \(wid) to workspace \(n)")
    }

    // MARK: Layout tree

    /// Runs a change on the focused window's tree; `change` returns false when there was nothing to do, which
    /// succeeds like `workspace N` on the workspace showing: the window is already where it was asked to go.
    private static func tree(_ name: String, _ change: (inout Workspace) -> Bool) -> Reply {
        guard let coordinator = AppState.shared.coordinator else { return .error("tiling is not running") }
        switch coordinator.command(change) {
        case nil: return .error("\(name): the focused window is not tiled")
        case false?: return .ok("\(name): nothing to do")
        case true?: return .ok(name)
        }
    }

    /// Applies the layout after the last that describes the window now (see `nextLayout`): floating or tiling
    /// for the window, or a mode, an orientation or both for its container, which in a master layout is the stack
    /// and in a scrolling layout its column. Anything but floating tiles a floating window first.
    private static func layout(_ names: [LayoutName], window: WindowID?) -> Reply {
        guard let coordinator = AppState.shared.coordinator else { return .error("tiling is not running") }
        let id = window ?? coordinator.effectiveFocusedWindow
        guard let floating = coordinator.isFloating(id) else { return .error("layout: no window dinky manages is focused") }
        var current: [LayoutName] = floating ? [.floating] : [.tiling]
        if !floating, let (container, axis) = coordinator.layoutContainer(of: id) {
            current += LayoutName.describing(container.mode, axis: axis, auto: container.orientation == .auto)
        }
        let name = nextLayout(in: names, current: current)
        switch name {
        case .floating, .tiling:
            coordinator.setFloating(id, name == .floating)
        default:
            if floating { coordinator.setFloating(id, false) }
            coordinator.command(on: id) { $0.setLayout(name.mode, name.orientation, of: id) }
        }
        return .ok("layout \(name.rawValue)")
    }

    /// Switches the window's workspace to the layout after the one it has now (see `nextLayout`),
    /// tiling a floating window first.
    private static func workspaceLayout(_ names: [WorkspaceLayoutName], window: WindowID?) -> Reply {
        guard let coordinator = AppState.shared.coordinator else { return .error("tiling is not running") }
        let id = window ?? coordinator.effectiveFocusedWindow
        guard let floating = coordinator.isFloating(id) else { return .error("workspace-layout: no window dinky manages is focused") }
        if floating { coordinator.setFloating(id, false) }
        guard let algorithm = coordinator.tilingAlgorithm(of: id) else { return .error("workspace-layout: the window is not tiled") }
        let name = nextLayout(in: names, current: [WorkspaceLayoutName.describing(algorithm)])
        coordinator.switchLayout(to: name, for: id)
        return .ok("workspace-layout \(name.rawValue)")
    }

    // MARK: Windows

    /// Moves a window to the current Space of the next or previous display (wrapping around), into that
    /// Space's tree. A floating window keeps its offset from the display's corner. Untested with two displays.
    private static func moveWindowToDisplay(_ target: DisplayTarget, follow: Bool, window wid: WindowID) -> Reply {
        let model = AppState.shared.displays
        model.reconcile()
        guard wid != 0, let from = model.display(ofWindow: wid) else { return .error("no focused window") }
        let displays = model.displays
        guard displays.count > 1, let i = displays.firstIndex(of: from) else { return .error("no other display") }
        let n = (i + (target == .next ? 1 : -1) + displays.count) % displays.count
        let to = displays[n]
        if let reply = relocate(wid, to: to.currentSpaceID, on: to, destination: "display \(n + 1)", follow: follow) {
            return reply
        }
        // The Space is on screen, so there is nothing to show first.
        if follow { AppState.shared.coordinator?.focus(wid) }
        return .ok("moved window \(wid) to display \(n + 1)")
    }

    /// Moves a new window to the current Space of `display`, without telling the coordinator, which is holding it
    /// out of the trees. Nil once moved, else the error.
    static func adopt(_ wid: WindowID, onto display: Display) -> Reply? {
        guard AppState.shared.virtualWorkspaces == nil else { return .error("native adoption disabled") }
        let source = dinky_window_space_id(wid)
        let from = AppState.shared.displays.display(ofWindow: wid)
        if let error = move(wid, from: source, to: display.currentSpaceID, arriving: "display \(display.id)") { return error }
        if let from { keepOffset(of: wid, from: from, to: display) }
        return nil
    }

    /// Moves a window to a Space on display `to` and tells the coordinator. Only a focused window needs a
    /// focus handoff on the Space left behind, and only when not following it. Nil lets the caller finish
    /// --follow, even when already there; otherwise returns the reply to answer.
    private static func relocate(_ wid: WindowID, to space: UInt64, on to: Display, destination: String,
                                 follow: Bool) -> Reply? {
        guard wid != 0 else { return .error("no focused window") }
        let source = dinky_window_space_id(wid)
        if source == space {
            // Let the caller perform --follow even when no move is needed.
            return follow ? nil : .ok("window \(wid) is already on \(destination)")
        }
        let refocusFrom: UInt64? = !follow && wid == AppState.shared.coordinator?.effectiveFocusedWindow ? source : nil
        let from = AppState.shared.displays.display(ofWindow: wid)
        if let error = move(wid, from: source, to: space, arriving: destination) { return error }
        if let from { keepOffset(of: wid, from: from, to: to) }
        AppState.shared.coordinator?.windowMoved(wid, refocusFrom: refocusFrom)
        return nil
    }

    /// A floating window moved to another display keeps its offset from the display's corner; the tree places a
    /// tiled one.
    private static func keepOffset(of wid: WindowID, from: Display, to: Display) {
        guard from.uuid != to.uuid, AppState.shared.coordinator?.isFloating(wid) != false,
              let pid = windowPID(wid), let element = axWindow(pid: pid, wid: wid, timeout: FrameApplier.timeout) else { return }
        let frame = dinky_window_info(wid).frame
        var origin = CGPoint(x: to.frame.minX + max(0, frame.minX - from.frame.minX),
                             y: to.frame.minY + max(0, frame.minY - from.frame.minY))
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
    }

    /// Moves a window to a Space and waits for it to arrive: the bridged move is asynchronous, and callers
    /// act on the window's new place. Nil on success, else the error to answer.
    private static func move(_ wid: WindowID, from source: UInt64, to space: UInt64, arriving destination: String) -> Reply? {
        var ids = [wid]
        guard dinky_move_windows_to_space(&ids, 1, space) else {
            return .error(moveFailureMessage(window: wid, destination: destination, dispatched: false,
                                             sourceSpace: source, currentSpace: source))
        }
        guard waitUntil(0.5, interval: 2_000, { dinky_window_space_id(wid) == space }) else {
            let current = dinky_window_space_id(wid)
            return .error(moveFailureMessage(window: wid, destination: destination, dispatched: true,
                                             sourceSpace: source, currentSpace: current))
        }
        return nil
    }
}

/// Actionable error for a window move that could not be dispatched or did not arrive on its destination Space.
/// Avoids overclaiming OS rejection or cause; points to `dinky doctor` for diagnostics.
func moveFailureMessage(window wid: WindowID, destination: String, dispatched: Bool,
                        sourceSpace: UInt64, currentSpace: UInt64) -> String {
    if !dispatched {
        return "move failed: could not dispatch bridged window move; see `dinky doctor`"
    }
    if currentSpace == 0 {
        return "window \(wid) did not arrive on \(destination) (current Space unknown)"
    }
    if sourceSpace != 0, currentSpace == sourceSpace {
        return "window \(wid) stayed on Space \(sourceSpace) instead of moving to \(destination); see `dinky doctor`"
    }
    return "window \(wid) did not arrive on \(destination) (now on Space \(currentSpace)); see `dinky doctor`"
}
