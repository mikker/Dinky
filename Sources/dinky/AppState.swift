import DinkyConfig
import Foundation

// State that outlives a single command: the current config, the hotkey engine, whether dinky is
// enabled, the display model and the coordinator that tiles. Main thread only.
final class AppState {
    static let shared = AppState(environment: ProcessInfo.processInfo.environment)

    let virtualWorkspaces: VirtualWorkspaces?
    var presentVirtualChange: VirtualCommand.Present?
    /// Invoked whenever a virtual workspace transition commits.
    var onVirtualWorkspaceChange: (() -> Void)?

    func currentWorkspace(on display: Display) -> Int? {
        if let virtualWorkspaces { return virtualWorkspaces.current(on: display).map { Int($0) } }
        return numbers.current(on: display)
    }

    /// Runs each binding's commands in order through the dispatcher. Started by the app once
    /// Accessibility is granted.
    let hotkeys = HotkeyEngine { commands in
        Dispatcher.runBinding(commands) { command, error in
            fputs("\(command): \(error)\n", stderr)
        }
    }

    /// The config in effect. A config that fails to load leaves the previous one here.
    private(set) var config = Config.default
    /// The last load error, shown first in the status item's menu. Nil once a load succeeds.
    private(set) var configError: ConfigError?
    private(set) var enabled = true
    /// Set while dinky lacks the access it needs, after it has started: tiling, key bindings and event taps
    /// stop without restoring windows, which needs that access, and resume when it is back.
    private(set) var accessPaused = false
    /// Enabled and not paused for access: what tiling, focus following and swipes go by.
    var running: Bool { enabled && !accessPaused }
    /// Displays and their Spaces, started on first use.
    private(set) lazy var displays: DisplayModel = {
        let model = DisplayModel()
        model.start()
        return model
    }()
    /// Which Space each workspace is, arranged by the app once tiling runs.
    let numbers = WorkspaceNumbers()
    /// Tiling and borders, started by the app once Accessibility is granted.
    private(set) var coordinator: Coordinator?
    /// The journal of original frames that disable, quit and `dinky recover` restore.
    let recovery = Recovery()
    private let hooks = Hooks()
    let hoverFocus = HoverFocus()
    private let swipeFocus: SwipeFocus
    var swiping: Bool { swipeFocus.inProgress }
    private var watcher: ConfigWatcher?

    init(swipeFocus: SwipeFocus = SwipeFocus(), environment: [String: String] = [:]) {
        virtualWorkspaces = environment["DINKY_VIRTUAL_WORKSPACES"] == "1" ? VirtualWorkspaces() : nil
        self.swipeFocus = swipeFocus
        hotkeys.load(modes: config.modes, sides: config.modifiers)
    }

    /// Loads `~/.config/dinky/dinky.toml`, writing the default config there first if it is missing.
    @discardableResult
    func loadConfig() -> ConfigError? {
        let url = Config.userConfigURL
        Config.writeDefaultIfMissing(at: url)
        apply(Result { () throws(ConfigError) in try Config.load(from: url) })
        if watcher == nil {
            watcher = ConfigWatcher(url: url) { [weak self] in self?.apply($0) }
        }
        return configError
    }

    func startCoordinator() {
        guard coordinator == nil else { return }
        // Display observers run in registration order. Refresh logical homes before tiling sees the change.
        if let virtualWorkspaces {
            virtualWorkspaces.configure(displays: displays.displays, config: config)
            displays.observe { [weak self] model in
                guard let self else { return }
                virtualWorkspaces.configure(displays: model.displays, config: self.config)
            }
        }
        let coordinator = Coordinator(displays: displays, config: config, virtualWorkspaces: virtualWorkspaces)
        self.coordinator = coordinator
        if virtualWorkspaces != nil {
            presentVirtualChange = { [weak coordinator] change in
                discardDirectSwitchCommit()
                return coordinator?.presentVirtualChange(change) ?? false
            }
            coordinator.onVirtualWorkspaceChange = { [weak self] in
                self?.hoverFocus.noteVirtualSwitch()
                self?.hooks.virtualWorkspaceDidChange()
                self?.onVirtualWorkspaceChange?()
            }
        }
        if virtualWorkspaces == nil {
            MissionControl.shared.observe { active in if active { SpaceDragGesture.cancel() } }
        }
        // A disable sent before Accessibility was granted had no coordinator to reach.
        coordinator.enabled = running
        // Journal the frames the model read before the first arrange writes any. Disabled, nothing is tiled, so
        // nothing is journaled until enabling resumes it; a restore on quit would move windows dinky never touched.
        coordinator.start {
            if virtualWorkspaces != nil {
                coordinator.applier.invalidateLayoutWork()
                do {
                    let journal = try VirtualParkingJournal(model: coordinator.model)
                    coordinator.parkingJournal = journal
                    if !journal.entries.isEmpty {
                        let remaining = try journal.rescue(displays: displays.displays)
                        if !remaining.isEmpty {
                            fputs("virtual-workspaces: \(remaining.count) parked window(s) could not be rescued at startup\n", stderr)
                        }
                        coordinator.model.reconcile()
                    }
                } catch {
                    fputs("virtual-workspaces: could not open parking journal (\(error)); parking disabled\n", stderr)
                }
                return
            }
            recovery.start(model: coordinator.model, applier: coordinator.applier)
            if enabled { recovery.resume() }
        }
        // Once the windows are known, so each workspace's windows move with it, and before the hooks, which
        // report workspace numbers.
        numbers.arrange()
        hooks.start()
        hoverFocus.update(config: config.focusFollowsMouse)
        if virtualWorkspaces == nil { swipeFocus.update(config: config.swipe) }
    }

