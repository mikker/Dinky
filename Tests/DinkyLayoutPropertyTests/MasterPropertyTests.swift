import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private enum MasterCommand: Sendable {
    case insert
    case remove(windowAt: Int)
    case focus(windowAt: Int)
    case focusToward(Direction, wrapping: Bool)
    case move(Direction)
    case join(Direction)
    case resize(by: Int, along: Orientation?)
    case resizeTo(windowAt: Int, width: Int, height: Int, moving: Direction?)
    case setLayout(LayoutMode?, ContainerOrientation?)
    case toggleFullscreen
    case balanceSizes
    case swap(windowAt: Int, withWindowAt: Int)
    case split(windowAt: Int, withWindowAt: Int, on: Direction)
    case flatten
    case replace(windowAt: Int)
    case setAlgorithm(TilingAlgorithm)
    case setMasterSide(MasterSide)
    case setMasterSize(Double)
    case swapWithMaster
    case setMinimumSize(windowAt: Int, width: Int, height: Int)
    case clearMinimumSizes
    case setBounds(CGRect)
}

private struct MasterScript: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gaps: Gaps
    var autoOrientAccordions: Bool
    var algorithm: TilingAlgorithm
    var side: MasterSide
    var size: Double
    var commands: [MasterCommand]

    var description: String {
        let gaps = [gaps.horizontal, gaps.vertical, gaps.top, gaps.bottom, gaps.left, gaps.right].map { "\(Int($0))" }.joined(separator: "/")
        let settings = "bounds \(bounds), gaps \(gaps), auto \(autoOrientAccordions), \(algorithm), side \(side), size \(size)"
        return ([settings] + commands.map { "\($0)" }).joined(separator: "; ")
    }
}

private func outline(_ container: Container) -> String {
    let axis = switch container.orientation {
    case .horizontal: "h"
    case .vertical: "v"
    case .auto: "*"
    }
    let inner = container.children.map { node in
        switch node {
        case .window(let id): "\(id)"
        case .container(let child): outline(child)
        }
    }
    return (container.mode == .accordion ? "a" : "") + axis + "[" + inner.joined(separator: " ") + "]"
}

private func proportions(_ container: Container) -> String {
    let inner = zip(container.children, container.ratios).map { node, ratio in
        let share = "\((ratio * 1e6).rounded())"
        return switch node {
        case .window: share
        case .container(let child): share + ":" + proportions(child)
        }
    }
    return "\(container.orientation)/\(container.mode)[" + inner.joined(separator: " ") + "]"
}

private func isSwap(of id: WindowID?, from before: [WindowID], to after: [WindowID]) -> Bool {
    guard before.count == after.count else { return false }
    let changed = before.indices.filter { before[$0] != after[$0] }
    guard changed.count == 2 else { return false }
    let (first, second) = (changed[0], changed[1])
    return before[first] == after[second] && before[second] == after[first]
        && (before[first] == id || before[second] == id)
}

private extension Workspace {
    var stacks: [[WindowID]] { stackPaths.map { root.node(at: $0).windows } }

    var masterShare: Double? {
        guard root.children.count > 1, let master = masterWindow, let path = root.path(of: master) else { return nil }
        return root.ratios[path[0]]
    }

    var hasEvenStacks: Bool {
        guard masterSide == .center else { return true }
        let counts = stacks.map(\.count)
        switch counts.count {
        case 1: return counts[0] == 1
        case 2: return counts[1] == counts[0] || counts[1] == counts[0] + 1
        default: return true
        }
    }

    var isCanonicalMaster: Bool {
        guard isMasterTree, hasEvenStacks else { return false }
        return stackPaths.allSatisfy { path in
            let stack = root.container(at: path)
            return stack.mode == stackMode && stack.orientation == stackOrientation
        }
    }

    func stacksAfterRemoving(_ id: WindowID) -> (master: WindowID?, stacks: [[WindowID]]) {
        var master = masterWindow
        var left = stacks.count == 2 ? stacks[0] : []
        var right = stacks.last ?? []
        left.removeAll { $0 == id }
        right.removeAll { $0 == id }
        if master == id { master = right.isEmpty ? nil : right.removeFirst() }
        guard masterSide == .center else { return (master, right.isEmpty ? [] : [right]) }
        if right.isEmpty, !left.isEmpty { right = [left.removeLast()] }
        if left.isEmpty, right.count > 1 { left = [right.removeLast()] }
        while left.count > right.count { right.append(left.removeLast()) }
        while right.count > left.count + 1 { left.append(right.removeLast()) }
        return (master, [left, right].filter { !$0.isEmpty })
    }
}

private struct MasterSession {
    var workspace: Workspace
    var tiled: Set<WindowID> = []
    var nextID: WindowID = 1

