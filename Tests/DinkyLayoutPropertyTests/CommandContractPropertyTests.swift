import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private enum Step: Sendable {
    case insert
    case insertKnown(windowAt: Int)
    case remove(windowAt: Int)
    case focus(windowAt: Int)
    case focusToward(Direction, wrapping: Bool)
    case move(Direction)
    case join(Direction)
    case resize(by: Int, along: Orientation?)
    case setMode(LayoutMode)
    case setOrientation(ContainerOrientation)
    case setLayout(LayoutMode, ContainerOrientation)
    case toggleFullscreen
    case balanceSizes
    case swap(windowAt: Int, withWindowAt: Int)
    case split(windowAt: Int, withWindowAt: Int, on: Direction)
    case flatten
    case replace(windowAt: Int)
    case replaceWithKnown(windowAt: Int, withWindowAt: Int)
    case setMinimum(windowAt: Int, width: Int, height: Int)
}

private struct Profile: Sendable {
    var modes: [LayoutMode] = [.tiles, .accordion]
    var orientations: [ContainerOrientation] = [.horizontal, .vertical, .auto]
    var gaps = [Gaps.zero, Gaps(all: 8), Gaps(horizontal: 20, vertical: 6, top: 44, bottom: 8, left: 8, right: 8)]
    var autoOrientAccordions = [false, true]
    var minimumSizes = false

    static let everything = Profile()
    static let gapless = Profile(orientations: [.horizontal, .vertical], gaps: [.zero], autoOrientAccordions: [false])
    static let withMinimumSizes = Profile(minimumSizes: true)
}

private struct Script: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gaps: Gaps
    var mode: LayoutMode
    var autoOrientAccordions: Bool
    var steps: [Step]

    var description: String {
        let inner = "\(gaps.horizontal)/\(gaps.vertical)", outer = "\(gaps.top)/\(gaps.bottom)/\(gaps.left)/\(gaps.right)"
        let setup = "bounds \(bounds), gaps \(inner) inside \(outer), dwindle \(mode), autoOrientAccordions \(autoOrientAccordions)"
        return ([setup] + steps.map { "\($0)" }).joined(separator: "; ")
    }
}

private struct Transition {
    var step: Step
    var before: Workspace
    var after: Workspace
    var windows: [WindowID] = []
    var returned: Bool?
}

private struct Session {
    var workspace: Workspace
    var nextID: WindowID = 1

    init(_ script: Script) {
        workspace = Workspace(bounds: script.bounds, gaps: script.gaps,
                              autoOrientAccordions: script.autoOrientAccordions, algorithm: .dwindle(script.mode))
    }

    func window(at index: Int) -> WindowID? {
        let windows = workspace.windows.sorted()
        return windows.isEmpty ? nil : windows[index % windows.count]
    }

    mutating func apply(_ step: Step) -> Transition {
        var transition = Transition(step: step, before: workspace, after: workspace)
        switch step {
        case .insert:
            transition.windows = [nextID]
            workspace.insert(nextID)
            nextID += 1
        case .insertKnown(let index):
            if let id = window(at: index) {
                transition.windows = [id]
                workspace.insert(id)
            }
        case .remove(let index):
            if let id = window(at: index) {
                transition.windows = [id]
                workspace.remove(id)
            }
        case .focus(let index):
            if let id = window(at: index) {
                transition.windows = [id]
                workspace.focus(id)
            }
        case .focusToward(let direction, let wrapping):
            transition.returned = workspace.focus(direction, wrapping: wrapping)
        case .move(let direction):
            transition.returned = workspace.move(direction)
        case .join(let direction):
            transition.returned = workspace.join(direction)
        case .resize(let delta, let axis):
            transition.returned = workspace.resize(by: CGFloat(delta), along: axis)
        case .setMode(let mode):
            workspace.setMode(mode)
        case .setOrientation(let orientation):
            workspace.setOrientation(orientation)
        case .setLayout(let mode, let orientation):
            workspace.setLayout(mode, orientation)
        case .toggleFullscreen:
            workspace.toggleFullscreen()
        case .balanceSizes:
            workspace.balanceSizes()
        case .swap(let first, let second):
            if let first = window(at: first), let second = window(at: second) {
                transition.windows = [first, second]
                transition.returned = workspace.swap(first, second)
            }
        case .split(let target, let moved, let side):
            if let target = window(at: target), let moved = window(at: moved) {
                transition.windows = [target, moved]
                transition.returned = workspace.split(target, with: moved, on: side)
            }
        case .flatten:
            workspace.flatten()
        case .replace(let index):
            if let old = window(at: index) {
                transition.windows = [old, nextID]
                workspace.replace(old, with: nextID)
                nextID += 1
            }
        case .replaceWithKnown(let old, let new):
            if let old = window(at: old), let new = window(at: new) {
                transition.windows = [old, new]
                workspace.replace(old, with: new)
            }
        case .setMinimum(let index, let width, let height):
            if let id = window(at: index) {
                transition.windows = [id]
                workspace.minimumSizes[id] = CGSize(width: width, height: height)
            }
        }
        transition.after = workspace
        return transition
    }
}

private let displays = [
    CGRect(x: 0, y: 0, width: 1600, height: 900),
    CGRect(x: 1600, y: -300, width: 1080, height: 1920),
]

