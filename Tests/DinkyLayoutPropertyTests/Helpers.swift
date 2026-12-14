import CoreGraphics
import PropertyBased
@testable import DinkyLayout

let allDirections: [Direction] = [.left, .right, .up, .down]

let onScreenAlgorithms: [TilingAlgorithm] = [
    .dwindle(.tiles), .dwindle(.accordion), .master,
    .fixed(rows: 2, columns: 2, expand: .rows),
    .fixed(rows: 1, columns: 3, expand: .columns),
    .fixed(rows: 2, columns: 1, expand: .accordion),
]

func oneOf<Value: Sendable>(_ values: [Value]) -> Generator<Value, some SendableSequenceType> {
    Gen.int(in: values.indices).map { values[$0] }
}

func isFinite(_ rect: CGRect) -> Bool {
    [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].allSatisfy(\.isFinite)
}

func shape(_ container: Container) -> String {
    let axis = switch container.orientation {
    case .horizontal: "h"
    case .vertical: "v"
    case .auto: "*"
    }
    let children = container.children.map { node in
        switch node {
        case .window(let id): "\(id)"
        case .container(let child): shape(child)
        }
    }
    return (container.mode == .accordion ? "a" : "") + axis + "[" + children.joined(separator: " ") + "]"
}

func hasAccordion(_ container: Container) -> Bool {
    container.mode == .accordion || container.children.contains {
        if case .container(let child) = $0 { hasAccordion(child) } else { false }
    }
}

func ratioViolation(_ container: Container) -> String? {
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

func workspaceConsistencyViolation(
    _ workspace: Workspace, tiled: Set<WindowID>, layout: Layout, requirePositiveFrames: Bool = false
) -> String? {
    let windows = workspace.windows
    if windows.sorted() != tiled.sorted() {
        return "the tree holds \(windows), the tiled windows are \(tiled.sorted())"
    }
    if let focused = workspace.focused {
        if !windows.contains(focused) { return "focused window \(focused) is not in the tree" }
    } else if !windows.isEmpty {
        return "no window is focused among \(windows)"
    }
    if let violation = ratioViolation(workspace.root) { return violation }
    if Set(layout.frames.keys) != tiled {
        return "frames for \(layout.frames.keys.sorted()), the tiled windows are \(tiled.sorted())"
    }
    if layout.order.sorted() != windows.sorted() { return "stacking order \(layout.order) is not the windows \(windows)" }
    for (id, frame) in layout.frames where !isFinite(frame) || (requirePositiveFrames && !(frame.width >= 1 && frame.height >= 1)) {
        return "window \(id) has frame \(frame)"
    }
    return nil
}

func areaViolation(_ workspace: Workspace, _ layout: Layout) -> String? {
    let frames = layout.frames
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
