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

    @Test func `Doctor reports error only when bridged API is missing or rejection is observed`() {
        let missingAPI = bridgedOperationStatus(moveAPIAvailable: false, rejectedOperations: [], logCheckFailed: false)
        #expect(missingAPI.error)
        #expect(missingAPI.message.contains("unavailable in SkyLight"))

        let rejectedOne = bridgedOperationStatus(
            moveAPIAvailable: true,
            rejectedOperations: ["SLSBridgedMoveWindowsToManagedSpaceOperation"],
            logCheckFailed: false
        )
        #expect(rejectedOne.error)
        #expect(rejectedOne.message.contains("SLSBridgedMoveWindowsToManagedSpaceOperation"))
        #expect(rejectedOne.message.contains("operation ("))
        #expect(rejectedOne.message.contains("SIP enabled"))

        let rejectedMany = bridgedOperationStatus(
            moveAPIAvailable: true,
            rejectedOperations: ["SLSBridgedMoveWindowsToManagedSpaceOperation", "SLSBridgedSpaceCreateOperation"],
            logCheckFailed: false
        )
        #expect(rejectedMany.error)
        #expect(rejectedMany.message.contains("operations (SLSBridgedMoveWindowsToManagedSpaceOperation, SLSBridgedSpaceCreateOperation)"))

        let clean = bridgedOperationStatus(moveAPIAvailable: true, rejectedOperations: [], logCheckFailed: false)
        #expect(!clean.error)
        #expect(clean.message.contains("no recent WindowManager rejections"))

        let logUnavailable = bridgedOperationStatus(moveAPIAvailable: true, rejectedOperations: [], logCheckFailed: true)
        #expect(!logUnavailable.error)
        #expect(logUnavailable.message.contains("could not inspect recent WindowManager logs"))
    }

    @Test func `Failed move messages are actionable without claiming OS rejection`() {
        let undispatched = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: false,
                                              sourceSpace: 7, currentSpace: 7)
        #expect(undispatched.contains("unavailable"))
        #expect(undispatched.contains("dinky doctor"))

        let vanished = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: true,
                                          sourceSpace: 7, currentSpace: 0)
        #expect(vanished.contains("no longer on any Space"))
        #expect(!vanished.contains("WindowManager"))

        let stayed = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: true,
                                        sourceSpace: 7, currentSpace: 7)
        #expect(stayed.contains("stayed on Space 7"))
        #expect(stayed.contains("workspace 2"))
        #expect(stayed.contains("dinky doctor"))
        #expect(stayed.contains("check for WindowManager rejections"))

        let elsewhere = moveFailureMessage(window: 42, destination: "workspace 2", dispatched: true,
                                           sourceSpace: 7, currentSpace: 9)
        #expect(elsewhere.contains("now on Space 9"))
        #expect(elsewhere.contains("dinky doctor"))
    }
}