private func scripts(_ profile: Profile = .everything) -> Generator<Script, some SendableSequenceType> {
    let window = Gen.int(in: 0...7)
    let direction = oneOf(allDirections)
    let mode = oneOf(profile.modes)
    let orientation = oneOf(profile.orientations)
    let step = Gen.frequency(
        (4, Gen.always(Step.insert)),
        (0.3, window.map { Step.insertKnown(windowAt: $0) }),
        (1, window.map { Step.remove(windowAt: $0) }),
        (1.5, window.map { Step.focus(windowAt: $0) }),
        (1.5, zip(direction, Gen.bool).map { Step.focusToward($0, wrapping: $1) }),
        (2, direction.map { Step.move($0) }),
        (1.5, direction.map { Step.join($0) }),
        (1.5, zip(Gen.int(in: -400...400), oneOf([Orientation?.none, .horizontal, .vertical]))
            .map { Step.resize(by: $0, along: $1) }),
        (1, mode.map { Step.setMode($0) }),
        (1, orientation.map { Step.setOrientation($0) }),
        (0.5, zip(mode, orientation).map { Step.setLayout($0, $1) }),
        (0.7, Gen.always(Step.toggleFullscreen)),
        (0.5, Gen.always(Step.balanceSizes)),
        (1, zip(window, window).map { Step.swap(windowAt: $0, withWindowAt: $1) }),
        (1, zip(window, window, direction).map { Step.split(windowAt: $0, withWindowAt: $1, on: $2) }),
        (0.3, Gen.always(Step.flatten)),
        (0.5, window.map { Step.replace(windowAt: $0) }),
        (0.2, zip(window, window).map { Step.replaceWithKnown(windowAt: $0, withWindowAt: $1) }),
        (profile.minimumSizes ? 1 : 0, zip(window, Gen.int(in: 0...900), Gen.int(in: 0...900))
            .map { Step.setMinimum(windowAt: $0, width: $1, height: $2) })
    )
    return zip(oneOf(displays), oneOf(profile.gaps), mode, oneOf(profile.autoOrientAccordions), step.array(of: 0...30))
        .map { Script(bounds: $0.0, gaps: $0.1, mode: $0.2, autoOrientAccordions: $0.3, steps: $0.4) }
}

private func skeleton(_ container: Container, renaming names: [WindowID: WindowID] = [:], ratios: Bool = true) -> String {
    let children = zip(container.children, container.ratios).map { node, ratio in
        let child = switch node {
        case .window(let id): "\(names[id] ?? id)"
        case .container(let child): skeleton(child, renaming: names, ratios: ratios)
        }
        return ratios ? "\(child)@\(ratio)" : child
    }
    let chosen = container.orientationChosen ? "!" : ""
    return "\(container.orientation)\(chosen) \(container.mode)[" + children.joined(separator: " ") + "]"
}

private func containers(in container: Container, at path: [Int] = []) -> [(path: [Int], container: Container)] {
    var found = [(path: path, container: container)]
    for case (let index, .container(let child)) in container.children.enumerated() {
        found += containers(in: child, at: path + [index])
    }
    return found
}

private func hasAuto(_ workspace: Workspace) -> Bool {
    containers(in: workspace.root).contains { $0.container.orientation == .auto }
}

private func withoutFullscreen(_ workspace: Workspace) -> Workspace {
    var copy = workspace
    if copy.fullscreen != nil { copy.toggleFullscreen() }
    return copy
}

private func matches(_ first: Container, _ second: Container) -> Bool {
    guard first.orientation == second.orientation, first.mode == second.mode, first.orientationChosen == second.orientationChosen,
          first.activeIndex == second.activeIndex, first.children.count == second.children.count,
          zip(first.ratios, second.ratios).allSatisfy({ abs($0 - $1) < 1e-9 }) else { return false }
    return zip(first.children, second.children).allSatisfy { one, other in
        switch (one, other) {
        case (.window(let one), .window(let other)): one == other
        case (.container(let one), .container(let other)): matches(one, other)
        default: false
        }
    }
}

private func matches(_ first: Workspace, _ second: Workspace) -> Bool {
    var rest = first
    rest.root = second.root
    return rest == second && matches(first.root, second.root)
}

private extension Node {
    var mostRecentWindow: WindowID? {
        switch self {
        case .window(let id): id
        case .container(let container): container.mostRecentWindow
        }
    }
}

private func resolvedAuto(_ container: Container, at path: [Int] = [], in layout: Layout, fallback: CGRect) -> Container {
    var resolved = container
    resolved.orientation = ContainerOrientation(container.axis(in: layout.containerRects[path] ?? fallback))
    for case (let index, .container(let child)) in container.children.enumerated() {
        resolved.replace(at: index, with: .container(resolvedAuto(child, at: path + [index], in: layout, fallback: fallback)))
    }
    return resolved
}

private func sideBySideFrames(_ workspace: Workspace) -> [WindowID: CGRect] {
    var layout = Layout()
    let tiled = workspace.tiledLayout()
    resolvedAuto(workspace.root, in: tiled, fallback: workspace.gaps.inset(workspace.bounds))
        .layout(in: workspace.bounds, gaps: .zero, padding: 0, virtual: true, into: &layout)
    return layout.frames
}

private func lower(_ rect: CGRect, _ axis: Orientation) -> CGFloat { axis == .horizontal ? rect.minX : rect.minY }
private func upper(_ rect: CGRect, _ axis: Orientation) -> CGFloat { axis == .horizontal ? rect.maxX : rect.maxY }
private func extent(_ rect: CGRect, _ axis: Orientation) -> CGFloat { axis == .horizontal ? rect.width : rect.height }

private func hasWindowFurther(_ direction: Direction, from id: WindowID, in workspace: Workspace, _ tiled: Layout? = nil) -> Bool {
    guard let path = workspace.root.path(of: id) else { return false }
    let layout = tiled ?? workspace.tiledLayout(), offset = direction.isForward ? 1 : -1
    return path.indices.contains { depth in
        let prefix = Array(path.prefix(depth))
        return workspace.axisOfContainer(at: prefix, in: layout) == direction.orientation
            && workspace.root.container(at: prefix).children.indices.contains(path[depth] + offset)
    }
}

