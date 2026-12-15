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
        var duringLookup: (() -> Void)?

        func open() throws -> Journal {
            try Journal(model: WindowModel(windows: [window]), url: url, read: { [self] _ in (owner, frame) },
                        lookup: { [self] _, _ in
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
}
