import AppKit
import DinkyCommands
import DinkyConfig

// Window classification for the coordinator: the AX window kind, its fullscreen button and the config's `[[rules]]`.

/// A real settling interval, independent of how many window events arrive during the opening animation.
final class ClassificationSettlement {
    let deadline: TimeInterval
    /// An explicit layout command while AX is settling takes precedence over the eventual default or rule.
    var floating: Bool?
    init(now: TimeInterval) { deadline = now + 1 }
    func isWaiting(at now: TimeInterval) -> Bool { now < deadline }
}

extension Coordinator {
    /// Classify only once AX is usable or its settling interval expires. Rules run only on the final snapshot.
    func classify(_ window: Window) -> (floating: Bool, runsRules: Bool)? {
        let needsTitle = config.rules.contains { $0.match.title != nil }
            || (config.borders.enabled && config.borders.rules.contains { $0.match.title != nil })
        var attributes = [kAXSubroleAttribute, "AXIdentifier"]
        if needsTitle { attributes.append(kAXTitleAttribute) }

        let snapshot: (element: AXUIElement, subrole: String?, identifier: String?, title: String, resizable: Bool)? =
            applier.withElement(pid: window.pid, id: window.id) { element in
                let (values, error) = axMultipleAttributes(element, attributes)
                guard error == .success else { return (nil, error) }
                var resizable: DarwinBoolean = false
                let settableError = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &resizable)
                if settableError == .invalidUIElement { return (nil, settableError) }
                let identifier = (values[1] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let title = needsTitle ? (values[2] as? String ?? "") : ""
                return ((element, values[0] as? String, identifier, title, resizable.boolValue), .success)
            } ?? nil

        guard let snapshot else {
            return awaitClassification(window.id, unsettled: true) ? nil : (true, false)
        }
        let kind = windowKind(subrole: snapshot.subrole) ?? .panel
        // Standard windows can briefly refuse resizing while opening. Known dialogs and panels need no wait.
        if awaitClassification(window.id, unsettled: snapshot.subrole == nil || (kind == .normal && !snapshot.resizable)) { return nil }
        return classify(window, kind: kind, resizable: snapshot.resizable, title: snapshot.title, identifier: snapshot.identifier,
                        lacksFullscreen: lacksFullscreen(snapshot.element, bundleID: window.bundleID))
    }

    /// One deadline and one retry chain per window, shared by missing AX and incomplete AX facts.
    func awaitClassification(_ id: UInt32, unsettled: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard unsettled else {
            settlements[id] = nil
            return false
        }
        let settlement: ClassificationSettlement
        if let pending = settlements[id] {
            settlement = pending
        } else {
            settlement = ClassificationSettlement(now: now)
            settlements[id] = settlement
            retryClassification(id, settlement: settlement)
        }
        guard settlement.isWaiting(at: now) else {
            settlements[id] = nil
            return false
        }
        return true
    }

    private func retryClassification(_ id: UInt32, settlement: ClassificationSettlement) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak settlement] in
            guard let self, let settlement, settlements[id] === settlement,
                  let window = model.windows[id] else { return }
            track(window)
            flush()
            if settlements[id] === settlement, settlement.isWaiting(at: ProcessInfo.processInfo.systemUptime) {
                retryClassification(id, settlement: settlement)
            }
        }
    }

    /// Applies the AX facts read above. Keep command scheduling separate from execution: a window must be
    /// placed before its workspace commands run. The fullscreen heuristic stays lazy and cannot override rules.
    func classify(_ window: Window, kind: WindowKind, resizable: Bool, title: String, identifier: String?,
                  lacksFullscreen: @autoclosure () -> Bool,
                  enqueue: ((Command, UInt32) -> Void)? = nil) -> (floating: Bool, runsRules: Bool) {
        windowFacts.record(window, facts: WindowFacts(title: title, kind: kind, identifier: identifier))
        // `layout floating` and `layout tiling` decide here, the last one wins. Other rule commands, such as
        // move-window-to-workspace, run for this window once it is placed.
        let appOnFocusedWorkspace = config.rules.contains(where: \.unlessOnFocusedWorkspace)
            && hasSiblingOnFocusedWorkspace(of: window)
        var floats: Bool?
        var runsRules = false
        for command in config.commands(for: window, kind: kind, title: title, identifier: identifier,
                                       appOnFocusedWorkspace: appOnFocusedWorkspace) {
            switch command {
            case .layout([.floating]): floats = true
            case .layout([.tiling]): floats = false
            default:
                runsRules = true
                let token = command.movesWindow(window.id) ? beginRuleMove(for: window.id) : nil
                if let enqueue {
                    enqueue(command, window.id)
                } else {
                    let id = window.id
                    enqueueWindowRule(command, id) { [weak self] in
                        if let token { self?.finishRuleMove(token, for: id) }
                    }
                }
            }
        }
        let floating = kind != .normal || !resizable
            || (floats ?? (config.floatWindowsWithoutFullscreen && lacksFullscreen()))
        return (floating, runsRules)
    }

    private func beginRuleMove(for id: UInt32) -> UInt64 {
        nextRuleMoveToken &+= 1
        let token = nextRuleMoveToken
        pendingRuleMoves[id, default: []].insert(token)
        return token
    }

    func finishRuleMove(_ token: UInt64, for id: UInt32) {
        guard var tokens = pendingRuleMoves[id], tokens.remove(token) != nil else { return }
        pendingRuleMoves[id] = tokens.isEmpty ? nil : tokens
    }

    /// Whether the window's app already has another placed, visible normal window on the focused workspace.
    func hasSiblingOnFocusedWorkspace(of window: Window) -> Bool {
        guard let space = focusedSpace(for: window) else { return false }
        return model.windows.values.contains { other in
            guard other.id != window.id, isSameApp(other, window),
                  other.isNormal, !other.isMinimized,
                  !isParked(other.id),
                  let placement = placements[other.id],
                  !adopting.contains(other.id),
                  pendingRuleMoves[other.id] == nil else { return false }
            if let virtualWorkspaces {
                return virtualWorkspaces.key(for: other.identity) == space
            }
            return (placement.space ?? other.spaceID) == space
        }
    }

    private func focusedSpace(for window: Window) -> UInt64? {
        if let virtualWorkspaces {
            let display: Display?
            if let uuid = adoptTargets[window.id] ?? (lastFocused == window.id ? displayBeforeFocus : nil),
               let chosen = displays.displays.first(where: { $0.uuid == uuid }) {
                display = chosen
            } else if displays.displays.count == 1 {
                display = displays.displays[0]
            } else if let chosen = displays.displays.first(where: { $0.uuid == displays.focusOverride }) {
                display = chosen
            } else if lastFocused != 0, lastFocused != window.id, !isParked(lastFocused),
                      let lastWindow = model.windows[lastFocused],
                      let lastKey = virtualWorkspaces.key(for: lastWindow.identity),
                      let lastDisplay = virtualWorkspaces.display(for: lastKey) {
                display = lastDisplay
            } else {
                display = displays.focusedDisplay(window: lastFocused == window.id ? nil : lastFocused)
            }
            return display.flatMap { virtualWorkspaces.current(on: $0) }
        }
        let space: UInt64?
        if let uuid = adoptTargets[window.id] ?? (lastFocused == window.id ? displayBeforeFocus : nil),
           let display = displays.displays.first(where: { $0.uuid == uuid }) {
            space = display.currentSpaceID
        } else if displays.displays.count == 1 {
            space = displays.displays[0].currentSpaceID
        } else if let chosen = displays.displays.first(where: { $0.uuid == displays.focusOverride }) {
            space = chosen.currentSpaceID
        } else if lastFocused != 0, lastFocused != window.id,
                  let lastSpace = model.windows[lastFocused]?.spaceID,
                  let display = displays.display(containingSpace: lastSpace) {
            space = display.currentSpaceID
        } else {
            space = displays.focusedDisplay(window: lastFocused == window.id ? nil : lastFocused)?.currentSpaceID
        }
        return space.flatMap { $0 != 0 ? $0 : nil }
    }
}