    init(_ script: MasterScript) {
        workspace = Workspace(bounds: script.bounds, gaps: script.gaps,
                              autoOrientAccordions: script.autoOrientAccordions, algorithm: script.algorithm)
        workspace.masterSize = script.size
        workspace.setMasterSide(script.side)
    }

    func window(at index: Int) -> WindowID? {
        tiled.isEmpty ? nil : tiled.sorted()[index % tiled.count]
    }

    mutating func run(_ command: MasterCommand) -> String? {
        let before = workspace
        let violation = apply(command, before)
        return violation ?? settingsViolation(command, before) ?? shapeViolation(command, before)
    }

    private mutating func apply(_ command: MasterCommand, _ before: Workspace) -> String? {
        switch command {
        case .insert:
            let id = nextID
            workspace.insert(id)
            tiled.insert(id)
            nextID += 1
            return insertViolation(id, before)
        case .remove(let index):
            guard let id = window(at: index) else { return nil }
            workspace.remove(id)
            tiled.remove(id)
            return removeViolation(id, before)
        case .focus(let index):
            guard let id = window(at: index) else { return nil }
            workspace.focus(id)
            return workspace.focused == id && workspace.windows == before.windows ? nil : "focus(\(id)) left \(describe)"
        case .focusToward(let direction, let wrapping):
            workspace.focus(direction, wrapping: wrapping)
            return outline(workspace.root) == outline(before.root) ? nil : "focusing changed the tree"
        case .move(let direction):
            let changed = workspace.move(direction)
            return moveViolation(changed, before)
        case .join(let direction):
            workspace.join(direction)
            return nil
        case .resize(let delta, let axis):
            let changed = workspace.resize(by: CGFloat(delta), along: axis)
            return resizeViolation(changed, axis, before)
        case .resizeTo(let index, let width, let height, let edge):
            guard let id = window(at: index) else { return nil }
            let changed = workspace.resize(id, to: CGSize(width: width, height: height), moving: edge.map { [$0] } ?? [])
            if !changed, workspace.root != before.root { return "resize to a size returned false and changed the tree" }
            return outline(workspace.root) == outline(before.root) ? nil : "resize to a size changed the tree's structure"
        case .setLayout(let mode, let orientation):
            switch (mode, orientation) {
            case (let mode?, nil): workspace.setMode(mode)
            case (nil, let orientation?): workspace.setOrientation(orientation)
            default: workspace.setLayout(mode, orientation)
            }
            return layoutViolation(mode, orientation, before)
        case .toggleFullscreen:
            workspace.toggleFullscreen()
            return workspace.root == before.root ? nil : "fullscreen changed the tree"
        case .balanceSizes:
            workspace.balanceSizes()
            return balanceViolation(before)
        case .swap(let first, let second):
            guard let first = window(at: first), let second = window(at: second) else { return nil }
            let changed = workspace.swap(first, second)
            if changed != (first != second) { return "swap(\(first), \(second)) returned \(changed)" }
            if proportions(workspace.root) != proportions(before.root) { return "swap changed the tiles' sizes" }
            return !changed || isSwap(of: first, from: before.windows, to: workspace.windows) ? nil
                : "swap(\(first), \(second)) turned \(before.windows) into \(workspace.windows)"
        case .split(let target, let moved, let side):
            guard let target = window(at: target), let moved = window(at: moved) else { return nil }
            let changed = workspace.split(target, with: moved, on: side)
            return before.isMasterTree && (changed || workspace.root != before.root) ? "a master tree was split" : nil
        case .flatten:
            workspace.flatten()
            return flattenViolation(before)
        case .replace(let index):
            guard let old = window(at: index) else { return nil }
            let new = nextID
            workspace.replace(old, with: new)
            tiled.remove(old)
            tiled.insert(new)
            nextID += 1
            return replaceViolation(old, new, before)
        case .setAlgorithm(let algorithm):
            workspace.setAlgorithm(algorithm)
            return algorithmViolation(algorithm, before)
        case .setMasterSide(let side):
            workspace.setMasterSide(side)
            return sideViolation(side, before)
        case .setMasterSize(let size):
            workspace.masterSize = size
            return workspace.root == before.root ? nil : "a new master size changed an open stack"
        case .swapWithMaster:
            let changed = workspace.swapWithMaster()
            return swapWithMasterViolation(changed, before)
        case .setMinimumSize(let index, let width, let height):
            guard let id = window(at: index) else { return nil }
            workspace.minimumSizes[id] = CGSize(width: width, height: height)
            return nil
        case .clearMinimumSizes:
            workspace.minimumSizes = [:]
            return nil
        case .setBounds(let bounds):
            workspace.bounds = bounds
            return nil
        }
    }

