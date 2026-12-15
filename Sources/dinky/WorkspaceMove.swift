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

    struct Attempt {
        let bridge: () -> Reply?
        let eligible: () -> Bool
        let point: () -> CGPoint?
        let prepare: () -> Void
        let drag: (CGPoint) throws -> Void

        // A timeout isn't evidence of permanent rejection. Keep trying the bridge,
        // but never spend its half-second verification budget on the main thread.
        @MainActor func run() async -> (failure: Reply?, dragged: Bool) {
            guard let failure = await Task.detached(priority: .userInitiated, operation: bridge).value else {
                return (nil, false)
            }
            guard eligible() else { return (failure, false) }
            guard let p = await Task.detached(priority: .userInitiated, operation: point).value else {
                return (.error("\(failure.text); no safe title bar"), false)
            }
            guard eligible() else { return (failure, false) }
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
            Dispatcher.move(window.id, from: source, to: target, arriving: "workspace \(number)")
        }, eligible: eligible, point: { SpaceDragTarget.point(for: window.id) }, prepare: noteOwnSwitch) { point in
            try SpaceDragGesture.move(window: window.id, from: source, to: target, point: point,
                                      generation: generation) { point, id in
                SpaceDragTarget.isSafe(point, for: id) && dinky_window_info(id).pid == window.pid &&
                    dinky_border_focused_window() == id && tap.isTapOperational && !tap.spaceDragHeld
            }
        }
        Task { @MainActor in
            guard eligible() else { return completion(.error("Window or Space changed before move.")) }
            let outcome = await attempt.run()
            finish(outcome.failure, dragged: outcome.dragged, completion)
        }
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
