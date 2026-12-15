import AppKit
import DinkyCommands
import DinkyLayout
import DinkyPrivate

// The list-* queries, and the window list they and the dispatcher share. Flags and output follow
// AeroSpace's; the format rendering lives in DinkyCommands. Monitor ids are 1-based display indices
// in the display model's order, workspaces are numbered across displays.

struct WindowInfo {
    let id: UInt32
    let pid: pid_t
    let app: String
    /// Global coordinates, top-left origin.
    let frame: CGRect
}

/// Normal windows on any Space, front to back, filtered like the spike's `ls`. Left out are dinky's own (borders),
/// slivers 40 pt or less across, and windows their app has ordered out, such as a settings window closed with Cmd-W
/// that the app keeps around hidden: WindowServer still lists those, on the Space they were last shown on.
/// No titles: WindowServer gives other apps' titles only to a process with Screen Recording, which dinky does not
/// ask for. `listWindows` reads them through Accessibility, as rules do.
func windowList(restrictedTo ids: Set<NSNumber>? = nil) -> [WindowInfo] {
    let info = dinky_copy_window_info(.optionAll, ids) as? [NSDictionary] ?? []

    return info.compactMap { w in
        guard w[kCGWindowLayer] as? Int == 0, (w[kCGWindowAlpha] as? Double ?? 0) > 0 else { return nil }

        let bounds = w[kCGWindowBounds] as? [String: CGFloat] ?? [:]
        let window = WindowInfo(
            id: w[kCGWindowNumber] as? UInt32 ?? 0,
            pid: w[kCGWindowOwnerPID] as? pid_t ?? 0,
            app: w[kCGWindowOwnerName] as? String ?? "",
            frame: CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0))
        guard window.app != "Dock", window.app != "WindowServer", window.pid != getpid(),
              window.frame.width > 40, window.frame.height > 40,
              dinky_window_is_ordered_in(window.id) else { return nil }
        return window
    }
}

/// The window a command acts on: the coordinator's focused window (the front app's frontmost document window
/// on a visible Space), falling back to the front app's AX key window, which can still be one on another Space.
func focusedWindowID() -> WindowID {
    if let coordinator = AppState.shared.coordinator {
        let id = coordinator.effectiveFocusedWindow
        if id != 0 { return id }
        let front = frontWindowID()
        return coordinator.isParked(front) ? 0 : front
    }
    return frontWindowID()
}

func listWorkspaces(_ query: WorkspaceQuery, in source: QuerySource = .live()) -> String {
    if let virtual = source.virtual {
        let occupied: Set<UInt64>? = query.empty == nil
            ? nil
            : Set(source.modelWindows.values.filter { $0.isNormal && !$0.isMinimized }.compactMap { virtual.key(for: $0.identity) })
        var entries: [(number: Int, displayIndex: Int)] = []
        for (i, display) in source.displays.enumerated() where source.matches(query.monitors, i) {
            for n in virtual.workspaces(on: display) {
                entries.append((n, i))
            }
        }
        entries.sort { $0.number < $1.number }
        var rows: [[String: String]] = []
        for (n, i) in entries {
            let key = UInt64(n)
            let visible = virtual.visibleKeys.contains(key)
            if let only = query.visible, only != visible { continue }
            if let only = query.empty, only == (occupied?.contains(key) ?? false) { continue }
            rows.append(row(source.monitorValues(i).merging(source.virtualWorkspaceValues(n, on: source.displays[i], visible: visible)) { a, _ in a },
                            WorkspaceQuery.variables))
        }
        return query.format.render(rows)
    }
    let occupied: Set<UInt64>? = query.empty == nil ? nil : Set(source.readWindows(nil).map(\.space))
    var rows: [[String: String]] = []
    for (n, sid) in source.numbers.sorted(by: { $0.key < $1.key }) {
        guard let i = source.displays.firstIndex(where: { $0.userSpaces.contains(sid) }), source.matches(query.monitors, i) else { continue }
        let visible = sid == source.displays[i].currentSpaceID
        if let only = query.visible, only != visible { continue }
        if let only = query.empty, only == (occupied?.contains(sid) ?? false) { continue }
        rows.append(row(source.monitorValues(i).merging(source.workspaceValues(n, space: sid, on: source.displays[i])) { a, _ in a },
                        WorkspaceQuery.variables))
    }
    return query.format.render(rows)
}