    private var describe: String {
        "\(outline(workspace.root)), master \(workspace.masterWindow.map { "\($0)" } ?? "none"), focus \(workspace.focused.map { "\($0)" } ?? "none")"
    }

    private func settingsViolation(_ command: MasterCommand, _ before: Workspace) -> String? {
        var mayChangeMode = false, mayChangeOrientation = false, mayChangeSide = false
        switch command {
        case .setLayout: (mayChangeMode, mayChangeOrientation) = (before.isMasterTree, before.isMasterTree)
        case .setAlgorithm(.master): mayChangeMode = !before.isMaster
        case .setMasterSide: mayChangeSide = true
        default: break
        }
        if !mayChangeMode, workspace.stackMode != before.stackMode {
            return "the stack's kept mode went from \(before.stackMode) to \(workspace.stackMode)"
        }
        if !mayChangeOrientation, workspace.stackOrientation != before.stackOrientation {
            return "the stack's kept orientation went from \(before.stackOrientation) to \(workspace.stackOrientation)"
        }
        if !mayChangeSide, workspace.masterSide != before.masterSide { return "the master side changed" }
        return nil
    }

    private func shapeViolation(_ command: MasterCommand, _ before: Workspace) -> String? {
        switch command {
        case .join, .setAlgorithm: return nil
        default: break
        }
        if before.isMasterTree, !workspace.isMasterTree { return "the tree left the master shape: \(describe)" }
        if before.isCanonicalMaster, !workspace.isCanonicalMaster {
            return "the stacks are uneven or lost the kept mode: \(describe)"
        }
        return nil
    }

    private func insertViolation(_ id: WindowID, _ before: Workspace) -> String? {
        if workspace.focused != id { return "the new window \(id) is not focused" }
        if workspace.fullscreen != nil { return "a new window left fullscreen on" }
        guard before.isCanonicalMaster else { return nil }
        if workspace.masterOrder != before.masterOrder + [id] {
            return "the new window \(id) made the master order \(workspace.masterOrder) from \(before.masterOrder)"
        }
        guard let share = workspace.masterShare else { return nil }
        let expected = before.masterShare ?? workspace.masterSize
        return abs(share - expected) <= 1e-9 ? nil : "the master's share is \(share), expected \(expected)"
    }

    private func removeViolation(_ id: WindowID, _ before: Workspace) -> String? {
        if before.focused != id, workspace.focused != before.focused {
            return "removing \(id) moved the focus from \(String(describing: before.focused)) to \(String(describing: workspace.focused))"
        }
        guard before.isCanonicalMaster else { return nil }
        let expected = before.stacksAfterRemoving(id)
        if workspace.masterWindow != expected.master || workspace.stacks != expected.stacks {
            return "removing \(id) from \(outline(before.root)) gave \(describe), expected master "
                + "\(String(describing: expected.master)) and stacks \(expected.stacks)"
        }
        if before.masterWindow == id, before.focused == id, workspace.focused != workspace.masterWindow {
            return "the closed master's focus went to \(String(describing: workspace.focused)), not the promoted window"
        }
        if let share = workspace.masterShare, let old = before.masterShare, abs(share - old) > 1e-9 {
            return "the master's share went from \(old) to \(share) when \(id) closed"
        }
        return nil
    }

    private func moveViolation(_ changed: Bool, _ before: Workspace) -> String? {
        guard before.isMasterTree else { return nil }
        if changed != (workspace.windows != before.windows) { return "move returned \(changed) for \(describe)" }
        if workspace.focused != before.focused { return "move changed the focus" }
        if proportions(workspace.root) != proportions(before.root) { return "move changed the tiles' sizes" }
        return !changed || isSwap(of: before.focused, from: before.windows, to: workspace.windows) ? nil
            : "move turned \(before.windows) into \(workspace.windows) without swapping the focused window"
    }

    private func resizeViolation(_ changed: Bool, _ axis: Orientation?, _ before: Workspace) -> String? {
        if !changed, workspace.root != before.root { return "resize returned false and changed the tree" }
        if outline(workspace.root) != outline(before.root) { return "resize changed the tree's structure" }
        guard before.isMasterTree else { return nil }
        let old = before.root.ratios, new = workspace.root.ratios
        if axis == .vertical, new != old { return "resize height changed the master's share: \(old) to \(new)" }
        guard axis == .horizontal else { return nil }
        for path in before.stackPaths where before.root.container(at: path).orientation == .vertical {
            if workspace.root.container(at: path).ratios != before.root.container(at: path).ratios {
                return "resize width changed a window's share of a stack running top to bottom"
            }
        }
        guard before.focused == before.masterWindow, old.count == 3 else { return nil }
        let area = before.gaps.inset(before.bounds), gap = before.gaps.horizontal
        let available = area.width - gap * CGFloat(old.count - 1)
        guard available > 0 else { return nil }
        let minimums = before.root.tileMinimums(along: .horizontal, available: available, gap: gap,
                                                padding: before.accordionPadding, minimums: before.minimumSizes)
        let rendered = before.root.renderedRatios(available: available, minimums: minimums)
        guard abs(rendered[0] - rendered[2]) <= 1e-9 else { return nil }
        return abs(new[0] - new[2]) <= 1e-9 ? nil : "resize width on the centred master left the stacks \(new[0]) and \(new[2])"
    }

