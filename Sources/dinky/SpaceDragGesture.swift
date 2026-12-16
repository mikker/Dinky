import ApplicationServices
import DinkyPrivate
import Foundation

// dinky_window_space_id returns only the first membership, including for sticky windows.
@_silgen_name("SLSCopySpacesForWindows")
private func copySpaces(_ connection: Int32, _ selector: Int32, _ windows: CFArray) -> Unmanaged<CFArray>?

@_silgen_name("SLSCopyManagedDisplaySpaces")
private func managedDisplays(_ connection: Int32) -> Unmanaged<CFArray>?

@_silgen_name("SLSFindWindowAndOwner")
private func hitTest(_ connection: Int32, _ zero: Int32, _ one: Int32, _ flags: Int32,
                     _ point: UnsafeMutablePointer<CGPoint>, _ local: UnsafeMutablePointer<CGPoint>,
                     _ id: UnsafeMutablePointer<CGWindowID>, _ owner: UnsafeMutablePointer<Int32>) -> CGError

enum SpaceDragGesture {
    // One worker owns admission through restoration and child cleanup. Never
    // queue stale targets or synchronously call main from the worker (including isSafe).
    final class Gate {
        private let lock = NSLock()
        private let finished = DispatchGroup()
        private var active = false
        private var stopping = false
        private var cancelled = false
        private var cancellations: UInt64 = 0
        var generation: UInt64 { lock.withLock { cancellations } }

        private struct Hold {
            let id = UUID()
            let up: (CGPoint?) -> Void
            var shortcutPending = false
        }
        private var hold: Hold?
        private let now: () -> ContinuousClock.Instant
        private var shortcutDeadline: ContinuousClock.Instant?

        init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

        var isolatingShortcut: Bool {
            lock.withLock { shortcutDeadline.map { now() < $0 } ?? false }
        }

        func sendShortcut(_ send: () throws -> Void) throws {
            try lock.withLock {
                guard hold != nil, !cancelled else { throw Failure("Space drag cancelled.") }
                hold?.shortcutPending = true
            }
            try send()
            lock.withLock { hold?.shortcutPending = false }
        }

        var busy: Bool { lock.withLock { active || stopping } }
        var held: Bool { lock.withLock { hold != nil } }

        // Serialize only the prepared event posts with cancellation. No cursor,
        // window server state or child queries inside the critical section.
        func press(down: () -> Void, up: @escaping (CGPoint?) -> Void) throws {
            let id = try lock.withLock {
                guard active, !cancelled, hold == nil else { throw Failure("Space drag cancelled.") }
                let pending = Hold(up: up)
                hold = pending
                down()
                return pending.id
            }
            // Outlast the normal ~4s hold, but release before tap isolation expires
            // even if a system call stalls. Never interrupt a subsequent move.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.expire(id)
            }
        }

        private func expire(_ id: UUID) {
            lock.withLock {
                guard hold?.id == id else { return }
                cancelled = true
                releaseLocked(at: nil)
            }
        }

        func release(at point: CGPoint) { lock.withLock { releaseLocked(at: point) } }

        private func releaseLocked(at point: CGPoint?) {
            // Killing osascript cannot recall a request already sent to System
            // Events. Cover child cleanup (250ms) and a short delivery tail,
            // even if the watchdog releases before the worker notices.
            if hold?.shortcutPending == true { shortcutDeadline = now() + .milliseconds(500) }
            hold?.up(point)
            hold = nil
        }

        func begin(expected: UInt64? = nil) throws {
            try lock.withLock {
                if let expected, expected != cancellations { throw Failure("Space drag cancelled.") }
                guard !active, !stopping else { throw Failure("Space drag unavailable.") }
                active = true
                cancelled = false
                finished.enter()
            }
        }

        func end() {
            lock.withLock {
                releaseLocked(at: nil)
                active = false
                finished.leave()
            }
        }

        func check() throws {
            if lock.withLock({ cancelled }) { throw Failure("Space drag cancelled.") }
        }

        func cancel() { lock.withLock { cancellations &+= 1; cancelled = true } }

