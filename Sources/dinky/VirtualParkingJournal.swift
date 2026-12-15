import AppKit
import DinkyPrivate

/// Main thread, one owner. Independent of Recovery: these are the frames immediately before
/// parking, not before tiling. Stop competing writes before clearing or rescuing.
final class VirtualParkingJournal {
    struct Request {
        let window: Window
        let source: String
        let plan: VirtualParking
    }

    struct Owner: Codable, Equatable {
        let pid: pid_t
        let bundleID: String?
        let launched: Date
        // Older journals used Launch Services. Never compare dates from different clocks/sources.
        var usesKernelStart: Bool? = nil

        static func resolve(pid: pid_t, bundleID: String?, launchDate: Date?, recorded: Owner? = nil) -> Owner? {
            // Apps started directly (e.g. a development build) may have no launchDate.
            // Pin the source on subsequent reads, even across a crash and restart.
            let useKernel = recorded == nil ? launchDate == nil : recorded?.usesKernelStart == true
            if useKernel {
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                      info.pbi_pid == pid, info.pbi_start_tvsec > 0 else { return nil }
                let start = Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
                return Owner(pid: pid, bundleID: bundleID, launched: start, usesKernelStart: true)
            }
            guard let launchDate else { return nil }
            return Owner(pid: pid, bundleID: bundleID, launched: launchDate)
        }
    }

    struct Entry: Codable, Equatable {
        let id: UInt32
        let owner: Owner
        let original: CGRect
        let source: String
        let parked: CGRect
    }

    enum Failure: Error { case invalidRecord(UInt32), duplicateEntry(UInt32) }

    typealias Read = (UInt32) -> (owner: Owner, frame: CGRect)?
    enum Write: Equatable { case position(CGPoint), size(CGSize) }
    typealias Lookup = (Owner, UInt32) -> ((Write) -> Void)?

    private let url: URL
    private let model: WindowModel
    private let read: (UInt32, Owner?) -> (owner: Owner, frame: CGRect)?
    private let lookup: Lookup
    private let isGone: (Entry) -> Bool
    private(set) var entries: [UInt32: Entry] = [:]
    // firstSeen is meaningful only within this model's lifetime.
    private var identities: [UInt32: Window.Identity] = [:]

