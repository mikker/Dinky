import Foundation
import DinkyConfig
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
        #expect(move.reply(beforeFocus: [40], afterFocus: [40], failure: nil, dragged: true).ok)
        #expect(move.reply(beforeFocus: [40], afterFocus: [40], failure: .error("timeout"), dragged: false).ok)
        #expect(!move.reply(beforeFocus: [40], afterFocus: [40], failure: .error("input"), dragged: true).ok)
        for spaces: [UInt64] in [[], [10], [10, 40], [99]] {
            #expect(!move.reply(beforeFocus: spaces, afterFocus: [40], failure: nil, dragged: true).ok)
            #expect(!move.reply(beforeFocus: [40], afterFocus: spaces, failure: nil, dragged: true).ok)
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

    enum Stall: CaseIterable { case bridge, point, drag }

    @MainActor @Test(arguments: Stall.allCases) func deadlineAnswersBeforeWorkerExits(_ stall: Stall) async {
        let worker = WorkspaceMove.Worker()
        let gate = SpaceDragGesture.Gate()
        let generation = gate.generation
        let release = DispatchSemaphore(value: 0)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        func block() {
            signal.yield(())
            #expect(release.wait(timeout: .now() + 5) == .success)
        }
        let attempt = WorkspaceMove.Attempt(bridge: {
            if stall == .bridge { block() }
            return .error("bridge")
        }, eligible: { true }, point: {
            #expect(stall != .bridge)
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
        let attempt = WorkspaceMove.Attempt(bridge: { nil }, eligible: { true }, point: { nil }, prepare: {}, drag: { _ in })
        await worker.start(attempt, cancel: { Issue.record("cancelled a later move") }, schedule: { expire = $0 },
                           finish: { _, _, answer in answer(.ok("done")) }, completion: { replies.append($0) }).value
        expire?()
        #expect(replies.count == 1 && replies.first?.ok == true)
    }

    @MainActor private func perform(_ worker: WorkspaceMove.Worker, bridge: @escaping () -> Reply?,
                                    point: CGPoint? = .zero, verified: Bool = true) async -> Bool {
        let attempt = WorkspaceMove.Attempt(bridge: bridge, eligible: { true }, point: { point }, prepare: {}, drag: { _ in })
        var dragged = false
        var replies = [Reply]()
        await worker.start(attempt, cancel: {}, schedule: { _ in }, finish: { failure, usedDrag, answer in
            dragged = usedDrag
            answer(failure ?? (verified ? .ok("arrived") : .error("lost focus")))
        }, completion: { replies.append($0) }).value
        #expect(replies.count == 1 && replies.first?.ok == verified)
        return dragged
    }

    @MainActor @Test func verifiedFallbackSkipsBridgeWithoutExtendingCooldown() async {
        var now = ContinuousClock.now
        let worker = WorkspaceMove.Worker(now: { now })
        let fallback = await perform(worker, bridge: { .error("timeout") })
        #expect(fallback)
        now += .seconds(29)
        let direct = await perform(worker, bridge: { Issue.record("dispatched bridge during cooldown"); return nil })
        #expect(direct)
        now += .seconds(1)
        let expired = await perform(worker, bridge: { nil })
        #expect(!expired)
    }

    @MainActor @Test func missingTitleBarStillTriesBridgeAndSuccessClearsCooldown() async {
        let worker = WorkspaceMove.Worker()
        _ = await perform(worker, bridge: { .error("timeout") })
        var called = false
        let native = await perform(worker, bridge: { called = true; return nil }, point: nil)
        #expect(called && !native)
        let next = await perform(worker, bridge: { nil })
        #expect(!next)
    }

    @MainActor @Test func unverifiedFallbackDoesNotSkipBridge() async {
        let worker = WorkspaceMove.Worker()
        let fallback = await perform(worker, bridge: { .error("timeout") }, verified: false)
        #expect(fallback)
        let next = await perform(worker, bridge: { nil })
        #expect(!next)
    }

    @MainActor @Test(arguments: [true, false]) func cooldownRechecksEligibilityAfterProbe(hasPoint: Bool) async {
        let attempt = WorkspaceMove.Attempt(bridge: { Issue.record("late bridge"); return nil }, eligible: { false },
                                            point: { hasPoint ? .zero : nil }, prepare: { Issue.record("late prepare") },
                                            drag: { _ in Issue.record("late drag") })
        let outcome = await attempt.run(preferDrag: true)
        #expect(outcome.failure != nil && !outcome.dragged)
    }

    enum Scenario: CaseIterable { case bridge, staleSource, noPoint, lostFocus, gesture, interrupted }

    @MainActor @Test(arguments: Scenario.allCases) func onlyRetryAStableFailure(_ scenario: Scenario) async {
        var checks = 0
        var prepared = 0
        let attempt = WorkspaceMove.Attempt(bridge: {
            #expect(!Thread.isMainThread)
            return scenario == .bridge ? nil : .error("bridge")
        }, eligible: {
            #expect(Thread.isMainThread)
            checks += 1
            return scenario != .staleSource && (scenario != .lostFocus || checks == 1)
        }, point: {
            #expect(!Thread.isMainThread)
            #expect(scenario != .bridge && scenario != .staleSource)
            return scenario == .noPoint ? nil : .zero
        }, prepare: {
            #expect(Thread.isMainThread)
            prepared += 1
        }, drag: { _ in
            #expect(!Thread.isMainThread)
            #expect(scenario == .gesture || scenario == .interrupted)
            if scenario == .interrupted { throw SpaceDragGesture.Failure("cancelled") }
        })
        let outcome = await attempt.run()
        #expect(outcome.dragged == (scenario == .gesture || scenario == .interrupted))
        #expect(prepared == (outcome.dragged ? 1 : 0))
        #expect((outcome.failure == nil) == (scenario == .bridge || scenario == .gesture))
        #expect(checks == (scenario == .bridge ? 0 : scenario == .staleSource || scenario == .noPoint ? 1 : 2))
    }
}
