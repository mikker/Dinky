import CoreGraphics
import Foundation
import Testing
@testable import DinkyLayout

/// A pretend window server: windows hold frames, some refuse widths below a minimum, writes can be held.
private final class FakeWindows: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [WindowID: CGRect] = [:]
    private var minWidths: [WindowID: CGFloat] = [:]
    private(set) var writes: [(WindowID, CGRect)] = []
    private(set) var prepared: [Int32] = []
    /// Writes to windows in here block until the semaphore is signalled.
    var holds: [WindowID: DispatchSemaphore] = [:]
    /// Signalled as a held write starts blocking.
    private let held = DispatchSemaphore(value: 0)
    /// Processes that have quit.
    var dead: Set<Int32> {
        get { lock.withLock { _dead } }
        set { lock.withLock { _dead = newValue } }
    }
    private var _dead: Set<Int32> = []

    init(_ frames: [WindowID: CGRect] = [:], minWidths: [WindowID: CGFloat] = [:]) {
        self.frames = frames
        self.minWidths = minWidths
    }

    /// Waits until a held write is under way, and its process's queue stuck in it.
    func waitForHeldWrite(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(held.wait(timeout: .now() + 5) == .success, "no held write started", sourceLocation: sourceLocation)
    }

    func writes(to id: WindowID) -> [CGRect] { lock.withLock { writes.filter { $0.0 == id }.map(\.1) } }

    func scheduler() -> FrameScheduler {
        FrameScheduler(
            settle: 0,
            prepare: { pid in self.lock.withLock { self.prepared.append(pid) } },
            alive: { pid in !self.dead.contains(pid) },
            read: { job in self.lock.withLock { self.frames[job.id] } },
            write: { job in
                if let hold = self.holds[job.id] {
                    self.held.signal()
                    hold.wait()
                }
                self.lock.withLock {
                    self.writes.append((job.id, job.frame))
                    var frame = job.frame
                    frame.size.width = max(frame.width, self.minWidths[job.id] ?? 0)
                    self.frames[job.id] = frame
                }
            })
    }
}

private func job(_ pid: Int32, _ id: WindowID, _ x: CGFloat) -> FrameJob {
    FrameJob(pid: pid, id: id, frame: CGRect(x: x, y: 0, width: 100, height: 100))
}

/// A job of another width: a minimum needs two different sizes asked.
private func job(_ pid: Int32, _ id: WindowID, _ x: CGFloat, width: CGFloat) -> FrameJob {
    FrameJob(pid: pid, id: id, frame: CGRect(x: x, y: 0, width: width, height: 100))
}

private func submitAndWait(_ scheduler: FrameScheduler, _ jobs: [FrameJob],
                           fileID: String = #fileID, filePath: String = #filePath, line: Int = #line, column: Int = #column) -> [FrameResult] {
    let done = DispatchSemaphore(value: 0)
    var results: [FrameResult] = []
    scheduler.submit(jobs) { results = $0; done.signal() }
    #expect(done.wait(timeout: .now() + 2) == .success,
            sourceLocation: SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column))
    return results.sorted { $0.job.id < $1.job.id }
}

struct FrameSchedulerTests {
    @Test func `Writes and reads back`() {
        let fake = FakeWindows()
        let results = submitAndWait(fake.scheduler(), [job(1, 10, 0), job(2, 20, 100)])
        #expect(results.map(\.matched) == [true, true])
        #expect(results.map(\.written) == [true, true])
        #expect(results.map(\.retried) == [false, false])
        #expect(results.map(\.got) == [job(1, 10, 0).frame, job(2, 20, 100).frame])
    }

    @Test func `Skips window already in place within one point`() {
        let fake = FakeWindows([10: CGRect(x: 0.5, y: 0, width: 100, height: 100.5)])
        let results = submitAndWait(fake.scheduler(), [job(1, 10, 0)])
        #expect(results.map(\.written) == [false])
        #expect(results.map(\.matched) == [true])
        #expect(fake.writes(to: 10).isEmpty)
    }