private func lies(_ target: WindowID, _ direction: Direction, of origin: WindowID, in workspace: Workspace, _ tiled: Layout? = nil) -> Bool {
    guard let from = workspace.root.path(of: origin), let to = workspace.root.path(of: target) else { return false }
    let shared = zip(from, to).prefix { $0 == $1 }.count
    guard shared < from.count, shared < to.count else { return false }
    return workspace.axisOfContainer(at: Array(from.prefix(shared)), in: tiled ?? workspace.tiledLayout()) == direction.orientation
        && (to[shared] > from[shared]) == direction.isForward
}

private func change(_ transition: Transition) -> String {
    "\(shape(transition.before.root)) focused \(transition.before.focused.map { "\($0)" } ?? "none")"
        + " became \(shape(transition.after.root)) focused \(transition.after.focused.map { "\($0)" } ?? "none")"
}

private func refusalViolation(_ transition: Transition) -> String? {
    let before = transition.before, after = transition.after
    switch transition.step {
    case .move, .join, .resize:
        guard transition.returned == false else { return nil }
        if withoutFullscreen(after) != withoutFullscreen(before) { return "returned false but changed the workspace: \(change(transition))" }
    case .focusToward, .swap, .split:
        guard transition.returned != true else { return nil }
        if after != before { return "returned false but changed the workspace: \(change(transition))" }
    case .insertKnown, .replaceWithKnown:
        if after != before { return "changed the workspace for a window already here: \(change(transition))" }
    default: break
    }
    return nil
}

private func effectViolation(_ transition: Transition) -> String? {
    guard transition.returned == true else { return nil }
    let before = transition.before, after = transition.after
    switch transition.step {
    case .focusToward:
        if after.focused == before.focused { return "returned true but the focus stayed on \(String(describing: before.focused))" }
    case .resize:
        guard let focused = before.focused else { return "returned true with no focused window" }
        if after.tiledLayout().frames[focused] == before.tiledLayout().frames[focused] {
            return "returned true but window \(focused) kept its frame"
        }
    case .move, .join, .swap:
        if after.tiledLayout() == before.tiledLayout() {
            return "returned true but every frame is as before: \(change(transition))"
        }
    default: break
    }
    return nil
}

private func normalFormViolation(_ transition: Transition) -> String? {
    let root = transition.after.root
    if root.children.count == 1, case .container = root.children[0] { return "the root \(shape(root)) wraps one container" }
    for (_, container) in containers(in: root) {
        for case .container(let child) in container.children {
            if child.children.count < 2 { return "\(shape(root)) holds a container with \(child.children.count) children" }
            if child.orientation == container.orientation, child.orientation != .auto, child.mode == container.mode {
                return "\(shape(root)) nests a container in one of its own orientation and mode"
            }
        }
    }
    var tidied = transition.after
    tidied.normalize()
    if skeleton(tidied.root, ratios: false) != skeleton(root, ratios: false) || tidied.focused != transition.after.focused {
        return "normalize turns \(shape(root)) into \(shape(tidied.root))"
    }
    return nil
}

private func focusInvariantViolation(_ transition: Transition) -> String? {
    let workspace = transition.after, windows = workspace.windows
    guard let focused = workspace.focused else {
        return windows.isEmpty ? nil : "no window is focused among \(windows)"
    }
    if !windows.contains(focused) { return "focused window \(focused) is not in the tree" }
    if workspace.root.mostRecentWindow != focused {
        return "the active children of \(shape(workspace.root)) do not lead to the focused window \(focused)"
    }
    if workspace.layout().order.first != focused { return "focused window \(focused) is not frontmost in \(workspace.layout().order)" }
    return nil
}

private func repeated(_ step: Step, on workspace: Workspace, _ windows: [WindowID]) -> Workspace? {
    var again = workspace
    switch step {
    case .balanceSizes: again.balanceSizes()
    case .flatten: again.flatten()
    case .setMode(let mode): again.setMode(mode)
    case .setOrientation(let orientation): again.setOrientation(orientation)
    case .setLayout(let mode, let orientation): again.setLayout(mode, orientation)
    case .focus: if let id = windows.first { again.focus(id) }
    default: return nil
    }
    return again
}

private func focusViolation(_ transition: Transition) -> String? {
    guard case .focus = transition.step, let id = transition.windows.first else { return nil }
    let before = transition.before, after = transition.after
    if after.focused != id { return "window \(id) is not focused" }
    if skeleton(after.root) != skeleton(before.root) { return "focusing changed the tree: \(change(transition))" }
    guard !hasAccordion(before.root) else { return nil }
    return after.tiledLayout().frames == before.tiledLayout().frames ? nil : "focusing moved a tile in \(shape(before.root))"
}

private func idempotenceViolation(_ transition: Transition) -> String? {
    guard let again = repeated(transition.step, on: transition.after, transition.windows), !matches(again, transition.after) else { return nil }
    return "a second application turns \(skeleton(transition.after.root)) into \(skeleton(again.root))"
}

