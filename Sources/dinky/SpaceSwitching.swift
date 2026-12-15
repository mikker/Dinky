import AppKit
import DinkyPrivate

// Switching a display's Space with mimi's swipe. Shared by the app, the dispatcher and the activation follower.

/// Nanoseconds since boot, not counting sleep.
func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// The time of day to the millisecond, to prefix log lines whose timing matters.
func stamp() -> String {
    var ts = timespec()
    clock_gettime(CLOCK_REALTIME, &ts)
    var local = tm()
    localtime_r(&ts.tv_sec, &local)
    let h = Int(local.tm_hour), m = Int(local.tm_min), s = Int(local.tm_sec)
    let ms = Int(ts.tv_nsec / 1_000_000)
    let bytes: [UInt8] = [
        48 &+ UInt8(h / 10), 48 &+ UInt8(h % 10), 58,
        48 &+ UInt8(m / 10), 48 &+ UInt8(m % 10), 58,
        48 &+ UInt8(s / 10), 48 &+ UInt8(s % 10), 46,
        48 &+ UInt8(ms / 100), 48 &+ UInt8((ms / 10) % 10), 48 &+ UInt8(ms % 10),
    ]
    return String(decoding: bytes, as: UTF8.self)
}

/// Swipes the display to one of its Spaces, full-screen ones included. False if it is already there.
/// Returns once the swipe is posted; `SpaceSwitcher` confirms it and coalesces rapid requests. `landed` runs
/// once the display is on the Space, unless a newer request replaced this one first.
@discardableResult
func switchSpace(toSpaceID target: UInt64, on display: Display, landed: (() -> Void)? = nil) -> Bool {
    SpaceSwitcher.shared.request(target, on: display.uuid, landed: landed)
}

/// The Space the display is on, or is switching to while a switch is in flight.
func targetSpaceID(on display: Display) -> UInt64 {
    SpaceSwitcher.shared.destination(on: display.uuid) ?? display.currentSpaceID
}

// Caches the Dock PID so polling does not hit LaunchServices on every tick.
// Verified with kill(pid, 0) (~0.5 us); Dock.app is LSUIElement so NSWorkspace exit/launch notices do not fire for it.
final class DockPIDCache: @unchecked Sendable {
    static let shared = DockPIDCache()
    private let lock = NSLock()
    private let isAlive: (pid_t) -> Bool
    private let lookup: () -> pid_t?
    private var pid: pid_t?

    init(isAlive: @escaping (pid_t) -> Bool = { kill($0, 0) == 0 || errno == EPERM },
         lookup: @escaping () -> pid_t? = {
             NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
         }) {
        self.isAlive = isAlive
        self.lookup = lookup
    }

    func current() -> pid_t? {
        if let cached = lock.withLock({ pid }), isAlive(cached) { return cached }
        let found = lookup()
        lock.withLock { pid = found }
        return found
    }
}

// Native movement is not cancellable. Keep its ownership until WindowServer acknowledges the posted
// destination or the stall deadline expires. New requests only replace the queued target.
final class SpaceSwitcher {
    static let shared = SpaceSwitcher()

    private struct Request {
        let target: UInt64
        var origin: UInt64
        let landed: (() -> Void)?
        let failed: (() -> Void)?
        var startedAt: UInt64
    }

    private struct Pending {
        let destination: UInt64
        let postedAt: UInt64
        var lastObserved: UInt64
        var lastProgressAt: UInt64
        let dockProcess: pid_t?
    }

    private struct Flight {
        var request: Request?
        var pending: Pending?
    }

    private let currentSpace: (String) -> UInt64
    private let dockProcess: () -> pid_t?
    private let spaceIDs: (String) -> [UInt64]
    private let swipe: (Int32, Int32, String) -> Bool
    private let clock: () -> UInt64
    private let overviewActive: () -> Bool
    private let pollAutomatically: Bool
    private let batchMovement: Bool
    private var flights: [String: Flight] = [:]
    private var timer: Timer?
    private var observingEvents = false
    // Cursor warping pumps the run loop. Neither polls nor reentrant requests may post inside a post.
    private var posting = false
    // Preserve the old two-second give-up budget, without treating it as native cancellation.
    private let requestTimeout: UInt64 = 2_000_000_000
    // Abandon a stalled swipe after 5 s without Space movement (10 s hard cap) rather than locking out switching.
    private let abandonTimeout: UInt64 = 5_000_000_000
    private let maxPendingDuration: UInt64 = 10_000_000_000