    /// Only a missing file means an empty journal. On any other error refuse to park.
    init(model: WindowModel, url: URL = Recovery.url.deletingLastPathComponent()
        .appendingPathComponent("virtual-parking.json"), read: Read? = nil,
         lookup: @escaping Lookup = writer, isGone: ((Entry) -> Bool)? = nil) throws {
        self.model = model
        self.url = url
        if let read {
            self.read = { id, _ in read(id) }
            self.isGone = isGone ?? { read($0.id) == nil }
        } else {
            self.read = Self.liveWindow
            self.isGone = isGone ?? Self.windowIsGone
        }
        self.lookup = lookup
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return }
        for entry in try JSONDecoder().decode([Entry].self, from: data) {
            guard entries[entry.id] == nil else { throw Failure.duplicateEntry(entry.id) }
            entries[entry.id] = entry
            identities[entry.id] = model.windows[entry.id]?.identity
        }
    }

    /// Submit the batch for parking ONLY after this returns successfully. Retrying the same
    /// intent is harmless; never replace an unresolved target or capture a parked frame as home.
    func record(_ requests: [Request]) throws {
        var next = entries
        for request in requests {
            let window = request.window, id = window.id
            guard model.windows[id]?.identity == window.identity, let live = read(id, entries[id]?.owner),
                  live.owner.pid == window.pid, live.owner.bundleID == window.bundleID,
                  live.owner.launched <= window.identity.firstSeen else { throw Failure.invalidRecord(id) }
            if let old = next[id] {
                guard matches(old, live.owner),
                      old.parked.minX == request.plan.frame.minX,
                      old.parked.size == request.plan.frame.size,
                      old.parked.minY <= request.plan.frame.minY,
                      live.frame == old.original ||
                      (live.frame.minX == old.parked.minX && live.frame.size == old.parked.size &&
                       live.frame.minY <= old.parked.minY && live.frame.minY.isFinite) else {
                    throw Failure.invalidRecord(id)
                }
            } else {
                guard live.frame == window.frame, live.frame != request.plan.frame,
                      live.frame.size == request.plan.frame.size else { throw Failure.invalidRecord(id) }
                next[id] = Entry(id: id, owner: live.owner, original: live.frame,
                                 source: request.source, parked: request.plan.frame)
            }
        }
        try save(next)
        for request in requests { identities[request.window.id] = request.window.identity }
    }

    /// Persist verified actual parked frames (e.g. after AppKit Y-clamps a titled window's origin).
    func confirm(_ observed: [UInt32: CGRect]) throws {
        var next = entries
        for (id, actual) in observed {
            guard let entry = next[id],
                  actual.minX == entry.parked.minX,
                  actual.size == entry.parked.size,
                  actual.minY.isFinite, actual.minY <= entry.parked.minY else { continue }
            next[id] = Entry(id: entry.id, owner: entry.owner, original: entry.original,
                             source: entry.source, parked: actual)
        }
        try save(next)
    }

    /// Drops journal entries for windows that no longer exist or whose owning process terminated.
    @discardableResult
    func pruneGone(_ ids: Set<UInt32>) throws -> Set<UInt32> {
        var next = entries
        for id in ids {
            guard let entry = entries[id], isGone(entry) else { continue }
            next[id] = nil
        }
        let pruned = Set(entries.keys).subtracting(next.keys)
        try save(next)
        for id in pruned { identities[id] = nil }
        return pruned
    }

    /// Re-read WindowServer, not a cached model frame or a successful AX return code.
    /// Also handles a crash before the move, dead/closed windows, and windows the user already put back.
    @discardableResult
    func clearVerified(_ ids: Set<UInt32>, displays: [Display]) throws -> Set<UInt32> {
        var next = entries
        for id in ids {
            guard let entry = entries[id] else { continue }
            if isGone(entry) {
                next[id] = nil
                continue
            }
            guard let live = read(id, entry.owner), matches(entry, live.owner),
                  !Self.isStillParked(live: live.frame, entry: entry, displays: displays),
                  Self.isMeaningfullyOnScreen(live.frame, displays: displays) else { continue }
            next[id] = nil
        }
        let cleared = Set(entries.keys).subtracting(next.keys)
        try save(next)
        for id in cleared { identities[id] = nil }
        return cleared
    }

    /// One AX wait budget across all apps. A slow lookup cannot initiate a late write.
    /// Returns IDs still unresolved. No raises, activation, or native Space operations.
    @discardableResult
    func rescue(displays: [Display], timeout: TimeInterval = 3) throws -> Set<UInt32> {
        let deadline = DispatchTime.now() + max(0, timeout)
        let group = DispatchGroup()
        for entry in entries.values {
            guard !isGone(entry),
                  let live = read(entry.id, entry.owner), matches(entry, live.owner),
                  Self.isStillParked(live: live.frame, entry: entry, displays: displays),
                  let target = VirtualParking.restore(entry.original, source: entry.source, displays: displays),
                  DispatchTime.now() < deadline else { continue }
            DispatchQueue.global(qos: .userInitiated).async(group: group) { [lookup, read] in
                // A cold AXWindows read can return the application itself instead of a
                // window. Retry discovery only, never replay a write or extend the budget.
                var writer = lookup(entry.owner, entry.id)
                for delay in [50, 150, 400] where writer == nil {
                    guard DispatchTime.now() + .milliseconds(delay) < deadline else { break }
                    Thread.sleep(forTimeInterval: Double(delay) / 1000)
                    guard DispatchTime.now() < deadline,
                          let current = read(entry.id, entry.owner), current.owner == entry.owner,
                          Self.isStillParked(live: current.frame, entry: entry, displays: displays) else { return }
                    writer = lookup(entry.owner, entry.id)
                }
                guard let write = writer else {
                    fputs("virtual-workspaces: AX window lookup failed for \(entry.id) (pid \(entry.owner.pid))\n", stderr)
                    return
                }
                guard let now = read(entry.id, entry.owner), now.owner == entry.owner,
                      Self.isStillParked(live: now.frame, entry: entry, displays: displays),
                      DispatchTime.now() < deadline else { return }
                // Move first: a timeout between calls must not strand a resized window offscreen
                // at a frame the next rescue can no longer recognize.
                write(.position(target.origin))
                let moveDeadline = min(deadline, DispatchTime.now() + .milliseconds(250))
                var moved = read(entry.id, entry.owner)
                while DispatchTime.now() < moveDeadline {
                    if let current = moved, current.owner == entry.owner,
                       !Self.isStillParked(live: current.frame, entry: entry, displays: displays) {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.02)
                    moved = read(entry.id, entry.owner)
                }
                guard target.size != now.frame.size, let moved, moved.owner == entry.owner,
                      !Self.isStillParked(live: moved.frame, entry: entry, displays: displays),
                      DispatchTime.now() < deadline else { return }
                write(.size(target.size))
                let sizeDeadline = min(deadline, DispatchTime.now() + .milliseconds(250))
                var resized = read(entry.id, entry.owner)
                while DispatchTime.now() < sizeDeadline {
                    if let current = resized, current.owner == entry.owner,
                       !Self.isStillParked(live: current.frame, entry: entry, displays: displays),
                       Self.isMeaningfullyOnScreen(current.frame, displays: displays) {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.02)
                    resized = read(entry.id, entry.owner)
                }
            }
        }
        _ = group.wait(timeout: deadline)
        try clearVerified(Set(entries.keys), displays: displays)
        return Set(entries.keys)
    }

    private static func isMeaningfullyOnScreen(_ frame: CGRect, displays: [Display]) -> Bool {
        !frame.isEmpty && displays.contains { display in
            let hit = display.frame.intersection(frame)
            return hit.width > 2 && hit.height > 2
        }
    }

    // Exclusion only, never authorization to move. A failed startup rescue has no
    // in-memory ParkedWindow, but the model must not classify the corner as home.
    func awaitingRescue(_ window: Window, displays: [Display]) -> Bool {
        guard let entry = entries[window.id], entry.owner.pid == window.pid,
              entry.owner.bundleID == window.bundleID else { return false }
        return Self.isStillParked(live: window.frame, entry: entry, displays: displays)
    }

    private static func isStillParked(live: CGRect, entry: Entry, displays: [Display]) -> Bool {
        if live == entry.parked { return true }
        return live.minX == entry.parked.minX &&
            live.size == entry.parked.size &&
            live.minY.isFinite && live.minY <= entry.parked.minY &&
            !isMeaningfullyOnScreen(live, displays: displays)
    }

    private func matches(_ entry: Entry, _ owner: Owner) -> Bool {
        guard entry.owner == owner else { return false }
        guard let identity = identities[entry.id] else { return true }
        return model.windows[entry.id]?.identity == identity
    }

    private func save(_ next: [UInt32: Entry]) throws {
        guard next != entries else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(next.values.sorted { $0.id < $1.id })
        try data.write(to: url, options: .atomic)
        entries = next
    }

    private static func windowIsGone(_ entry: Entry) -> Bool {
        let info = dinky_window_info(entry.id)
        guard info.exists, info.pid == entry.owner.pid else { return true }
        // An unavailable timestamp is not evidence the process has exited.
        guard let current = processOwner(info.pid, recorded: entry.owner) else { return false }
        return current.launched != entry.owner.launched
    }

    private static func processOwner(_ pid: pid_t, recorded: Owner?) -> Owner? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return Owner.resolve(pid: pid, bundleID: app.bundleIdentifier, launchDate: app.launchDate, recorded: recorded)
    }

    private static func liveWindow(_ id: UInt32, recorded: Owner?) -> (owner: Owner, frame: CGRect)? {
        let info = dinky_window_info(id)
        guard info.exists, info.parentID == 0, info.level == 0, info.isDocument, !info.isMinimized,
              let owner = processOwner(info.pid, recorded: recorded) else { return nil }
        return (owner, info.frame)
    }

    private static func writer(_ owner: Owner, _ id: UInt32) -> ((Write) -> Void)? {
        guard let element = axWindow(pid: owner.pid, wid: id, timeout: FrameApplier.timeout),
              axString(element, kAXRoleAttribute) == kAXWindowRole else { return nil }
        return { change in
            switch change {
            case .position(var origin):
                AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
            case .size(var size):
                AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
            }
        }
    }
}
