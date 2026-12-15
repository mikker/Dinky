import DinkyCommands

/// Synchronous for every caller, including rules and hooks. No native Space IDs enter this path.
enum VirtualCommand {
    /// Called with the new state installed. On false the presenter must unwind its own effects;
    /// the dispatcher restores logical state. Finish before publishing hooks or accepting another command.
    typealias Present = (VirtualChange, VirtualWorkspaces.Snapshot) -> Bool

    /// Nil only for commands outside workspace routing. A failed workspace command never falls back.
    static func run(_ command: Command, window: UInt32?, spaces: VirtualWorkspaces,
                    displays: () -> [Display], focusedDisplay: () -> Display?, focusedWindow: () -> UInt32,
                    identity: (UInt32) -> Window.Identity?, present: Present?) -> Reply? {
        let action: Command
        let explicit: UInt32?
        if case .targetWindow(let id, let inner) = command {
            (action, explicit) = (inner, id)
        } else {
            (action, explicit) = (command, nil)
        }
        func resolve(_ target: WorkspaceTarget, from source: UInt64? = nil) throws -> Int {
            if case .number(let n) = target { return n }
            let origin = source ?? focusedDisplay().flatMap(spaces.current(on:))
            return try spaces.resolve(target, relativeTo: origin)
        }

        func selected() throws -> (Window.Identity, UInt64) {
            let id = explicit ?? window ?? focusedWindow()
            guard id != 0, let member = identity(id), let source = spaces.key(for: member) else {
                throw VirtualWorkspaces.Failure.unknownWindow
            }
            return (member, source)
        }

        switch action {
        case .workspace, .workspaceBackAndForth, .moveWindowToWorkspace, .moveWindowToDisplay: break
        default: return nil
        }
        guard let present else { return .error("virtual workspaces are not ready") }
        let before = spaces.snapshot()
        let change: VirtualChange
        let message: String
        do {
            switch action {
            case .workspace(let target):
                let n = try resolve(target)
                change = try spaces.show(n)
                message = "workspace \(n)"
            case .workspaceBackAndForth:
                guard let key = focusedDisplay().flatMap(spaces.previous(on:)) else { return .error("no previous workspace") }
                change = try spaces.show(Int(key))
                message = "workspace \(key)"
            case .moveWindowToWorkspace(let target, let follow):
                let (member, source) = try selected()
                // Rule overrides select a window but only --window-id changes the relative origin.
                let n = try resolve(target, from: explicit == nil ? nil : source)
                change = try spaces.move(member, to: n, follow: follow)
                message = "moved window \(member.id) to workspace \(n)"
            case .moveWindowToDisplay(let direction, let follow):
                let (member, source) = try selected()
                let all = displays()
                guard all.count > 1, let home = spaces.display(for: source),
                      let i = all.firstIndex(where: { $0.uuid == home.uuid }) else { return .error("no other display") }
                let next = (i + (direction == .next ? 1 : -1) + all.count) % all.count
                guard let key = spaces.current(on: all[next]) else { return .error("no workspace on display \(next + 1)") }
                change = try spaces.move(member, to: Int(key), follow: follow)
                message = "moved window \(member.id) to display \(next + 1)"
            default: return nil
            }
        } catch VirtualWorkspaces.Failure.unknownWindow {
            return .error("no managed window on a virtual workspace")
        } catch VirtualWorkspaces.Failure.noNeighbor {
            return .error("no neighboring workspace on this display")
        } catch {
            return .error("workspace unavailable")
        }
        return commit(change, before: before, spaces: spaces, present: present)
            ? .ok(message) : .error("could not present virtual workspace")
    }

    static func commit(_ change: VirtualChange, before: VirtualWorkspaces.Snapshot, spaces: VirtualWorkspaces,
                       present: Present) -> Bool {
        guard present(change, before) else {
            spaces.restore(before)
            return false
        }
        return true
    }
}