    /// Starts and retargets logical requests; intermediate native steps do not announce new targets.
    var onTarget: ((String, UInt64) -> Void)?
    /// Logical completion, including give-up and abandonment.
    var onSettled: ((String) -> Void)?

    init(currentSpace: @escaping (String) -> UInt64 = { dinky_current_space_id($0 as CFString) },
         spaceIDs: @escaping (String) -> [UInt64] = { uuid in
             dinky_display_space_ids(uuid as CFString).map(\.uint64Value)
         },
         swipe: @escaping (Int32, Int32, String) -> Bool = { from, to, uuid in
             noteOwnSwitch()
             return dinky_switch_to_space_index(from, to, uuid as CFString)
         },
         clock: @escaping () -> UInt64 = uptime, pollAutomatically: Bool = true,
         batchMovement: Bool = dinky_can_batch_space_swipes(),
         dockProcess: @escaping () -> pid_t? = { DockPIDCache.shared.current() },
         overviewActive: @escaping () -> Bool = { MissionControl.shared.isTransitioning(settleWindow: 100_000_000) }) {
        self.currentSpace = currentSpace
        self.dockProcess = dockProcess
        self.spaceIDs = spaceIDs
        self.swipe = swipe
        self.clock = clock
        self.overviewActive = overviewActive
        self.pollAutomatically = pollAutomatically
        self.batchMovement = batchMovement
    }

    /// The logical target; nil after give-up so workspace hooks can settle the failed request.
    func target(on uuid: String) -> UInt64? { flights[uuid]?.request?.target }

    /// Where the display is still headed, including a late native landing after logical give-up.
    /// Command resolution must not mistake the currently observed Space for a settled destination.
    func destination(on uuid: String) -> UInt64? { target(on: uuid) ?? flights[uuid]?.pending?.destination }

    /// Includes unacknowledged native movement whose logical request has timed out.
    var switching: Bool { movingWindow || !flights.isEmpty }
    private(set) var movingWindow = false

    func beginMove() -> Bool {
        guard !switching, !posting, !overviewActive() else { return false }
        movingWindow = true
        return true
    }

    func endMove() { movingWindow = false }

    // The return swipe owns its request through settlement. A normal landed callback
    // alone can disappear on failure, leaving a CLI connection open indefinitely.
    func settleMove(_ target: UInt64, on uuid: String, completion: @escaping (Bool) -> Void) {
        guard movingWindow, flights.isEmpty else { return completion(false) }
        if currentSpace(uuid) == target { return completion(true) }
        if !start(target, on: uuid, landed: { completion(true) }, failed: { completion(false) }) {
            completion(currentSpace(uuid) == target)
        }
    }

    private func shouldAbandon(_ pending: Pending, now: UInt64) -> Bool {
        now - pending.lastProgressAt > abandonTimeout
            || now - pending.postedAt > maxPendingDuration
    }

    func request(_ target: UInt64, on uuid: String, landed: (() -> Void)? = nil) -> Bool {
        guard !movingWindow else { return false }
        return start(target, on: uuid, landed: landed, failed: nil)
    }

    private func start(_ target: UInt64, on uuid: String, landed: (() -> Void)?, failed: (() -> Void)?) -> Bool {
        let previous = flights[uuid]?.request?.target
        let observed = currentSpace(uuid)
        if flights[uuid] == nil {
            guard observed != target else { return false }
            flights[uuid] = Flight()
        }
        flights[uuid]!.request = Request(target: target, origin: observed, landed: landed, failed: failed, startedAt: clock())
        if previous != target { onTarget?(uuid, target) }
        if !posting, flights[uuid]?.pending == nil { post(on: uuid) }
        startPolling()
        return true
    }

