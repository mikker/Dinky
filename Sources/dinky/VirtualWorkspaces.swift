import DinkyCommands
import DinkyConfig

struct VirtualChange: Equatable {
    struct Membership: Equatable {
        let identity: Window.Identity
        let from: UInt64
        let to: UInt64
    }

    enum Focus: Equatable {
        case workspace(UInt64)
        case window(Window.Identity)
        case stay
    }

    let oldVisible: Set<UInt64>
    let newVisible: Set<UInt64>
    let membership: Membership?
    let focus: Focus
}

/// Main thread only. Keys are workspace numbers, never native Space IDs.
final class VirtualWorkspaces {
    enum Failure: Error {
        case unknownWorkspace, noNeighbor, unknownWindow
    }

    struct Snapshot: Equatable {
        fileprivate var homes: [UInt64: Display] = [:]
        fileprivate var active: [String: UInt64] = [:]
        fileprivate var previous: [String: UInt64] = [:]
        fileprivate var members: [Window.Identity: UInt64] = [:]
    }

    private var state = Snapshot()

    func snapshot() -> Snapshot { state }
    func restore(_ snapshot: Snapshot) { state = snapshot }

    func configure(displays: [Display], config: Config, name: (Display) -> String = { $0.name }) {
        let planDisplays = displays.map { display in
            let monitor = Monitor(name: name(display), isMain: display.isMain, count: displays.count)
            return PlanDisplay(uuid: display.uuid, monitor: monitor, spaces: [], current: 0)
        }
        let homes = WorkspacePlan(config).homes(planDisplays)
        state.homes = [:]
        for (number, uuid) in homes {
            state.homes[UInt64(number)] = displays.first { $0.uuid == uuid }
        }

        state.active = state.active.filter { uuid, key in state.homes[key]?.uuid == uuid }
        for key in state.homes.keys.sorted() {
            if let uuid = state.homes[key]?.uuid, state.active[uuid] == nil { state.active[uuid] = key }
        }
        state.previous = state.previous.filter { uuid, key in
            state.homes[key]?.uuid == uuid && state.active[uuid] != key
        }
        // Keep assignments through a temporary loss of all displays. A reduced count, though,
        // releases windows from deleted workspaces for admission on the next reconciliation.
        state.members = state.members.filter { $0.value <= config.workspaces }
    }

    var visibleKeys: Set<UInt64> { Set(state.active.values) }
    func current(on display: Display) -> UInt64? { state.active[display.uuid] }
    func previous(on display: Display) -> UInt64? { state.previous[display.uuid] }
    func display(for key: UInt64) -> Display? { state.homes[key] }
    func key(for identity: Window.Identity) -> UInt64? { state.members[identity] }

    func workspaces(on display: Display) -> [Int] {
        state.homes.compactMap { key, home in home.uuid == display.uuid ? Int(key) : nil }.sorted()
    }

    /// Step from the focused display's current key or an explicitly selected window's key.
    func resolve(_ target: WorkspaceTarget, relativeTo key: UInt64?) throws -> Int {
        switch target {
        case .number(let number):
            _ = try destination(number)
            return number
        case .next, .prev:
            guard let key, let home = display(for: key) else { throw Failure.unknownWorkspace }
            let here = workspaces(on: home)
            guard let index = here.firstIndex(of: Int(key)) else { throw Failure.unknownWorkspace }
            let neighbor = index + (target == .next ? 1 : -1)
            guard here.indices.contains(neighbor) else { throw Failure.noNeighbor }
            return here[neighbor]
        }
    }

    @discardableResult
    func admit(_ identity: Window.Identity, on display: Display) -> UInt64? {
        if let existing = key(for: identity) { return existing }
        let key = current(on: display)
        state.members[identity] = key
        return key
    }

    func forget(_ identity: Window.Identity) { state.members[identity] = nil }

    func show(_ number: Int, focusing window: Window.Identity? = nil) throws -> VirtualChange {
        let before = visibleKeys
        let (key, home) = try destination(number)
        if let window, state.members[window] != key { throw Failure.unknownWindow }
        activate(key, on: home)
        return VirtualChange(oldVisible: before, newVisible: visibleKeys, membership: nil,
                             focus: window.map(VirtualChange.Focus.window) ?? .workspace(key))
    }

    func move(_ identity: Window.Identity, to number: Int, follow: Bool) throws -> VirtualChange {
        guard let from = key(for: identity) else { throw Failure.unknownWindow }
        let (to, home) = try destination(number)
        let before = visibleKeys
        state.members[identity] = to
        if follow { activate(to, on: home) }
        return VirtualChange(oldVisible: before, newVisible: visibleKeys,
                             membership: from == to ? nil : .init(identity: identity, from: from, to: to),
                             focus: follow ? .window(identity) : .stay)
    }

    private func destination(_ number: Int) throws -> (UInt64, Display) {
        guard let key = UInt64(exactly: number), let home = display(for: key) else { throw Failure.unknownWorkspace }
        return (key, home)
    }

    private func activate(_ key: UInt64, on display: Display) {
        guard current(on: display) != key else { return }
        state.previous[display.uuid] = current(on: display)
        state.active[display.uuid] = key
    }
}