/// Windows sorted by display, workspace, then id. Windows on no Space (minimized ones) are left out.
func listWindows(_ query: WindowQuery, in source: QuerySource = .live()) -> Reply {
    let focused = query.focused ? source.focusedWindow() : nil
    // Each title is an AX call, so only made when the format shows them.
    let titles = query.format.uses("window-title")
    var rows: [(display: Int, workspace: Int, id: UInt32, values: [String: String])] = []
    for (window, sid) in source.readWindows(focused) {
        let i: Int
        let display: Display
        let n: Int?
        let visible: Bool
        let workspaceValues: [String: String]
        let isNativeFullscreen: Bool

        if let virtual = source.virtual {
            if let modelWindow = source.modelWindows[window.id], let key = virtual.key(for: modelWindow.identity) {
                guard let home = virtual.display(for: key),
                      let index = source.displays.firstIndex(where: { $0.uuid == home.uuid }) else { continue }
                i = index
                display = source.displays[index]
                let number = Int(key)
                n = number
                visible = virtual.visibleKeys.contains(key)
                workspaceValues = source.virtualWorkspaceValues(number, on: display, visible: visible)
                isNativeFullscreen = sid != 0 && display.spaces.contains(sid) && !display.userSpaces.contains(sid)
            } else {
                guard let index = source.displays.firstIndex(where: { $0.spaces.contains(sid) }) else { continue }
                i = index
                display = source.displays[index]
                n = nil
                visible = sid == display.currentSpaceID
                workspaceValues = [:]
                isNativeFullscreen = !display.userSpaces.contains(sid)
            }
        } else {
            guard let index = source.displays.firstIndex(where: { $0.spaces.contains(sid) }) else { continue }
            i = index
            display = source.displays[index]
            n = source.numbers.first { $0.value == sid }?.key
            visible = sid == display.currentSpaceID
            workspaceValues = n.map { source.workspaceValues($0, space: sid, on: display) } ?? [:]
            isNativeFullscreen = !display.userSpaces.contains(sid)
        }

        if let focused { guard window.id == focused else { continue } } else if !source.matches(query.monitors, i) { continue }
        guard query.workspaces.isEmpty || query.workspaces.contains(where: { spec in
            switch spec {
            case .focused: display.uuid == source.focused?.uuid && visible
            case .visible: visible
            case .number(let k): n == k
            }
        }) else { continue }
        let app = source.appInfo(window.pid, window.app)
        if let bundleID = query.appBundleID, app.bundleID != bundleID { continue }
        // Nothing is tiled on a native full-screen Space.
        let layout = isNativeFullscreen ? "fullscreen" : source.layoutOfWindow(window.id)
        let title = titles ? source.titleOfWindow(window.pid, window.id) : nil
        var values = source.monitorValues(i).merging(workspaceValues) { a, _ in a }
        values.merge([
            "window-id": "\(window.id)", "window-title": title ?? "",
            "window-identifier": source.identifierOfWindow(window.id),
            "window-layout": layout, "window-parent-container-layout": layout,
            "window-is-floating": "\(layout == "floating")", "window-is-fullscreen": "\(layout == "fullscreen")",
            "app-name": app.name, "app-bundle-id": app.bundleID,
            "app-pid": "\(window.pid)",
        ]) { a, _ in a }
        rows.append((i, n ?? Int.max, window.id, row(values, WindowQuery.variables)))
    }
    if query.focused, rows.isEmpty { return .error("no window is focused") }
    rows.sort { ($0.display, $0.workspace, $0.id) < ($1.display, $1.workspace, $1.id) }
    return .ok(query.format.render(rows.map(\.values)))
}

func listMonitors(_ query: MonitorQuery, in source: QuerySource = .live()) -> String {
    let rows = source.displays.indices.filter { i in
        query.focused.map { $0 == (source.displays[i].uuid == source.focused?.uuid) } ?? true
    }.map { row(source.monitorValues($0), MonitorQuery.variables) }
    return query.format.render(rows)
}

/// A query's row of format values. Every key must be one of the query's `variables`, the list its
/// `--format` is checked against, so a value filed under a misspelt or renamed variable fails in debug builds.
private func row(_ values: [String: String], _ variables: [String]) -> [String: String] {
    assert(values.keys.allSatisfy(variables.contains), "not format variables: \(values.keys.filter { !variables.contains($0) })")
    return values
}

