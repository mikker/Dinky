import AppKit

// Whether Mission Control, App Exposé or Show Desktop is showing. On macOS 27 WindowManager draws them:
// it orders in a display-sized window at level 19 on entry and hides it on exit, which the window model
// sees like any other window. Layout writes, activation following and Space switches stand down while it is up.
final class MissionControl {
    static let shared = MissionControl()

    private let clock: () -> UInt64
    private let screenSizes: () -> [CGSize]
    private(set) var active = false
    private(set) var generation: UInt64 = 0
    private var lastExitedAt: UInt64?
    private var observers: [(Bool) -> Void] = []

    init(clock: @escaping () -> UInt64 = uptime,
         screenSizes: @escaping () -> [CGSize] = { NSScreen.screens.map { $0.frame.size } }) {
        self.clock = clock
        self.screenSizes = screenSizes
    }

    func observe(_ handler: @escaping (Bool) -> Void) {
        observers.append(handler)
    }

    // WindowServer takes ~20 ms after the level-19 overview window hides to re-register indirect gesture targets.
    func isTransitioning(settleWindow: UInt64) -> Bool {
        if active { return true }
        let now = clock()
        guard let exited = lastExitedAt, now >= exited else { return false }
        return now - exited < settleWindow
    }

    /// Called with the window model after each of its events. True if `active` changed.
    func update(from model: WindowModel) -> Bool {
        let screens = screenSizes()
        let showing = model.windows.values.contains { window in
            window.bundleID == "com.apple.WindowManager" && window.level == 19 && window.isOrderedIn
                && screens.contains { abs($0.width - window.frame.width) < 2 && abs($0.height - window.frame.height) < 2 }
        }
        guard showing != active else { return false }
        active = showing
        generation &+= 1
        if !showing { lastExitedAt = clock() }
        observers.forEach { $0(showing) }
        return true
    }
}
