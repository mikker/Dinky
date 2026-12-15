import AppKit
import DinkyLayout

// Glides windows to their tiles. Each window rides a spring from where it is to its tile, stepped on every frame
// of the main display and written through the applier's per-app queues without readback. Once a tree's windows
// have arrived, its pass finishes as an unanimated one would: the full write with readback, retry and raises.
// A new pass mid-flight retargets the springs, so windows curve to their new tiles instead of restarting.
// Main thread only.
final class Animator: NSObject {
    private struct Entry {
        var animation: FrameAnimation
        let pid: pid_t
        var key: UInt64
        var lastFrame: CGRect?
    }

    private let applier: FrameApplier
    private var entries: [WindowID: Entry] = [:]
    /// By tree, the rest of its latest pass, run once its windows have arrived.
    private var finishes: [UInt64: () -> Void] = [:]
    private var link: CADisplayLink?
    private var clock = AnimationClock()
    /// When a frame was last stepped, on the wall clock, so a display link that stopped firing is noticed.
    private var lastStepAt = CACurrentMediaTime()
    private var watchdog: Timer?
    private var spring = Spring(response: 0.15, damping: 0.9)
    private var timeout = 1.0
    /// Where windows came to rest the last time they were written unanimated, by the frame they were asked for.
    /// An app that snaps to a grid (Terminal) or keeps a minimum size never reaches its tile exactly, and
    /// must not be sent gliding towards it on every pass.
    private var landed: [WindowID: (asked: CGRect, got: CGRect)] = [:]
    /// Called with the windows that just arrived.
    var onArrive: ([WindowID]) -> Void = { _ in }

    init(applier: FrameApplier) {
        self.applier = applier
        super.init()
        applier.animator = self
        // The link is made for one screen; with that screen gone it never fires again.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in self?.screensChanged() }
    }

    /// How long a window takes to arrive, roughly.
    func setDuration(ms: Int) {
        let response = Double(ms) / 1000
        spring = Spring(response: response, damping: 0.9)
        timeout = max(1, 4 * response)
    }

    /// Whether dinky is moving the window right now, so its frame changes are not the user's.
    func isAnimating(_ id: WindowID) -> Bool { entries[id] != nil }

    /// The windows moving now.
    var animating: [WindowID] { Array(entries.keys) }

    /// Move the tree's windows from `starts` to `targets`, then run `finish`. Windows already there, or with
    /// no start, are left to `finish`; with none left to move, it runs at once. With nothing moving before, the
    /// first step is written at once.
    func animate(_ key: UInt64, from starts: [WindowID: CGRect], to targets: [WindowID: CGRect],
                 pids: [WindowID: pid_t], then finish: @escaping () -> Void) {
        let wasMoving = !entries.isEmpty
        for (id, entry) in entries where entry.key == key && targets[id] == nil { entries[id] = nil }
        for (id, target) in targets {
            if entries[id] != nil {
                entries[id]!.animation.retarget(target)
                entries[id]!.key = key
            } else if let start = starts[id], let pid = pids[id], !isResting(id, at: start, for: target) {
                entries[id] = Entry(animation: FrameAnimation(from: start, to: target), pid: pid, key: key)
            }
        }
        finishes[key] = finish
        finishArrived()
        if !wasMoving, !entries.isEmpty, let screen {
            step(dt: clock.advance(to: CACurrentMediaTime(), firstStep: screen.minimumRefreshInterval))
        }
        if !entries.isEmpty { run() }
    }

    /// Whether a window at `start` is as close to `target` as it gets: on it, or where it came to rest when last asked for it.
    func isResting(_ id: WindowID, at start: CGRect, for target: CGRect) -> Bool {
        if start.isClose(to: target, within: 1) { return true }
        guard let landed = landed[id], landed.asked == target else { return false }
        return start.isClose(to: landed.got, within: 1)
    }

    /// Note where written windows came to rest.
    func noteLanded(_ results: [FrameResult]) {
        for result in results { landed[result.job.id] = result.got.map { (result.job.frame, $0) } }
    }

    /// Forgets a window that is gone, so a new window given its id starts fresh.
    func forget(_ id: WindowID) {
        entries[id] = nil
        landed[id] = nil
    }

    /// Stops every animation where it is. Nothing is finished.
    func cancel() {
        entries = [:]
        finishes = [:]
        link?.isPaused = true
        clock = AnimationClock()
        watchdog?.invalidate()
        watchdog = nil
    }

    private var screen: NSScreen? { NSScreen.main ?? NSScreen.screens.first }

    private func run() {
        if link == nil {
            link = screen?.displayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
        }
        link?.isPaused = false
        lastStepAt = CACurrentMediaTime()
        if watchdog == nil {
            watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkStalled() }
        }
    }

    /// Drops the link, so the next pass makes one for the screen that is main now, and carries on with a pass in flight.
    private func screensChanged() {
        dropLink()
        if !entries.isEmpty { run() }
    }

    /// A link that has not fired for a while (its screen went away without a screen change reaching us) would
    /// leave windows mid-glide for good: put them on their tiles now and start over with a new link next time.
    private func checkStalled() {
        guard !entries.isEmpty, CACurrentMediaTime() - lastStepAt > 2 else { return }
        dropLink()
        step(dt: timeout)
    }

    private func dropLink() {
        link?.invalidate()
        link = nil
        clock = AnimationClock()
    }

    @objc private func tick(_ link: CADisplayLink) {
        step(dt: clock.advance(to: link.timestamp, firstStep: link.duration))
    }

    /// Advances every window by `dt` seconds and writes the frames; `dt` of `timeout` or more lands them all.
    private func step(dt: Double) {
        lastStepAt = CACurrentMediaTime()
        var jobs: [FrameJob] = [], arrived: [WindowID] = []
        for (id, entry) in entries {
            let done = entries[id]!.animation.step(spring, dt: dt, timeout: timeout)
            let frame = entries[id]!.animation.frame
            if frame != entry.lastFrame {
                entries[id]?.lastFrame = frame
                jobs.append(FrameJob(pid: entry.pid, id: id, frame: frame))
            }
            if done { entries[id] = nil; arrived.append(id) }
        }
        if !jobs.isEmpty { applier.step(jobs) }
        if !arrived.isEmpty { onArrive(arrived) }
        finishArrived()
        if entries.isEmpty {
            link?.isPaused = true
            clock = AnimationClock()
            watchdog?.invalidate()
            watchdog = nil
        }
    }

    /// Finish every tree none of whose windows is still moving.
    private func finishArrived() {
        let moving = Set(entries.values.map(\.key))
        for (key, finish) in finishes where !moving.contains(key) {
            finishes[key] = nil
            finish()
        }
    }
}