/// What the queries read, taken fresh once per query. Injectable so tests can run queries without WindowServer.
struct QuerySource {
    let displays: [Display]
    let focused: Display?
    /// Native workspace number to Space ID. Empty in virtual mode.
    let numbers: [Int: UInt64]
    let virtual: VirtualWorkspaces?
    let modelWindows: [UInt32: Window]
    let focusedWindow: () -> WindowID
    /// Only read descriptions and Space IDs for windows the query can return.
    let readWindows: (WindowID?) -> [(window: WindowInfo, space: UInt64)]
    let layoutOfWindow: (WindowID) -> String
    let layoutOfWorkspace: (UInt64) -> String?
    let titleOfWindow: (pid_t, WindowID) -> String?
    let identifierOfWindow: (WindowID) -> String
    let appInfo: (pid_t, String) -> (name: String, bundleID: String)
    let displayName: (Display) -> String

    init(
        displays: [Display],
        focused: Display?,
        numbers: [Int: UInt64] = [:],
        virtual: VirtualWorkspaces? = nil,
        modelWindows: [UInt32: Window] = [:],
        focusedWindow: @escaping () -> WindowID = { 0 },
        readWindows: @escaping (WindowID?) -> [(window: WindowInfo, space: UInt64)] = { _ in [] },
        layoutOfWindow: @escaping (WindowID) -> String = { _ in "floating" },
        layoutOfWorkspace: @escaping (UInt64) -> String? = { _ in nil },
        titleOfWindow: @escaping (pid_t, WindowID) -> String? = { _, _ in nil },
        identifierOfWindow: @escaping (WindowID) -> String = { _ in "" },
        appInfo: @escaping (pid_t, String) -> (name: String, bundleID: String) = { _, fallback in (fallback, "") },
        displayName: @escaping (Display) -> String = { $0.name }
    ) {
        self.displays = displays
        self.focused = focused
        self.numbers = numbers
        self.virtual = virtual
        self.modelWindows = modelWindows
        self.focusedWindow = focusedWindow
        self.readWindows = readWindows
        self.layoutOfWindow = layoutOfWindow
        self.layoutOfWorkspace = layoutOfWorkspace
        self.titleOfWindow = titleOfWindow
        self.identifierOfWindow = identifierOfWindow
        self.appInfo = appInfo
        self.displayName = displayName
    }

    static func live() -> QuerySource {
        let state = AppState.shared
        let model = state.displays
        model.reconcile()
        let coordinator = state.coordinator
        let virtual = state.virtualWorkspaces
        return QuerySource(
            displays: model.displays,
            focused: model.focusedDisplay(),
            numbers: virtual == nil ? state.numbers.binding : [:],
            virtual: virtual,
            modelWindows: coordinator?.model.windows ?? [:],
            focusedWindow: focusedWindowID,
            readWindows: { id in
                let ids: Set<NSNumber>? = id.map { [NSNumber(value: $0)] }
                return windowList(restrictedTo: ids).map { ($0, dinky_window_space_id($0.id)) }
            },
            layoutOfWindow: { coordinator?.layoutName(of: $0) ?? "floating" },
            layoutOfWorkspace: { coordinator?.layoutName(ofWorkspace: $0) },
            titleOfWindow: { pid, id in coordinator?.applier.title(pid: pid, id: id) },
            identifierOfWindow: { coordinator?.windowFacts.identifier(for: $0) ?? "" },
            appInfo: { pid, fallback in
                let app = NSRunningApplication(processIdentifier: pid)
                return (app?.localizedName ?? fallback, app?.bundleIdentifier ?? "")
            },
            displayName: { $0.name }
        )
    }

    func matches(_ monitors: [MonitorSpec], _ index: Int) -> Bool {
        monitors.contains { spec in
            switch spec {
            case .all: true
            case .focused: displays[index].uuid == focused?.uuid
            case .number(let n): index == n - 1
            }
        }
    }

    func monitorValues(_ index: Int) -> [String: String] {
        let display = displays[index]
        return ["monitor-id": "\(index + 1)", "monitor-name": displayName(display), "monitor-is-main": "\(display.isMain)"]
    }

    /// Values for native workspace `n`, on `space` of `display`.
    func workspaceValues(_ n: Int, space: UInt64, on display: Display) -> [String: String] {
        let visible = space == display.currentSpaceID
        return ["workspace": "\(n)", "workspace-is-visible": "\(visible)",
                "workspace-is-focused": "\(visible && display.uuid == focused?.uuid)",
                "workspace-layout": layoutOfWorkspace(space) ?? ""]
    }

    /// Values for logical virtual workspace `n` homed on `display`.
    func virtualWorkspaceValues(_ n: Int, on display: Display, visible: Bool) -> [String: String] {
        return ["workspace": "\(n)", "workspace-is-visible": "\(visible)",
                "workspace-is-focused": "\(visible && display.uuid == focused?.uuid)",
                "workspace-layout": layoutOfWorkspace(UInt64(n)) ?? ""]
    }
}
