import Foundation
import DinkyConfig
import DinkyCommands
import Testing
@testable import dinky

struct WorkspaceMoveTests {
    @Test func fourModifierBindingDispatchesTheWorkspaceCommand() throws {
        let config = try Config.parse("""
        [mode.main]
        ctrl-alt-cmd-shift-2 = 'move-window-to-workspace 2 --follow'
        """)
        var lines: [String] = []
        let engine = HotkeyEngine { lines = $0 }
        engine.load(modes: config.modes, sides: config.modifiers)
        let key = KeyPress(try KeyCombo("ctrl-alt-cmd-shift-2"))
        let binding = try #require(engine.match(key))
        engine.dispatch(binding.commands, predicted: binding.predicted)
        #expect(lines == ["move-window-to-workspace 2 --follow"])
    }

    @Test func adjacencyUsesAllSpacesAndActiveSource() {
        let display = Display(uuid: "A", id: 1, frame: .zero, visibleArea: .zero, isMain: true,
                              spaces: [10, 40, 80, 50], userSpaces: [10, 40, 50], currentSpaceID: 40)
        #expect(WorkspaceMove.adjacent(40, 10, on: display))
        #expect(!WorkspaceMove.adjacent(10, 40, on: display))
        for other: UInt64 in [40, 80, 50, 99] {
            #expect(!WorkspaceMove.adjacent(40, other, on: display))
        }
    }

    @Test(arguments: [true, false]) func handoffUsesActualMembership(follow: Bool) {
        let move = WorkspaceMove(window: .init(id: 7, pid: 9, firstSeen: Date()), source: 10, target: 40,
                                 uuid: "A", number: 2, follow: follow)
        #expect(move.focusSpace(memberships: [40], active: 40, dragged: true) == (follow ? 40 : 10))
        #expect(move.focusSpace(memberships: [40], active: 10, dragged: false) == (follow ? 40 : 10))
        #expect(move.focusSpace(memberships: [40], active: 99, dragged: true) == nil)
        #expect(move.reply(beforeFocus: [40], afterFocus: [40], failure: nil).ok)
        #expect(!move.reply(beforeFocus: [40], afterFocus: [40], failure: .error("input")).ok)
        for spaces: [UInt64] in [[], [10], [10, 40], [99]] {
            #expect(!move.reply(beforeFocus: spaces, afterFocus: [40], failure: nil).ok)
            #expect(!move.reply(beforeFocus: [40], afterFocus: spaces, failure: nil).ok)
            #expect(move.focusSpace(memberships: spaces, active: 40, dragged: true) == 10)
            #expect(move.focusSpace(memberships: spaces, active: 10, dragged: true) == nil)
        }
    }

    @Test func cancellationBetweenProbeAndWorkerSurvivesBegin() throws {
        let gate = SpaceDragGesture.Gate()
        let generation = gate.generation
        gate.cancel()
        #expect(throws: SpaceDragGesture.Failure.self) { try gate.begin(expected: generation) }
        try gate.begin(expected: gate.generation)
        #expect(gate.busy)
        gate.end()
    }

    enum Stall: CaseIterable { case point, drag }

    @MainActor @Test(arguments: Stall.allCases) func deadlineAnswersBeforeWorkerExits(_ stall: Stall) async {
        let worker = WorkspaceMove.Worker()
        let gate = SpaceDragGesture.Gate()
        let generation = gate.generation
        let release = DispatchSemaphore(value: 0)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        // Holds the worker until the test has seen the deadline answer. The release comes from the main actor,
        // which other suites' tests share: under load it can be busy for seconds, so it is awaited, not timed.
        func block() {
            signal.yield(())
            release.wait()
        }
        let attempt = WorkspaceMove.Attempt(eligible: { true }, point: {
            if stall == .point { block() }
            return .zero
        }, prepare: { #expect(stall == .drag) }, drag: { _ in
            #expect(stall == .drag)
            try gate.begin(expected: generation)
            defer { gate.end() }
            block()
            try gate.press(down: { Issue.record("late press") }, up: { _ in })
        })
        var expire: (() -> Void)?
        var replies = [Reply]()
        let task = worker.start(attempt, cancel: gate.cancel, schedule: { expire = $0 }, finish: { _, _, _ in
            Issue.record("late result reached reconciliation")
        }) { reply in
            #expect(Thread.isMainThread)
            #expect(worker.busy)
            replies.append(reply)
        }
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()
        expire?()
        expire?()
        #expect(gate.generation == generation + 1)
        #expect(worker.busy)
        #expect(replies.count == 1 && replies.first?.ok == false)
        var rejected = false
        worker.start(attempt, cancel: {}, schedule: { _ in Issue.record("admitted overlapping move") },
                     finish: { _, _, _ in Issue.record("overlapping finish") }, completion: { rejected = !$0.ok })
        #expect(rejected)
        release.signal()
        await task.value
        #expect(!worker.busy && !gate.busy)
        #expect(replies.count == 1)
    }

