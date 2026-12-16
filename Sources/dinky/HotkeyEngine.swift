import AppKit
import CoreGraphics
import DinkyCommands
import DinkyConfig
import Foundation

struct AppSwitcherTracker {
    private(set) var active = false

    mutating func reset() { active = false }

    mutating func handleKeyDown(keycode: Int64, flags: CGEventFlags) {
        if keycode == 48 {
            if flags.contains(.maskCommand), !flags.contains(.maskControl), !flags.contains(.maskAlternate) { active = true }
        } else if active, keycode == 53 || keycode == 12 || keycode == 4 {
            active = false
        }
    }

    mutating func handleFlagsChanged(flags: CGEventFlags) -> Bool {
        guard active, !flags.contains(.maskCommand) else { return false }
        active = false
        return true
    }
}

/// Key/mouse event tap on its own high-priority run loop so main-thread work never stalls input.
final class HotkeyEngine: @unchecked Sendable {
    private let onCommands: ([String]) -> Void
    private let lock = NSLock()
    private struct Binding {
        let key: KeyBinding
        let prediction: String?
    }
    private var modes: [String: [KeyPress: Binding]] = [:]
    private var sides = ModifierSides()
    private var tapMode = "main"
    private var pendingPredictions = 0
    private var reportedMode = "main"
    private var _enabled = true
    private var frontmostBundleID: String?
    private var frontObserver: NSObjectProtocol?
    private var tap: CFMachPort?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var _onAppSwitcherCommit: (() -> Void)?
    private var _onLeftMouseUp: ((CGPoint) -> Void)?
    // Shared by the event tap and main-thread tile drag recognition. Both Space
    // movers tag their mouse events; System Events sends the keys separately.
    private static let spaceDragTag: Int64 = 0x44494E4B44524147 // DINKDRAG
    private let now: () -> ContinuousClock.Instant
    private let gesture: SpaceDragGesture.Gate
    private var spaceDragDeadline: ContinuousClock.Instant?
    private var spaceDragHeldLocked: Bool {
        // The in-app hold also covers a delayed or missed tagged down. The
        // deadline covers the standalone mover and transit of the posted up.
        if gesture.held { return true }
        guard let spaceDragDeadline else { return false }
        return now() < spaceDragDeadline
    }
    var spaceDragHeld: Bool { lock.withLock { spaceDragHeldLocked } }

    var isTapOperational: Bool {
        guard let port = lock.withLock({ tap }) else { return false }
        return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
    }

    private var switcher = AppSwitcherTracker()

