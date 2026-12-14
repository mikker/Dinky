import DinkyConfig
import Foundation

// State that outlives a single command: the current config, the hotkey engine, whether dinky is
// enabled, the display model and the coordinator that tiles. Main thread only.
final class AppState {
    static let shared = AppState()

    let virtualWorkspaces = VirtualWorkspaces()
    var presentVirtualChange: VirtualCommand.Present?
    /// Invoked whenever a virtual workspace transition commits.
    var onVirtualWorkspaceChange: (() -> Void)?

    func currentWorkspace(on display: Display) -> Int? {
        virtualWorkspaces.current(on: display).map { Int($0) }
    }

    /// Runs each binding's commands in order through the dispatcher. Started by the app once
    /// Accessibility is granted.
    let hotkeys = HotkeyEngine { commands in
        for command in commands {
            let reply = Dispatcher.run(command)
            if !reply.ok { fputs("\(command): \(reply.text)\n", stderr) }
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
    /// Enabled and not paused for access: what tiling and focus following go by.
    var running: Bool { enabled && !accessPaused }
    /// Displays, started on first use.
    private(set) lazy var displays: DisplayModel = {
        let model = DisplayModel()
        model.start()
        return model
    }()
    /// Tiling and borders, started by the app once Accessibility is granted.
    private(set) var coordinator: Coordinator?
    private let hooks = Hooks()
    let hoverFocus = HoverFocus()
    var onConfigLoad: (() -> Void)?
    private var watcher: ConfigWatcher?

    init() {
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
        virtualWorkspaces.configure(displays: displays.displays, config: config)
        displays.observe { [weak self] model in
            guard let self else { return }
            virtualWorkspaces.configure(displays: model.displays, config: config)
        }
        let coordinator = Coordinator(displays: displays, config: config, virtualWorkspaces: virtualWorkspaces)
        self.coordinator = coordinator
        presentVirtualChange = { [weak coordinator] change in
            discardDirectSwitchCommit()
            return coordinator?.presentVirtualChange(change) ?? false
        }
        coordinator.onVirtualWorkspaceChange = { [weak self] in
            self?.hoverFocus.noteVirtualSwitch()
            self?.hooks.virtualWorkspaceDidChange()
            self?.onVirtualWorkspaceChange?()
        }
        // A disable sent before Accessibility was granted had no coordinator to reach.
        coordinator.enabled = running
        // Rescue windows a previous session left parked before the first layout pass can move them.
        coordinator.start {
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
        }
        hooks.start()
        hoverFocus.update(config: config.focusFollowsMouse)
    }

    /// The one enable transition. Off stops tiling and brings every parked window back on screen. This is the
    /// emergency path: `dinky enable off`, the menu's Enabled item and quitting all come through here.
    func setEnabled(_ on: Bool) {
        enabled = on
        propagateEnabled()
        if !on { coordinator?.restoreAllParkedWindows() }
    }

    func setAccessPaused(_ paused: Bool) {
        guard paused != accessPaused else { return }
        accessPaused = paused
        // Taps made before access was lost would stay dead, so they are made again on resume.
        if paused { hotkeys.stop() }
        hoverFocus.setSuspended(paused)
        propagateEnabled()
        if !paused { _ = hotkeys.start() }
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
            // Re-home workspaces before mode hooks or layout updates can pump the run loop.
            if let coordinator {
                virtualWorkspaces.configure(displays: displays.displays, config: config)
                coordinator.reconcileVirtualDisplays()
                hooks.virtualWorkspaceDidChange()
            }
            hotkeys.load(modes: config.modes, sides: config.modifiers)
            if let coordinator {
                coordinator.update(config: config)
                hoverFocus.update(config: config.focusFollowsMouse)
            }
            applyStartAtLogin(config.startAtLogin)
        case .failure(let error):
            configError = error
            fputs("config: \(error), keeping the previous config\n", stderr)
        }
        // The new hotkeys and a reload while disabled stay disabled.
        propagateEnabled()
        onConfigLoad?()
    }

    /// Hands `enabled` to the parts that keep their own copy. The activation follower and hover focus read it
    /// when they decide.
    private func propagateEnabled() {
        let on = running
        hotkeys.enabled = on
        coordinator?.enabled = on
    }
}
