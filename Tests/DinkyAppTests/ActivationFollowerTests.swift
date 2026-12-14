import CoreGraphics
import Foundation
import Testing
@testable import dinky

struct ActivationFollowerTests {
    private func makeWindow(
        id: UInt32 = 1,
        pid: pid_t = 42,
        spaceID: UInt64 = 10,
        normal: Bool = true,
        minimized: Bool = false
    ) -> Window {
        Window(
            identity: Window.Identity(id: id, pid: pid, firstSeen: Date()),
            appName: "Notes",
            bundleID: "com.apple.Notes",
            frame: CGRect(x: 0, y: 0, width: 400, height: 300),
            level: 0,
            spaceID: spaceID,
            isOrderedIn: normal,
            isDocument: true,
            isVisible: normal,
            isMinimized: minimized,
            cornerRadius: 0
        )
    }

    @Test func resolveFollowWithRefreshFindsWindowAfterRefreshingStaleNonNormalEntries() {
        var isNormal = false
        var refreshedKnown = 0
        var reconciledAll = 0

        let target = resolveFollowWithRefresh(
            findTarget: { isNormal ? UInt64(10) : nil },
            refreshKnownNonNormal: {
                refreshedKnown += 1
                isNormal = true
                return true
            },
            reconcileAll: { reconciledAll += 1 }
        )

        #expect(target == 10)
        #expect(refreshedKnown == 1)
        #expect(reconciledAll == 0)
    }

    @Test func resolveFollowWithRefreshFallsBackToFullReconcileForNewlyCreatedHiddenSpaceWindow() {
        var found = false
        var refreshedKnown = 0
        var reconciledAll = 0

        let target = resolveFollowWithRefresh(
            findTarget: { found ? UInt64(10) : nil },
            refreshKnownNonNormal: {
                refreshedKnown += 1
                return false
            },
            reconcileAll: {
                reconciledAll += 1
                found = true
            }
        )

        #expect(target == 10)
        #expect(refreshedKnown == 1)
        #expect(reconciledAll == 1)
    }

    @Test func resolveFollowWithRefreshSkipsRefreshWhenNormalWindowAlreadyKnown() {
        var refreshedKnown = 0
        var reconciledAll = 0

        let target = resolveFollowWithRefresh(
            findTarget: { UInt64(10) },
            refreshKnownNonNormal: {
                refreshedKnown += 1
                return true
            },
            reconcileAll: { reconciledAll += 1 }
        )

        #expect(target == 10)
        #expect(refreshedKnown == 0)
        #expect(reconciledAll == 0)
    }

    @Test func pendingFollowFollowsOnceWhenReopenedWindowBecomesNormalOnOtherSpace() {
        var pending = PendingActivationFollow()
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 7, now: 1_000, window: 1_750)

        // Unrelated app and still-minimized windows are ignored.
        let otherApp = makeWindow(id: 2, pid: 99, spaceID: 10, normal: true)
        #expect(pending.handleWindow(otherApp, spaceID: 10, enabled: true, currentActivation: 7, now: 1_200) == .stay)

        let stillHidden = makeWindow(id: 1, pid: 42, spaceID: 10, normal: false, minimized: true)
        #expect(pending.handleWindow(stillHidden, spaceID: 10, enabled: true, currentActivation: 7, now: 1_300) == .stay)

        // A settling window whose Space ID is not yet reported (0) does not burn the pending follow.
        let settling = makeWindow(id: 1, pid: 42, spaceID: 0, normal: true)
        #expect(pending.handleWindow(settling, spaceID: 0, enabled: true, currentActivation: 7, now: 1_350) == .stay)
        #expect(pending.entry != nil)

