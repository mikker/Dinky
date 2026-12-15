import AppKit
import DinkyPrivate

/// One explicit, focused move. The switcher reserves the display transition from
/// the bridge attempt through the final focus handoff. Only immutable identity,
/// WindowServer probes and the thread-safe tap cross onto the worker.
struct WorkspaceMove {
    let window: Window.Identity
    let source: UInt64
    let target: UInt64
    let uuid: String
    let number: Int
    let follow: Bool
    let generation = SpaceDragGesture.gate.generation

    static func adjacent(_ source: UInt64, _ target: UInt64, on display: Display) -> Bool {
        guard source != 0, target != 0, display.currentSpaceID == source,
              display.userSpaces.contains(source), display.userSpaces.contains(target),
              let i = display.spaces.firstIndex(of: source), let j = display.spaces.firstIndex(of: target) else { return false }
        return abs(i - j) == 1
    }

    private var valid: Bool {
        let app = AppState.shared
        return app.enabled && generation == SpaceDragGesture.gate.generation &&
            app.coordinator?.model.windows[window.id]?.identity == window && app.numbers.space(of: number) == target
    }

    func eligible() -> Bool {
        let app = AppState.shared
        guard valid, !app.swiping, let coordinator = app.coordinator, coordinator.enabled, coordinator.dragging == nil,
              coordinator.effectiveFocusedWindow == window.id, coordinator.focusedWindow == window.id,
              coordinator.isFloating(window.id) != nil, coordinator.model.windows[window.id]?.spaceID == source,
              !MissionControl.shared.isTransitioning(settleWindow: 100_000_000),
              app.hotkeys.isTapOperational, !app.hotkeys.spaceDragHeld, !SpaceDragGesture.gate.busy,
              let display = app.displays.display(containingSpace: source), display.uuid == uuid,
              Self.adjacent(source, target, on: display), dinky_current_space_id(uuid as CFString) == source,
              SpaceDragGesture.memberships(of: window.id) == [source] else { return false }
        let info = dinky_window_info(window.id)
        return info.pid == window.pid && SpaceDragTarget.eligible(info)
    }

    // Main queue only. The socket suspends its listener until we answer. Never
    // join a stalled worker to deliver that answer, or admit a second worker
    // before the first has actually unwound (including bridge and AX probes).
    final class Worker {
        static let shared = Worker()
        private(set) var busy = false
        private let now: () -> ContinuousClock.Instant
        private var retryBridgeAt: ContinuousClock.Instant?

        init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
            self.now = now
        }

