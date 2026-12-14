import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private enum Command: Sendable {
    case insert
    case remove(windowAt: Int)
    case focus(windowAt: Int)
    case focusToward(Direction, wrapping: Bool)
    case move(Direction)
    case join(Direction)
    case resize(by: Int, along: Orientation?)
    case setMode(LayoutMode)
    case setOrientation(ContainerOrientation)
    case toggleFullscreen
    case balanceSizes
    case swap(windowAt: Int, withWindowAt: Int)
    case split(windowAt: Int, withWindowAt: Int, on: Direction)
    case flatten
    case replace(windowAt: Int)
    case setAlgorithm(TilingAlgorithm)
}

private struct Script: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gap: CGFloat
    var algorithm: TilingAlgorithm
    var commands: [Command]

    var description: String {
        (["bounds \(bounds), gap \(gap), \(algorithm)"] + commands.map { "\($0)" }).joined(separator: "; ")
    }
}

private struct Session {
    var workspace: Workspace
    var tiled: Set<WindowID> = []
    var nextID: WindowID = 1

    init(_ script: Script) {
        workspace = Workspace(bounds: script.bounds, gaps: Gaps(all: script.gap), algorithm: script.algorithm)
    }

    func window(at index: Int) -> WindowID? {
        tiled.isEmpty ? nil : tiled.sorted()[index % tiled.count]
    }

    mutating func run(_ command: Command) {
        switch command {
        case .insert:
            workspace.insert(nextID)
            tiled.insert(nextID)
            nextID += 1
        case .remove(let index):
            guard let id = window(at: index) else { return }
            workspace.remove(id)
            tiled.remove(id)
        case .focus(let index):
            guard let id = window(at: index) else { return }
            workspace.focus(id)
        case .focusToward(let direction, let wrapping):
            workspace.focus(direction, wrapping: wrapping)
        case .move(let direction):
            workspace.move(direction)
        case .join(let direction):
            workspace.join(direction)
        case .resize(let delta, let axis):
            workspace.resize(by: CGFloat(delta), along: axis)
        case .setMode(let mode):
            workspace.setMode(mode)
        case .setOrientation(let orientation):
            workspace.setOrientation(orientation)
        case .toggleFullscreen:
            workspace.toggleFullscreen()
        case .balanceSizes:
            workspace.balanceSizes()
        case .swap(let first, let second):
            guard let first = window(at: first), let second = window(at: second) else { return }
            workspace.swap(first, second)
        case .split(let target, let moved, let side):
            guard let target = window(at: target), let moved = window(at: moved) else { return }
            workspace.split(target, with: moved, on: side)
        case .flatten:
            workspace.flatten()
        case .replace(let index):
            guard let old = window(at: index) else { return }
            workspace.replace(old, with: nextID)
            tiled.remove(old)
            tiled.insert(nextID)
            nextID += 1
        case .setAlgorithm(let algorithm):
            workspace.setAlgorithm(algorithm)
        }
    }
}

private let directions: [Direction] = [.left, .right, .up, .down]

private let displays = [
    CGRect(x: 0, y: 0, width: 1600, height: 900),
    CGRect(x: 1600, y: -300, width: 1080, height: 1920),
]

private let onScreenAlgorithms: [TilingAlgorithm] = [
    .dwindle(.tiles), .dwindle(.accordion), .master,
    .fixed(rows: 2, columns: 2, expand: .rows),
    .fixed(rows: 1, columns: 3, expand: .columns),
    .fixed(rows: 2, columns: 1, expand: .accordion),
]

private func oneOf<Value: Sendable>(_ values: [Value]) -> Generator<Value, some SendableSequenceType> {
    Gen.int(in: values.indices).map { values[$0] }
}