private func neighborViolation(_ transition: Transition) -> String? {
    let workspace = transition.after, layout = workspace.tiledLayout(), tiled = layout.frames, accordion = hasAccordion(workspace.root)
    for id in workspace.windows {
        for direction in allDirections {
            let further = hasWindowFurther(direction, from: id, in: workspace, layout)
            guard let neighbor = workspace.neighbor(of: id, direction) else {
                if further { return "in \(shape(workspace.root)), \(id) has no neighbour \(direction) though a sibling subtree lies that way" }
                continue
            }
            let tree = shape(workspace.root)
            if neighbor == id { return "in \(tree), \(id) is its own neighbour \(direction)" }
            if !workspace.contains(neighbor) { return "in \(tree), the neighbour \(neighbor) of \(id) is not tiled" }
            if !lies(neighbor, direction, of: id, in: workspace, layout) {
                return "in \(tree), the neighbour \(direction) of \(id) is \(neighbor), which does not lie that way"
            }
            if workspace.neighbor(of: neighbor, direction.opposite) == nil {
                return "in \(tree), \(neighbor) is \(direction) of \(id) but has no neighbour \(direction.opposite)"
            }
            if !accordion, let from = tiled[id], let to = tiled[neighbor] {
                let axis = direction.orientation
                let apart = direction.isForward ? lower(to, axis) - upper(from, axis) : lower(from, axis) - upper(to, axis)
                if apart < -1 { return "in \(tree), the neighbour \(direction) of \(id) at \(from) is \(neighbor) at \(to)" }
            }
        }
    }
    return nil
}

private func directionalFocusViolation(_ transition: Transition) -> String? {
    guard case .focusToward(let direction, let wrapping) = transition.step, let old = transition.before.focused else { return nil }
    let before = transition.before, after = transition.after
    let further = hasWindowFurther(direction, from: old, in: before)
    guard transition.returned == true, let new = after.focused else {
        return further ? "returned false in \(shape(before.root)) though a window lies \(direction) of \(old)" : nil
    }
    if further {
        if !lies(new, direction, of: old, in: before) { return "focused \(new), which does not lie \(direction) of \(old) in \(shape(before.root))" }
    } else {
        if !wrapping { return "focused \(new) from \(old) at the \(direction) edge of \(shape(before.root)) without wrapping" }
        if hasWindowFurther(direction.opposite, from: new, in: after) {
            return "wrapped \(direction) from \(old) to \(new), which is not at the opposite edge of \(shape(after.root))"
        }
        if after.neighbor(of: new, direction.opposite) != nil {
            return "wrapped \(direction) from \(old) to \(new), which has a neighbour \(direction.opposite) in \(shape(after.root))"
        }
    }
    var expected = before
    expected.focus(new)
    return after == expected ? nil : "changed more than the focus: \(change(transition))"
}

private func swapViolation(_ transition: Transition) -> String? {
    guard case .swap = transition.step, transition.returned == true else { return nil }
    let before = transition.before, after = transition.after, first = transition.windows[0], second = transition.windows[1]
    if after.focused != before.focused { return "moved the focus from \(String(describing: before.focused)) to \(String(describing: after.focused))" }
    if skeleton(after.root) != skeleton(before.root, renaming: [first: second, second: first]) {
        return "changed more than the two windows' places: \(skeleton(before.root)) became \(skeleton(after.root))"
    }
    guard before.minimumSizes.isEmpty else { return nil }
    let old = before.tiledLayout().frames, new = after.tiledLayout().frames
    if new[first]?.size != old[second]?.size || new[second]?.size != old[first]?.size { return "the two tiles did not keep their sizes" }
    guard !hasAccordion(before.root) else { return nil }
    for (id, frame) in new where frame != old[id == first ? second : id == second ? first : id] {
        return "window \(id) is at \(frame) after the swap of \(first) and \(second) in \(shape(before.root))"
    }
    return nil
}

private func moveViolation(_ transition: Transition) -> String? {
    guard case .move(let direction) = transition.step, let focused = transition.before.focused else { return nil }
    let before = transition.before, after = transition.after
    if after.focused != focused { return "moved the focus from \(focused) to \(String(describing: after.focused))" }
    if after.windows.sorted() != before.windows.sorted() { return "changed the windows from \(before.windows) to \(after.windows)" }
    let axis = direction.orientation, root = before.root
    let alone = root.children.count == 1
    let atRootEdge = (direction.isForward ? root.children.last : root.children.first) == .window(focused)
    let stays = alone || (atRootEdge && root.mode == .tiles && before.axisOfContainer(at: []) == axis)
    if transition.returned == stays {
        let reason = stays ? "already tiles that way or holds it alone" : "can still take it further"
        return "returned \(!stays) for \(focused) in \(shape(root)), where the root \(reason)"
    }
    guard transition.returned == true, let path = root.path(of: focused) else { return nil }
    let parent = root.container(at: Array(path.dropLast())), beside = path.last! + (direction.isForward ? 1 : -1)
    if before.containerAxis(of: focused) == axis, parent.children.indices.contains(beside),
       case .window(let sibling) = parent.children[beside], skeleton(after.root) != skeleton(root, renaming: [focused: sibling, sibling: focused]) {
        return "did not swap \(focused) with its sibling \(sibling): \(change(transition))"
    }
    guard before.minimumSizes.isEmpty else { return nil }
    let old = sideBySideFrames(before), new = sideBySideFrames(after)
    guard let from = old[focused], let to = new[focused] else { return "lost the frame" }
    func isPast(_ one: CGRect, _ other: CGRect) -> Bool {
        direction.isForward ? lower(one, axis) >= upper(other, axis) : upper(one, axis) <= lower(other, axis)
    }
    for (id, frame) in new where id != focused {
        guard let was = old[id], isPast(from, was), isPast(frame, to) else { continue }
        return "moving \(focused) \(direction) put it behind \(id), which it was past: \(change(transition))"
    }
    return nil
}

