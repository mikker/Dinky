// Workspace hook bookkeeping: the workspace each display showed when hooks last ran, by display UUID.
struct WorkspaceHookState {
    var workspaces: [String: String] = [:]

    init(workspaces: [String: String] = [:]) {
        self.workspaces = workspaces
    }

    /// Seeds the current workspace per display from `VirtualWorkspaces`.
    init(displays: [Display], virtual: VirtualWorkspaces) {
        for display in displays {
            workspaces[display.uuid] = virtual.current(on: display).map(String.init) ?? ""
        }
    }

    /// Reconciles against `VirtualWorkspaces`, pruning disconnected displays and returning `(new, old, displayIndex)`
    /// transitions for displays whose current workspace changed. A newly connected display is seeded silently.
    mutating func reconcile(displays: [Display], virtual: VirtualWorkspaces) -> [(new: String, old: String, displayIndex: Int)] {
        let connected = Set(displays.map(\.uuid))
        workspaces = workspaces.filter { connected.contains($0.key) }
        var transitions: [(new: String, old: String, displayIndex: Int)] = []
        for (i, display) in displays.enumerated() {
            let new = virtual.current(on: display).map(String.init) ?? ""
            guard let old = workspaces.updateValue(new, forKey: display.uuid), old != new else { continue }
            transitions.append((new: new, old: old, displayIndex: i))
        }
        return transitions
    }
}
