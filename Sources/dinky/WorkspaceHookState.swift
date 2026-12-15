// Workspace hook bookkeeping, shared by native switches and numbering announcements. A renumber is a
// change even when the visible number stays the same; it must not produce a second hook when it differs.
struct WorkspaceHookState {
    var workspaces: [String: String] = [:]
    private var pendingChanges: Set<String> = []

    init(workspaces: [String: String] = [:]) {
        self.workspaces = workspaces
    }

    /// Seeds logical active workspace per display from `VirtualWorkspaces`.
    init(displays: [Display], virtual: VirtualWorkspaces) {
        for display in displays {
            workspaces[display.uuid] = virtual.current(on: display).map(String.init) ?? ""
        }
    }

    /// Contents changed or a switch finished; both owe a refresh even if the visible number is unchanged.
    mutating func invalidate(_ displays: Set<String>) { pendingChanges.formUnion(displays) }

    /// Returns the previous number once all operations affecting this display have settled.
    mutating func update(_ uuid: String, to new: String, stable: Bool) -> String? {
        guard let old = workspaces[uuid] else {
            workspaces[uuid] = new
            pendingChanges.remove(uuid)
            return nil
        }
        guard stable else { return nil }
        let changed = pendingChanges.remove(uuid) != nil
        guard old != new || changed else { return nil }
        workspaces[uuid] = new
        return old
    }

    /// Reconciles against logical `VirtualWorkspaces`, pruning disconnected displays and returning
    /// `(new, old, displayIndex)` transitions for displays whose visible logical workspace changed.
    mutating func reconcile(displays: [Display], virtual: VirtualWorkspaces) -> [(new: String, old: String, displayIndex: Int)] {
        let connected = Set(displays.map(\.uuid))
        workspaces = workspaces.filter { connected.contains($0.key) }
        pendingChanges.formIntersection(connected)
        var transitions: [(new: String, old: String, displayIndex: Int)] = []
        for (i, display) in displays.enumerated() {
            let new = virtual.current(on: display).map(String.init) ?? ""
            guard let old = update(display.uuid, to: new, stable: true) else { continue }
            transitions.append((new: new, old: old, displayIndex: i))
        }
        return transitions
    }
}