    @Test func `Prepares each process once`() {
        let fake = FakeWindows()
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0), job(1, 11, 100)])
        _ = submitAndWait(scheduler, [job(1, 10, 200), job(2, 20, 0)])
        #expect(fake.prepared.sorted() == [1, 2])
    }

    @Test func `A process that quit is prepared again when its pid comes back`() {
        let fake = FakeWindows()
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        scheduler.forget(pid: 1)
        _ = submitAndWait(scheduler, [job(1, 11, 0)])
        #expect(fake.prepared == [1, 1], "pids are reused, and the new process has not had its timeout or Enhanced UI set")
    }

    @Test func `A process forgotten while frames were queued for it is prepared again when its pid comes back`() {
        let fake = FakeWindows()
        let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let scheduler = fake.scheduler()
        scheduler.submit([job(1, 10, 0)])
        fake.waitForHeldWrite()  // the queue is now stuck in window 10's write
        scheduler.forget(pid: 1)
        let done = DispatchSemaphore(value: 0)
        scheduler.submit([job(1, 11, 0)]) { _ in done.signal() }  // a late pass for the quit process
        hold.signal()
        #expect(done.wait(timeout: .now() + 2) == .success)
        _ = submitAndWait(scheduler, [job(1, 12, 0)])
        #expect(fake.prepared == [1, 1, 1], "the queue was forgotten once the late frames were written")
    }

    @Test func `A process that quit is prepared again after a late pass recreated its queue`() {
        let fake = FakeWindows()
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        fake.dead = [1]
        scheduler.forget(pid: 1)
        _ = submitAndWait(scheduler, [job(1, 10, 0)])  // its windows are not destroyed yet
        fake.dead = []
        _ = submitAndWait(scheduler, [job(1, 11, 0)])
        #expect(fake.prepared == [1, 1, 1], "pids are reused, and the new process has not had its timeout or Enhanced UI set")
    }

    @Test func `Forgetting a busy process still writes what it had queued`() {
        let fake = FakeWindows()
        let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let scheduler = fake.scheduler()
        let done = DispatchSemaphore(value: 0)
        var results: [FrameResult] = []
        scheduler.submit([job(1, 10, 0)]) { results = $0; done.signal() }
        scheduler.forget(pid: 1)
        hold.signal()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(results.map(\.matched) == [true])
    }

    @Test func `Newest frame wins while queue is busy`() {
        let fake = FakeWindows()
        let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let scheduler = fake.scheduler()
        let done = DispatchSemaphore(value: 0)
        scheduler.submit([job(1, 10, 0)])
        fake.waitForHeldWrite()  // the queue is now stuck in window 10's write
        scheduler.submit([job(1, 10, 1), job(1, 11, 1)])
        scheduler.submit([job(1, 11, 2)])
        var last: [FrameResult] = []
        scheduler.submit([job(1, 10, 3), job(1, 11, 3)]) { last = $0; done.signal() }
        hold.signal()
        hold.signal()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(fake.writes(to: 10).map(\.minX) == [0, 3])
        #expect(fake.writes(to: 11).map(\.minX) == [3])
        #expect(last.map(\.job.frame.minX) == [3, 3])
    }

    @Test func `Busy app does not block others`() {
        let fake = FakeWindows()
        let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let scheduler = fake.scheduler()
        scheduler.submit([job(1, 10, 0)])
        let results = submitAndWait(scheduler, [job(2, 20, 0)])
        #expect(results.map(\.matched) == [true])
        #expect(fake.writes(to: 10).isEmpty)
        hold.signal()
    }

    @Test func `Cancel drops queued frames`() {
        let fake = FakeWindows()
        let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let scheduler = fake.scheduler()
        let done = DispatchSemaphore(value: 0)
        scheduler.submit([job(1, 10, 0)])
        fake.waitForHeldWrite()  // the queue is now stuck in window 10's write
        var results: [FrameResult] = []
        scheduler.submit([job(1, 10, 1), job(1, 11, 1)]) { results = $0; done.signal() }
        scheduler.cancel()
        hold.signal()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(fake.writes(to: 10).map(\.minX) == [0])
        #expect(fake.writes(to: 11).isEmpty)
        #expect(results.isEmpty)
        #expect(submitAndWait(scheduler, [job(1, 11, 2)]).map(\.matched) == [true])
    }

    @Test func `Waiting until idle outlasts a write already under way when cancelled`() {
        let fake = FakeWindows(); let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let scheduler = fake.scheduler()
        scheduler.submit([job(1, 10, 7)])
        fake.waitForHeldWrite()  // the queue is now stuck in window 10's write
        scheduler.cancel()
        #expect(scheduler.waitUntilIdle([1], timeout: 0.1) == false)
        #expect(fake.writes(to: 10).isEmpty)
        DispatchQueue(label: "release").asyncAfter(deadline: .now() + 0.1) { hold.signal() }
        #expect(scheduler.waitUntilIdle([1, 2], timeout: 2))
        #expect(fake.writes(to: 10).map(\.minX) == [7])  // landed before the wait returned
        #expect(scheduler.waitUntilIdle([3], timeout: 0))  // no queue, nothing to wait for
    }

    /// MBP VM: a switch cancelled a layout resize its app had taken but not yet committed. The queue stopped
    /// settling at the first checkpoint, so the wait returned and parking read the old size.
    @Test func `Waiting until idle outlasts a cancelled write still settling`() {
        let lock = NSLock()
        let old = CGRect(x: 0, y: 0, width: 456, height: 600), target = CGRect(x: 0, y: 0, width: 944, height: 600)
        var committed: TimeInterval?  // the app shows the new size 60ms after the write
        let wrote = DispatchSemaphore(value: 0)
        let scheduler = FrameScheduler(settle: 0.2, alive: { _ in true }, read: { _ in
            lock.withLock { committed.map { ProcessInfo.processInfo.systemUptime >= $0 } == true ? target : old }
        }, write: { _ in
            lock.withLock { committed = ProcessInfo.processInfo.systemUptime + 0.06 }
            wrote.signal()
        })
        scheduler.submit([FrameJob(pid: 1, id: 10, frame: target)])
        #expect(wrote.wait(timeout: .now() + 2) == .success)
        scheduler.cancel()
        #expect(scheduler.waitUntilIdle([1], timeout: 2))
        #expect(lock.withLock { committed.map { ProcessInfo.processInfo.systemUptime >= $0 } } == true)
    }

    @Test func `Cancel stops the second try`() {
        var writes = 0
        let wrote = DispatchSemaphore(value: 0)
        let scheduler = FrameScheduler(settle: 0.2, read: { _ in CGRect(x: 0, y: 0, width: 574, height: 100) },
                                       write: { _ in
                                           writes += 1
                                           if writes == 1 { wrote.signal() }
                                       })
        let done = DispatchSemaphore(value: 0)
        var results: [FrameResult] = []
        scheduler.submit([job(1, 10, 0)]) { results = $0; done.signal() }
        #expect(wrote.wait(timeout: .now() + 2) == .success)  // the first write is done and settling
        scheduler.cancel()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(writes == 1)
        #expect(results.map(\.retried) == [false])
    }

    @Test func `Progress reports each process before a busy one finishes`() {
        let fake = FakeWindows()
        let hold = DispatchSemaphore(value: 0)
        fake.holds[10] = hold
        let lock = NSLock()
        var reported: [FrameResult] = []
        let progressed = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        fake.scheduler().submit([job(1, 10, 0), job(2, 20, 0)],
                                progress: { results in lock.withLock { reported += results }; progressed.signal() },
                                completion: { _ in done.signal() })
        #expect(progressed.wait(timeout: .now() + 2) == .success)
        #expect(lock.withLock { reported.map(\.job.id) } == [20])
        #expect(lock.withLock { reported.map(\.matched) } == [true])
        #expect(done.wait(timeout: .now() + 0.1) == .timedOut)
        hold.signal()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(lock.withLock { reported.map(\.job.id).sorted() } == [10, 20])
    }

    @Test func `Completion waits for every process`() {
        let fake = FakeWindows()
        let results = submitAndWait(fake.scheduler(), [job(1, 10, 0), job(2, 20, 0), job(3, 30, 0)])
        #expect(results.map(\.job.id) == [10, 20, 30])
    }

    @Test func `Refused size is retried once and recorded as minimum when another size is refused the same`() {
        let fake = FakeWindows(minWidths: [10: 574])
        let scheduler = fake.scheduler()
        let results = submitAndWait(scheduler, [job(1, 10, 0), job(1, 11, 100)])
        #expect(results.map(\.matched) == [false, true])
        #expect(results.map(\.retried) == [true, false])
        #expect(results[0].got?.width == 574)
        #expect(fake.writes(to: 10).count == 2)
        #expect(scheduler.minimumSizes == [:], "one refusal could be an app still catching up")
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        #expect(scheduler.minimumSizes == [10: CGSize(width: 574, height: 0)])
    }

    /// Fuzz seed 1337: TextEdit refused a 100 pt tile once and nothing asked another size, so its 115 pt
    /// minimum went unlearned and it overflowed the margin until some later, different layout.
    @Test func `A refusal is confirmed by the next pass of the same layout`() {
        let fake = FakeWindows(minWidths: [10: 115])
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(scheduler.minimumSizes == [:], "one refusal could be an app still catching up")
        #expect(scheduler.unconfirmedMinimums == [10], "so the caller runs that next pass soon")
        let again = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(scheduler.minimumSizes == [10: CGSize(width: 115, height: 0)])
        #expect(scheduler.unconfirmedMinimums == [])
        #expect(again.map(\.matched) == [true])
        #expect(again.map(\.retried) == [false], "already where its minimum lets it be")
    }

    @Test func `A window that snaps to a grid shows no minimum, one with a real minimum does`() {
        // Like Terminal: rows and columns of 7x16, so it lands on the next whole cell above what it was asked.
        var grid = CGRect.zero
        let snapping = FrameScheduler(settle: 0, read: { _ in grid }, write: { job in
            grid = CGRect(origin: job.frame.origin, size: CGSize(width: (job.frame.width / 7).rounded(.up) * 7,
                                                                 height: (job.frame.height / 16).rounded(.up) * 16))
        })
        // Always 500x400 for anything smaller.
        var fixed = CGRect.zero
        let refusing = FrameScheduler(settle: 0, read: { _ in fixed }, write: { job in
            fixed = CGRect(origin: job.frame.origin, size: job.frame.size.grown(to: CGSize(width: 500, height: 400)))
        })
        for size in [CGSize(width: 330, height: 1320), CGSize(width: 330, height: 1320), CGSize(width: 330, height: 657),
                     CGSize(width: 163, height: 657), CGSize(width: 163, height: 325), CGSize(width: 100, height: 200)] {
            let job = FrameJob(pid: 1, id: 10, frame: CGRect(origin: .zero, size: size))
            #expect(submitAndWait(snapping, [job]).map(\.retried) == [true])
            _ = submitAndWait(refusing, [job])
        }
        #expect(snapping.minimumSizes == [:])
        #expect(snapping.unconfirmedMinimums == [], "probed once, a grid snap asks for no more follow-up passes")
        #expect(grid.size == CGSize(width: 105, height: 208), "left at its last tile, not the smaller probe")
        #expect(refusing.minimumSizes == [10: CGSize(width: 500, height: 400)])
    }

    @Test func `An app that catches up shows no minimum`() {
        var lagging = true
        let scheduler = FrameScheduler(settle: 0, read: { job in
            lagging ? CGRect(x: 0, y: 0, width: 2524, height: 100) : job.frame
        }, write: { _ in })
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        lagging = false
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        lagging = true
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        #expect(scheduler.minimumSizes == [:], "landing where it was put forgets the earlier refusal")
    }

    @Test func `Two refusals in one pass complete once with both minimums`() {
        let fake = FakeWindows(minWidths: [10: 574, 20: 115])
        let scheduler = fake.scheduler()
        var completions = 0
        var minimums: [WindowID: CGSize] = [:]
        _ = submitAndWait(scheduler, [job(1, 10, 0), job(2, 20, 100), job(2, 21, 200)])
        let done = DispatchSemaphore(value: 0)
        scheduler.submit([job(1, 10, 0, width: 50), job(2, 20, 100, width: 50), job(2, 21, 200)]) { _ in
            completions += 1
            minimums = scheduler.minimumSizes
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 2) == .success)
        Thread.sleep(forTimeInterval: 0.05)
        #expect(completions == 1)
        #expect(minimums == [10: CGSize(width: 574, height: 0), 20: CGSize(width: 115, height: 0)])
    }

    @Test func `Recorded minimum is not written again`() {
        let fake = FakeWindows(minWidths: [10: 574])
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        let again = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(fake.writes(to: 10).count == 4)
        #expect(again.map(\.written) == [false])
    }

    @Test func `Move of a window at its minimum is written once without retry`() {
        let fake = FakeWindows(minWidths: [10: 574])
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        let moved = submitAndWait(scheduler, [job(1, 10, 50)])
        #expect(fake.writes(to: 10).count == 5)
        #expect(moved.map(\.retried) == [false])
    }

    @Test func `Minimums found in each dimension are kept`() {
        var frame = CGRect.zero
        let scheduler = FrameScheduler(settle: 0, read: { _ in frame }, write: { job in
            frame = CGRect(origin: job.frame.origin, size: job.frame.size.grown(to: CGSize(width: 574, height: 300)))
        })
        for width in [100.0, 150] { _ = submitAndWait(scheduler, [FrameJob(pid: 1, id: 10, frame: CGRect(x: 0, y: 0, width: width, height: 400))]) }
        for height in [100.0, 150] { _ = submitAndWait(scheduler, [FrameJob(pid: 1, id: 10, frame: CGRect(x: 0, y: 0, width: 600, height: height))]) }
        #expect(scheduler.minimumSizes == [10: CGSize(width: 574, height: 300)])
    }

    @Test func `A window at its recorded minimum is matched without a write`() {
        let fake = FakeWindows(minWidths: [10: 574])
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        let again = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(again.map(\.written) == [false])
        #expect(again.map(\.matched) == [true], "as close as it will come is where it was asked to go")
    }

    @Test func `Forget clears a window's minimum and its last refusal`() {
        let fake = FakeWindows(minWidths: [10: 574, 20: 115])
        let scheduler = fake.scheduler()
        _ = submitAndWait(scheduler, [job(1, 10, 0), job(1, 20, 100, width: 50)])
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        #expect(scheduler.minimumSizes[10] != nil)
        scheduler.forget(10)
        scheduler.forget(20)
        #expect(scheduler.minimumSizes == [:])
        _ = submitAndWait(scheduler, [job(1, 20, 100, width: 60)])
        #expect(scheduler.minimumSizes == [:], "a new window with a reused id starts with no refusal")
    }

    @Test func `Unreadable window is written once and reported unmatched`() {
        var writes = 0
        let scheduler = FrameScheduler(settle: 0, read: { _ in nil }, write: { _ in writes += 1 })
        let results = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(results.map(\.matched) == [false])
        #expect(results.map(\.retried) == [false])
        #expect(writes == 1)
        #expect(scheduler.minimumSizes == [:])
    }

    @Test func `Windows that could not be read back are the unreadable ones`() {
        let scheduler = FrameScheduler(settle: 0, read: { $0.id == 20 ? nil : $0.frame }, write: { _ in })
        let results = submitAndWait(scheduler, [job(1, 10, 0), job(2, 20, 100)])
        #expect(results.unreadable == [20])
    }

    @Test func `Empty submit completes immediately`() {
        let results = submitAndWait(FakeWindows().scheduler(), [])
        #expect(results.isEmpty)
    }

    @Test func `Plain tiles need no raises`() {
        let layout = workspace(3, gaps: Gaps(all: 8)).layout()
        #expect(!layout.hasOverlaps)
        #expect(layout.raises(current: [3, 1, 2]) == [])
        let tight = workspace(3).layout()
        #expect(!tight.hasOverlaps)
        #expect(tight.raises(current: [2, 3, 1]) == [])
    }

    @Test func `Accordion raises only when order differs`() {
        let layout = workspace(3, algorithm: .dwindle(.accordion)).layout()
        #expect(layout.hasOverlaps)
        #expect(layout.order == [3, 2, 1])
        #expect(layout.raises(current: [3, 99, 2, 1]) == [])
        #expect(layout.raises(current: [1, 2, 3]) == [2, 3], "1 is already below 2, so only 2 and 3 go up")
        #expect(layout.raises(current: [3, 1, 2]) == [], "the front window is on top; which one peeks is not worth a flash")
    }

    @Test func `Accordion neighbours only need the front window on top`() {
        var ws = workspace(3, algorithm: .dwindle(.accordion))
        ws.focus(2)
        let layout = ws.layout()
        #expect(layout.order == [2, 1, 3])
        #expect(layout.raises(current: [2, 3, 1]) == [], "1 and 3 peek out at opposite edges, so their order never shows")
        #expect(layout.raises(current: [3, 2, 1]) == [2], "only the front window goes up, nothing flashes above it")
    }

    @Test func `Fullscreen raises when not in front`() {
        var ws = workspace(2)
        ws.toggleFullscreen()
        let layout = ws.layout()
        #expect(layout.raises(current: [2, 1]) == [])
        #expect(layout.raises(current: [1, 2]) == [2])
    }
}

