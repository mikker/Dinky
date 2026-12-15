import Foundation
import Testing
@testable import dinky

struct SpaceSwitcherTests {
    private final class World {
        var now: UInt64 = 0
        var current: [String: UInt64] = ["A": 1, "B": 101]
        // Noncontiguous IDs include a full-screen Space between ordinary desktops.
        var spaces: [String: [UInt64]] = ["A": [1, 13, 99, 15, 16, 17], "B": [101, 113, 114]]
        var posts: [String] = []
        var settlements: [String] = []
        var targets: [UInt64] = []
        var duringPost: (() -> Void)?
        var ok = true
        let batches: Bool
        var dock: pid_t? = 42
        var overview = false
        lazy var switcher = SpaceSwitcher(currentSpace: { [unowned self] in current[$0] ?? 0 },
                                         spaceIDs: { [unowned self] in spaces[$0] ?? [] },
                                         swipe: { [unowned self] from, to, uuid in
                                             posts.append("\(uuid):\(from)->\(to)")
                                             let action = duringPost
                                             duringPost = nil
                                             action?()
                                             return ok
                                         }, clock: { [unowned self] in now },
                                         pollAutomatically: false, batchMovement: batches,
                                         dockProcess: { [unowned self] in dock },
                                         overviewActive: { [unowned self] in overview })
        init(batches: Bool = false) {
            self.batches = batches
            switcher.onSettled = { [unowned self] in settlements.append($0) }
            switcher.onTarget = { [unowned self] _, target in targets.append(target) }
        }
        func observe(_ id: UInt64, on uuid: String = "A") {
            current[uuid] = id
            switcher.poll()
        }
    }

    @Test func moveOwnsReturnUntilVerifiedLanding() {
        let w = World()
        #expect(w.switcher.beginMove())
        #expect(!w.switcher.beginMove())
        #expect(!w.switcher.request(101, on: "B"))
        w.observe(13)
        var results = [Bool]()
        w.switcher.settleMove(1, on: "A") { results.append($0); w.switcher.endMove() }
        #expect(!w.switcher.request(15, on: "A"))
        #expect(w.posts == ["A:2->1"])
        #expect(results.isEmpty)
        w.observe(1)
        w.switcher.poll()
        #expect(results == [true])
        #expect(!w.switcher.switching)
    }