    private func layoutViolation(_ mode: LayoutMode?, _ orientation: ContainerOrientation?, _ before: Workspace) -> String? {
        if workspace.fullscreen != nil { return "a layout command left fullscreen on" }
        guard before.isMasterTree else { return nil }
        if workspace.stackMode != mode ?? before.stackMode || workspace.stackOrientation != orientation ?? before.stackOrientation {
            return "the stack is kept as \(workspace.stackMode) \(workspace.stackOrientation) after layout "
                + "\(String(describing: mode)) \(String(describing: orientation))"
        }
        let stacksFollow = workspace.stackPaths.allSatisfy { path in
            let stack = workspace.root.container(at: path)
            return stack.mode == workspace.stackMode && stack.orientation == workspace.stackOrientation
        }
        if !stacksFollow { return "a stack did not take the layout: \(describe)" }
        if workspace.windows != before.windows || workspace.focused != before.focused
            || workspace.root.ratios != before.root.ratios {
            return "a layout command moved windows, focus or the master's share: \(describe)"
        }
        return nil
    }

    private func balanceViolation(_ before: Workspace) -> String? {
        guard before.isMasterTree else { return nil }
        if outline(workspace.root) != outline(before.root) { return "balancing changed the tree's structure" }
        if let share = workspace.masterShare, abs(share - workspace.masterSize) > 1e-9 {
            return "balancing left the master a share of \(share), configured \(workspace.masterSize)"
        }
        for path in workspace.stackPaths {
            let ratios = workspace.root.container(at: path).ratios
            if ratios.contains(where: { abs($0 - ratios[0]) > 1e-9 }) { return "balancing left stack shares \(ratios)" }
        }
        let sides = workspace.stackPaths.map { workspace.root.ratios[$0[0]] }
        return sides.contains { abs($0 - sides[0]) > 1e-9 } ? "balancing left the two stacks shares of \(sides)" : nil
    }

    private func flattenViolation(_ before: Workspace) -> String? {
        if workspace.fullscreen != nil { return "flatten left fullscreen on" }
        if workspace.focused != before.focused { return "flatten changed the focus" }
        guard before.isMaster else { return nil }
        if !workspace.isCanonicalMaster { return "flatten did not rebuild the master shape: \(describe)" }
        let expected = before.isMasterTree ? before.masterOrder : before.windows
        if workspace.masterOrder != expected {
            return "flattening \(outline(before.root)) gave the master order \(workspace.masterOrder), expected \(expected)"
        }
        if before.isCanonicalMaster, outline(workspace.root) != outline(before.root) {
            return "flattening \(outline(before.root)) rearranged it into \(outline(workspace.root))"
        }
        if let share = workspace.masterShare, abs(share - workspace.masterSize) > 1e-9 {
            return "flatten left the master a share of \(share), configured \(workspace.masterSize)"
        }
        return nil
    }

    private func replaceViolation(_ old: WindowID, _ new: WindowID, _ before: Workspace) -> String? {
        let renamed = before.masterOrder.map { $0 == old ? new : $0 }
        if workspace.masterOrder != renamed { return "replacing \(old) gave the order \(workspace.masterOrder), expected \(renamed)" }
        if proportions(workspace.root) != proportions(before.root) { return "replacing a window changed the tiles' sizes" }
        let focus = before.focused == old ? new : before.focused
        if workspace.focused != focus { return "replacing \(old) left the focus on \(String(describing: workspace.focused))" }
        return workspace.fullscreen == (before.fullscreen == old ? new : before.fullscreen) ? nil : "replacing changed fullscreen"
    }