struct FrameSchedulerStepTests {
    @Test func `Steps move when the size is unchanged and are not read back`() {
        let lock = NSLock()
        var calls: [String] = []
        let scheduler = FrameScheduler(settle: 0, read: { _ in Issue.record("steps are not read back"); return nil },
                                       write: { job in lock.withLock { calls.append("write \(Int(job.frame.minX))") } },
                                       move: { job in lock.withLock { calls.append("move \(Int(job.frame.minX))") } })
        scheduler.step([job(1, 10, 0)])
        scheduler.step([job(1, 10, 10)])
        var wider = job(1, 10, 20)
        wider.frame.size.width = 200
        scheduler.step([wider])
        scheduler.step([])
        #expect(scheduler.waitUntilIdle([1], timeout: 5))
        // The first two may coalesce; either way the first write sizes the window and a resize writes again.
        let result = lock.withLock { calls }
        #expect(result.first?.hasPrefix("write") == true)
        #expect(result.last == "write 20")
        #expect(!result.dropFirst().dropLast().contains { $0.hasPrefix("write") })
    }

    @Test func `A size an animation step asked for is not a minimum`() {
        // The window is stuck at 300 wide, a size a step asked for: it is catching up, not refusing.
        let lagging = FakeWindows([10: CGRect(x: 0, y: 0, width: 300, height: 100)], minWidths: [10: 300])
        let scheduler = lagging.scheduler()
        var step = job(1, 10, 0)
        step.frame.size.width = 300
        scheduler.step([step])
        let results = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(results[0].retried)
        #expect(scheduler.minimumSizes[10] == nil)

        // Stuck at a size nothing asked for is a minimum.
        let refusing = FakeWindows([20: CGRect(x: 0, y: 0, width: 250, height: 100)], minWidths: [20: 250])
        let other = refusing.scheduler()
        var small = job(1, 20, 0)
        small.frame.size.width = 300
        other.step([small])
        _ = submitAndWait(other, [job(1, 20, 0)])
        _ = submitAndWait(other, [job(1, 20, 0, width: 200)])
        #expect(other.minimumSizes[20]?.width == 250)
    }