private func isSameApp(_ a: Window, _ b: Window) -> Bool {
    if let idA = a.bundleID, let idB = b.bundleID { return idA == idB }
    return a.bundleID == nil && b.bundleID == nil && a.pid == b.pid
}

private extension Command {
    /// Whether this command moves `id` off its current workspace or display.
    func movesWindow(_ id: UInt32) -> Bool {
        switch self {
        case .moveWindowToWorkspace, .moveWindowToDisplay: true
        case .targetWindow(let target, let command): target == id && command.movesWindow(id)
        default: false
        }
    }
}

func enqueueRule(_ command: Command, _ window: UInt32, onComplete: @escaping () -> Void = {}) {
    DispatchQueue.main.async {
        defer { onComplete() }
        let reply = Dispatcher.run(command, window: window)
        if !reply.ok { fputs("rule: \(reply.text)\n", stderr) }
    }
}

/// AeroSpace's heuristic: a standard window whose fullscreen button is missing or disabled was not made to be
/// big, such as Finder's copy progress, About This Mac or Calculator. Apps that can hide their title bar, and
/// Chrome, whose torn-off tab enables its button a moment late, are left to tile.
private func lacksFullscreen(_ element: AXUIElement, bundleID: String?) -> Bool {
    if let bundleID, titleBarOptional.contains(bundleID) { return false }
    let fullscreen = buttonEnabled(element, kAXFullScreenButtonAttribute)
    // Ghostty with its title bar hidden has no close button either.
    if bundleID == "com.mitchellh.ghostty" { return !fullscreen && buttonEnabled(element, kAXCloseButtonAttribute) }
    return !fullscreen
}

private let titleBarOptional: Set<String> = [
    "com.google.Chrome", "com.apple.ActivityMonitor", "org.gimp.gimp-2.10", "com.valvesoftware.steam.helper",
    "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "com.googlecode.iterm2",
    "org.qutebrowser.qutebrowser", "org.gnu.Emacs", "com.microsoft.VSCode", "com.vscodium",
]

private func buttonEnabled(_ element: AXUIElement, _ attribute: String) -> Bool {
    var button: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &button) == .success,
          let button, CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
    // The timeout is per element, and the button's would otherwise be the 6 s default, on the main thread.
    let buttonElement = button as! AXUIElement
    AXUIElementSetMessagingTimeout(buttonElement, FrameApplier.timeout)
    var enabled: CFTypeRef?
    AXUIElementCopyAttributeValue(buttonElement, kAXEnabledAttribute as CFString, &enabled)
    return enabled as? Bool == true
}

extension Config {
    /// The commands of every rule that matches, in order. Commands that do not parse are skipped.
    func commands(for window: Window, kind: WindowKind, title: String, identifier: String?,
                  appOnFocusedWorkspace: Bool = false) -> [Command] {
        rules.filter { rule in
            !(rule.unlessOnFocusedWorkspace && appOnFocusedWorkspace)
                && rule.match.matches(appId: window.bundleID, appName: window.appName, title: title, kind: kind, windowIdentifier: identifier)
        }
        .flatMap { $0.run.compactMap { try? Command.parse($0) } }
    }
}