private func joinViolation(_ transition: Transition) -> String? {
    guard case .join(let direction) = transition.step, let focused = transition.before.focused else { return nil }
    let before = transition.before, after = transition.after
    if after.focused != focused { return "moved the focus from \(focused) to \(String(describing: after.focused))" }
    if after.windows.sorted() != before.windows.sorted() { return "changed the windows from \(before.windows) to \(after.windows)" }
    let further = hasWindowFurther(direction, from: focused, in: before)
    if transition.returned != further {
        return "returned \(!further) in \(shape(before.root)) where a window \(further ? "lies" : "does not lie") \(direction) of \(focused)"
    }
    guard further, let path = before.root.path(of: focused) else { return nil }
    let layout = before.tiledLayout(), offset = direction.isForward ? 1 : -1
    guard let depth = path.indices.last(where: { depth in
        let prefix = Array(path.prefix(depth))
        return before.axisOfContainer(at: prefix, in: layout) == direction.orientation
            && before.root.container(at: prefix).children.indices.contains(path[depth] + offset)
    }) else { return nil }
    let neighbours = before.root.node(at: Array(path.prefix(depth)) + [path[depth] + offset]).windows
    guard let joined = after.container(of: focused) else { return "lost the focused window" }
    let together = Set(Node.container(joined).windows)
    if !together.isSuperset(of: neighbours) {
        return "\(focused) is not in a container with its neighbours \(neighbours): \(change(transition))"
    }
    if before.minimumSizes.isEmpty, after.containerAxis(of: focused) != direction.orientation.opposite {
        return "the container of \(focused) does not run across \(direction): \(change(transition))"
    }
    return nil
}

private func splitViolation(_ transition: Transition) -> String? {
    guard case .split(_, _, let side) = transition.step, transition.returned == true else { return nil }
    let before = transition.before, after = transition.after, target = transition.windows[0], moved = transition.windows[1]
    if after.focused != before.focused { return "moved the focus from \(String(describing: before.focused)) to \(String(describing: after.focused))" }
    if after.windows.sorted() != before.windows.sorted() { return "changed the windows from \(before.windows) to \(after.windows)" }
    guard let targetPath = after.root.path(of: target), let movedPath = after.root.path(of: moved) else { return "lost a window" }
    let parent = after.root.container(at: Array(targetPath.dropLast()))
    let adjacent = targetPath.dropLast() == movedPath.dropLast() && movedPath.last! == targetPath.last! + (side.isForward ? 1 : -1)
    if !adjacent || parent.mode != .tiles || parent.orientation != ContainerOrientation(side.orientation) {
        return "\(moved) is not the tile \(side) of \(target): \(change(transition))"
    }
    if abs(parent.ratios[targetPath.last!] - parent.ratios[movedPath.last!]) > 1e-9 {
        return "\(moved) and \(target) do not share the tile equally: \(parent.ratios)"
    }
    let frames = after.tiledLayout().frames, axis = side.orientation
    guard before.minimumSizes.isEmpty, let kept = frames[target], let given = frames[moved] else { return nil }
    let gap = after.gaps.inner(axis)
    let apart = side.isForward ? lower(given, axis) - upper(kept, axis) : lower(kept, axis) - upper(given, axis)
    let across = axis.opposite
    if abs(apart - gap) > 1 || lower(kept, across) != lower(given, across) || extent(kept, across) != extent(given, across) {
        return "\(moved) at \(given) is not the \(side) half beside \(target) at \(kept)"
    }
    return nil
}

private func removeViolation(_ transition: Transition) -> String? {
    guard case .remove = transition.step, let removed = transition.windows.first else { return nil }
    let before = transition.before, after = transition.after
    if after.windows != before.windows.filter({ $0 != removed }) { return "windows \(before.windows) became \(after.windows)" }
    guard before.focused == removed else {
        return after.focused == before.focused && after.fullscreen == before.fullscreen ? nil
            : "removing \(removed) changed the focus or fullscreen: \(change(transition))"
    }
    guard let path = before.root.path(of: removed) else { return nil }
    let parent = before.root.container(at: Array(path.dropLast())), index = path.last!
    let heir = parent.children.indices.contains(index + 1) ? index + 1 : index - 1
    let expected = parent.children.indices.contains(heir) ? parent.children[heir].mostRecentWindow : nil
    if after.focused != expected {
        return "focus went to \(String(describing: after.focused)), the window in its place is \(String(describing: expected)): \(change(transition))"
    }
    return nil
}

private func removeGeometryViolation(_ transition: Transition) -> String? {
    guard case .remove = transition.step, let removed = transition.windows.first else { return nil }
    let before = transition.before, after = transition.after
    guard before.minimumSizes.isEmpty, !hasAuto(before), !hasAccordion(before.root), let path = before.root.path(of: removed) else { return nil }
    let siblings = Set(Node.container(before.root.container(at: Array(path.dropLast()))).windows)
    let old = before.tiledLayout().frames, new = after.tiledLayout().frames
    guard old.values.allSatisfy({ min($0.width, $0.height) > Container.usableExtent + 1 }) else { return nil }
    for (id, frame) in new {
        guard let was = old[id] else { continue }
        if frame.width < was.width - 1 || frame.height < was.height - 1 {
            return "window \(id) shrank from \(was) to \(frame) when \(removed) left \(shape(before.root))"
        }
        if !siblings.contains(id), !frame.isClose(to: was, within: 1) {
            return "window \(id), no sibling of \(removed), moved from \(was) to \(frame) in \(shape(before.root))"
        }
    }
    return nil
}

private func replaceViolation(_ transition: Transition) -> String? {
    guard case .replace = transition.step, transition.windows.count == 2 else { return nil }
    let before = transition.before, after = transition.after, old = transition.windows[0], new = transition.windows[1]
    var renamed = before.root
    if let path = renamed.path(of: old) { renamed.modify(at: Array(path.dropLast())) { $0.replace(at: path.last!, with: .window(new)) } }
    if after.root != renamed { return "changed more than the window: \(change(transition))" }
    if after.focused != (before.focused == old ? new : before.focused) {
        return "focus \(String(describing: before.focused)) became \(String(describing: after.focused))"
    }
    if after.fullscreen != (before.fullscreen == old ? new : before.fullscreen) {
        return "fullscreen \(String(describing: before.fullscreen)) became \(String(describing: after.fullscreen))"
    }
    guard before.minimumSizes[old] == nil else { return nil }
    let was = before.layout(), now = after.layout()
    if now.frames[new] != was.frames[old] {
        return "\(new) is at \(String(describing: now.frames[new])), \(old) was at \(String(describing: was.frames[old]))"
    }
    if now.order != was.order.map({ $0 == old ? new : $0 }) { return "stacking \(was.order) became \(now.order)" }
    for (id, frame) in now.frames where id != new && frame != was.frames[id] { return "window \(id) moved when \(new) replaced \(old)" }
    return nil
}

