import AppKit
import DinkyCommands
import DinkyConfig
import DinkyLayout
import DinkyPrivate

// Runs commands from bindings, the CLI and the menu against what exists today. Main thread only.
// Workspaces are numbered across displays; relative workspace targets stay within one display.
enum Dispatcher {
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
        guard let member = virtualIdentity(id), AppState.shared.virtualWorkspaces.key(for: member) != nil else {
            return .error("window \(id) is not a managed window on a workspace; see `dinky list-windows --all`")
        }
        return nil
    }

    /// `window` stands in for the focused window in commands that act on one. Rules supply it directly;
    /// --window-id uses the same path after validating that the window can be targeted.
    static func run(_ command: Command, window: WindowID? = nil, env: [String: String] = [:]) -> Reply {
        let app = AppState.shared
        // Workspace commands, with or without --window-id, go to the virtual workspaces and never fall through.
        if let reply = VirtualCommand.run(command, window: window, spaces: app.virtualWorkspaces,
                                          displays: { app.displays.displays }, focusedDisplay: { app.displays.focusedDisplay() },
                                          focusedWindow: focusedWindowID, identity: virtualIdentity,
                                          present: app.running ? app.presentVirtualChange : nil) {
            return reply
        }
        switch command {
        case .targetWindow(let id, let command):
            if let error = validateTarget(id) { return error }
            return run(command, window: id, env: env)
        case .workspace, .workspaceBackAndForth, .moveWindowToWorkspace, .moveWindowToDisplay:
            // Answered by VirtualCommand above.
            return .error("workspace unavailable")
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
}