    private func algorithmViolation(_ algorithm: TilingAlgorithm, _ before: Workspace) -> String? {
        if algorithm == before.algorithm { return workspace == before ? nil : "setting the same algorithm changed the workspace" }
        if workspace.focused != before.focused { return "switching algorithms changed the focus" }
        var templateOrder = false
        if case .fixed = before.algorithm, before.isFixedTree { templateOrder = true }
        let order = before.isMasterTree ? before.masterOrder : before.windows
        switch algorithm {
        case .master:
            if !workspace.isCanonicalMaster { return "switching to master did not build the shape: \(describe)" }
            guard let focused = before.focused else { return nil }
            if workspace.masterWindow != focused { return "the focused window \(focused) did not become the master: \(describe)" }
            let others = order.filter { $0 != focused }
            if !templateOrder, workspace.masterOrder != [focused] + others {
                return "switching \(outline(before.root)) to master stacked \(workspace.masterOrder), expected \([focused] + others)"
            }
            let inAccordions = others.filter { before.container(of: $0)?.mode == .accordion }.count
            let mode: LayoutMode = inAccordions * 2 > others.count ? .accordion : .tiles
            return workspace.stackMode == mode ? nil : "the stack became \(workspace.stackMode) with \(inAccordions) of \(others.count) windows in accordions"
        case .dwindle where before.isMaster:
            if workspace.root.mode != before.stackMode { return "leaving master for dwindle gave \(workspace.root.mode), the stack was \(before.stackMode)" }
            return workspace.windows == order ? nil : "leaving \(outline(before.root)) for dwindle gave \(workspace.windows), expected \(order)"
        case .scrolling where before.isMaster:
            return workspace.windows == order ? nil : "leaving \(outline(before.root)) for scrolling gave \(workspace.windows), expected \(order)"
        default:
            return nil
        }
    }

    private func sideViolation(_ side: MasterSide, _ before: Workspace) -> String? {
        if side == before.masterSide { return workspace == before ? nil : "setting the same side changed the workspace" }
        if workspace.masterSide != side { return "the side is \(workspace.masterSide) after setting \(side)" }
        guard before.isMaster else { return workspace.root == before.root ? nil : "a new side changed a tree that is not master's" }
        if workspace.focused != before.focused || workspace.fullscreen != before.fullscreen { return "a new side changed the focus or fullscreen" }
        guard before.isMasterTree else { return nil }
        if workspace.masterWindow != before.masterWindow {
            return "a new side changed the master from \(String(describing: before.masterWindow)) to \(String(describing: workspace.masterWindow))"
        }
        guard before.isCanonicalMaster else { return nil }
        if workspace.masterOrder != before.masterOrder {
            return "a new side changed the master order from \(before.masterOrder) to \(workspace.masterOrder)"
        }
        var cycled = workspace
        for next in [MasterSide.left, .right, .center, before.masterSide] { cycled.setMasterSide(next) }
        return outline(cycled.root) == outline(before.root) ? nil
            : "cycling the sides turned \(outline(before.root)) into \(outline(cycled.root))"
    }

    private func swapWithMasterViolation(_ changed: Bool, _ before: Workspace) -> String? {
        if changed != (workspace.windows != before.windows) { return "swap-with-master returned \(changed) for \(describe)" }
        if workspace.fullscreen != nil { return "swap-with-master left fullscreen on" }
        if workspace.focused != before.focused { return "swap-with-master changed the focus" }
        guard before.isMasterTree, let focused = before.focused, let master = before.masterWindow,
              let top = before.stacks.last?.first else {
            return changed || workspace.root != before.root ? "swap-with-master changed a tree with nothing to swap" : nil
        }
        if !changed { return "swap-with-master did nothing in \(outline(before.root))" }
        let promoted = focused == master ? top : focused
        if workspace.masterWindow != promoted { return "swap-with-master made \(String(describing: workspace.masterWindow)) the master, expected \(promoted)" }
        if !isSwap(of: focused, from: before.windows, to: workspace.windows) {
            return "swap-with-master turned \(before.windows) into \(workspace.windows)"
        }
        if proportions(workspace.root) != proportions(before.root) { return "swap-with-master changed the tiles' sizes" }
        guard focused == master || focused == top else { return nil }
        var again = workspace
        again.swapWithMaster()
        return again.windows == before.windows ? nil : "swapping with the master twice turned \(before.windows) into \(again.windows)"
    }
}

private func ratioFault(_ container: Container) -> String? {
    if container.ratios.count != container.children.count {
        return "\(container.ratios.count) ratios for \(container.children.count) children"
    }
    if container.ratios.contains(where: { !($0 > 0) }) { return "ratios \(container.ratios) are not all positive" }
    if !container.children.isEmpty, abs(container.ratios.reduce(0, +) - 1) > 1e-6 {
        return "ratios \(container.ratios) do not sum to 1"
    }
    for case .container(let child) in container.children {
        if let fault = ratioFault(child) { return fault }
    }
    return nil
}