    var currentMode: String { lock.withLock { reportedMode } }
    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }
    var onModeChange: ((_ mode: String, _ previous: String) -> Void)?
    var onAppSwitcherCommit: (() -> Void)? {
        get { lock.withLock { _onAppSwitcherCommit } }
        set { lock.withLock { _onAppSwitcherCommit = newValue } }
    }
    var onLeftMouseUp: ((CGPoint) -> Void)? {
        get { lock.withLock { _onLeftMouseUp } }
        set { lock.withLock { _onLeftMouseUp = newValue } }
    }

    /// `onCommands` is called on the main queue with the binding's commands, in order.
    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         gesture: SpaceDragGesture.Gate = SpaceDragGesture.gate,
         onCommands: @escaping ([String]) -> Void) {
        self.now = now
        self.gesture = gesture
        self.onCommands = onCommands
        frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        frontObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.lock.withLock { self?.frontmostBundleID = app?.bundleIdentifier }
        }
    }

    deinit {
        if let frontObserver { NSWorkspace.shared.notificationCenter.removeObserver(frontObserver) }
    }

    /// Replaces all bindings and goes back to `main`.
    func load(modes: [String: Mode], sides: ModifierSides) {
        let compiled = modes.mapValues { mode in
            Dictionary(uniqueKeysWithValues: mode.bindings.map { combo, key in
                let prediction = Self.prediction(for: key, modes: modes)
                return (KeyPress(combo), Binding(key: key, prediction: prediction))
            })
        }
        let previous: String? = lock.withLock {
            self.sides = sides
            self.modes = compiled
            return setReportedModeLocked("main")
        }
        if let previous { onModeChange?("main", previous) }
    }

    // Compile off the tap thread. After a potentially deferred move only
    // the dispatcher knows when the remaining mode changes take effect.
    private static func prediction(for binding: KeyBinding, modes: [String: Mode]) -> String? {
        var next: String?
        for line in binding.commands {
            switch try? Command.parse(line) {
            case .moveWindowToWorkspace, .targetWindow(_, .moveWindowToWorkspace): return next
            case .mode(let name) where modes[name] != nil: next = name
            default: continue
            }
        }
        return next
    }

    func setMode(_ name: String) {
        let (exists, previous): (Bool, String?) = lock.withLock {
            guard modes[name] != nil else { return (false, nil) }
            return (true, setReportedModeLocked(name))
        }
        guard exists else {
            fputs("hotkeys: unknown mode '\(name)', staying in '\(currentMode)'\n", stderr)
            return
        }
        if let previous { onModeChange?(name, previous) }
    }

    private func setReportedModeLocked(_ name: String) -> String? {
        if pendingPredictions == 0 { tapMode = name }
        guard name != reportedMode else { return nil }
        let old = reportedMode
        reportedMode = name
        return old
    }

    /// Creates the tap on a dedicated high-priority run loop, unless it exists. False if it could not
    /// (Accessibility missing); the caller reports that, since it tries again.
    func start() -> Bool {
        if lock.withLock({ tap != nil }) { return true }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: hotkeyCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            self?.lock.withLock { self?.tapRunLoop = CFRunLoopGetCurrent() }
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "dinky.hotkeys"
        thread.qualityOfService = .userInteractive
        lock.withLock {
            self.tap = tap
            self.tapThread = thread
            self.frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        thread.start()
        ready.wait()
        return true
    }

    /// Removes the tap and ends its thread, so the next `start` creates a fresh one. A tap made under access
    /// that has since been lost does not come back by itself.
    func stop() {
        let (tap, loop): (CFMachPort?, CFRunLoop?) = lock.withLock {
            defer { (self.tap, tapThread, tapRunLoop) = (nil, nil, nil) }
            return (self.tap, tapRunLoop)
        }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        if let loop { CFRunLoopStop(loop) }
        switcher.reset()
    }

    func match(_ press: KeyPress) -> (commands: [String], predicted: Bool)? {
        lock.withLock { matchLocked(press) }
    }

    /// Reads `sides` and matches against `modes` under a single lock so a concurrent `load()` cannot split them.
    func match(_ event: CGEvent) -> (commands: [String], predicted: Bool)? {
        lock.withLock {
            guard let press = KeyPress(event, sides: sides) else { return nil }
            if press.modifiers == .ctrl,
               press.code == KeyCombo.keyCodes["left"] || press.code == KeyCombo.keyCodes["right"],
               spaceDragHeldLocked || gesture.isolatingShortcut {
                return nil
            }
            return matchLocked(press)
        }
    }

    private func matchLocked(_ press: KeyPress) -> (commands: [String], predicted: Bool)? {
        guard _enabled, let binding = modes[tapMode]?[press],
              binding.key.applies(to: frontmostBundleID) else { return nil }
        if let next = binding.prediction {
            tapMode = next
            pendingPredictions += 1
            return (binding.key.commands, true)
        }
        return (binding.key.commands, false)
    }

    func dispatch(_ commands: [String], predicted: Bool) {
        onCommands(commands)
        guard predicted else { return }
        lock.withLock {
            pendingPredictions = max(0, pendingPredictions - 1)
            if pendingPredictions == 0 { tapMode = reportedMode }
        }
    }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            gesture.cancel()
            switcher.reset()
            if let tap = lock.withLock({ self.tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if type == .flagsChanged {
            if switcher.handleFlagsChanged(flags: event.flags) { onAppSwitcherCommit?() }
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseDown {
            let tagged = event.getIntegerValueField(.eventSourceUserData) == Self.spaceDragTag
            // Bound a lost release beyond both movers' ~4s hold budgets.
            if tagged {
                lock.withLock { spaceDragDeadline = now() + .seconds(6) }
            } else {
                gesture.cancel()
            }
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseUp {
            // Only a tagged up ends isolation. A real click can interleave
            // with the worker unwinding or the standalone mover's shortcut.
            if event.getIntegerValueField(.eventSourceUserData) == Self.spaceDragTag {
                lock.withLock { spaceDragDeadline = nil }
            } else if !spaceDragHeld {
                switcher.reset()
                onLeftMouseUp?(event.location)
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        if let matched = match(event) {
            DispatchQueue.main.async { self.dispatch(matched.commands, predicted: matched.predicted) }
            return nil
        }
        switcher.handleKeyDown(keycode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags)
        return Unmanaged.passUnretained(event)
    }
}

private func hotkeyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                            refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotkeyEngine>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
}