private func scripts(algorithms: [TilingAlgorithm]) -> Generator<Script, some SendableSequenceType> {
    let window = Gen.int(in: 0...7)
    let direction = oneOf(directions)
    let command = Gen.frequency(
        (3, Gen.always(Command.insert)),
        (1, window.map { Command.remove(windowAt: $0) }),
        (1, window.map { Command.focus(windowAt: $0) }),
        (1, zip(direction, Gen.bool).map { Command.focusToward($0, wrapping: $1) }),
        (1, direction.map { Command.move($0) }),
        (1, direction.map { Command.join($0) }),
        (1, zip(Gen.int(in: -2000...2000), oneOf([Orientation?.none, .horizontal, .vertical]))
            .map { Command.resize(by: $0, along: $1) }),
        (1, oneOf([LayoutMode.tiles, .accordion]).map { Command.setMode($0) }),
        (1, oneOf([ContainerOrientation.horizontal, .vertical, .auto]).map { Command.setOrientation($0) }),
        (1, Gen.always(Command.toggleFullscreen)),
        (1, Gen.always(Command.balanceSizes)),
        (1, zip(window, window).map { Command.swap(windowAt: $0, withWindowAt: $1) }),
        (1, zip(window, window, direction).map { Command.split(windowAt: $0, withWindowAt: $1, on: $2) }),
        (1, Gen.always(Command.flatten)),
        (1, window.map { Command.replace(windowAt: $0) }),
        (1, oneOf(algorithms).map { Command.setAlgorithm($0) })
    )
    return zip(oneOf(displays), oneOf([CGFloat(0), 8, 24]), oneOf(algorithms), command.array(of: 0...40))
        .map { Script(bounds: $0.0, gap: $0.1, algorithm: $0.2, commands: $0.3) }
}

private func ratioViolation(_ container: Container) -> String? {
    if container.ratios.count != container.children.count {
        return "\(container.ratios.count) ratios for \(container.children.count) children"
    }
    if container.ratios.contains(where: { !($0 > 0) }) { return "ratios \(container.ratios) are not all positive" }
    if !container.children.isEmpty, abs(container.ratios.reduce(0, +) - 1) > 1e-6 {
        return "ratios \(container.ratios) do not sum to 1"
    }
    for case .container(let child) in container.children {
        if let violation = ratioViolation(child) { return violation }
    }
    return nil
}

private func consistencyViolation(_ session: Session) -> String? {
    let workspace = session.workspace, windows = workspace.windows
    if windows.sorted() != session.tiled.sorted() {
        return "the tree holds \(windows), the tiled windows are \(session.tiled.sorted())"
    }
    if let focused = workspace.focused {
        if !windows.contains(focused) { return "focused window \(focused) is not in the tree" }
    } else if !windows.isEmpty {
        return "no window is focused among \(windows)"
    }
    if let violation = ratioViolation(workspace.root) { return violation }
    let layout = workspace.layout()
    if Set(layout.frames.keys) != session.tiled {
        return "frames for \(layout.frames.keys.sorted()), the tiled windows are \(session.tiled.sorted())"
    }
    if layout.order.sorted() != windows.sorted() { return "stacking order \(layout.order) is not the windows \(windows)" }
    if let fullscreen = workspace.fullscreen, layout.order.first != fullscreen {
        return "fullscreen window \(fullscreen) is not frontmost in \(layout.order)"
    }
    for (id, frame) in layout.frames where frame.isNull || frame.isInfinite || !(frame.width >= 1 && frame.height >= 1) {
        return "window \(id) has frame \(frame)"
    }
    return nil
}

private func hasAccordion(_ container: Container) -> Bool {
    container.mode == .accordion || container.children.contains {
        if case .container(let child) = $0 { hasAccordion(child) } else { false }
    }
}

private func geometryViolation(_ session: Session) -> String? {
    let workspace = session.workspace, frames = workspace.layout().frames
    let area = workspace.gaps.inset(workspace.bounds).insetBy(dx: -1, dy: -1)
    for (id, frame) in frames where !area.contains(frame) {
        return "window \(id) at \(frame) leaves the workspace area \(area)"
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

private func recordFirstViolation(in script: Script, _ violation: (Session) -> String?) {
    var session = Session(script)
    for (step, command) in script.commands.enumerated() {
        session.run(command)
        if let violation = violation(session) {
            Issue.record("After step \(step + 1), \(command): \(violation)")
            return
        }
    }
}

struct WorkspacePropertyTests {
    @Test func `Command sequences under any algorithm keep the tree, focus and frames consistent`() async {
        await propertyCheck(count: 1000, input: scripts(algorithms: onScreenAlgorithms + [.scrolling])) { script in
            recordFirstViolation(in: script, consistencyViolation)
        }
    }

    @Test func `Command sequences keep tiles inside the workspace area without overlapping`() async {
        await propertyCheck(count: 1000, input: scripts(algorithms: onScreenAlgorithms)) { script in
            recordFirstViolation(in: script) { consistencyViolation($0) ?? geometryViolation($0) }
        }
    }
}
