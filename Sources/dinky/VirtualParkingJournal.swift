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
    private let read: Read
    private let lookup: Lookup
    private(set) var entries: [UInt32: Entry] = [:]
    // firstSeen is meaningful only within this model's lifetime.
    private var identities: [UInt32: Window.Identity] = [:]

    /// Only a missing file means an empty journal. On any other error refuse to park.
    init(model: WindowModel, url: URL = Recovery.url.deletingLastPathComponent()
        .appendingPathComponent("virtual-parking.json"), read: @escaping Read = liveWindow,
         lookup: @escaping Lookup = writer) throws {
        self.model = model
        self.url = url
        self.read = read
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
            guard model.windows[id]?.identity == window.identity, let live = read(id),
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

    /// Re-read WindowServer, not a cached model frame or a successful AX return code.
    /// Also handles a crash before the move, and windows the user already put back.
    @discardableResult
    func clearVerified(_ ids: Set<UInt32>, displays: [Display]) throws -> Set<UInt32> {
        var next = entries
        for id in ids {
            guard let entry = entries[id], let live = read(id), matches(entry, live.owner),
                  !Self.isStillParked(live: live.frame, entry: entry, displays: displays),
                  !live.frame.isEmpty,
                  displays.contains(where: { $0.frame.contains(live.frame) }) else { continue }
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
            guard let live = read(entry.id), matches(entry, live.owner),
                  Self.isStillParked(live: live.frame, entry: entry, displays: displays),
                  let target = VirtualParking.restore(entry.original, source: entry.source, displays: displays),
                  DispatchTime.now() < deadline else { continue }
            DispatchQueue.global(qos: .userInitiated).async(group: group) { [lookup, read] in
                guard let write = lookup(entry.owner, entry.id),
                      let now = read(entry.id), now.owner == entry.owner,
                      Self.isStillParked(live: now.frame, entry: entry, displays: displays),
                      DispatchTime.now() < deadline else { return }
                // Move first: a timeout between calls must not strand a resized window offscreen
                // at a frame the next rescue can no longer recognize.
                write(.position(target.origin))
                guard target.size != now.frame.size, let moved = read(entry.id), moved.owner == entry.owner,
                      moved.frame == CGRect(origin: target.origin, size: now.frame.size),
                      DispatchTime.now() < deadline else { return }
                write(.size(target.size))
            }
        }
        _ = group.wait(timeout: deadline)
        try clearVerified(Set(entries.keys), displays: displays)
        return Set(entries.keys)
    }

    private static func isStillParked(live: CGRect, entry: Entry, displays: [Display]) -> Bool {
        if live == entry.parked { return true }
        return live.minX == entry.parked.minX &&
            live.size == entry.parked.size &&
            live.minY.isFinite && live.minY <= entry.parked.minY &&
            !displays.contains(where: { $0.frame.contains(live) })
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

    private static func liveWindow(_ id: UInt32) -> (owner: Owner, frame: CGRect)? {
        let info = dinky_window_info(id)
        guard info.exists, info.parentID == 0, info.level == 0, info.isDocument, !info.isMinimized,
              let app = NSRunningApplication(processIdentifier: info.pid), let launched = app.launchDate else { return nil }
        return (Owner(pid: info.pid, bundleID: app.bundleIdentifier, launched: launched), info.frame)
    }

    private static func writer(_ owner: Owner, _ id: UInt32) -> ((Write) -> Void)? {
        guard let element = axWindow(pid: owner.pid, wid: id, timeout: FrameApplier.timeout) else { return nil }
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