private func windowFault(_ session: MasterSession) -> String? {
    let workspace = session.workspace, windows = workspace.windows
    if windows.sorted() != session.tiled.sorted() {
        return "the tree holds \(windows), the tiled windows are \(session.tiled.sorted())"
    }
    if let focused = workspace.focused {
        if !windows.contains(focused) { return "focused window \(focused) is not in the tree" }
        if workspace.root.mostRecentWindow != focused {
            return "the tree's most recent window is \(String(describing: workspace.root.mostRecentWindow)), the focus is on \(focused)"
        }
    } else if !windows.isEmpty {
        return "no window is focused among \(windows)"
    }
    if let fault = ratioFault(workspace.root) { return fault }
    let layout = workspace.layout()
    if Set(layout.frames.keys) != session.tiled {
        return "frames for \(layout.frames.keys.sorted()), the tiled windows are \(session.tiled.sorted())"
    }
    if layout.order.sorted() != windows.sorted() { return "stacking order \(layout.order) is not the windows \(windows)" }
    if layout.order.first != workspace.focused {
        return "the focused window \(String(describing: workspace.focused)) is not frontmost in \(layout.order)"
    }
    for (id, frame) in layout.frames where frame.isNull || frame.isInfinite || frame.width.isNaN || frame.height.isNaN {
        return "window \(id) has frame \(frame)"
    }
    return nil
}

private func shapeFault(_ session: MasterSession) -> String? {
    let workspace = session.workspace
    guard workspace.isMaster else { return nil }
    if workspace.windows.isEmpty {
        return workspace.root == Container(.horizontal) ? nil : "an empty master workspace kept the root \(outline(workspace.root))"
    }
    guard workspace.isMasterTree else {
        var tidied = workspace
        tidied.normalize()
        return outline(tidied.root) == outline(workspace.root) ? nil : "the plain tree \(outline(workspace.root)) is not tidy: \(outline(tidied.root))"
    }
    guard let master = workspace.masterWindow else { return "a master-shaped tree has no master: \(outline(workspace.root))" }
    let order = workspace.masterOrder
    if order.first != master || order.sorted() != workspace.windows.sorted() {
        return "the master order \(order) does not list \(workspace.windows) once with the master \(master) first"
    }
    if workspace.isCanonicalMaster, let shown = workspace.layoutContainer(of: master)?.container,
       shown.mode != workspace.stackMode || shown.orientation != workspace.stackOrientation {
        return "layout commands see a \(shown.mode) \(shown.orientation) stack, kept is \(workspace.stackMode) \(workspace.stackOrientation)"
    }
    let open = workspace.stacks.count
    let allowed = workspace.windows.count == 1 ? 0...0 : workspace.masterSide == .center ? 1...2 : 1...1
    return allowed.contains(open) ? nil : "\(open) stacks are open for \(workspace.windows.count) windows on the \(workspace.masterSide)"
}

private func hasAccordion(_ container: Container) -> Bool {
    container.mode == .accordion || container.children.contains {
        if case .container(let child) = $0 { hasAccordion(child) } else { false }
    }
}

private func isCrowded(_ workspace: Workspace) -> Bool {
    workspace.tiledLayout().containerRects.contains { path, rect in
        let container = workspace.root.container(at: path), axis = container.axis(in: rect), count = container.children.count
        let extent = axis == .horizontal ? rect.width : rect.height
        return container.mode == .tiles && extent - workspace.gaps.inner(axis) * CGFloat(count - 1) < CGFloat(count)
    }
}

private func frameFault(_ session: MasterSession) -> String? {
    let workspace = session.workspace, frames = workspace.layout().frames
    guard !workspace.isScrolling, !isCrowded(workspace) else { return nil }
    let pressed = workspace.minimumSizes.keys.contains(where: session.tiled.contains)
    for (id, frame) in frames where !pressed && !(frame.width >= 1 && frame.height >= 1) {
        return "window \(id) has frame \(frame)"
    }
    let whole = workspace.gaps.inset(workspace.bounds), area = whole.insetBy(dx: -1, dy: -1)
    for (id, frame) in frames where !area.contains(frame) {
        return "window \(id) at \(frame) leaves the workspace area \(area)"
    }
    if workspace.isMaster, frames.count == 1, let (id, frame) = frames.first, frame != whole {
        return "the lone window \(id) has \(frame), not the whole area \(whole)"
    }
    guard workspace.fullscreen == nil, !hasAccordion(workspace.root) else { return nil }
    let ids = frames.keys.sorted()
    for (index, first) in ids.enumerated() {
        for second in ids[(index + 1)...] {
            let shared = frames[first]!.intersection(frames[second]!)
            if !shared.isNull, shared.width > 1, shared.height > 1 {
                return "tiles \(first) and \(second) overlap by \(shared)"
            }
        }
    }
    return nil
}