private func insertViolation(_ transition: Transition) -> String? {
    guard case .insert = transition.step, let new = transition.windows.first else { return nil }
    let before = transition.before, after = transition.after
    if after.focused != new { return "the new window \(new) is not focused" }
    if after.fullscreen != nil { return "window \(String(describing: after.fullscreen)) is still fullscreen" }
    guard let focused = before.focused, let place = before.windows.firstIndex(of: focused) else {
        return after.windows == [new] ? nil : "an empty workspace holds \(after.windows)"
    }
    var expected = before.windows
    expected.insert(new, at: place + 1)
    if after.windows != expected { return "the new window does not follow the focused one: \(change(transition))" }
    guard let oldPath = after.root.path(of: focused), let newPath = after.root.path(of: new) else { return "lost a window" }
    if oldPath.dropLast() != newPath.dropLast() { return "the new window is no sibling of the focused one: \(change(transition))" }
    guard before.minimumSizes.isEmpty, let leaf = before.tiledLayout().frames[focused],
          before.container(of: focused)?.mode == .tiles else { return nil }
    let longer: Orientation = leaf.width >= leaf.height ? .horizontal : .vertical
    if after.containerAxis(of: new) != longer {
        return "the focused tile \(leaf) was not split along its longer side: \(change(transition))"
    }
    let was = before.tiledLayout().frames, frames = after.tiledLayout().frames
    guard let kept = frames[focused], let given = frames[new] else { return "lost a frame" }
    if abs(lower(given, longer) - upper(kept, longer) - after.gaps.inner(longer)) > 1 {
        return "the new window at \(given) is not beside the focused one at \(kept)"
    }
    guard !hasAuto(before), frames.values.allSatisfy({ min($0.width, $0.height) > Container.usableExtent + 1 }) else { return nil }
    let siblings = Set(before.container(of: focused).map { Node.container($0).windows } ?? [])
    for (id, frame) in was where !siblings.contains(id) && frames[id] != frame {
        return "window \(id), outside the focused window's container, moved from \(frame): \(change(transition))"
    }
    return nil
}

private func fullscreenViolation(_ transition: Transition) -> String? {
    let before = transition.before, after = transition.after
    let expected: WindowID?? = switch transition.step {
    case .toggleFullscreen: before.fullscreen == nil ? before.focused : WindowID?.none
    case .move, .join, .resize, .setMode, .setOrientation, .setLayout, .balanceSizes, .flatten: WindowID?.none
    case .focus: transition.windows.first == before.focused ? before.fullscreen : WindowID?.none
    case .focusToward, .split: transition.returned == true ? WindowID?.none : before.fullscreen
    case .insert: WindowID?.none
    case .insertKnown, .replaceWithKnown, .setMinimum: before.fullscreen
    case .remove: transition.windows.first == before.focused ? WindowID?.none : before.fullscreen
    case .replace, .swap: nil
    }
    if let expected, after.fullscreen != expected {
        return "fullscreen is \(String(describing: after.fullscreen)), expected \(String(describing: expected)): \(change(transition))"
    }
    if case .toggleFullscreen = transition.step {
        var twice = after
        twice.toggleFullscreen()
        if after.root != before.root || after.focused != before.focused { return "the toggle changed the tree or focus" }
        if twice != before { return "toggling twice did not restore the workspace" }
    }
    if let fullscreen = after.fullscreen {
        let layout = after.layout()
        if fullscreen != after.focused { return "fullscreen window \(fullscreen) is not the focused one" }
        if layout.frames[fullscreen] != after.gaps.inset(after.bounds) || layout.order.first != fullscreen {
            return "fullscreen window \(fullscreen) does not cover the workspace in front"
        }
        if layout.excluding(fullscreen) != after.tiledLayout().excluding(fullscreen) { return "fullscreen moved the tiles under it" }
    }
    return nil
}

private func queryViolation(_ transition: Transition) -> String? {
    let workspace = transition.after, layout = workspace.tiledLayout(), tree = shape(workspace.root)
    for id in workspace.windows {
        guard let container = workspace.container(of: id), let axis = workspace.containerAxis(of: id),
              let asked = workspace.layoutContainer(of: id) else { return "in \(tree), window \(id) has no container" }
        guard let index = container.children.firstIndex(of: .window(id)) else { return "in \(tree), the container of \(id) does not hold it" }
        if asked.container != container || asked.axis != axis { return "in \(tree), the layout container of \(id) is not its parent" }
        guard container.mode == .tiles, index + 1 < container.children.count, let frame = layout.frames[id],
              let next = container.children[index + 1].mostRecentWindow.flatMap({ layout.frames[$0] }) else { continue }
        if lower(next, axis) < upper(frame, axis) - 1 {
            return "in \(tree), the container of \(id) is said to run \(axis) but its next tile at \(next) is not past \(frame)"
        }
    }
    let unknown = (workspace.windows.max() ?? 0) + 1
    if workspace.container(of: unknown) != nil || workspace.containerAxis(of: unknown) != nil || workspace.layoutContainer(of: unknown) != nil
        || workspace.neighbor(of: unknown, .left) != nil || workspace.contains(unknown) {
        return "an unknown window has a container or a neighbour"
    }
    for side in allDirections {
        guard let edge = workspace.edgeWindow(side) else {
            if workspace.windows.isEmpty { continue }
            return "in \(tree), no window is at the \(side) edge"
        }
        if !workspace.contains(edge) { return "in \(tree), the \(side) edge window \(edge) is not tiled" }
        if hasWindowFurther(side, from: edge, in: workspace, layout) {
            return "in \(tree), a window lies \(side) of the \(side) edge window \(edge)"
        }
        if let beyond = workspace.neighbor(of: edge, side) {
            return "in \(tree), the \(side) edge window \(edge) has the neighbour \(beyond) further \(side)"
        }
    }
    return nil
}