        // Notes unminimizes on workspace 1 (Space 10) within the deadline: follow once and clear.
        let reopened = makeWindow(id: 1, pid: 42, spaceID: 10, normal: true)
        #expect(pending.handleWindow(reopened, spaceID: 10, enabled: true, currentActivation: 7, now: 1_500)
                == .follow(pid: 42, name: "Notes"))
        #expect(pending.entry == nil)

        // A second update for the same window does not follow again.
        #expect(pending.handleWindow(reopened, spaceID: 10, enabled: true, currentActivation: 7, now: 1_600) == .stay)
    }

    @Test func pendingFollowCancelsWhenNewWindowOpensOnCurrentSpace() {
        var pending = PendingActivationFollow()
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 7, now: 1_000, window: 1_750)

        let localWindow = makeWindow(id: 5, pid: 42, spaceID: 30, normal: true)
        #expect(pending.handleWindow(localWindow, spaceID: 30, enabled: true, currentActivation: 7, now: 1_400) == .cancel)
        #expect(pending.entry == nil)
    }

    @Test func pendingFollowCancelsOnAnotherActivationOrDisableOrClear() {
        var pending = PendingActivationFollow()
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 7, now: 1_000, window: 1_750)

        let reopened = makeWindow(id: 1, pid: 42, spaceID: 10, normal: true)
        // Newer activation invalidates.
        #expect(pending.handleWindow(reopened, spaceID: 10, enabled: true, currentActivation: 8, now: 1_200) == .cancel)
        #expect(pending.entry == nil)

        // Disabled state invalidates.
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 9, now: 2_000, window: 1_750)
        #expect(pending.handleWindow(reopened, spaceID: 10, enabled: false, currentActivation: 9, now: 2_200) == .cancel)
        #expect(pending.entry == nil)

        // Space change clears explicitly.
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 10, now: 3_000, window: 1_750)
        pending.clear()
        #expect(pending.handleWindow(reopened, spaceID: 10, enabled: true, currentActivation: 10, now: 3_200) == .stay)
    }

    @Test func pendingFollowExpiresAfterDeadlineWithoutSpuriousSwitch() {
        var pending = PendingActivationFollow()
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 7, now: 1_000, window: 1_750)

        // Not due before deadline.
        let beforeDeadline = pending.expireIfDue(activation: 7, now: 2_749)
        #expect(!beforeDeadline)
        #expect(pending.entry != nil)

        // Wrong activation does not expire the current entry.
        let wrongActivation = pending.expireIfDue(activation: 6, now: 3_000)
        #expect(!wrongActivation)
        #expect(pending.entry != nil)

        // Late window arrival after deadline expires without following.
        let lateWindow = makeWindow(id: 1, pid: 42, spaceID: 10, normal: true)
        #expect(pending.handleWindow(lateWindow, spaceID: 10, enabled: true, currentActivation: 7, now: 2_751) == .expire)
        #expect(pending.entry == nil)

        // Timer expiry clears the entry when no window ever appeared.
        pending.arm(pid: 42, name: "Notes", originSpace: 30, activation: 8, now: 4_000, window: 1_750)
        let expired = pending.expireIfDue(activation: 8, now: 5_750)
        #expect(expired)
        #expect(pending.entry == nil)
    }

    @Test func missionControlTracksOverviewStateSettleWindowAndGeneration() {
        var now: UInt64 = 1_000
        let screen = CGSize(width: 1728, height: 1117)
        let mc = MissionControl(clock: { now }, screenSizes: { [screen] })
        var observed: [Bool] = []
        mc.observe { observed.append($0) }

        let overview = Window(
            identity: Window.Identity(id: 99, pid: 619, firstSeen: Date()),
            appName: "WindowManager",
            bundleID: "com.apple.WindowManager",
            frame: CGRect(origin: .zero, size: screen),
            level: 19,
            spaceID: 1,
            isOrderedIn: true,
            isDocument: false,
            isVisible: true,
            isMinimized: false,
            cornerRadius: 0
        )
        let idleModel = WindowModel(windows: [])
        let activeModel = WindowModel(windows: [overview])

        #expect(!mc.isTransitioning(settleWindow: 300))
        let initialGeneration = mc.generation

        now = 2_000
        #expect(mc.update(from: activeModel))
        #expect(!mc.update(from: activeModel))
        #expect(mc.active)
        #expect(mc.generation == initialGeneration + 1)
        #expect(mc.isTransitioning(settleWindow: 0))
        #expect(mc.isTransitioning(settleWindow: 300))

        now = 3_000
        #expect(mc.update(from: idleModel))
        #expect(!mc.active)
        #expect(mc.generation == initialGeneration + 2)
        #expect(observed == [true, false])

        now = 3_020
        #expect(!mc.isTransitioning(settleWindow: 0))
        #expect(mc.isTransitioning(settleWindow: 100))
        #expect(mc.isTransitioning(settleWindow: 300))

        now = 3_100
        #expect(!mc.isTransitioning(settleWindow: 100))
        #expect(mc.isTransitioning(settleWindow: 300))

        now = 3_300
        #expect(!mc.isTransitioning(settleWindow: 300))
    }
}