private func sideFault(_ session: MasterSession) -> String? {
    let workspace = session.workspace
    guard workspace.isMasterTree, workspace.windows.count > 1, let master = workspace.masterWindow,
          let share = workspace.masterShare else { return nil }
    let layout = workspace.tiledLayout(), area = workspace.gaps.inset(workspace.bounds), gap = workspace.gaps.horizontal
    guard let frame = layout.frames[master] else { return "the master \(master) has no frame" }
    if frame.minY != area.minY || frame.height != area.height { return "the master at \(frame) does not span the area \(area)" }
    let stacks = workspace.stackPaths.compactMap { layout.containerRects[$0] }
    var row: [CGRect]
    switch (workspace.masterSide, stacks.count) {
    case (.right, 1): row = [stacks[0], frame]
    case (_, 1): row = [frame, stacks[0]]
    case (.center, 2): row = [stacks[0], frame, stacks[1]]
    default: return "\(stacks.count) stack rectangles for a master on the \(workspace.masterSide)"
    }
    if row[0].minX != area.minX || row[row.count - 1].maxX != area.maxX {
        return "the row \(row) does not reach the edges of \(area)"
    }
    for (near, far) in zip(row, row.dropFirst()) where abs(near.maxX + gap - far.minX) > 1 {
        return "the master on the \(workspace.masterSide) and its stacks are out of order or apart: \(row)"
    }
    let children = workspace.root.children, available = area.width - gap * CGFloat(children.count - 1)
    let preferred = children.map {
        $0.minimumExtent(.horizontal, gap: gap, padding: workspace.accordionPadding, floor: Container.usableExtent, workspace.minimumSizes)
    }
    let required = children.map { $0.minimumExtent(.horizontal, gap: gap, padding: 0, workspace.minimumSizes) }
    let widths = workspace.root.ratios.map { available * CGFloat($0) }
    let pressed = [preferred, required].contains { minimums in
        minimums.reduce(0, +) <= available && zip(widths, minimums).contains { $0 < $1 }
    }
    guard !pressed else { return nil }
    return abs(frame.width - available * CGFloat(share)) <= 1 ? nil
        : "the master is \(frame.width) wide with a share of \(share) of \(available)"
}

private func recordFirstFault(in script: MasterScript, _ faults: [(MasterSession) -> String?]) {
    var session = MasterSession(script)
    for (step, command) in script.commands.enumerated() {
        let violation = session.run(command)
        if let fault = violation ?? faults.lazy.compactMap({ $0(session) }).first {
            Issue.record("After step \(step + 1), \(command): \(fault)")
            return
        }
    }
}

private let masterDirections: [Direction] = [.left, .right, .up, .down]

private let masterDisplays = [
    CGRect(x: 0, y: 0, width: 1600, height: 900),
    CGRect(x: 1600, y: -300, width: 1080, height: 1920),
    CGRect(x: -3440, y: 0, width: 3440, height: 1440),
]

private let masterGaps = [
    Gaps.zero, Gaps(all: 8), Gaps(all: 24),
    Gaps(horizontal: 10, vertical: 30, top: 40, bottom: 5, left: 0, right: 20),
]

private let masterSides: [MasterSide] = [.left, .right, .center]

private let otherAlgorithms: [TilingAlgorithm] = [
    .dwindle(.tiles), .dwindle(.accordion), .scrolling,
    .fixed(rows: 2, columns: 2, expand: .rows),
    .fixed(rows: 1, columns: 3, expand: .columns),
    .fixed(rows: 2, columns: 1, expand: .accordion),
]

private func pick<Value: Sendable>(_ values: [Value]) -> Generator<Value, some SendableSequenceType> {
    Gen.int(in: values.indices).map { values[$0] }
}