    @Test func `A pass that finds the window in place forgets the sizes steps asked for`() {
        // Stepped to 300 wide and already there when the pass arrives, so nothing is written.
        let fake = FakeWindows(minWidths: [10: 300])
        let scheduler = fake.scheduler()
        var step = job(1, 10, 0)
        step.frame.size.width = 300
        scheduler.step([step])
        #expect(submitAndWait(scheduler, [step]).map(\.written) == [false])

        // Then it refuses 100 and 200 at 300: that is a minimum, as for a window never stepped.
        _ = submitAndWait(scheduler, [job(1, 10, 0)])
        #expect(scheduler.minimumSizes[10] == nil, "one refusal could be an app still catching up")
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 200)])
        #expect(scheduler.minimumSizes[10]?.width == 300)
    }

    @Test func `A window that left shows no minimum`() {
        // Gone to native full screen while it was written: whole-display size, somewhere else.
        let scheduler = FrameScheduler(settle: 0, read: { _ in CGRect(x: 0, y: 0, width: 1024, height: 768) }, write: { _ in })
        let results = submitAndWait(scheduler, [job(1, 10, 50)])
        #expect(results[0].retried)
        #expect(scheduler.minimumSizes[10] == nil)
    }

    @Test func `Animation steps run beforeBatch once per burst, reset on cancel, and use stepWrite`() {
        let lock = NSLock()
        var batches = 0, stepWrites = 0, fullWrites = 0
        let firstStarted = DispatchSemaphore(value: 0), releaseFirst = DispatchSemaphore(value: 0)
        let stepDone = DispatchSemaphore(value: 0)
        let scheduler = FrameScheduler(
            settle: 0,
            beforeBatch: { _ in lock.withLock { batches += 1 } },
            read: { $0.frame },
            write: { _ in lock.withLock { fullWrites += 1 } },
            stepWrite: { _ in
                let n = lock.withLock { stepWrites += 1; return stepWrites }
                if n == 1 { firstStarted.signal(); releaseFirst.wait() }
                stepDone.signal()
            }
        )
        var s1 = job(1, 10, 0); s1.frame.size.width = 120
        var s2 = job(1, 10, 10); s2.frame.size.width = 140
        var s3 = job(1, 10, 20); s3.frame.size.width = 160
        scheduler.step([s1])
        #expect(firstStarted.wait(timeout: .now() + 2) == .success)
        scheduler.step([s2])
        releaseFirst.signal()
        #expect(stepDone.wait(timeout: .now() + 2) == .success)
        #expect(stepDone.wait(timeout: .now() + 2) == .success)
        #expect(lock.withLock { (batches, stepWrites, fullWrites) } == (1, 2, 0))

        scheduler.cancel()
        scheduler.step([s3])
        #expect(stepDone.wait(timeout: .now() + 2) == .success)
        #expect(lock.withLock { batches } == 2)

        _ = submitAndWait(scheduler, [job(1, 10, 50)])
        #expect(lock.withLock { batches } == 3)
    }

    @Test func `Adaptive settle confirms on two matches, retries bounce-back with nil previous, and full-settles after refusal`() {
        let lock = NSLock()
        let initial = CGRect(x: 0, y: 0, width: 100, height: 100)
        var reads = 0, actual = initial, previousSeen: [CGRect?] = [], refuse = false
        let scheduler = FrameScheduler(
            settle: 0.04,
            read: { _ in lock.withLock { reads += 1; return actual } },
            write: { _ in },
            writeWithCurrent: { job, previous in
                lock.withLock {
                    previousSeen.append(previous)
                    actual = refuse ? CGRect(origin: job.frame.origin, size: CGSize(width: 574, height: 100)) : job.frame
                }
            }
        )
        #expect(submitAndWait(scheduler, [job(1, 10, 100)]).map(\.matched) == [true])
        #expect(lock.withLock { reads } == 3)
        #expect(lock.withLock { previousSeen } == [initial])

        // Refusal records history, forcing the next clean pass to skip early reads and read once at full settle.
        lock.withLock { refuse = true }
        _ = submitAndWait(scheduler, [job(1, 10, 0, width: 300)])
        lock.withLock { reads = 0; refuse = false }
        #expect(submitAndWait(scheduler, [job(1, 10, 100, width: 600)]).map(\.matched) == [true])
        #expect(lock.withLock { reads } == 2)

        // Bounce-back after checkpoint 1 triggers a retry with previous == nil (1 pre + 3 first + 1 retry = 5 reads).
        var bounceReads = 0, bouncePrevious: [CGRect?] = []
        let bouncing = FrameScheduler(
            settle: 0.04,
            read: { job in
                lock.withLock {
                    bounceReads += 1
                    if bounceReads == 1 { return initial }
                    if bounceReads == 2 { return job.frame }
                    return CGRect(x: 0, y: 0, width: 574, height: 100)
                }
            },
            write: { _ in },
            writeWithCurrent: { _, previous in lock.withLock { bouncePrevious.append(previous) } }
        )
        #expect(submitAndWait(bouncing, [job(1, 10, 100)]).map(\.retried) == [true])
        #expect(lock.withLock { bouncePrevious } == [initial, nil])
        #expect(lock.withLock { bounceReads } == 5)
    }
}