        // Only normal app termination waits. Close admission before signalling the worker.
        func shutdown(until deadline: DispatchTime) -> DispatchTimeoutResult {
            lock.withLock { stopping = true; cancelled = true }
            let result = finished.wait(timeout: deadline)
            if result == .timedOut { lock.withLock { releaseLocked(at: nil) } }
            return result
        }
    }

    static let gate = Gate()
    static func cancel() { gate.cancel() }
    static func shutdown() { _ = gate.shutdown(until: .now() + 0.5) }

    private static func identifier(_ display: DinkyDisplay) -> String? {
        let managed = managedDisplays(dinky_connection())?.takeRetainedValue() as? [[String: Any]]
        return managed?.compactMap { $0["Display Identifier"] as? String }.first {
            $0.caseInsensitiveCompare(display.uuid) == .orderedSame ||
                ($0 == "Main" && display.displayID == CGMainDisplayID())
        }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func memberships(of window: CGWindowID) -> [UInt64] {
        let result = copySpaces(dinky_connection(), 7, [window] as CFArray)?.takeRetainedValue()
        return (result as? [NSNumber])?.map(\.uint64Value) ?? []
    }

    static func move(window: CGWindowID, from: UInt64, to: UInt64, point: CGPoint, generation: UInt64? = nil,
                     isSafe: (CGPoint, CGWindowID) -> Bool) throws {
        guard !Thread.isMainThread else { throw Failure("Space drags require a worker thread.") }
        try gate.begin(expected: generation)
        defer { gate.end() }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            throw Failure("Allow dinky in Privacy & Security → \(Access.settingName()).")
        }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: .left) else {
            throw Failure("Could not create drag events.")
        }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: 0x44494E4B44524147) // DINKDRAG
        }

        // Kill on interruption, then give Foundation time to reap the child
        // after unwinding the hold. A stuck child cannot block admission forever.
        var interrupted: DispatchSemaphore?
        defer { _ = interrupted?.wait(timeout: .now() + 0.25) }

        let session = Session(
            display: {
                dinky_displays().first { $0.displayID != 0 && CGDisplayBounds($0.displayID).contains(point) }
            },
            identifier: identifier,
            current: { dinky_current_space_id($0 as CFString) },
            hit: { p in
                var global = p, local = CGPoint.zero
                var id: CGWindowID = 0, owner: Int32 = 0
                guard hitTest(dinky_connection(), 0, 1, 0, &global, &local, &id, &owner) == .success,
                      owner != 0 else { return 0 }
                return id
            },
            check: gate.check,
            memberships: {
                memberships(of: window)
            },
            buttonsDown: {
                [CGMouseButton.left, .right, .center].contains {
                    CGEventSource.buttonState(.combinedSessionState, button: $0)
                }
            },
            modifiersDown: {
                !CGEventSource.flagsState(.combinedSessionState).intersection(
                    [.maskShift, .maskControl, .maskCommand, .maskAlternate, .maskSecondaryFn]).isEmpty
            },
            cursor: { CGEvent(source: nil)?.location },
            warp: { CGWarpMouseCursorPosition($0) == .success },
            press: {
                try gate.press(down: { down.post(tap: .cghidEventTap) }, up: { position in
                    if let position { up.location = position }
                    up.post(tap: .cghidEventTap)
                })
            },
            release: gate.release,
            systemEvents: { key, poll in
                try poll()
                if let key {
                    try gate.sendShortcut { try systemEvents(key, poll: poll, interrupted: &interrupted) }
                } else {
                    try systemEvents(nil, poll: poll, interrupted: &interrupted)
                }
            },
            now: { ProcessInfo.processInfo.systemUptime }, sleep: Thread.sleep(forTimeInterval:)
        )
        try session.run(window: window, from: from, to: to, point: point, isSafe: isSafe)
    }

    struct Session {
        let display: () -> DinkyDisplay?
        let identifier: (DinkyDisplay) -> String?
        let current: (String) -> UInt64
        let hit: (CGPoint) -> CGWindowID
        let check: () throws -> Void
        let memberships: () -> [UInt64]
        let buttonsDown: () -> Bool
        let modifiersDown: () -> Bool
        let cursor: () -> CGPoint?
        let warp: (CGPoint) -> Bool
        let press: () throws -> Void
        let release: (CGPoint) -> Void
        let systemEvents: (Int?, () throws -> Void) throws -> Void
        let now: () -> TimeInterval
        let sleep: (TimeInterval) -> Void

        private func wait(_ seconds: TimeInterval, poll: () throws -> Void,
                          until ready: () -> Bool = { false }) throws -> Bool {
            let deadline = now() + seconds
            while true {
                try poll()
                if ready() { return true }
                let remaining = deadline - now()
                if remaining <= 0 { return false }
                sleep(min(remaining, 0.02))
            }
        }

        func run(window: CGWindowID, from: UInt64, to: UInt64, point: CGPoint,
                 isSafe: (CGPoint, CGWindowID) -> Bool) throws {
            guard let original = cursor() else { throw Failure("Pointer unavailable.") }
            var expected = original
            var displaced = false
            func poll() throws {
                if cursor() != expected {
                    displaced = true
                    throw Failure("Pointer moved during Space drag.")
                }
                try check()
            }
            guard !buttonsDown(), try wait(1, poll: poll, until: { !modifiersDown() }), !buttonsDown() else {
                throw Failure("Release the mouse buttons and modifier keys before moving a window.")
            }
            try systemEvents(nil, poll) // Automation may prompt. Never do this with the button held.
            guard !buttonsDown(), !modifiersDown() else {
                throw Failure("Cannot start a drag while the mouse or keyboard is in use.")
            }
            try poll()
            guard warp(point) else { throw Failure("Could not position the pointer for the drag.") }
            expected = point
            defer { if !displaced && cursor() == point { _ = warp(original) } }
            try poll()
            guard isSafe(point, window) else {
                throw Failure("The drag point is no longer safe for window \(window).")
            }
            // Preserve fullscreen and system Spaces in the order: Control-Arrow won't skip them.
            guard window != 0, from != 0, to != 0, let source = display(),
                  source.currentSpaceID == from, memberships() == [from],
                  let i = source.spaces.firstIndex(where: { $0.spaceID == from && $0.isUser }),
                  let j = source.spaces.firstIndex(where: { $0.spaceID == to && $0.isUser }),
                  abs(i - j) == 1, let managed = identifier(source), current(managed) == from else {
                throw Failure("Window \(window) must be on Space \(from) alone, active beside desktop \(to).")
            }
            let uuid = source.uuid
            try poll()
            guard !buttonsDown(), !modifiersDown(), hit(point) == window else {
                throw Failure("Input or window changed before the drag started.")
            }
            try poll()
            do {
                try press()
                defer {
                    let position = cursor()
                    if position != point { displaced = true }
                    release(position ?? point)
                }
                _ = try wait(0.1, poll: poll)
                guard !modifiersDown() else { throw Failure("Input interrupted the drag.") }
                try systemEvents(j < i ? 123 : 124, poll)
                guard try wait(1.2, poll: poll, until: {
                    let id = current(managed)
                    return id != 0 && id != from
                }) else { throw Failure("Space did not switch. Check the Control-Arrow shortcuts in Mission Control.") }
                _ = try wait(0.15, poll: poll)
            }
            guard try wait(1, poll: poll, until: { current(managed) == to && memberships() == [to] }),
                  let live = display(), live.uuid == uuid, live.currentSpaceID == to else {
                throw Failure("Could not verify window \(window) on active Space \(to) of display \(uuid).")
            }
        }
    }

    private static func systemEvents(_ key: Int?, poll: () throws -> Void, interrupted: inout DispatchSemaphore?) throws {
        let action = key.map { "key code \($0) using control down" } ?? "count of processes"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", "tell application \"System Events\" to \(action)"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in exited.signal() }
        try poll() // Process setup can outlive cancellation.
        try task.run()
        let deadline = ProcessInfo.processInfo.systemUptime + (key == nil ? 5 : 2.5)
        do {
            while task.isRunning {
                try poll()
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    throw Failure("System Events timed out during \(action).")
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        } catch {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            interrupted = exited
            throw error
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else {
            throw Failure("System Events failed during \(action). Check Privacy & Security → Automation → dinky.")
        }
    }
}
