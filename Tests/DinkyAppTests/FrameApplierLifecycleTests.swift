import DinkyLayout
import Foundation
import Testing
@testable import dinky

struct FrameApplierLifecycleTests {
    @MainActor @Test func invalidatingInLayoutModeReplacesThePermitAndKeepsOverviewClosed() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let applier = FrameApplier(supportURL: support)
        let initial = try #require(applier.permit)
        applier.invalidateLayoutWork()
        #expect(!applier.allows(initial))
        #expect(applier.allows(try #require(applier.permit)))
        applier.updateLayoutState(enabled: true, overview: true)
        applier.invalidateLayoutWork()
        #expect(applier.permit == nil)
    }

    /// Construct the production writer, but never look up an AX element, submit a PID, or touch user storage.
    @Test func disableOrQuitInOverviewAdmitsRestorationButNotStaleLayoutWork() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let applier = FrameApplier(supportURL: support)
        let oldLayout = try #require(applier.permit)
        applier.updateLayoutState(enabled: true, overview: true)
        #expect(applier.permit == nil)
        applier.updateLayoutState(enabled: false, overview: true)
        let restoration = try #require(applier.permit)
        #expect(applier.allows(restoration))
        #expect(!applier.allows(oldLayout), "queued layout/animation/raise work must not revive")
        applier.updateLayoutState(enabled: false, overview: false)
        #expect(applier.allows(restoration), "native exit must not interrupt explicit restoration")
        applier.updateLayoutState(enabled: false, overview: true)
        #expect(applier.allows(restoration), "disabled overview entry is not layout suspension")
        applier.updateLayoutState(enabled: true, overview: true)
        #expect(applier.permit == nil)
        #expect(!applier.allows(restoration))
        applier.updateLayoutState(enabled: true, overview: false)
        #expect(applier.allows(try #require(applier.permit)))
        #expect(!applier.allows(oldLayout))
        #expect(!applier.allows(restoration))
    }

    @Test func repeatedEnabledStatePropagationDoesNotCancelCurrentLayout() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let applier = FrameApplier(supportURL: support)
        let current = try #require(applier.permit)
        applier.updateLayoutState(enabled: true, overview: false)
        #expect(applier.allows(current))
    }

    /// A loaded test run crashed: a coordinator fixture went while its applier's pass was still on an app's queue,
    /// and the queue read the window through the applier that was gone. What is left of the pass reads and writes
    /// nothing, and its completion still runs. The pid is never a running process's.
    @Test func aPassStillQueuedWhenTheApplierGoesCompletesWithoutIt() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let done = DispatchGroup()
        for id in WindowID(1)...20 {
            var applier: FrameApplier? = FrameApplier(supportURL: support)
            done.enter()
            applier?.apply(Layout(frames: [id: CGRect(x: 0, y: 0, width: 400, height: 300)], order: [id]),
                           pids: [id: .max]) { _ in done.leave() }
            applier = nil
        }
        #expect(done.wait(timeout: .now() + 10) == .success)
    }
}
