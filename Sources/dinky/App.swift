import AppKit
import DinkyConfig
import Sparkle

// `dinky app`: a menu bar item showing the focused display's workspace number, with commands as menu
// items, and the socket the CLI talks to.
func runApp() -> Int32 {
    guard !appIsRunning() else {
        fputs("dinky: already running (\(socketPath))\n", stderr)
        return 1
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = DinkyApp()
    app.delegate = delegate
    app.run()
    return 0
}

// AX can be trusted yet return AXApplication in place of every window at the lock screen.
// Wait before installing the activation follower or seeding the model, not just before AX
// writes: classification and workspace admission must see the rescued frames. Poll only
// during startup; locking the screen need not switch sessions or post a wake notification.
enum VirtualStartup {
    static func desktopReady(session: [String: Any]?, frontmost: String?) -> Bool {
        guard let session, session["CGSSessionScreenIsLocked"] as? Bool != true,
              session[kCGSessionOnConsoleKey as String] as? Bool != false,
              let frontmost, frontmost != "com.apple.loginwindow" else { return false }
        return true
    }

    static func whenReady(ready: @escaping () -> Bool = {
        desktopReady(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                     frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }, retry: @escaping (@escaping () -> Void) -> Void = { check in
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
    }, start: @escaping () -> Void) {
        if ready() { start() }
        else { retry { whenReady(ready: ready, retry: retry, start: start) } }
    }
}

final class DinkyApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var refreshPending = false
    private var lastMenuBarSnapshot: MenuBarSnapshot?
    /// Other tiling window managers seen running at the last check.
    private var otherTilers: [String] = []
    private let tilerCheckQueue = DispatchQueue(label: "dinky.other-tilers", qos: .utility)
    /// Whether the key bindings' event tap exists. Creating it can fail right after Accessibility is granted.
    private var hotkeysActive = true
    private var socket: SocketServer?
    private let onboarding = Onboarding()
    private var signals: [DispatchSourceSignal] = []
    private var accessWatch = AccessWatch()
    // Only a bundle carries the feed URL; a bare debug binary would otherwise show an "Unable to Check
    // For Updates" alert at launch that blocks the socket until dismissed.
    private let updater = SPUStandardUpdaterController(startingUpdater: Bundle.main.infoDictionary?["SUFeedURL"] != nil,
                                                       updaterDelegate: nil, userDriverDelegate: nil)

    func applicationDidFinishLaunching(_ note: Notification) {
        AppState.shared.loadConfig()
        socket = SocketServer(path: socketPath, handle: { Dispatcher.run($0) })
        // `kill` and logout quit through NSApplication, so windows are restored on the way out.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        onboarding.run { [weak self] in
            VirtualStartup.whenReady { self?.start() }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        AppState.shared.quit()
        socket?.stop()
    }

    private func start() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self
        // Before the coordinator, which the follower observes once it exists.
        installActivationFollower()
        AppState.shared.startCoordinator()
        AppState.shared.displays.observeAfterUpdates { [weak self] _ in self?.scheduleRefresh() }
        AppState.shared.onVirtualWorkspaceChange = { [weak self] in self?.scheduleRefresh() }
        AppState.shared.onConfigLoad = { [weak self] in self?.scheduleRefresh() }
        AppState.shared.coordinator?.model.observe { [weak self] event in
            if event.kind == .frontApp || (AppState.shared.config.menuBar.workspaces != .current &&
                event.change != .none && (event.kind != .windowMove || event.change == .removed)) {
                self?.scheduleRefresh()
            }
        }
        // Nothing publishes the enabled state or other tilers starting and quitting. Listing
        // every process costs more than the rest of a refresh together, so tilers are looked for less often.
        let refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
        refreshTimer.tolerance = 0.2
        let tilerTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkOtherTilers() }
        tilerTimer.tolerance = 1.0
        let accessTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkAccess() }
        accessTimer.tolerance = 0.5
        checkOtherTilers()
        refresh()
        print("app: status item up, listening on \(socketPath)")
        print("STATUS:READY")  // fut's run extension watches for this line
        fflush(stdout)
    }

    /// Pauses tiling, key bindings and event taps when access is lost or narrowed to chosen apps, shows the
    /// access step, and resumes once access to all apps is back. Onboarding polls while paused.
    private func checkAccess() {
        guard case .pause(let level)? = accessWatch.note(Access.current()) else { return }
        print("app: paused, access is \(level.rawValue), needs all-apps")
        AppState.shared.setAccessPaused(true)
        refresh()
        onboarding.waitForAccess { [weak self] in
            guard let self else { return }
            _ = self.accessWatch.note(.allApps)
            self.onboarding.close()
            AppState.shared.setAccessPaused(false)
            print("app: access to all apps is back, resumed")
            self.refresh()
        }
    }

    @objc private func showAccessStep(_ sender: NSMenuItem) {
        onboarding.showAccessAgain()
    }

    /// The next refresh shows the result. Runs off the main thread so scanning every process never stalls input.
    private func checkOtherTilers() {
        tilerCheckQueue.async { [weak self] in
            let tilers = runningOtherTilers()
            DispatchQueue.main.async {
                guard let self, tilers != self.otherTilers else { return }
                self.otherTilers = tilers
                if !tilers.isEmpty { print("app: \(otherTilersWarning(tilers))") }
                self.refresh()
            }
        }
    }

    // A reconcile publishes once per window. Coalesce bursts so we read the settled virtual
    // workspace and window state once on the next turn of the main queue.
    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshPending = false
            self?.refresh()
        }
    }

    private func refresh() {
        let state = AppState.shared
        let workspace = state.displays.focusedDisplay().flatMap(state.currentWorkspace(on:))
        // Tries again on every refresh until the tap exists; once it does, this returns at once. Paused for
        // access, the tap is left down.
        let keys = state.accessPaused ? hotkeysActive : state.hotkeys.start()
        if keys != hotkeysActive {
            hotkeysActive = keys
            print(keys ? "app: key bindings on" : "app: key bindings off, could not create the keyboard event tap (Accessibility?)")
        }
        let trouble = state.configError != nil || !state.config.warnings.isEmpty || !otherTilers.isEmpty || !hotkeysActive
            || state.accessPaused
        guard let button = statusItem.button else { return }
        let menuBar = state.config.menuBar
        let disabled = !state.enabled
        let snapshot: MenuBarSnapshot
        if menuBar.workspaces == .current {
            snapshot = MenuBarSnapshot(
                mode: .current,
                focusedLabel: workspace.map(menuBar.label(for:)),
                items: [],
                trouble: trouble,
                disabled: disabled
            )
        } else {
            let visible = Set(state.virtualWorkspaces.visibleKeys.map(Int.init))
            let occupied = state.coordinator.map {
                menuBarOccupancy(windows: $0.model.windows.values, virtual: state.virtualWorkspaces)
            } ?? []
            let items = menuBarItems(
                mode: menuBar.workspaces,
                count: state.config.workspaces,
                focused: workspace,
                visible: visible,
                occupied: occupied,
                menuBar: menuBar
            )
            snapshot = MenuBarSnapshot(
                mode: menuBar.workspaces,
                focusedLabel: workspace.map(menuBar.label(for:)),
                items: items,
                trouble: trouble,
                disabled: disabled
            )
        }
        // Only on change: every set redraws the status item, which kept dinky and WindowServer busy while idle.
        guard snapshot != lastMenuBarSnapshot else { return }
        lastMenuBarSnapshot = snapshot
        if snapshot.mode == .current || snapshot.items.isEmpty {
            let title = (snapshot.focusedLabel ?? "?") + (snapshot.trouble ? "!" : "")
            if button.image != nil { button.image = nil }
            if button.title != title { button.title = title }
        } else {
            if !button.title.isEmpty { button.title = "" }
            let image = renderMenuBarBadges(items: snapshot.items, trouble: snapshot.trouble)
            // The badges are drawn, so VoiceOver reads this instead of the title the text mode shows.
            image.accessibilityDescription = "Workspace \(snapshot.focusedLabel ?? "?")" + (snapshot.trouble ? ", needs attention" : "")
            button.image = image
        }
        if button.appearsDisabled != disabled { button.appearsDisabled = disabled }
    }

    /// The focused mode's bindings while the menu is built, so each item shows its key.
    private var bindings = MenuBindings(nil)

    // Every action is a command string, run exactly as `dinky <command>` would run it, and shows the key
    // bound to that command in the current mode.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = AppState.shared
        let mode = state.hotkeys.currentMode
        bindings = MenuBindings(state.config.modes[mode])
        let count = state.config.workspaces
        let current = state.displays.focusedDisplay().flatMap(state.currentWorkspace(on:))
        menu.addItem(withTitle: "Workspace \(current.map { "\($0)" } ?? "?") of \(count)", action: nil, keyEquivalent: "")
        if mode != "main" {
            menu.addItem(withTitle: "Mode: \(mode)", action: nil, keyEquivalent: "")
        }
        if let error = state.configError {
            menu.addItem(withTitle: "Config error: \(error)", action: nil, keyEquivalent: "")
        }
        for warning in state.config.warnings {
            menu.addItem(withTitle: "Config warning: \(warning)", action: nil, keyEquivalent: "")
        }
        if !otherTilers.isEmpty {
            menu.addItem(withTitle: otherTilersWarning(otherTilers), action: nil, keyEquivalent: "")
        }
        if state.accessPaused {
            let paused = NSMenuItem(title: Access.pausedTitle(),
                                    action: #selector(showAccessStep(_:)), keyEquivalent: "")
            paused.target = self
            menu.addItem(paused)
        } else if !hotkeysActive {
            menu.addItem(withTitle: "Key bindings are off: dinky can't read the keyboard. Check \(Access.settingName()) in System Settings.",
                         action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())

        let go = NSMenu()
        let moveTo = NSMenu()
        let moveFollow = NSMenu()
        // These commands exist even when their workspace has no display. Honor explicit availability
        // rather than AppKit's action-based validation, which would enable them again.
        for menu in [go, moveTo, moveFollow] { menu.autoenablesItems = false }
        for n in 1...max(count, 1) {
            let title = "Workspace \(n)" + (n == current ? " (current)" : "")
            let assigned = state.virtualWorkspaces.display(for: UInt64(n)) != nil
            let available = n != current && assigned
            go.addItem(item(title, "workspace \(n)", enabled: available))
            moveTo.addItem(item(title, "move-window-to-workspace \(n)", enabled: available))
            moveFollow.addItem(item(title, "move-window-to-workspace \(n) --follow", enabled: available))
        }
        for menu in [go, moveTo, moveFollow] { menu.addItem(.separator()) }
        go.addItem(item("Previous", "workspace prev"))
        go.addItem(item("Next", "workspace next"))
        go.addItem(item("Back and Forth", "workspace-back-and-forth"))
        moveTo.addItem(item("Previous", "move-window-to-workspace prev"))
        moveTo.addItem(item("Next", "move-window-to-workspace next"))
        moveFollow.addItem(item("Previous", "move-window-to-workspace prev --follow"))
        moveFollow.addItem(item("Next", "move-window-to-workspace next --follow"))
        menu.addItem(submenu("Go to Workspace", go))
        menu.addItem(submenu("Move Window to Workspace", moveTo))
        menu.addItem(submenu("Move Window and Follow", moveFollow))
        menu.addItem(.separator())

        menu.addItem(submenu("Focus", directions("focus")))
        menu.addItem(submenu("Move Window", directions("move")))
        menu.addItem(submenu("Join With", directions("join-with")))
        menu.addItem(submenu("Resize", items([
            ("Grow", "resize smart +50"), ("Shrink", "resize smart -50"),
            ("Wider", "resize width +50"), ("Narrower", "resize width -50"),
            ("Taller", "resize height +50"), ("Shorter", "resize height -50"),
        ])))
        menu.addItem(submenu("Layout", items([
            ("Tiles", "layout tiles"), ("Accordion", "layout accordion"), nil,
            ("Dwindle", "workspace-layout dwindle"), ("Master", "workspace-layout master"), ("Scrolling", "workspace-layout scrolling"), nil,
            ("Horizontal", "layout horizontal"), ("Vertical", "layout vertical"),
            ("Follow Longer Side", "layout auto"), nil,
            ("Toggle Floating", "layout floating tiling"),
        ])))
        menu.addItem(item("Fullscreen", "fullscreen"))
        menu.addItem(item("Balance Sizes", "balance-sizes"))
        menu.addItem(item("Flatten Workspace Tree", "flatten-workspace-tree"))
        menu.addItem(.separator())

        menu.addItem(submenu("Display", items([
            ("Focus Left", "focus-monitor left"), ("Focus Down", "focus-monitor down"),
            ("Focus Up", "focus-monitor up"), ("Focus Right", "focus-monitor right"),
            ("Focus Next", "focus-monitor next"), ("Focus Previous", "focus-monitor prev"), nil,
            ("Move Window to Next", "move-window-to-display next"),
            ("Move Window to Previous", "move-window-to-display prev"),
            ("Move Window to Next and Follow", "move-window-to-display next --follow"),
            ("Move Window to Previous and Follow", "move-window-to-display prev --follow"),
        ])))
        let modes = NSMenu()
        let names = state.config.modes.keys.sorted()
        for name in names.filter({ $0 == "main" }) + names.filter({ $0 != "main" }) {
            let it = item(name, "mode \(name)")
            it.state = name == mode ? .on : .off
            modes.addItem(it)
        }
        menu.addItem(submenu("Mode", modes))
        // Bindings no item above runs, such as several commands at once or exec-and-forget.
        let others = bindings.unshown
        if !others.isEmpty {
            let other = NSMenu()
            for binding in others {
                other.addItem(item(binding.commands.joined(separator: "; "), binding.commands, key: binding.combo))
            }
            menu.addItem(submenu("Other Key Bindings", other))
        }
        menu.addItem(.separator())

        menu.addItem(item("Re-tile", "retile"))
        menu.addItem(item("Clear Saved Minimum Sizes", "clear-minimum-sizes"))
        menu.addItem(item("Reload Config", "reload-config"))
        let enabled = item("Enabled", "enable toggle")
        enabled.state = state.enabled ? .on : .off
        menu.addItem(enabled)
        menu.addItem(.separator())
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        updates.target = self
        menu.addItem(updates)
        menu.addItem(NSMenuItem(title: "Quit dinky", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    }

    private func item(_ title: String, _ command: String, enabled: Bool = true) -> NSMenuItem {
        item(title, [command], key: bindings.combo(for: command), enabled: enabled)
    }

    private func item(_ title: String, _ commands: [String], key: KeyCombo?, enabled: Bool = true) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: #selector(runCommand(_:)), keyEquivalent: "")
        it.target = self
        it.representedObject = commands
        it.toolTip = commands.map { "dinky \($0)" }.joined(separator: "\n")
        it.isEnabled = enabled
        if let (equivalent, mask) = key?.menuKey {
            it.keyEquivalent = equivalent
            it.keyEquivalentModifierMask = mask
        }
        return it
    }

    /// A menu of titled commands, nil for a separator.
    private func items(_ entries: [(String, String)?]) -> NSMenu {
        let menu = NSMenu()
        for entry in entries {
            menu.addItem(entry.map { item($0.0, $0.1) } ?? .separator())
        }
        return menu
    }

    private func directions(_ command: String) -> NSMenu {
        items(["left", "down", "up", "right"].map { ($0.capitalized, "\(command) \($0)") })
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.submenu = menu
        return it
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        updater.checkForUpdates(sender)
    }

    @objc private func runCommand(_ sender: NSMenuItem) {
        guard let commands = sender.representedObject as? [String] else { return }
        for command in commands {
            let reply = Dispatcher.run(command)
            if !reply.ok {
                fputs("\(command): \(reply.text)\n", stderr)
                NSSound.beep()
            }
        }
    }
}
