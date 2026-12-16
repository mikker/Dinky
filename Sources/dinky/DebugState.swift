import AppKit
import DinkyLayout
import DinkyPrivate

// `debug-state`: the coordinator's view of the world as JSON, for the fuzzer (scripts/fuzz.py), `dinky doctor`
// and bug reports. `accessibility` is the app's own access: none, per-app or all-apps. Before tiling has
// started, only that is reported, with `tiling: false`. Frames are [x, y, width, height] in global coordinates, top-left origin. `live-frame` and
// `live-space` are read from WindowServer now; `frame` and `space` are what the model last saw. `hidden` is
// whether the window's app is hidden now.
extension Coordinator {
    func debugState(
        displays: DisplayModel = AppState.shared.displays,
        numbers: [Int: UInt64] = AppState.shared.numbers.binding,
        virtual: VirtualWorkspaces? = AppState.shared.virtualWorkspaces,
        access: AccessLevel? = nil,
        liveWindow: ((UInt32) -> (frame: [CGFloat], space: UInt64))? = nil
    ) -> String {
        displays.reconcile()
        var hidden: [pid_t: Bool] = [:]
        func isHidden(_ pid: pid_t) -> Bool {
            if let known = hidden[pid] { return known }
            let value = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
            hidden[pid] = value
            return value
        }
        func displayUUID(for key: UInt64) -> String {
            if let virtual { return virtual.display(for: key)?.uuid ?? "" }
            return displays.display(containingSpace: key)?.uuid ?? ""
        }
        var state: [String: Any] = [
            "enabled": enabled,
            "focused": focusedWindow,
            "displays": displays.displays.map { d in
                ["uuid": d.uuid, "current-space": d.currentSpaceID, "spaces": d.spaces, "user-spaces": d.userSpaces,
                 "visible-area": debugFrame(d.visibleArea)] as [String: Any]
            },
            "workspaces": Dictionary(uniqueKeysWithValues: (virtual == nil ? numbers : [:]).map { ("\($0.key)", $0.value) }),
            "trees": workspaces.map { key, workspace in
                let layout = workspace.layout()
                var tree: [String: Any] = [
                    "display": displayUUID(for: key), "space": key,
                    "mode": workspace.root.mode == .accordion ? "accordion" : "tiles",
                    "windows": workspace.windows,
                    "focused": workspace.focused ?? 0,
                    "fullscreen": workspace.fullscreen ?? 0,
                    "expected": Dictionary(uniqueKeysWithValues: layout.frames.map { ("\($0.key)", debugFrame($0.value)) }),
                ]
                if virtual != nil {
                    // A nested tile's layout command need not change the root mode.
                    var modes: [String: String] = [:]
                    if case .dwindle = workspace.algorithm {
                        for id in workspace.windows {
                            if let parent = workspace.container(of: id) {
                                modes["\(id)"] = parent.mode == .accordion ? "accordion" : "tiles"
                            }
                        }
                    }
                    tree["layout-modes"] = modes
                    // Probe a copy: even wrapping can legitimately stop at a boundary.
                    var targets: [String: WindowID] = [:]
                    for direction in [Direction.left, .right, .up, .down] {
                        var probe = workspace
                        if probe.focus(direction, wrapping: true) { targets["\(direction)"] = probe.focused }
                    }
                    tree["focus-targets"] = targets
                }
                return tree
            },
            "placements": placements.map { id, placement in
                ["id": id, "floating": placement.floating,
                 "display": placement.space.map(displayUUID(for:)) ?? "",
                 "space": placement.space ?? 0] as [String: Any]
            },
            "animating": animatingWindows.sorted(),
            "dragging": dragging ?? 0,
            "minimum-sizes": Dictionary(uniqueKeysWithValues: applier.minimumSizes.map { ("\($0.key)", [$0.value.width, $0.value.height]) }),
            "windows": model.windows.values.sorted { $0.id < $1.id }.map { w in
                let liveFrame: [CGFloat]
                let liveSpace: UInt64
                if let liveWindow {
                    (liveFrame, liveSpace) = liveWindow(w.id)
                } else {
                    let live = dinky_window_info(w.id)
                    liveFrame = live.exists ? debugFrame(live.frame) : []
                    liveSpace = dinky_window_space_id(w.id)
                }
                var entry: [String: Any] = [
                    "id": w.id, "pid": w.pid, "app": w.appName ?? "", "bundle-id": w.bundleID ?? "",
                    "window-identifier": windowFacts.facts(for: w)?.identifier.map { $0 as Any } ?? NSNull(),
                    "frame": debugFrame(w.frame), "space": w.spaceID, "normal": w.isNormal, "minimized": w.isMinimized,
                    "hidden": isHidden(w.pid),
                    "live-frame": liveFrame, "live-space": liveSpace,
                ]
                if let virtual {
                    if let parked = parkedWindows[w.id] {
                        entry["parking-plan"] = debugFrame(parked.plan.frame)
                    }
                    entry["virtual-workspace"] = virtual.key(for: w.identity).map { Int($0) as Any } ?? NSNull()
                }
                return entry
            },
        ]
        if let virtual {
            var active: [String: UInt64] = [:]
            var previous: [String: UInt64] = [:]
            var homes: [String: String] = [:]
            for display in displays.displays {
                if let key = virtual.current(on: display) { active[display.uuid] = key }
                if let key = virtual.previous(on: display) { previous[display.uuid] = key }
                for n in virtual.workspaces(on: display) { homes["\(n)"] = display.uuid }
            }
            // focusedWindow masks parked IDs; the fuzzer needs the underlying read too.
            state["raw-focused"] = readFocusedWindow()
            state["virtual-mode"] = true
            state["virtual-workspaces"] = [
                "visible": virtual.visibleKeys.sorted(),
                "active": active,
                "previous": previous,
                "homes": homes,
            ] as [String: Any]
        }
        if let access { state["accessibility"] = access.rawValue }
        let data = try! JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// `debug-state` while dinky waits for access, before the coordinator exists.
func debugStateBeforeTiling(access: AccessLevel) -> String {
    let data = try! JSONSerialization.data(withJSONObject: ["accessibility": access.rawValue, "tiling": false] as [String: Any],
                                           options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

/// Missing and transient WindowServer frames use the same empty array, never non-JSON floating-point values.
func debugFrame(_ rect: CGRect) -> [CGFloat] {
    guard !rect.isNull, !rect.isInfinite else { return [] }
    let values = [rect.minX, rect.minY, rect.width, rect.height]
    return values.allSatisfy(\.isFinite) ? values : []
}