    private func post(on uuid: String) {
        guard !overviewActive(), var flight = flights[uuid], flight.pending == nil, let request = flight.request else { return }
        let spaces = spaceIDs(uuid)
        let current = currentSpace(uuid)
        guard let from = spaces.firstIndex(of: current), let target = spaces.firstIndex(of: request.target) else {
            return finish(uuid, "switch: Space \(request.target) is not on display \(uuid)")
        }
        guard from != target else { return finish(uuid, "switch: display \(uuid) reached Space \(current)", landed: true) }
        // Augmented gestures retain their fast, final-only redraw. Legacy gestures acknowledge each
        // adjacent landing; neither form may replay or retarget its outstanding native movement.
        let to = batchMovement ? target : from + (target > from ? 1 : -1)
        let now = clock()
        flight.pending = Pending(destination: spaces[to], postedAt: now, lastObserved: current,
                                 lastProgressAt: now, dockProcess: dockProcess())
        flights[uuid] = flight
        posting = true
        let ok = swipe(Int32(from + 1), Int32(to + 1), uuid)
        posting = false
        if !ok { finish(uuid, "switch: posting the swipe to Space \(to + 1) failed") }
    }

    func poll() {
        guard !posting else { return }
        guard !flights.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        // A native post pumps the run loop, so read each flight afresh.
        let dock = dockProcess()
        for uuid in Array(flights.keys) {
            guard var flight = flights[uuid] else { continue }
            let now = clock()
            guard var pending = flight.pending else {
                guard let request = flight.request else {
                    flights.removeValue(forKey: uuid)
                    continue
                }
                if overviewActive() {
                    let observed = currentSpace(uuid)
                    if observed != request.origin && observed != request.target {
                        finish(uuid, "switch: cancelled queued Space \(request.target) after Space changed on display \(uuid)")
                    } else if now >= request.startedAt && now - request.startedAt > requestTimeout {
                        finish(uuid, "switch: gave up on Space \(request.target) while Mission Control was active on display \(uuid)", to: stderr)
                    }
                } else {
                    post(on: uuid)
                }
                continue
            }
            // A native endpoint is meaningful only in the context it was posted into. Never carry
            // its relative intent over to replacement Spaces, a reconnected display or a new Dock.
            // This invalidates the request, rather than claiming the old movement succeeded.
            guard dock == pending.dockProcess, spaceIDs(uuid).contains(pending.destination) else {
                finish(uuid, "switch: native context changed while waiting for Space \(pending.destination) on display \(uuid)")
                continue
            }
            let observed = currentSpace(uuid)
            if observed == pending.destination {
                flight.pending = nil
                if flight.request == nil {
                    flights.removeValue(forKey: uuid) // late landing after logical give-up
                } else {
                    flight.request?.origin = observed
                    flight.request?.startedAt = now
                    flights[uuid] = flight
                    post(on: uuid)
                }
                continue
            }
            if observed != pending.lastObserved {
                pending.lastObserved = observed
                pending.lastProgressAt = now
                flight.pending = pending
                flights[uuid] = flight
            }
            // If the swipe is already past its stall deadline, abandon directly in one transition
            // instead of emitting a spurious give-up followed by an immediate abandonment.
            if shouldAbandon(pending, now: now) {
                let dropped = flight.request.map { " (dropped queued Space \($0.target))" } ?? ""
                finish(uuid, "switch: abandoned stalled Space \(pending.destination)\(dropped) on display \(uuid)", to: stderr)
                continue
            }
            if let request = flight.request,
               now - max(pending.postedAt, request.startedAt) > requestTimeout {
                // A timeout cannot revoke an event already sent to Dock; retire only the logical request.
                flights[uuid]?.request = nil
                fputs("\(stamp()) switch: gave up on Space \(request.target); waiting for pending Space \(pending.destination) on display \(uuid)\n", stderr)
                onSettled?(uuid)
                request.failed?()
            }
        }
        if flights.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func finish(_ uuid: String, _ message: String, landed: Bool = false, to stream: UnsafeMutablePointer<FILE> = stdout) {
        guard let flight = flights.removeValue(forKey: uuid) else { return }
        fputs("\(stamp()) \(message)\n", stream)
        fflush(stream)
        if flight.request != nil { onSettled?(uuid) }
        if landed { flight.request?.landed?() } else { flight.request?.failed?() }
    }

    private func startPolling() {
        guard pollAutomatically, !flights.isEmpty else { return }
        if !observingEvents {
            observingEvents = true
            EventHub.shared.subscribe { [weak self] event in
                if event.kind == .spaceChange { self?.poll() }
            }
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.poll() }
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
