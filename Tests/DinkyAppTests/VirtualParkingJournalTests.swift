import Foundation
import Testing
@testable import dinky

struct VirtualParkingJournalTests {
    typealias Journal = VirtualParkingJournal

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var url: URL { directory.appendingPathComponent("parking.json") }
        let display = Display(uuid: "main", id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                              visibleArea: CGRect(x: 0, y: 24, width: 1000, height: 720), isMain: true,
                              spaces: [], userSpaces: [], currentSpaceID: 0)
        var owner = Journal.Owner(pid: 7, bundleID: "app", launched: Date(timeIntervalSinceReferenceDate: 123.456))
        var frame = CGRect(x: 100, y: 100, width: 500, height: 300)
        var window: Window {
            Window(identity: .init(id: 1, pid: 7, firstSeen: Date(timeIntervalSinceReferenceDate: 200)),
                   appName: nil, bundleID: "app", frame: frame)
        }
        var request: Journal.Request {
            .init(window: window, source: "gone", plan: VirtualParking.plan(frame, source: "gone", displays: [display])!)
        }
        var writes: [Journal.Write] = []
        var ignore = false
        var lookupMisses = 0
        var duringLookup: (() -> Void)?

        func open() throws -> Journal {
            try Journal(model: WindowModel(windows: [window]), url: url, read: { [self] _ in (owner, frame) },
                        lookup: { [self] _, _ in
                if lookupMisses > 0 {
                    lookupMisses -= 1
                    return nil
                }
                duringLookup?()
                return { [self] change in
                    writes.append(change)
                    if ignore { return }
                    switch change {
                    case let .position(origin): frame.origin = origin
                    case let .size(size): frame.size = size
                    }
                }
            })
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    @Test func persistedOwnerPinsItsTimestampSource() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let owner = try #require(Journal.Owner.resolve(pid: pid, bundleID: "dev", launchDate: nil))
        let data = try JSONEncoder().encode(owner)
        let recorded = try JSONDecoder().decode(Journal.Owner.self, from: data)
        #expect(Journal.Owner.resolve(pid: pid, bundleID: "dev", launchDate: Date(), recorded: recorded) == owner)
        #expect(Journal.Owner.resolve(pid: -1, bundleID: "dev", launchDate: nil) == nil)

        let legacy = Journal.Owner(pid: pid, bundleID: "dev", launched: Date())
        #expect(Journal.Owner.resolve(pid: pid, bundleID: "dev", launchDate: nil, recorded: legacy) == nil)
    }

    @Test func durableBeforeMoveAndIdempotentAfterMove() throws {
        let f = Fixture(), journal = try f.open(), original = f.frame
        try journal.record([f.request])
        let reopened = try f.open()
        #expect(reopened.entries == journal.entries)
        #expect(reopened.entries[1]?.source == "gone")
        f.frame = f.request.plan.frame
        try reopened.record([f.request])
        #expect(reopened.entries[1]?.original == original)
        #expect(try reopened.rescue(displays: [f.display]).isEmpty)
        #expect(f.writes == [.position(original.origin)])
        #expect(try f.open().entries.isEmpty)
    }

    @Test func lockedStartupLeavesJournalUntouchedUntilDesktopReturns() throws {
        let f = Fixture(), original = f.frame
        try f.open().record([f.request])
        f.frame = f.request.plan.frame
        let saved = try Data(contentsOf: f.url)
        var session: [String: Any] = ["CGSSessionScreenIsLocked": NSNumber(value: 1)]
        var frontmost = "com.example.app"
        var pending: (() -> Void)?
        var starts = 0
        var admitted: CGRect?
        VirtualStartup.whenReady(ready: {
            VirtualStartup.desktopReady(session: session, frontmost: frontmost)
        }, retry: { pending = $0 }) {
            starts += 1
            do {
                let reopened = try f.open()
                #expect(try reopened.rescue(displays: [f.display]).isEmpty)
                admitted = f.frame
            } catch { Issue.record(error) }
        }
        func tick() throws {
            let check = try #require(pending)
            pending = nil
            check()
        }
        try tick()
        session = [:] // Unlocked sessions can omit the lock key before loginwindow yields focus.
        frontmost = "com.apple.loginwindow"
        try tick()
        #expect(starts == 0)
        #expect(f.writes.isEmpty)
        #expect(try Data(contentsOf: f.url) == saved)
        frontmost = "com.example.app"
        try tick()
        #expect(starts == 1)
        #expect(pending == nil)
        #expect(admitted == original)
        #expect(f.writes == [.position(original.origin)])
        #expect(try f.open().entries.isEmpty)
    }