private func resizeViolation(_ transition: Transition) -> String? {
    guard case .resize(let delta, let along) = transition.step, let focused = transition.before.focused else { return nil }
    let before = transition.before, after = transition.after
    guard let path = before.root.path(of: focused) else { return nil }
    let layout = before.tiledLayout()
    let nearest = path.indices.reversed().first { depth in
        let prefix = Array(path.prefix(depth)), container = before.root.container(at: prefix)
        return container.mode == .tiles && container.children.count > 1
            && (along == nil || before.axisOfContainer(at: prefix, in: layout) == along)
    }
    guard transition.returned == true else {
        guard let nearest, before.minimumSizes.isEmpty, abs(delta) >= 2 else { return nil }
        let prefix = Array(path.prefix(nearest)), container = before.root.container(at: prefix), index = path[nearest]
        let axis = before.axisOfContainer(at: prefix, in: layout), rect = before.rect(at: prefix, in: layout)
        let available = extent(rect, axis) - before.gaps.inner(axis) * CGFloat(container.children.count - 1)
        let old = container.ratios[index], new = old + Double(CGFloat(delta) / available)
        let others = container.ratios.enumerated().filter { $0.offset != index }.map { $0.element * (1 - new) / (1 - old) }
        let roomy = zip(container.children, container.ratios.indices.map { $0 == index ? new : container.ratios[$0] * (1 - new) / (1 - old) })
            .allSatisfy { available * CGFloat($1) > (Container.usableExtent + before.gaps.inner(axis)) * CGFloat($0.windows.count) + 1 }
        guard roomy, new > Workspace.minimumRatio, others.allSatisfy({ $0 > Workspace.minimumRatio }) else { return nil }
        return "refused \(delta) points in \(shape(before.root)) though every share of \(container.ratios) stays above the minimum"
    }
    guard let nearest else { return "resized \(focused) with no tiles container to resize in \(shape(before.root))" }
    if skeleton(after.root, ratios: false) != skeleton(before.root, ratios: false) { return "changed the tree: \(change(transition))" }
    let prefix = Array(path.prefix(nearest)), container = before.root.container(at: prefix), index = path[nearest]
    let axis = before.axisOfContainer(at: prefix, in: layout), rect = before.rect(at: prefix, in: layout)
    let gap = before.gaps.inner(axis)
    let available = extent(rect, axis) - gap * CGFloat(container.children.count - 1)
    for (other, child) in containers(in: before.root) where other != prefix && after.root.container(at: other).ratios != child.ratios {
        return "changed the ratios of the container at \(other), not the nearest tiles container at \(prefix), in \(shape(before.root))"
    }
    let minimums = container.tileMinimums(along: axis, available: available, gap: gap,
                                          padding: before.accordionPadding, minimums: before.minimumSizes)
    let old = container.renderedRatios(available: available, minimums: minimums)
    let new = after.root.container(at: prefix).ratios
    if (new[index] > old[index]) != (delta > 0) { return "a resize by \(delta) took the share from \(old[index]) to \(new[index])" }
    if abs(new.reduce(0, +) - 1) > 1e-9 { return "ratios \(new) do not sum to 1" }
    for (was, now) in zip(old, new) where now < min(was, Workspace.minimumRatio) - 1e-9 {
        return "a share dropped below the minimum: \(old) became \(new)"
    }
    let others = old.indices.filter { $0 != index }
    if others.allSatisfy({ old[$0] > 1e-9 }) {
        let scales = others.map { new[$0] / old[$0] }
        if scales.contains(where: { abs($0 - scales[0]) > 1e-9 }) {
            return "siblings did not give or take proportionally: \(old) became \(new)"
        }
    }
    guard before.minimumSizes.isEmpty, !hasAuto(before) else { return nil }
    guard let was = before.tiledLayout().frames[focused], let now = after.tiledLayout().frames[focused] else { return "lost a frame" }
    if (extent(now, axis) > extent(was, axis)) != (delta > 0) {
        return "a resize by \(delta) took \(focused) from \(was) to \(now) in \(shape(before.root))"
    }
    return nil
}