private func masterScripts(sizes: [Double], algorithms: [TilingAlgorithm]) -> Generator<MasterScript, some SendableSequenceType> {
    let window = Gen.int(in: 0...8)
    let direction = pick(masterDirections)
    let mode = pick([LayoutMode?.none, .tiles, .accordion])
    let orientation = pick([ContainerOrientation?.none, .vertical, .horizontal, .auto])
    let extent = pick([0, 150, 400, 700, 1200, 2000])
    let edit = Gen.frequency(
        (4, Gen.always(MasterCommand.insert)),
        (2, window.map { MasterCommand.remove(windowAt: $0) }),
        (1, window.map { MasterCommand.focus(windowAt: $0) }),
        (1, zip(direction, Gen.bool).map { MasterCommand.focusToward($0, wrapping: $1) }),
        (1, direction.map { MasterCommand.move($0) }),
        (1, direction.map { MasterCommand.join($0) }),
        (1, zip(window, window).map { MasterCommand.swap(windowAt: $0, withWindowAt: $1) }),
        (1, zip(window, window, direction).map { MasterCommand.split(windowAt: $0, withWindowAt: $1, on: $2) }),
        (1, window.map { MasterCommand.replace(windowAt: $0) }),
        (2, Gen.always(MasterCommand.swapWithMaster))
    )
    let sizing = Gen.frequency(
        (2, zip(Gen.int(in: -2000...2000), pick([Orientation?.none, .horizontal, .vertical]))
            .map { MasterCommand.resize(by: $0, along: $1) }),
        (1, zip(window, extent, extent, pick([Direction?.none] + masterDirections))
            .map { MasterCommand.resizeTo(windowAt: $0, width: $1, height: $2, moving: $3) }),
        (1, Gen.always(MasterCommand.balanceSizes)),
        (1, pick(sizes).map { MasterCommand.setMasterSize($0) }),
        (1, zip(window, extent, extent).map { MasterCommand.setMinimumSize(windowAt: $0, width: $1, height: $2) }),
        (1, Gen.always(MasterCommand.clearMinimumSizes)),
        (1, pick(masterDisplays).map { MasterCommand.setBounds($0) })
    )
    let arrangement = Gen.frequency(
        (2, zip(mode, orientation).map { MasterCommand.setLayout($0, $1) }),
        (1, Gen.always(MasterCommand.toggleFullscreen)),
        (1, Gen.always(MasterCommand.flatten)),
        (1, pick(algorithms).map { MasterCommand.setAlgorithm($0) }),
        (2, pick(masterSides).map { MasterCommand.setMasterSide($0) })
    )
    let command = Gen.frequency((14, edit), (7, sizing), (7, arrangement))
    return zip(pick(masterDisplays), pick(masterGaps), Gen.bool, pick(algorithms), pick(masterSides), pick(sizes),
               command.array(of: 0...40))
        .map { MasterScript(bounds: $0.0, gaps: $0.1, autoOrientAccordions: $0.2, algorithm: $0.3, side: $0.4, size: $0.5, commands: $0.6) }
}

private func brokenShapeScripts() -> Generator<MasterScript, some SendableSequenceType> {
    let join = zip(Gen.int(in: 0...8), pick(masterDirections)).map { [MasterCommand.focus(windowAt: $0), .join($1)] }
    let rebuild = pick([MasterCommand.flatten, .setMasterSide(.left), .setMasterSide(.right), .setMasterSide(.center),
                        .setAlgorithm(.dwindle(.tiles)), .setAlgorithm(.scrolling), .setAlgorithm(.master)])
    return zip(pick(masterDisplays), pick([TilingAlgorithm.master, .scrolling, .dwindle(.tiles)]), pick(masterSides),
               Gen.int(in: 2...7), join.array(of: 1...4), rebuild)
        .map { bounds, algorithm, side, windows, joins, rebuild in
            MasterScript(bounds: bounds, gaps: .zero, autoOrientAccordions: false, algorithm: algorithm, side: side, size: 0.6,
                         commands: Array(repeating: .insert, count: windows) + joins.flatMap { $0 } + [rebuild])
        }
}

private let configurableSizes = [0.6, 0.5, 0.1, 0.9, 0.35, 0.75]

struct MasterPropertyTests {
    @Test func `Master sessions keep one master on its side, the documented stack order and the tiles inside the area`() async {
        await propertyCheck(count: 250, input: masterScripts(sizes: configurableSizes, algorithms: [.master])) { script in
            recordFirstFault(in: script, [windowFault, shapeFault, frameFault, sideFault])
        }
    }

    @Test func `Switching between master and the other layouts keeps the documented order, mode and focus`() async {
        let algorithms = [TilingAlgorithm.master, .master, .master] + otherAlgorithms
        await propertyCheck(count: 400, input: masterScripts(sizes: configurableSizes, algorithms: algorithms)) { script in
            recordFirstFault(in: script, [windowFault, shapeFault])
        }
    }

    @Test func `Trees that left the master shape stay tidy and rebuild in tree order`() async {
        await propertyCheck(count: 500, input: brokenShapeScripts()) { script in
            recordFirstFault(in: script, [windowFault, shapeFault])
        }
    }

    @Test func `Master sizes outside the configurable range never trap or lose a window`() async {
        let sizes = [0, 0.001, 0.999, 1, 0.5]
        await propertyCheck(count: 400, input: masterScripts(sizes: sizes, algorithms: [.master, .master, .dwindle(.tiles)])) { script in
            var session = MasterSession(script)
            for (step, command) in script.commands.enumerated() {
                _ = session.run(command)
                if session.workspace.windows.sorted() != session.tiled.sorted() {
                    Issue.record("After step \(step + 1), \(command): the tree holds \(session.workspace.windows), the tiled windows are \(session.tiled.sorted())")
                    return
                }
                _ = session.workspace.layout()
            }
        }
    }
}