    @Test(arguments: [true, false]) func returnFailureCompletesOnceEvenAfterLateLanding(post: Bool) {
        let w = World()
        w.ok = post
        #expect(w.switcher.beginMove())
        var results = [Bool]()
        w.switcher.settleMove(13, on: "A") { results.append($0); w.switcher.endMove() }
        w.now = 2_100_000_000
        w.switcher.poll()
        if post { #expect(!w.switcher.beginMove()) }
        w.observe(13)
        #expect(results == [false])
        #expect(!w.switcher.switching)
    }

    @Test func stalledMovementIsNeverRetriedAndEachStepNeedsAcknowledgment() {
        let w = World()
        var landed = 0
        #expect(w.switcher.request(15, on: "A", landed: { landed += 1 }))
        w.now = 1_200_000_000
        w.switcher.poll()
        #expect(w.posts == ["A:1->2"])
        w.observe(13)
        #expect(w.posts == ["A:1->2", "A:2->3"])
        w.observe(99) // full-screen Space is an actual native ordinal, not a numbered workspace
        #expect(w.posts == ["A:1->2", "A:2->3", "A:3->4"])
        w.observe(15)
        #expect(landed == 1)
        #expect(w.settlements == ["A"])
        #expect(!w.switcher.switching)
    }

    @Test func retargetToObservedOriginCannotReversePendingMovement() {
        let w = World()
        var oldArrival = false
        var latestArrival = false
        _ = w.switcher.request(15, on: "A", landed: { oldArrival = true })
        _ = w.switcher.request(1, on: "A", landed: { latestArrival = true })
        w.now = 1_500_000_000
        w.switcher.poll()
        #expect(w.posts.count == 1)
        #expect(!latestArrival)
        w.observe(13)
        #expect(w.posts.last == "A:2->1")
        w.observe(1)
        #expect(!oldArrival)
        #expect(latestArrival)
    }

    @Test func giveUpRetainsNativeOwnershipAndLateLandingDoesNotActivate() {
        let w = World()
        var arrived = false
        _ = w.switcher.request(15, on: "A", landed: { arrived = true })
        w.now = 2_000_000_001
        w.switcher.poll()
        #expect(w.switcher.target(on: "A") == nil)
        #expect(w.switcher.destination(on: "A") == 13)
        #expect(w.switcher.switching)
        #expect(w.settlements == ["A"])
        w.now = 4_000_000_000
        w.switcher.poll()
        #expect(w.posts.count == 1)
        #expect(w.switcher.switching)
        w.observe(13)
        #expect(!arrived)
        #expect(!w.switcher.switching)
        #expect(w.switcher.destination(on: "A") == nil)
        #expect(w.settlements == ["A"])
        #expect(w.posts.count == 1)
    }

    @Test(arguments: [false, true]) func stalledMovementAbandonsAfterGraceAndAllowsFreshRequest(batches: Bool) {
        let w = World(batches: batches)
        var firstArrived = false
        var secondArrived = false
        let firstPost = batches ? "A:1->4" : "A:1->2"
        let secondPost = batches ? "A:1->6" : "A:1->2"
        _ = w.switcher.request(15, on: "A", landed: { firstArrived = true })
        w.now = 2_000_000_001
        w.switcher.poll()
        w.now = 5_000_000_000
        w.switcher.poll()
        #expect(w.switcher.switching)
        w.now = 5_000_000_001
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(w.switcher.destination(on: "A") == nil)
        #expect(!firstArrived)
        #expect(w.posts == [firstPost])
        #expect(w.settlements == ["A"])

        #expect(w.switcher.request(17, on: "A", landed: { secondArrived = true }))
        #expect(w.posts == [firstPost, secondPost])
        if batches {
            w.observe(17)
        } else {
            for id: UInt64 in [13, 99, 15, 16, 17] { w.observe(id) }
        }
        #expect(secondArrived)
        #expect(!w.switcher.switching)
    }

    @Test func abandonmentSettlesQueuedRequestWithoutPosting() {
        let w = World(batches: true)
        var secondArrived = false
        _ = w.switcher.request(15, on: "A")
        w.now = 2_500_000_000
        w.switcher.poll()
        w.now = 4_000_000_000
        _ = w.switcher.request(17, on: "A", landed: { secondArrived = true })
        w.now = 5_000_000_001
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(!secondArrived)
        #expect(w.posts == ["A:1->4"])
        #expect(w.settlements == ["A", "A"])
    }

    @Test func intermediateProgressExtendsAbandonWindowUntilHardCap() {
        let w = World(batches: true)
        _ = w.switcher.request(15, on: "A")
        w.now = 3_000_000_000
        w.observe(13)
        w.now = 7_000_000_000
        w.switcher.poll()
        #expect(w.switcher.switching)
        w.now = 8_000_000_001
        w.switcher.poll()
        #expect(!w.switcher.switching)

        let capped = World(batches: true)
        _ = capped.switcher.request(15, on: "A")
        for (t, space): (UInt64, UInt64) in [(3_000_000_000, 13), (6_000_000_000, 99), (9_000_000_000, 13)] {
            capped.now = t
            capped.observe(space)
            #expect(capped.switcher.switching)
        }
        capped.now = 10_000_000_001
        capped.switcher.poll()
        #expect(!capped.switcher.switching)
    }

    @Test func samePassAbandonmentSettlesOnceAndAllowsFreshReentrantRequest() {
        let w = World()
        var firstArrived = false
        var reentrantArrived = false
        w.switcher.onSettled = { uuid in
            w.settlements.append(uuid)
            if w.settlements.count == 1 {
                w.now += 1_000_000_000
                _ = w.switcher.request(17, on: uuid, landed: { reentrantArrived = true })
            }
        }
        _ = w.switcher.request(15, on: "A", landed: { firstArrived = true })
        w.now = 6_000_000_000
        w.switcher.poll()
        #expect(w.switcher.switching)
        #expect(w.switcher.target(on: "A") == 17)
        #expect(w.settlements == ["A"])
        #expect(w.posts == ["A:1->2", "A:1->2"])
        #expect(!firstArrived)
        for id: UInt64 in [13, 99, 15, 16, 17] { w.observe(id) }
        #expect(reentrantArrived)
        #expect(!w.switcher.switching)
        #expect(w.settlements == ["A", "A"])
    }

    @Test func abandonmentDuringStallWithUnsettledRequestSettlesOnce() {
        let w = World()
        var arrived = false
        _ = w.switcher.request(15, on: "A", landed: { arrived = true })
        w.now = 6_000_000_000
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(!arrived)
        #expect(w.settlements == ["A"])
        #expect(w.posts == ["A:1->2"])
    }

    @Test func newRequestsAfterGiveUpCoalesceBehindUnresolvedNativeMovement() {
        let w = World()
        _ = w.switcher.request(15, on: "A")
        w.now = 2_000_000_001
        w.switcher.poll()
        _ = w.switcher.request(1, on: "A")
        _ = w.switcher.request(17, on: "A")
        w.switcher.poll()
        #expect(w.posts == ["A:1->2"])
        w.observe(13)
        #expect(w.posts == ["A:1->2", "A:2->3"])
        #expect(w.switcher.target(on: "A") == 17)
    }

    @Test func retargetToPendingEndpointCompletesWithoutPostingObsoleteRemainingSteps() {
        let w = World()
        var arrived = false
        _ = w.switcher.request(17, on: "A")
        _ = w.switcher.request(13, on: "A", landed: { arrived = true })
        w.switcher.poll()
        #expect(w.posts == ["A:1->2"])
        #expect(!arrived)
        w.observe(13)
        #expect(w.posts == ["A:1->2"])
        #expect(arrived)
    }

    @Test func reentrantRequestsAndOtherDisplaysDoNotPostInsideCursorWarp() {
        let w = World()
        w.duringPost = {
            _ = w.switcher.request(1, on: "A")
            _ = w.switcher.request(114, on: "B")
            w.switcher.poll()
            #expect(w.posts == ["A:1->2"])
        }
        _ = w.switcher.request(15, on: "A")
        w.switcher.poll()
        #expect(w.posts == ["A:1->2", "B:1->2"])
        w.observe(13)
        #expect(w.posts.last == "A:2->1")
        w.observe(113, on: "B")
        #expect(w.posts.last == "B:2->3")
        w.observe(1)
        w.observe(114, on: "B")
        #expect(Set(w.settlements) == ["A", "B"])
        #expect(!w.switcher.switching)
    }

    @Test func missingRetargetIsRejectedOnlyAfterPendingMovementLands() {
        let w = World()
        _ = w.switcher.request(15, on: "A")
        _ = w.switcher.request(999, on: "A")
        w.switcher.poll()
        #expect(w.switcher.target(on: "A") == 999)
        w.observe(13)
        #expect(!w.switcher.switching)
        #expect(w.posts.count == 1)
        #expect(w.settlements == ["A"])
    }

    @Test func reverseJourneyUsesFreshNativeOrdinalsAndOnlyLatestArrival() {
        let w = World()
        w.current["A"] = 17
        var obsoleteArrival = false
        var latestArrivals = 0
        _ = w.switcher.request(1, on: "A", landed: { obsoleteArrival = true })
        _ = w.switcher.request(1, on: "A", landed: { latestArrivals += 1 })
        for id: UInt64 in [16, 15, 99, 13, 1] { w.observe(id) }
        #expect(w.posts == ["A:6->5", "A:5->4", "A:4->3", "A:3->2", "A:2->1"])
        #expect(w.targets == [1])
        #expect(!obsoleteArrival)
        #expect(latestArrivals == 1)
    }

    @Test func giveUpBudgetIsPerPendingStepNotWholeJourney() {
        let w = World()
        var arrived = false
        _ = w.switcher.request(15, on: "A", landed: { arrived = true })
        for id: UInt64 in [13, 99, 15] {
            w.now += 1_500_000_000
            w.observe(id)
        }
        #expect(arrived)
        #expect(!w.switcher.switching)
        #expect(w.settlements == ["A"])
    }

    @Test func removedPendingDestinationInvalidatesRatherThanReplaysTheRequest() {
        let w = World()
        var arrived = false
        _ = w.switcher.request(15, on: "A")
        w.spaces["A"] = [1, 99, 15, 16, 17]
        _ = w.switcher.request(17, on: "A", landed: { arrived = true })
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(!arrived)
        #expect(w.posts == ["A:1->2"])
        #expect(w.settlements == ["A"])
    }

    @Test func disconnectReleasesOnlyThatDisplaysFlight() {
        let w = World()
        _ = w.switcher.request(15, on: "A")
        _ = w.switcher.request(114, on: "B")
        w.spaces.removeValue(forKey: "A")
        w.current.removeValue(forKey: "A")
        w.switcher.poll()
        #expect(w.switcher.target(on: "A") == nil)
        #expect(w.switcher.target(on: "B") == 114)
        #expect(w.switcher.switching)
        #expect(w.settlements == ["A"])
        w.observe(113, on: "B")
        w.observe(114, on: "B")
        #expect(!w.switcher.switching)
        #expect(w.posts == ["A:1->2", "B:1->2", "B:2->3"])
    }

    @Test(arguments: [true, false]) func dockReplacementReleasesLostMovementWithoutObsoleteArrival(giveUpFirst: Bool) {
        let w = World()
        var arrived = false
        _ = w.switcher.request(15, on: "A", landed: { arrived = true })
        if giveUpFirst {
            w.now = 3_000_000_000
            w.switcher.poll()
        }
        w.dock = 43 // actual native queue owner changed, not just elapsed time
        w.observe(13) // even a coincident endpoint cannot activate the obsolete request
        #expect(!w.switcher.switching)
        #expect(!arrived)
        #expect(w.settlements == ["A"])
        #expect(w.posts == ["A:1->2"])
        _ = w.switcher.request(15, on: "A")
        #expect(w.posts == ["A:1->2", "A:2->3"])
    }

    @Test func missedEndpointDuringPhysicalGestureIsNotProofQueuedMovementWasCancelled() {
        let w = World()
        var arrived = false
        _ = w.switcher.request(15, on: "A", landed: { arrived = true })
        w.observe(99) // a physical gesture can move first, while our 1->13 is still pending
        w.now = 3_000_000_000
        w.switcher.poll()
        #expect(w.switcher.switching)
        #expect(!arrived)
        #expect(w.posts == ["A:1->2"])
        w.dock = nil // confirmed native owner exit is an explicit recovery boundary
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(w.settlements == ["A"])
    }

    @Test func augmentedBatchIsAcknowledgedBeforeRetargetingWithoutIntermediateActivation() {
        let w = World(batches: true)
        var obsoleteArrival = false
        var latestArrival = false
        _ = w.switcher.request(15, on: "A", landed: { obsoleteArrival = true })
        w.observe(13)
        _ = w.switcher.request(1, on: "A", landed: { latestArrival = true })
        #expect(w.posts == ["A:1->4"])
        #expect(w.settlements.isEmpty)
        w.observe(15)
        #expect(w.posts == ["A:1->4", "A:4->1"])
        #expect(!obsoleteArrival)
        #expect(!latestArrival)
        w.observe(1)
        #expect(latestArrival)
        #expect(w.settlements == ["A"])
        #expect(!w.switcher.switching)
    }

    @Test func augmentedGiveUpRetainsTheWholePostedBatchEndpoint() {
        let w = World(batches: true)
        var obsoleteArrival = false
        _ = w.switcher.request(15, on: "A", landed: { obsoleteArrival = true })
        w.now = 3_000_000_000
        w.switcher.poll()
        #expect(w.switcher.target(on: "A") == nil)
        #expect(w.switcher.destination(on: "A") == 15)
        _ = w.switcher.request(17, on: "A")
        w.observe(13)
        #expect(w.posts == ["A:1->4"])
        w.observe(15)
        #expect(w.posts == ["A:1->4", "A:4->6"])
        w.observe(17)
        #expect(!obsoleteArrival)
        #expect(w.settlements == ["A", "A"])
        #expect(!w.switcher.switching)
    }

    @Test(arguments: [true, false]) func failedPostReleasesOwnershipWithoutArrival(batches: Bool) {
        let w = World(batches: batches)
        w.ok = false
        var arrived = false
        _ = w.switcher.request(15, on: "A", landed: { arrived = true })
        #expect(!w.switcher.switching)
        #expect(!arrived)
        #expect(w.settlements == ["A"])
    }

    @Test(arguments: [false, true]) func requestDuringMissionControlDefersPostUntilExit(batches: Bool) {
        let w = World(batches: batches)
        w.overview = true
        var oldArrived = false
        var latestArrived = false
        #expect(w.switcher.request(15, on: "A", landed: { oldArrived = true }))
        #expect(w.posts.isEmpty)
        #expect(w.switcher.switching)
        #expect(w.switcher.target(on: "A") == 15)

        w.now = 200_000_000
        #expect(w.switcher.request(17, on: "A", landed: { latestArrived = true }))
        w.switcher.poll()
        #expect(w.posts.isEmpty)

        w.overview = false
        w.now = 500_000_000
        w.switcher.poll()
        #expect(w.posts == [batches ? "A:1->6" : "A:1->2"])
        if batches {
            w.observe(17)
        } else {
            for id: UInt64 in [13, 99, 15, 16, 17] { w.observe(id) }
        }
        #expect(!oldArrived)
        #expect(latestArrived)
        #expect(!w.switcher.switching)
        #expect(w.settlements == ["A"])
    }

    @Test func requestDuringMissionControlGivesUpWithoutStallingAfterTimeout() {
        let w = World(batches: true)
        w.overview = true
        var arrived = false
        #expect(w.switcher.request(15, on: "A", landed: { arrived = true }))
        w.now = 2_000_000_001
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(w.switcher.destination(on: "A") == nil)
        #expect(w.posts.isEmpty)
        #expect(!arrived)
        #expect(w.settlements == ["A"])

        w.overview = false
        w.now = 3_000_000_000
        w.switcher.poll()
        #expect(w.posts.isEmpty)

        #expect(w.switcher.request(17, on: "A", landed: { arrived = true }))
        #expect(w.posts == ["A:1->6"])
        w.observe(17)
        #expect(arrived)
        #expect(!w.switcher.switching)
    }

    @Test func externalSpaceChangeDuringMissionControlCancelsDeferredRequest() {
        let w = World(batches: true)
        w.overview = true
        var arrived = false
        #expect(w.switcher.request(15, on: "A", landed: { arrived = true }))
        w.observe(13)
        #expect(!w.switcher.switching)
        #expect(!arrived)
        #expect(w.posts.isEmpty)
        #expect(w.settlements == ["A"])

        w.overview = false
        w.switcher.poll()
        #expect(w.posts.isEmpty)
    }

    @Test func nativeArrivalAtRequestedSpaceDuringMissionControlCompletesOnExit() {
        let w = World(batches: true)
        w.overview = true
        var arrived = false
        #expect(w.switcher.request(15, on: "A", landed: { arrived = true }))
        w.observe(15)
        #expect(w.switcher.switching)
        #expect(!arrived)
        #expect(w.posts.isEmpty)

        w.overview = false
        w.switcher.poll()
        #expect(!w.switcher.switching)
        #expect(arrived)
        #expect(w.posts.isEmpty)
        #expect(w.settlements == ["A"])
    }

    @Test func multiStepSwitchPausesNextStepIfMissionControlOpensBetweenLandings() {
        let w = World(batches: false)
        var arrived = false
        #expect(w.switcher.request(15, on: "A", landed: { arrived = true }))
        #expect(w.posts == ["A:1->2"])

        w.overview = true
        w.now = 1_500_000_000
        w.observe(13)
        #expect(w.posts == ["A:1->2"])
        #expect(w.switcher.switching)
        #expect(!arrived)

        w.now = 2_500_000_000
        w.switcher.poll()
        #expect(w.switcher.switching)
        #expect(w.posts == ["A:1->2"])

        w.overview = false
        w.switcher.poll()
        #expect(w.posts == ["A:1->2", "A:2->3"])
        w.observe(99)
        #expect(w.posts == ["A:1->2", "A:2->3", "A:3->4"])
        w.observe(15)
        #expect(arrived)
        #expect(!w.switcher.switching)
    }
}
