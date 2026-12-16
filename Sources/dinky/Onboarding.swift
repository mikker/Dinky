import AppKit
import ServiceManagement

// First-run flow: waits for Accessibility (on macOS 27.3, System & App Protection Override for all apps), which
// dinky needs to move windows and to install its event taps; the app comes back to it if that access is lost.
final class Onboarding: NSObject {
    private var window: NSWindow?
    private var timer: Timer?
    private var onTrusted: () -> Void = {}
    private var shownAccess: AccessLevel?

    // Calls `onTrusted` once dinky has the access it needs, right away if it already has.
    func run(onTrusted: @escaping () -> Void) {
        self.onTrusted = onTrusted
        waitForAccess { [weak self] in self?.trusted() }
    }

    private func trusted() {
        onTrusted()
        close()
    }

    // MARK: Accessibility

    /// Shows the access step until dinky has access to all apps, then calls `done`; right away if it has.
    /// Polls once a second: granting needs no relaunch, and the step follows the access as it changes.
    func waitForAccess(_ done: @escaping () -> Void) {
        timer?.invalidate()
        timer = nil
        shownAccess = nil
        if accessGranted() { return done() }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.accessGranted() else { return }
            self.timer?.invalidate()
            self.timer = nil
            self.shownAccess = nil
            done()
        }
    }

    /// Brings the access step back while waiting for access, after its window was closed.
    func showAccessAgain() {
        guard timer != nil else { return }
        shownAccess = nil
        _ = accessGranted(front: true)
    }

    /// Whether dinky has access to all apps. If not, shows the step for the access it has. A change while
    /// the step is on screen only updates it, unless `front`: the user is in System Settings mid-change.
    private func accessGranted(front: Bool = false) -> Bool {
        let level = Access.current()
        guard level != .allApps else { return true }
        if level != shownAccess {
            shownAccess = level
            let step = AccessStep.for(level, os: ProcessInfo.processInfo.operatingSystemVersion)
            show(title: step.title, text: step.text, buttons: [button(step.button, #selector(openAccessibility))],
                 inPlace: !front)
        }
        return false
    }

    @objc private func openAccessibility() {
        // On macOS 27.3 this opens System & App Protection Override.
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // MARK: Window

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    /// Whether showing a step activates dinky and orders its window front: always when the window isn't on
    /// screen yet; when it is, unless the step only updates `inPlace`.
    static func bringsFront(windowVisible: Bool, inPlace: Bool) -> Bool {
        !windowVisible || !inPlace
    }

    private func show(title: String, text: String, buttons: [NSButton], inPlace: Bool = false) {
        let heading = NSTextField(labelWithString: title)
        heading.font = .boldSystemFont(ofSize: 15)
        let body = NSTextField(wrappingLabelWithString: text)
        body.preferredMaxLayoutWidth = 380
        body.widthAnchor.constraint(equalToConstant: 380).isActive = true
        buttons.first?.keyEquivalent = "\r"
        let row = NSStackView(views: buttons)
        let stack = NSStackView(views: [heading, body, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        if window == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "dinky"
            w.isReleasedWhenClosed = false
            window = w
        }
        let front = Onboarding.bringsFront(windowVisible: window?.isVisible == true, inPlace: inPlace)
        window?.contentView = stack
        window?.setContentSize(NSSize(width: 420, height: stack.fittingSize.height))
        guard front else { return }
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
        window = nil
    }
}

// Registers or unregisters dinky as a login item to match `start-at-login`. Only for the app bundle:
// a bare binary run from a shell is not a login item.
func applyStartAtLogin(_ wanted: Bool) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let service = SMAppService.mainApp
    do {
        if wanted, service.status != .enabled { try service.register() }
        if !wanted, service.status == .enabled { try service.unregister() }
    } catch {
        fputs("login item: \(error)\n", stderr)
    }
}