    @Test func restartRetriesMissingAXWindowBeforeTiling() throws {
        let f = Fixture(), original = f.frame
        try f.open().record([f.request])
        f.frame = f.request.plan.frame.offsetBy(dx: 0, dy: -30)
        f.lookupMisses = 2
        let restarted = try f.open()
        #expect(try restarted.rescue(displays: [f.display]).isEmpty)
        #expect(f.writes == [.position(original.origin)])
        #expect(try f.open().entries.isEmpty)
    }

    @Test func restartRejectsOwnerChangeDuringRetriedLookup() throws {
        let f = Fixture()
        try f.open().record([f.request])
        f.frame = f.request.plan.frame
        f.lookupMisses = 1
        f.duringLookup = { [unowned f] in
            f.owner = .init(pid: 7, bundleID: "app", launched: f.owner.launched.addingTimeInterval(1))
        }
        let restarted = try f.open()
        #expect(try restarted.rescue(displays: [f.display]) == [1])
        #expect(f.lookupMisses == 0)
        #expect(f.writes.isEmpty)
        #expect(try f.open().entries == restarted.entries)
    }

    @Test func failedBatchAndCorruptFileNeverAuthorizeParking() throws {
        let f = Fixture(), journal = try f.open()
        let invalid = Window(identity: .init(id: 2, pid: 7, firstSeen: Date()), appName: nil, bundleID: "app")
        #expect(throws: Journal.Failure.self) {
            try journal.record([f.request, .init(window: invalid, source: "gone", plan: f.request.plan)])
        }
        #expect(journal.entries.isEmpty)
        try Data().write(to: f.directory)
        #expect(throws: (any Error).self) { try journal.record([f.request]) }
        #expect(journal.entries.isEmpty)
        try FileManager.default.removeItem(at: f.directory)
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: f.url)
        #expect(throws: DecodingError.self) { try f.open() }
    }

    @Test func requiresSameProcessAndExactParkingEvenAfterLookup() throws {
        let f = Fixture(), journal = try f.open(), owner = f.owner
        try journal.record([f.request])
        f.frame = f.request.plan.frame
        for changed in [Journal.Owner(pid: 8, bundleID: "app", launched: owner.launched),
                        .init(pid: 7, bundleID: "other", launched: owner.launched),
                        .init(pid: 7, bundleID: "app", launched: owner.launched.addingTimeInterval(1))] {
            f.owner = changed
            #expect(try journal.rescue(displays: [f.display]) == [1])
        }
        f.owner = owner
        f.duringLookup = { [unowned f] in f.frame.origin.x += 1 }
        #expect(try journal.rescue(displays: [f.display]) == [1])
        #expect(try journal.rescue(displays: [f.display]) == [1])
        #expect(f.writes.isEmpty)
    }

    @Test func onlyVerifiedVisibleReadbackClears() throws {
        let f = Fixture(), journal = try f.open(), original = f.frame
        try journal.record([f.request])
        f.frame = f.request.plan.frame
        #expect(try journal.rescue(displays: []) == [1])
        #expect(try journal.rescue(displays: [f.display], timeout: 0) == [1])
        #expect(f.writes.isEmpty)
        f.ignore = true
        #expect(try journal.rescue(displays: [f.display]) == [1])
        #expect(try f.open().entries.count == 1)
        f.frame = original.offsetBy(dx: 25, dy: 25)
        #expect(try journal.clearVerified([1], displays: [f.display]) == [1])
        #expect(try f.open().entries.isEmpty)
    }

    @Test func lostDisplayShrinksOnlyWhenNecessary() throws {
        let f = Fixture()
        f.frame = CGRect(x: -1500, y: 0, width: 1500, height: 1000)
        let journal = try f.open()
        try journal.record([f.request])
        f.frame = f.request.plan.frame
        #expect(try journal.rescue(displays: [f.display]).isEmpty)
        #expect(f.writes == [.position(f.display.visibleArea.origin), .size(f.display.visibleArea.size)])
    }

    @Test func confirmPersistsYClampedParkedFrameAndIgnoresInvalidObserved() throws {
        let f = Fixture(), journal = try f.open()
        let request = f.request
        try journal.record([request])
        let clamped = CGRect(x: request.plan.frame.minX, y: f.display.visibleArea.maxY - 52,
                             width: request.plan.frame.width, height: request.plan.frame.height)
        // Unknown ID, X-snapped frame, resized frame, and downward Y shift are ignored.
        try journal.confirm([
            99: clamped,
            1: clamped.offsetBy(dx: -40, dy: 0)
        ])
        #expect(journal.entries[1]?.parked == request.plan.frame)
        try journal.confirm([1: clamped.insetBy(dx: 1, dy: 0)])
        #expect(journal.entries[1]?.parked == request.plan.frame)
        try journal.confirm([1: request.plan.frame.offsetBy(dx: 0, dy: 2)])
        #expect(journal.entries[1]?.parked == request.plan.frame)

        // Valid Y-clamped observation persists to disk.
        try journal.confirm([1: clamped])
        #expect(journal.entries[1]?.parked == clamped)
        let reopened = try f.open()
        #expect(reopened.entries[1]?.parked == clamped)
    }

    /// Parking only moves a window, so it goes home at the size it was found parked at, and stays recognized
    /// as parked when its app changes its size while it waits.
    @Test func confirmAdoptsTheParkedSizeAndRescueIgnoresLaterSizeChanges() throws {
        let f = Fixture(), journal = try f.open(), original = f.frame
        let request = f.request
        try journal.record([request])
        let parked = CGRect(x: request.plan.frame.minX, y: f.display.visibleArea.maxY - 32,
                            width: original.width, height: original.height + 2)
        try journal.confirm([1: parked])
        let home = CGRect(origin: original.origin, size: parked.size)
        #expect(journal.entries[1]?.parked == parked)
        #expect(journal.entries[1]?.original == home)
        f.frame = parked.insetBy(dx: 0, dy: 1).offsetBy(dx: 0, dy: -1)  // the app takes the 2pt back
        #expect(f.frame.minX == parked.minX && f.frame.size != parked.size)
        let reopened = try f.open()
        #expect(reopened.awaitingRescue(f.window, displays: [f.display]))
        #expect(try reopened.clearVerified([1], displays: [f.display]).isEmpty)
        #expect(try reopened.rescue(displays: [f.display]).isEmpty)
        #expect(f.writes == [.position(home.origin), .size(home.size)])
        #expect(f.frame == home)
    }

    @Test func rescueRecognizesAWindowWhoseSizeChangedBeforeConfirm() throws {
        let f = Fixture(), journal = try f.open(), original = f.frame
        try journal.record([f.request])
        f.frame = CGRect(origin: f.request.plan.frame.origin, size: CGSize(width: 944, height: 300))
        #expect(try journal.rescue(displays: [f.display]).isEmpty)
        #expect(f.writes == [.position(original.origin), .size(original.size)])
    }

    @Test func rescueRestoresYClampedWindowWithoutConfirm() throws {
        let f = Fixture(), journal = try f.open(), original = f.frame
        let request = f.request
        try journal.record([request])
        // Simulate AppKit Y-clamping and a crash before confirm() is ever called.
        f.frame = CGRect(x: request.plan.frame.minX, y: f.display.visibleArea.maxY - 32,
                         width: request.plan.frame.width, height: request.plan.frame.height)
        let reopened = try f.open()
        #expect(reopened.entries[1]?.parked == request.plan.frame)
        // clearVerified must not drop a still-parked Y-clamped window.
        #expect(try reopened.clearVerified([1], displays: [f.display]).isEmpty)
        #expect(reopened.entries.count == 1)
        // rescue recognizes and restores the Y-clamped window.
        #expect(try reopened.rescue(displays: [f.display]).isEmpty)
        #expect(f.writes == [.position(original.origin)])
        #expect(f.frame == original)
        #expect(try f.open().entries.isEmpty)
    }

    @Test func clearVerifiedClearsEdgeStraddlingWindowButNotParkingCorner() throws {
        let f = Fixture(), journal = try f.open()
        try journal.record([f.request])
        // Still at the 2x2 parking corner: must not clear.
        f.frame = f.request.plan.frame
        #expect(try journal.clearVerified([1], displays: [f.display]).isEmpty)
        #expect(journal.entries.count == 1)

        // Straddling the right edge (e.g. scrolling column or grid-snapped Terminal overhanging by 150pt):
        // intersection with display is 350x300 (> 2x2), so clearVerified must clear it.
        f.frame = CGRect(x: 650, y: 100, width: 500, height: 300)
        #expect(!f.display.frame.contains(f.frame))
        #expect(try journal.clearVerified([1], displays: [f.display]) == [1])
        #expect(try f.open().entries.isEmpty)
    }

    @Test func pruneGoneClearVerifiedAndRescueDropDeadWindows() throws {
        let f = Fixture()
        var alive = true
        let journal = try Journal(
            model: WindowModel(windows: [f.window]),
            url: f.url,
            read: { [f] _ in alive ? (f.owner, f.frame) : nil },
            lookup: { _, _ in nil }
        )
        try journal.record([f.request])
        f.frame = f.request.plan.frame

        // While alive, pruneGone does nothing.
        #expect(try journal.pruneGone([1]).isEmpty)
        #expect(journal.entries.count == 1)

        // Once closed/terminated (read == nil), pruneGone drops the entry from disk.
        alive = false
        #expect(try journal.pruneGone([1]) == [1])
        #expect(try f.open().entries.isEmpty)

        // Re-record while alive, then verify clearVerified and rescue also prune dead entries.
        alive = true
        f.frame = CGRect(x: 100, y: 100, width: 500, height: 300)
        try journal.record([f.request])
        f.frame = f.request.plan.frame
        alive = false
        #expect(try journal.clearVerified([1], displays: [f.display]) == [1])
        #expect(journal.entries.isEmpty)

        alive = true
        f.frame = CGRect(x: 100, y: 100, width: 500, height: 300)
        try journal.record([f.request])
        f.frame = f.request.plan.frame
        alive = false
        #expect(try journal.rescue(displays: [f.display]).isEmpty)
        #expect(journal.entries.isEmpty)
    }

    @Test func rescuePollsUntilWindowServerReflectsDelayedMove() throws {
        let f = Fixture(), original = f.frame
        var pendingOrigin: CGPoint?
        var readsAfterWrite = 0
        let lock = NSLock()
        let journal = try Journal(
            model: WindowModel(windows: [f.window]),
            url: f.url,
            read: { [f] _ in
                lock.withLock {
                    if let target = pendingOrigin {
                        readsAfterWrite += 1
                        if readsAfterWrite >= 3 {
                            f.frame.origin = target
                            pendingOrigin = nil
                        }
                    }
                    return (f.owner, f.frame)
                }
            },
            lookup: { [f] _, _ in
                return { change in
                    lock.withLock {
                        f.writes.append(change)
                        if case let .position(origin) = change {
                            pendingOrigin = origin
                            readsAfterWrite = 0
                        }
                    }
                }
            }
        )
        try journal.record([f.request])
        f.frame = f.request.plan.frame
        #expect(try journal.rescue(displays: [f.display]).isEmpty)
        #expect(f.frame == original)
        #expect(try f.open().entries.isEmpty)
    }
}