    /// The one enable transition. Off stops tiling and puts every window back where it was before dinky
    /// touched it, and returns the restore's summary. This is the emergency path: `dinky enable off`, the
    /// menu's Enabled item, `dinky recover` and quitting all come through here.
    @discardableResult
    func setEnabled(_ on: Bool) -> String {
        if on, virtualWorkspaces == nil { recovery.resume() }
        let wasOn = enabled
        enabled = on
        if !on, virtualWorkspaces == nil { SpaceDragGesture.cancel() }
        propagateEnabled()
        // Displays may have come or gone while off, when arranging only numbers the Spaces. Already on, they are
        // arranged, and arranging blocks the main thread.
        if on, !wasOn, coordinator != nil { numbers.arrange() }
        if !on, virtualWorkspaces != nil {
            coordinator?.restoreAllParkedWindows()
        }
        // Native recovery always attempts Space relocation. Keep its journal untouched until
        // a frame-only restore is available for virtual workspaces.
        return on || virtualWorkspaces != nil ? "" : recovery.restore()
    }

    func setAccessPaused(_ paused: Bool) {
        guard paused != accessPaused else { return }
        accessPaused = paused
        if paused, virtualWorkspaces == nil { SpaceDragGesture.cancel() }
        // Taps made before access was lost would stay dead, so they are made again on resume.
        if paused { hotkeys.stop() }
        hoverFocus.setSuspended(paused)
        propagateEnabled()
        if !paused {
            _ = hotkeys.start()
            if enabled, coordinator != nil { numbers.arrange() }
        }
    }

    /// `dinky recover` and the menu's restore item: after a crash, stops tiling and restores every
    /// journaled window, including those the crashed session left tiled.
    func recover() -> Reply {
        guard virtualWorkspaces == nil else { return .error("recovery unavailable with virtual workspaces") }
        guard recovery.recoverable > 0 else { return .error("no windows from a previous session to restore") }
        return .ok(setEnabled(false) + "; dinky is disabled, `dinky enable on` tiles again")
    }

    /// Quitting stops tiling and puts every window back.
    func quit() {
        setEnabled(false)
    }

    private func apply(_ result: Result<Config, ConfigError>) {
        switch result {
        case .success(let config):
            self.config = config
            configError = nil
            // Invalidate before mode hooks or layout/Space updates can pump the run loop.
            // At launch, the swipe tap starts only after the coordinator knows its windows.
            if coordinator != nil {
                if let virtualWorkspaces {
                    virtualWorkspaces.configure(displays: displays.displays, config: config)
                    coordinator?.reconcileVirtualDisplays()
                    hooks.virtualWorkspaceDidChange()
                } else {
                    swipeFocus.update(config: config.swipe)
                }
            }
            hotkeys.load(modes: config.modes, sides: config.modifiers)
            // At launch the app arranges the workspaces itself, once the coordinator has started.
            if let coordinator {
                if coordinator.update(config: config) { numbers.arrange() }
                hoverFocus.update(config: config.focusFollowsMouse)
            }
            applyStartAtLogin(config.startAtLogin)
        case .failure(let error):
            configError = error
            fputs("config: \(error), keeping the previous config\n", stderr)
        }
        // The new hotkeys and a reload while disabled stay disabled.
        propagateEnabled()
    }

    /// Hands `enabled` to the parts that keep their own copy. The activation follower and hover focus read it
    /// when they decide.
    private func propagateEnabled() {
        // Invalidate swipe actions before coordinator enable/restore paths can reenter the run loop.
        let on = running
        if virtualWorkspaces == nil { swipeFocus.setEnabled(on) }
        hotkeys.enabled = on
        coordinator?.enabled = on
    }
}
