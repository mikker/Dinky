import ApplicationServices
import DinkyPrivate
import Foundation

// dinky_window_space_id returns only the first membership, including for sticky windows.
@_silgen_name("SLSCopySpacesForWindows")
private func copySpaces(_ connection: Int32, _ selector: Int32, _ windows: CFArray) -> Unmanaged<CFArray>?

enum SpaceDragGesture {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func move(window: CGWindowID, from: UInt64, to: UInt64, point: CGPoint,
                     isSafe: (CGPoint, CGWindowID) -> Bool) throws {
        guard !Thread.isMainThread else { throw Failure("Space drags require a worker thread.") }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            throw Failure("Allow dinky in Privacy & Security → Accessibility.")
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
        }
        down.setIntegerValueField(.eventSourceUserData, value: 0x44494E4B44524147) // DINKDRAG

        let session = Session(
            display: {
                dinky_displays().first { $0.displayID != 0 && CGDisplayBounds($0.displayID).contains(point) }
            },
            memberships: {
                let result = copySpaces(dinky_connection(), 7, [window] as CFArray)?.takeRetainedValue()
                return (result as? [NSNumber])?.map(\.uint64Value) ?? []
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
            press: { down.post(tap: .cghidEventTap) },
            release: { up.location = $0; up.post(tap: .cghidEventTap) },
            systemEvents: systemEvents,
            now: { ProcessInfo.processInfo.systemUptime }, sleep: Thread.sleep(forTimeInterval:)
        )
        try session.run(window: window, from: from, to: to, point: point, isSafe: isSafe)
    }

    struct Session {
        let display: () -> DinkyDisplay?
        let memberships: () -> [UInt64]
        let buttonsDown: () -> Bool
        let modifiersDown: () -> Bool
        let cursor: () -> CGPoint?
        let warp: (CGPoint) -> Bool
        let press: () -> Void
        let release: (CGPoint) -> Void
        let systemEvents: (Int?) throws -> Void
        let now: () -> TimeInterval
        let sleep: (TimeInterval) -> Void

        private func wait(_ seconds: TimeInterval, until ready: () -> Bool) -> Bool {
            let deadline = now() + seconds
            repeat {
                if ready() { return true }
                sleep(0.02)
            } while now() < deadline
            return false
        }

        func run(window: CGWindowID, from: UInt64, to: UInt64, point: CGPoint,
                 isSafe: (CGPoint, CGWindowID) -> Bool) throws {
            guard let original = cursor(), !buttonsDown(), wait(1, until: { !modifiersDown() }), !buttonsDown() else {
                throw Failure("Release the mouse buttons and modifier keys before moving a window.")
            }
            try systemEvents(nil) // Automation may prompt. Never do this with the button held.
            guard cursor() == original, !buttonsDown(), !modifiersDown() else {
                throw Failure("Cannot start a drag while the mouse or keyboard is in use.")
            }
            func atPoint() -> Bool {
                guard let p = cursor() else { return false }
                return hypot(p.x - point.x, p.y - point.y) <= 1
            }
            guard warp(point) else { throw Failure("Could not position the pointer for the drag.") }
            defer { if atPoint() { _ = warp(original) } }
            guard atPoint(), isSafe(point, window) else {
                throw Failure("The drag point is no longer safe for window \(window).")
            }
            // Preserve fullscreen and system Spaces in the order: Control-Arrow won't skip them.
            guard window != 0, from != 0, to != 0, let source = display(),
                  source.currentSpaceID == from, memberships() == [from],
                  let i = source.spaces.firstIndex(where: { $0.spaceID == from && $0.isUser }),
                  let j = source.spaces.firstIndex(where: { $0.spaceID == to && $0.isUser }),
                  abs(i - j) == 1 else {
                throw Failure("Window \(window) must be on Space \(from) alone, active beside desktop \(to).")
            }
            guard atPoint(), !buttonsDown(), !modifiersDown() else {
                throw Failure("Input changed before the drag started.")
            }
            let uuid = source.uuid
            func current() -> UInt64 {
                guard let live = display(), live.uuid == uuid else { return 0 }
                return live.currentSpaceID
            }
            do {
                press()
                defer { release(cursor() ?? point) }
                sleep(0.1)
                guard atPoint(), !modifiersDown() else { throw Failure("Input interrupted the drag.") }
                try systemEvents(j < i ? 123 : 124)
                guard wait(1.2, until: {
                    let id = current()
                    return id != 0 && id != from
                }) else { throw Failure("Space did not switch. Check the Control-Arrow shortcuts in Mission Control.") }
                sleep(0.15)
            }
            guard wait(1, until: { current() == to && memberships() == [to] }) else {
                throw Failure("Could not verify window \(window) on active Space \(to) of display \(uuid).")
            }
        }
    }

    private static func systemEvents(_ key: Int?) throws {
        let action = key.map { "key code \($0) using control down" } ?? "count of processes"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", "tell application \"System Events\" to \(action)"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        let deadline = ProcessInfo.processInfo.systemUptime + (key == nil ? 5 : 2.5)
        while task.isRunning {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                if task.isRunning { kill(task.processIdentifier, SIGKILL) }
                throw Failure("System Events timed out during \(action).")
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else {
            throw Failure("System Events failed during \(action). Check Privacy & Security → Automation → dinky.")
        }
    }
}
