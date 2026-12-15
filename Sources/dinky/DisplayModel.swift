import AppKit
import DinkyPrivate

// Fans the one process-wide WindowServer callback out to every model that wants events.
// dinky_events_start keeps a single callback, so exactly one owner may call it: this hub.
// Subscribers run on the main queue. The models subscribe here; everything else observes a model, which has
// taken the event in by the time its observers run.
final class EventHub {
    static let shared = EventHub()
    private var subscribers: [(DinkyEvent) -> Void] = []
    private var started = false

    /// Starts the stream on first use. False if WindowServer refused the registration.
    @discardableResult
    func subscribe(_ handler: @escaping (DinkyEvent) -> Void) -> Bool {
        subscribers.append(handler)
        guard !started else { return true }
        started = dinky_events_start({ event, _ in
            DispatchQueue.main.async { EventHub.shared.subscribers.forEach { $0(event) } }
        }, nil)
        return started
    }
}

/// One display as the model last read it.
struct Display: Equatable {
    let uuid: String
    let id: CGDirectDisplayID
    /// Global CG coordinates, top-left origin.
    let frame: CGRect
    /// The frame minus menu bar and Dock, in the same coordinates. Part of the equality, so the Dock or menu bar
    /// showing, hiding or moving is a change and the trees are fitted again.
    let visibleArea: CGRect
    let isMain: Bool
    /// Every Space in Mission Control order, full-screen ones included. Swipes step over all of them.
    let spaces: [UInt64]
    /// User Spaces only, in Mission Control order; full-screen Spaces are left out. Which workspace each is,
    /// if any, is `WorkspaceNumbers`'s business.
    let userSpaces: [UInt64]
    let currentSpaceID: UInt64
}

// Displays, their Spaces, the current and previous Space per display, and which display has focus.
// Refreshed from WindowServer Space events, screen reconfiguration, a poll and `reconcile()`. Main thread only.
final class DisplayModel {
    private(set) var displays: [Display] = []
    private let readSnapshot: (() -> [Display])?
    /// The Space each display was on before its current one, by display UUID, for back-and-forth.
    private var previousSpaceIDs: [String: UInt64] = [:]
    /// The Space each display last settled on: a swipe passes through the Spaces between, which don't count.
    private var settledSpaceIDs: [String: UInt64] = [:]
    private var observers: [(DisplayModel) -> Void] = []
    private var settledObservers: [(DisplayModel) -> Void] = []
    /// The UUID of a display `focus-monitor` focused without a window to focus there. It stands in for the
    /// focused window's display until focus next changes.
    var focusOverride: String? {
        didSet { if focusOverride != oldValue { onFocusOverrideChange?() } }
    }
    /// Called when `focusOverride` changes, so `focused-display-changed` sees focus move to an empty display.
    var onFocusOverrideChange: (() -> Void)?

    init(readSnapshot: (() -> [Display])? = nil) {
        self.readSnapshot = readSnapshot
    }

    /// Reads the displays and follows their changes from then on. Call once.
    func start() {
        reconcile()
        EventHub.shared.subscribe { [weak self] event in
            switch event.kind {
            case .spaceChange, .spaceCreated, .spaceDestroyed: self?.reconcile()
            default: break
            }
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reconcile()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.reconcile()
        }
        // Neither notification is reliable for swipes posted by other processes.
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.reconcile() }
    }

    /// Re-reads every display from WindowServer. Records previous Spaces and publishes if anything changed.
    func reconcile() {
        let fresh = readSnapshot?() ?? readDisplays()
        // Also when nothing else changed: a swipe that gave up settles where it already was.
        for display in fresh {
            if let target = SpaceSwitcher.shared.target(on: display.uuid), target != display.currentSpaceID { continue }
            if let settled = settledSpaceIDs[display.uuid], settled != display.currentSpaceID {
                previousSpaceIDs[display.uuid] = settled
            }
            settledSpaceIDs[display.uuid] = display.currentSpaceID
        }
        guard fresh != displays else { return }
        // Displays coming and going (as around sleep) leave the focus where the windows are.
        if Set(fresh.map(\.uuid)) != Set(displays.map(\.uuid)) { focusOverride = nil }
        // A disconnected display takes its history with it.
        previousSpaceIDs = previousSpaceIDs.filter { uuid, _ in fresh.contains { $0.uuid == uuid } }
        settledSpaceIDs = settledSpaceIDs.filter { uuid, _ in fresh.contains { $0.uuid == uuid } }
        displays = fresh
        observers.forEach { $0(self) }
        settledObservers.forEach { $0(self) }
    }

    /// Calls `handler` after every change, in the order observers were added.
    func observe(_ handler: @escaping (DisplayModel) -> Void) {
        observers.append(handler)
    }

    /// External effects consume the snapshot after derived state (including numbering) has updated,
    /// regardless of startup registration order.
    func observeAfterUpdates(_ handler: @escaping (DisplayModel) -> Void) {
        settledObservers.append(handler)
    }

    /// The display chosen by `focus-monitor`, else that of the focused window (or `window`), else the one under
    /// the cursor, else the main display.
    func focusedDisplay(window wid: UInt32? = nil) -> Display? {
        // The only display, without asking the front app over Accessibility which window has focus.
        if displays.count == 1 { return displays[0] }
        if let chosen = displays.first(where: { $0.uuid == focusOverride }) { return chosen }
        let coordinator = AppState.shared.coordinator
        let candidate = wid ?? coordinator?.pendingFocusedWindow ?? frontWindowID()
        let activeID = (candidate != 0 && coordinator?.isParked(candidate) == true) ? 0 : candidate
        if activeID != 0, let display = display(ofWindow: activeID) { return display }
        if let cursor = CGEvent(source: nil)?.location, let display = displays.first(where: { $0.frame.contains(cursor) }) {
            return display
        }
        return displays.first(where: \.isMain) ?? displays.first
    }

    /// The display showing the window's Space, or failing that the one containing its frame's centre.
    func display(ofWindow wid: UInt32) -> Display? {
        if let display = display(containingSpace: dinky_window_space_id(wid)) { return display }
        let info = dinky_window_info(wid)
        guard info.exists else { return nil }
        return display(containing: info.frame)
    }

    /// Also accepts the model's last frame when a closing window no longer has live WindowServer information.
    func display(containing frame: CGRect) -> Display? {
        displays.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
    }

    func display(containingSpace spaceID: UInt64) -> Display? {
        spaceID == 0 ? nil : displays.first { $0.spaces.contains(spaceID) }
    }

    /// The Space the display was on before its current one.
    func previousSpace(on display: Display) -> UInt64? {
        previousSpaceIDs[display.uuid]
    }

    private func readDisplays() -> [Display] {
        dinky_displays().compactMap { d in
            // Skip a display that went away between the Space query and now; its bounds would be stale.
            guard d.displayID != 0, CGDisplayIsOnline(d.displayID) != 0 else { return nil }
            let frame = CGDisplayBounds(d.displayID)
            return Display(uuid: d.uuid, id: d.displayID, frame: frame, visibleArea: visibleArea(of: d.displayID, frame: frame),
                           isMain: CGDisplayIsMain(d.displayID) != 0,
                           spaces: d.spaces.map(\.spaceID),
                           userSpaces: d.spaces.filter(\.isUser).map(\.spaceID),
                           currentSpaceID: d.currentSpaceID)
        }
    }
}
