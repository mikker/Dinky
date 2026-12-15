import Foundation
import Testing
import DinkyPrivate
@testable import dinky

struct BridgedDiagnosticsTests {
    @Test func `Read-only bridged move probe resolves on supported SkyLight`() {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            #expect(dinky_can_move_windows())
        }
    }

    @Test func `Log scan is gated to macOS 27.3 and later`() {
        #expect(!WorkspaceMove.requiresDrag(on: .init(majorVersion: 26, minorVersion: 4, patchVersion: 0)))
        #expect(!WorkspaceMove.requiresDrag(on: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1)))
        #expect(WorkspaceMove.requiresDrag(on: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)))
        #expect(WorkspaceMove.requiresDrag(on: .init(majorVersion: 28, minorVersion: 0, patchVersion: 0)))
    }

    @Test func `Parses WindowManager bridged rejections only for dinky and deduplicates`() {
        let log = """
        Timestamp               Ty Process[PID:TID]
        2026-11-17 14:10:01.123 Df WindowManager[412:1a2b] [com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation SLSBridgedMoveWindowsToManagedSpaceOperation from (900) yabai
        2026-11-17 14:10:02.456 Df WindowManager[412:1a2b] [com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation SLSBridgedMoveWindowsToManagedSpaceOperation from (1234) dinky
        2026-11-17 14:10:03.789 Df WindowManager[412:1a2b] [com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation SLSBridgedMoveWindowsToManagedSpaceOperation from (1234) dinky
        2026-11-17 14:10:04.000 Df WindowManager[412:1a2b] [com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation SLSBridgedSpaceCreateOperation from (1234) dinky
        2026-11-17 14:10:05.000 Df WindowManager[412:1a2b] [com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation  from (1234) dinky
        2026-11-17 14:10:06.000 Df WindowManager[412:1a2b] unrelated log line
        """

        #expect(bridgedRejections(in: log) == [
            "SLSBridgedMoveWindowsToManagedSpaceOperation",
            "SLSBridgedSpaceCreateOperation",
        ])
        #expect(bridgedRejections(in: log, processName: "yabai") == [
            "SLSBridgedMoveWindowsToManagedSpaceOperation",
        ])
        #expect(bridgedRejections(in: "Timestamp               Ty Process[PID:TID]\n").isEmpty)
    }

    @Test func `Doctor reports only observed rejections and does not imply scan when skipped`() {
        let missingAPI = bridgedOperationStatus(moveAPIAvailable: false, logCheck: .skipped)
        #expect(missingAPI.error)
        #expect(missingAPI.message.contains("unavailable in SkyLight"))

        let rejectedOne = bridgedOperationStatus(
            moveAPIAvailable: true,
            logCheck: .checked(["SLSBridgedMoveWindowsToManagedSpaceOperation"])
        )
        #expect(rejectedOne.error)
        #expect(rejectedOne.message == "WindowManager recently rejected dinky's bridged operation (SLSBridgedMoveWindowsToManagedSpaceOperation)")
        #expect(!rejectedOne.message.contains("SIP"))

        let rejectedMany = bridgedOperationStatus(
            moveAPIAvailable: true,
            logCheck: .checked(["SLSBridgedMoveWindowsToManagedSpaceOperation", "SLSBridgedSpaceCreateOperation"])
        )
        #expect(rejectedMany.error)
        #expect(rejectedMany.message == "WindowManager recently rejected dinky's bridged operations (SLSBridgedMoveWindowsToManagedSpaceOperation, SLSBridgedSpaceCreateOperation)")

        let clean = bridgedOperationStatus(moveAPIAvailable: true, logCheck: .checked([]))
        #expect(!clean.error)
        #expect(clean.message.contains("no recent WindowManager rejections"))

        let skipped = bridgedOperationStatus(moveAPIAvailable: true, logCheck: .skipped)
        #expect(!skipped.error)
        #expect(skipped.message == "bridged window move API is available")
        #expect(!skipped.message.contains("rejections"))

        let logUnavailable = bridgedOperationStatus(moveAPIAvailable: true, logCheck: .failed)
        #expect(!logUnavailable.error)
        #expect(logUnavailable.message.contains("could not inspect recent WindowManager logs"))
    }

    @Test func `Failed move messages are concise without overclaiming cause`() {
        let undispatched = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: false,
                                              sourceSpace: 7, currentSpace: 7)
        #expect(undispatched == "move failed: could not dispatch bridged window move; see `dinky doctor`")

        let unknown = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: true,
                                         sourceSpace: 7, currentSpace: 0)
        #expect(unknown == "window 42 did not arrive on workspace 2 (current Space unknown)")

        let stayed = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: true,
                                        sourceSpace: 7, currentSpace: 7)
        #expect(stayed == "window 42 stayed on Space 7 instead of moving to workspace 2; see `dinky doctor`")

        let elsewhere = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: true,
                                           sourceSpace: 7, currentSpace: 9)
        #expect(elsewhere == "window 42 did not arrive on workspace 2 (now on Space 9); see `dinky doctor`")
    }
}