private func layoutCommandViolation(_ transition: Transition) -> String? {
    let before = transition.before, after = transition.after
    let (mode, orientation): (LayoutMode?, ContainerOrientation?) = switch transition.step {
    case .setMode(let mode): (mode, nil)
    case .setOrientation(let orientation): (nil, orientation)
    case .setLayout(let mode, let orientation): (mode, orientation)
    default: (nil, nil)
    }
    guard mode != nil || orientation != nil else { return nil }
    guard let focused = before.focused, let was = before.container(of: focused) else {
        return after == before ? nil : "changed a workspace with no focused window"
    }
    if after.focused != focused || after.windows != before.windows { return "changed the focus or the windows: \(change(transition))" }
    guard let now = after.container(of: focused) else { return "lost the focused window" }
    if now.mode != mode ?? was.mode { return "the container's mode is \(now.mode): \(change(transition))" }
    let turnsAuto = mode == .accordion && was.mode != .accordion && before.autoOrientAccordions && !was.orientationChosen
    let restored = mode == .tiles && was.mode == .accordion ? was.orientationBeforeAccordion : nil
    let expected = orientation ?? restored ?? (turnsAuto ? .auto : was.orientation)
    if now.orientation != expected { return "the container's orientation is \(now.orientation), expected \(expected): \(change(transition))" }
    if let orientation {
        var accordion = after
        accordion.setMode(.accordion)
        if accordion.container(of: focused)?.orientation != orientation {
            return "the \(orientation) orientation set on \(shape(before.root)) was not kept on switching to accordion"
        }
    }
    let merged = containers(in: after.root).count != containers(in: before.root).count
    if mode == .accordion, orientation == nil, was.mode == .tiles, !turnsAuto, !merged {
        var tiles = after
        tiles.setMode(.tiles)
        let came = tiles.tiledLayout().frames
        for (id, frame) in before.tiledLayout().frames where came[id]?.isClose(to: frame, within: 1) != true {
            return "tile \(id) did not come back to \(frame) after an accordion in \(shape(before.root))"
        }
    }
    return nil
}

private func balanceViolation(_ transition: Transition) -> String? {
    let before = transition.before, after = transition.after
    switch transition.step {
    case .balanceSizes:
        if skeleton(after.root, ratios: false) != skeleton(before.root, ratios: false) || after.focused != before.focused {
            return "changed the tree or focus: \(change(transition))"
        }
        for (_, container) in containers(in: after.root) {
            let equal = 1 / Double(container.children.count)
            if container.ratios.contains(where: { abs($0 - equal) > 1e-12 }) { return "left the ratios \(container.ratios)" }
        }
    case .flatten:
        let flat = after.root.children.allSatisfy { if case .window = $0 { true } else { false } }
        if !flat || after.windows != before.windows { return "did not flatten in order: \(change(transition))" }
        if after.focused != before.focused { return "moved the focus: \(change(transition))" }
        if after.root.ratios.contains(where: { abs($0 - 1 / Double(after.windows.count)) > 1e-12 }) { return "left the ratios \(after.root.ratios)" }
        guard case .dwindle(let mode) = after.algorithm, after.root.mode == mode else { return "the root is not in the configured mode" }
    default: break
    }
    return nil
}

private func recordFirstViolation(in script: Script, of contracts: [@Sendable (Transition) -> String?]) {
    var session = Session(script)
    for (number, step) in script.steps.enumerated() {
        let transition = session.apply(step)
        for contract in contracts {
            if let violation = contract(transition) {
                Issue.record("After step \(number + 1), \(step) on windows \(transition.windows): \(violation)")
                return
            }
        }
    }
}

private func check(_ count: Int, _ profile: Profile = .everything, _ contracts: @Sendable (Transition) -> String?...) async {
    await propertyCheck(count: count, input: scripts(profile)) { script in
        recordFirstViolation(in: script, of: contracts)
    }
}

struct CommandContractPropertyTests {
    @Test func `A command that reports nothing to do leaves the workspace as it was`() async {
        await check(500, .withMinimumSizes, refusalViolation)
    }

    @Test func `A command that reports success changed what it names`() async {
        await check(500, .everything, effectViolation)
    }

    @Test func `Every command leaves the tree in normal form with the focused window frontmost`() async {
        await check(500, .everything, normalFormViolation, focusInvariantViolation)
    }

    @Test func `Balancing, flattening, layout commands and focusing are idempotent, and focusing moves no tile`() async {
        await check(500, .everything, idempotenceViolation, focusViolation)
    }

    @Test func `A neighbour lies in the asked direction and exists whenever a window does`() async {
        await check(100, .withMinimumSizes, neighborViolation)
    }

    @Test func `Directional focus goes to a window that way, or wraps to the opposite edge`() async {
        await check(500, .withMinimumSizes, directionalFocusViolation)
    }

    @Test func `Swap exchanges two windows' places and keeps the focus`() async {
        await check(500, .everything, swapViolation)
    }

    @Test func `Move keeps the windows and focus and never falls behind a window it was past`() async {
        await check(250, .everything, moveViolation)
        await check(250, .withMinimumSizes, moveViolation)
    }

    @Test func `Join puts the focused window in a container across the direction with its neighbour`() async {
        await check(500, .everything, joinViolation)
    }

    @Test func `Split gives the moved window the stated half beside the target`() async {
        await check(500, .everything, splitViolation)
    }

    @Test func `Removing the focused window focuses the window in its place`() async {
        await check(500, .everything, removeViolation)
    }

    @Test func `Removing a window shrinks no other and moves only its siblings`() async {
        await check(500, .gapless, removeGeometryViolation)
    }

    @Test func `Replace hands the place, frame, focus and fullscreen to the new window`() async {
        await check(500, .everything, replaceViolation)
    }

    @Test func `Insert focuses the new window beside the focused one, along its longer side`() async {
        await check(500, .everything, insertViolation)
    }

    @Test func `Fullscreen ends with any layout command or another focus, and toggles back`() async {
        await check(500, .everything, fullscreenViolation)
    }

    @Test func `Container and edge queries agree with the tree and the frames`() async {
        await check(200, .withMinimumSizes, queryViolation)
    }

    @Test func `Resize changes only the nearest tiles container, the asked way, within the minimum share`() async {
        await check(500, .withMinimumSizes, resizeViolation)
    }

    @Test func `Layout commands set the focused window's container and keep a chosen orientation`() async {
        await check(500, .everything, layoutCommandViolation)
    }

    @Test func `Balance equalizes every container and flatten restores one in order`() async {
        await check(500, .everything, balanceViolation)
    }
}
