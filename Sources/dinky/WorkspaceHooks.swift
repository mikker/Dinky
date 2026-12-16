// Workspace hook delivery: runs `workspace-changed` for each display whose current workspace changed since the
// last look. The display model and workspaces are the ones the app uses; tests can supply them without
// WindowServer.
final class WorkspaceHooks {
    private let model: DisplayModel
    private let virtual: VirtualWorkspaces
    private let run: (String, String, Int) -> Void
    private var state: WorkspaceHookState

    init(model: DisplayModel, virtual: VirtualWorkspaces, run: @escaping (String, String, Int) -> Void) {
        self.model = model
        self.virtual = virtual
        self.run = run
        state = WorkspaceHookState(displays: model.displays, virtual: virtual)
    }

    /// Publishes the transitions since the last call: after a workspace switch or follow-move, or a display change.
    func changed() {
        for transition in state.reconcile(displays: model.displays, virtual: virtual) {
            run(transition.new, transition.old, transition.displayIndex)
        }
    }
}