    @MainActor @Test func settledMoveDisarmsDeadlineBeforeNextMove() async {
        let worker = WorkspaceMove.Worker()
        var expire: (() -> Void)?
        var replies = [Reply]()
        let attempt = WorkspaceMove.Attempt(eligible: { true }, point: { .zero }, prepare: {}, drag: { _ in })
        await worker.start(attempt, cancel: { Issue.record("cancelled a later move") }, schedule: { expire = $0 },
                           finish: { _, _, answer in answer(.ok("done")) }, completion: { replies.append($0) }).value
        expire?()
        #expect(replies.count == 1 && replies.first?.ok == true)
    }

    @Test func versionSelectsExactlyOneRouteEvenWhenDragFails() {
        let move = Command.moveWindowToWorkspace(.next, follow: true)
        for (major, minor, useDrag) in [(26, 9, false), (27, 2, false), (27, 3, true), (28, 0, true)] {
            let os = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
            for command in [move, .targetWindow(7, move), .moveWindowToDisplay(.next, follow: true)] {
                var native = [Command]()
                var drags = 0
                var replies = [Reply]()
                Dispatcher.routeExplicit(command, on: os, run: {
                    native.append($0)
                    return .ok("native")
                }, drag: { target, follow, id, answer in
                    drags += 1
                    #expect(target == .next && follow)
                    #expect(id == (command == move ? nil : 7))
                    answer(.error("no safe point"))
                }, completion: { replies.append($0) })
                let expected = useDrag && (command == move || command == .targetWindow(7, move))
                #expect(native == (expected ? [] : [command]))
                #expect(drags == (expected ? 1 : 0))
                #expect(replies.count == 1 && replies.first?.ok == !expected)
            }
        }
    }

    enum Scenario: CaseIterable { case noPoint, lostFocus, gesture, interrupted }

    @MainActor @Test(arguments: Scenario.allCases) func firstMoveProbesOnceAndRechecksFocus(_ scenario: Scenario) async {
        var checks = 0
        var prepared = 0
        var probes = 0
        var gestures = 0
        let attempt = WorkspaceMove.Attempt(eligible: {
            #expect(Thread.isMainThread)
            checks += 1
            return checks == 1 || scenario != .lostFocus
        }, point: {
            #expect(!Thread.isMainThread)
            probes += 1
            return scenario == .noPoint ? nil : .zero
        }, prepare: {
            #expect(Thread.isMainThread)
            prepared += 1
        }, drag: { _ in
            #expect(!Thread.isMainThread)
            gestures += 1
            if scenario == .interrupted { throw SpaceDragGesture.Failure("cancelled") }
        })
        var replies = [Reply]()
        await WorkspaceMove.Worker().start(attempt, cancel: {}, schedule: { _ in }, finish: { failure, dragged, answer in
            #expect(dragged == (scenario == .gesture || scenario == .interrupted))
            answer(failure ?? .ok("arrived"))
        }, completion: { replies.append($0) }).value
        #expect(checks == 2 && probes == 1)
        #expect(gestures == (scenario == .gesture || scenario == .interrupted ? 1 : 0))
        #expect(prepared == gestures)
        #expect(replies.count == 1 && replies.first?.ok == (scenario == .gesture))
    }
}