struct PositionMoveTests {
    @Test func reportsClampsWithoutRetryOrSizeLearningAndOmitsFailures() {
        let actual = CGRect(x: 5, y: 8, width: 600, height: 400)
        var moves: [WindowID] = [], reads: [WindowID] = []
        let scheduler = FrameScheduler(settle: 0, alive: { _ in true }, read: { job in
            reads.append(job.id)
            return job.id == 2 ? nil : actual
        }, write: { _ in Issue.record("Unexpected frame write") })
        for width: CGFloat in [100, 200] {
            let done = DispatchSemaphore(value: 0)
            scheduler.movePositions([job(1, 1, 5, width: width), job(1, 2, 50), job(1, 3, 60), job(1, 4, 90)],
                                    move: { job, _ in moves.append(job.id); return job.id != 3 }) { frames in
                #expect(frames == [1: actual, 4: actual])
                done.signal()
            }
            #expect(done.wait(timeout: .now() + 2) == .success)
        }
        #expect(moves == [1, 2, 3, 4, 1, 2, 3, 4])
        #expect(reads == [1, 2, 4, 1, 2, 4])
        #expect(scheduler.minimumSizes.isEmpty)
    }

    @Test func deadlineKeepsOtherAppsReadbacksAndDropsMovesBehindAnEarlierWrite() {
        let held = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let scheduler = FrameScheduler(settle: 0, alive: { _ in true }, read: { $0.frame },
                                       write: { _ in entered.signal(); held.wait() })
        scheduler.step([job(1, 1, 10)])
        #expect(entered.wait(timeout: .now() + 2) == .success)
        let other = job(2, 3, 20)
        scheduler.movePositions([job(1, 2, 50), other], timeout: 0.25, move: { job, _ in
            #expect(job == other)
            return true
        }) { frames in
            #expect(frames == [3: other.frame])
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 2) == .success)
        held.signal()
        _ = submitAndWait(scheduler, [job(1, 4, 0)])
        #expect(done.wait(timeout: .now()) == .timedOut)
    }

    @Test func cancellationCompletesDuringLookupAndBlocksTheWrite() {
        let held = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let scheduler = FrameScheduler(settle: 0, alive: { _ in true }, read: { $0.frame },
                                       write: { _ in Issue.record("Unexpected frame write") })
        scheduler.movePositions([job(1, 1, 10), job(1, 2, 20)], timeout: 30, move: { job, live in
            #expect(job.id == 1)
            entered.signal()
            held.wait()
            #expect(!live())
            return false
        }) { frames in
            #expect(frames.isEmpty)
            done.signal()
        }
        #expect(entered.wait(timeout: .now() + 2) == .success)
        scheduler.cancel()
        #expect(done.wait(timeout: .now() + 2) == .success)
        held.signal()
        _ = submitAndWait(scheduler, [job(1, 3, 0)])
        #expect(done.wait(timeout: .now()) == .timedOut)
    }
}