        @discardableResult
        func start(_ attempt: Attempt, cancel: @escaping () -> Void,
                   schedule: (@escaping () -> Void) -> Void = { expire in
                       // Bridge, modifier release, Automation, hold, verification and return swipe.
                       DispatchQueue.main.asyncAfter(deadline: .now() + 16, execute: expire)
                   },
                   finish: @escaping (Reply?, Bool, @escaping (Reply) -> Void) -> Void,
                   completion: @escaping (Reply) -> Void) -> Task<Void, Never> {
            guard !busy else {
                completion(.error("Workspace move in progress."))
                return Task {}
            }
            busy = true
            var pending: ((Reply) -> Void)? = completion
            func answer(_ reply: Reply) {
                let callback = pending
                pending = nil
                callback?(reply)
            }
            schedule {
                guard pending != nil else { return }
                cancel()
                answer(.error("Workspace move timed out. Check the window’s workspace before retrying."))
            }
            return Task { @MainActor in
                guard pending != nil, attempt.eligible() else {
                    busy = false
                    return answer(.error("Window or Space changed before move."))
                }
                let preferDrag = retryBridgeAt.map { now() < $0 } ?? false
                let outcome = await attempt.run(preferDrag: preferDrag, remaining: { pending != nil })
                busy = false
                guard pending != nil else { return }
                finish(outcome.failure, outcome.dragged) { reply in
                    guard pending != nil else { return }
                    // Only a verified fallback earns a cooldown. Direct drags never extend it.
                    if reply.ok && !outcome.dragged {
                        self.retryBridgeAt = nil
                    } else if reply.ok && outcome.dragged && !preferDrag {
                        self.retryBridgeAt = self.now() + .seconds(30)
                    }
                    answer(reply)
                }
            }
        }
    }

    struct Attempt {
        let bridge: () -> Reply?
        let eligible: () -> Bool
        let point: () -> CGPoint?
        let prepare: () -> Void
        let drag: (CGPoint) throws -> Void

        @MainActor func run(preferDrag: Bool = false, remaining: () -> Bool = { true }) async -> (failure: Reply?, dragged: Bool) {
            if preferDrag {
                let candidate = await Task.detached(priority: .userInitiated, operation: point).value
                guard remaining(), eligible() else { return (.error("Workspace move cancelled."), false) }
                if let candidate { return await performDrag(candidate) }
                // Even during cooldown, a window without a safe title bar can move natively.
                return (await Task.detached(priority: .userInitiated, operation: bridge).value, false)
            }
            guard let failure = await Task.detached(priority: .userInitiated, operation: bridge).value else {
                return (nil, false)
            }
            guard remaining(), eligible() else { return (failure, false) }
            guard let p = await Task.detached(priority: .userInitiated, operation: point).value else {
                return (.error("\(failure.text); no safe title bar"), false)
            }
            guard remaining(), eligible() else { return (failure, false) }
            return await performDrag(p)
        }

        @MainActor private func performDrag(_ p: CGPoint) async -> (failure: Reply?, dragged: Bool) {
            prepare()
            do {
                try await Task.detached(priority: .userInitiated) { try drag(p) }.value
                return (nil, true)
            } catch {
                return (.error(error.localizedDescription), true)
            }
        }
    }

    func start(_ completion: @escaping (Reply) -> Void) {
        let tap = AppState.shared.hotkeys
        let attempt = Attempt(bridge: {
            guard generation == SpaceDragGesture.gate.generation else { return .error("Workspace move cancelled.") }
            return Dispatcher.move(window.id, from: source, to: target, arriving: "workspace \(number)") {
                generation == SpaceDragGesture.gate.generation
            }
        }, eligible: eligible, point: { SpaceDragTarget.point(for: window.id) }, prepare: noteOwnSwitch) { point in
            try SpaceDragGesture.move(window: window.id, from: source, to: target, point: point,
                                      generation: generation) { point, id in
                SpaceDragTarget.isSafe(point, for: id) && dinky_window_info(id).pid == window.pid &&
                    dinky_border_focused_window() == id && tap.isTapOperational && !tap.spaceDragHeld
            }
        }
        Worker.shared.start(attempt, cancel: SpaceDragGesture.cancel, finish: finish, completion: completion)
    }

    func focusSpace(memberships: [UInt64], active: UInt64, dragged: Bool) -> UInt64? {
        guard active == source || active == target else { return nil }
        if memberships == [target] { return follow ? target : source }
        // The display switched but the window didn't. Undo just that switch.
        return dragged && active == target ? source : nil
    }

    func reply(beforeFocus: [UInt64], afterFocus: [UInt64], failure: Reply?, dragged: Bool) -> Reply {
        // A late bridge arrival can supersede its timeout. Never erase an input error.
        if let failure, dragged || beforeFocus != [target] { return failure }
        guard beforeFocus == [target], afterFocus == [target] else {
            return .error("Window \(window.id) did not arrive on workspace \(number).")
        }
        return .ok("moved window \(window.id) to workspace \(number)")
    }

    // Even a failed shortcut can change the active Space or move the window.
    // Never infer membership from the gesture result, or retry after a late arrival.
    private func finish(_ failure: Reply?, dragged: Bool, _ completion: @escaping (Reply) -> Void) {
        let app = AppState.shared
        let id = window.id
        let spaces = SpaceDragGesture.memberships(of: id)
        guard app.coordinator?.model.windows[id]?.identity == window else {
            return completion(.error("Window \(id) disappeared during move."))
        }
        if spaces.count == 1, spaces != [source] || dragged { app.coordinator?.windowMoved(id) }
        app.displays.reconcile()
        guard valid else { return completion(.error("Window move interrupted. Check workspace membership.")) }
        let active = dinky_current_space_id(uuid as CFString)
        guard let expected = focusSpace(memberships: spaces, active: active, dragged: dragged) else {
            return completion(failure ?? .error("Could not verify window \(id) on workspace \(number)."))
        }
        SpaceSwitcher.shared.settleMove(expected, on: uuid) { landed in
            guard generation == SpaceDragGesture.gate.generation else {
                return completion(.error("Workspace move interrupted."))
            }
            let now = SpaceDragGesture.memberships(of: id)
            if now != spaces, now.count == 1, app.coordinator?.model.windows[id]?.identity == window {
                app.coordinator?.windowMoved(id)
            }
            app.displays.reconcile()
            guard landed, valid, let display = app.displays.display(containingSpace: expected),
                  display.uuid == uuid, display.currentSpaceID == expected,
                  dinky_current_space_id(uuid as CFString) == expected else {
                return completion(.error("Could not confirm focus on Space \(expected) after moving window \(id)."))
            }
            if expected == source {
                let next = app.coordinator?.workspace(on: display)?.focused
                _ = Dispatcher.focus(display, window: next.flatMap { dinky_window_space_id($0) == source ? $0 : nil })
            } else if now == [target] {
                app.coordinator?.focus(id)
            }
            completion(reply(beforeFocus: spaces, afterFocus: now, failure: failure, dragged: dragged))
        }
    }
}
