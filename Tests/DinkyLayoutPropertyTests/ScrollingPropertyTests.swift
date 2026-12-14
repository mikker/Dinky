import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private enum StripCommand: Sendable, CustomStringConvertible {
    case insert
    case remove(windowAt: Int)
    case focus(windowAt: Int)
    case focusToward(Direction, wrapping: Bool)
    case move(Direction)
    case join(Direction)
    case resize(by: Int, along: Orientation?)
    case resizeTo(windowAt: Int, widthBy: Int, heightBy: Int, moving: [Direction])
    case setMode(LayoutMode)
    case setOrientation(ContainerOrientation)
    case toggleFullscreen
    case balanceSizes
    case swap(windowAt: Int, withWindowAt: Int)
    case flatten
    case replace(windowAt: Int)
    case setAlgorithm(TilingAlgorithm)
    case setBounds(CGRect)
    case setGaps(StripGaps)
    case setWalls([Direction])
    case setColumnWidth(Double)
    case setMinimumSize(windowAt: Int, width: Int, height: Int)
    case setFullscreenWidth(Double)
    case setAccordionPadding(Int)

    var description: String {
        switch self {
        case .insert: "insert"
        case .remove(let index): "remove(\(index))"
        case .focus(let index): "focus(\(index))"
        case .focusToward(let direction, let wrapping): "focus(.\(direction)\(wrapping ? ", wrapping" : ""))"
        case .move(let direction): "move(.\(direction))"
        case .join(let direction): "join(.\(direction))"
        case .resize(let delta, let axis): "resize(by: \(delta)\(axis.map { ", along: .\($0)" } ?? ""))"
        case .resizeTo(let index, let width, let height, let edges): "resizeTo(\(index), widthBy: \(width), heightBy: \(height), moving: \(edges))"
        case .setMode(let mode): "setMode(.\(mode))"
        case .setOrientation(let orientation): "setOrientation(.\(orientation))"
        case .toggleFullscreen: "toggleFullscreen"
        case .balanceSizes: "balanceSizes"
        case .swap(let first, let second): "swap(\(first), \(second))"
        case .flatten: "flatten"
        case .replace(let index): "replace(\(index))"
        case .setAlgorithm(let algorithm): "setAlgorithm(.\(algorithm))"
        case .setBounds(let bounds): "bounds = \(bounds)"
        case .setGaps(let gaps): "gaps = \(gaps)"
        case .setWalls(let walls): "walls = \(walls)"
        case .setColumnWidth(let share): "columnWidth = \(share)"
        case .setMinimumSize(let index, let width, let height): "minimumSize(\(index)) = \(width)x\(height)"
        case .setFullscreenWidth(let share): "fullscreenWidth = \(share)"
        case .setAccordionPadding(let padding): "accordionPadding = \(padding)"
        }
    }
}

private struct StripGaps: Sendable, CustomStringConvertible {
    var inner: CGFloat
    var left: CGFloat
    var right: CGFloat

    var gaps: Gaps { Gaps(horizontal: inner, vertical: inner, top: left, bottom: right, left: left, right: right) }
    var description: String { "(inner \(inner), left \(left), right \(right))" }
}

private struct StripScript: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gaps: StripGaps
    var walls: [Direction]
    var columnWidth: Double
    var algorithm: TilingAlgorithm
    var commands: [StripCommand]

    var description: String {
        (["bounds \(bounds), gaps \(gaps), walls \(walls), columnWidth \(columnWidth), \(algorithm)"] + commands.map(\.description))
            .joined(separator: "; ")
    }
}

private struct StripSession {
    var workspace: Workspace
    var tiled: Set<WindowID> = []
    var nextID: WindowID = 1

    init(_ script: StripScript) {
        workspace = Workspace(bounds: script.bounds, gaps: script.gaps.gaps, algorithm: script.algorithm)
        workspace.walls = Set(script.walls)
        workspace.columnWidth = script.columnWidth
    }

    func window(at index: Int) -> WindowID? {
        tiled.isEmpty ? nil : tiled.sorted()[index % tiled.count]
    }

    mutating func run(_ command: StripCommand) -> StripStep {
        var before = workspace
        if case .resizeTo(let index, _, _, _) = command, let id = window(at: index) {
            workspace.focus(id)
            before = workspace
        }
        let returned = apply(command)
        return StripStep(before: before, command: command, returned: returned, session: self)
    }

    private mutating func apply(_ command: StripCommand) -> Bool? {
        switch command {
        case .insert:
            workspace.insert(nextID)
            tiled.insert(nextID)
            nextID += 1
        case .remove(let index):
            guard let id = window(at: index) else { return nil }
            workspace.remove(id)
            tiled.remove(id)
        case .focus(let index):
            guard let id = window(at: index) else { return nil }
            workspace.focus(id)
        case .focusToward(let direction, let wrapping):
            return workspace.focus(direction, wrapping: wrapping)
        case .move(let direction):
            return workspace.move(direction)
        case .join(let direction):
            return workspace.join(direction)
        case .resize(let delta, let axis):
            return workspace.resize(by: CGFloat(delta), along: axis)
        case .resizeTo(let index, let width, let height, let edges):
            guard let id = window(at: index), let frame = workspace.tiledLayout().frames[id] else { return nil }
            let size = CGSize(width: frame.width + CGFloat(width), height: frame.height + CGFloat(height))
            return workspace.resize(id, to: size, moving: Set(edges))
        case .setMode(let mode):
            workspace.setMode(mode)
        case .setOrientation(let orientation):
            workspace.setOrientation(orientation)
        case .toggleFullscreen:
            workspace.toggleFullscreen()
        case .balanceSizes:
            workspace.balanceSizes()
        case .swap(let first, let second):
            guard let first = window(at: first), let second = window(at: second) else { return nil }
            return workspace.swap(first, second)
        case .flatten:
            workspace.flatten()
        case .replace(let index):
            guard let old = window(at: index) else { return nil }
            workspace.replace(old, with: nextID)
            tiled.remove(old)
            tiled.insert(nextID)
            nextID += 1
        case .setAlgorithm(let algorithm):
            workspace.setAlgorithm(algorithm)
        case .setBounds(let bounds):
            workspace.bounds = bounds
        case .setGaps(let gaps):
            workspace.gaps = gaps.gaps
        case .setWalls(let walls):
            workspace.walls = Set(walls)
        case .setColumnWidth(let share):
            workspace.columnWidth = share
        case .setMinimumSize(let index, let width, let height):
            guard let id = window(at: index) else { return nil }
            workspace.minimumSizes[id] = width == 0 && height == 0 ? nil : CGSize(width: width, height: height)
        case .setFullscreenWidth(let share):
            workspace.fullscreenWidth = share
            workspace.loneWindowWidth = share < 1 ? 0.8 : nil
        case .setAccordionPadding(let padding):
            workspace.accordionPadding = CGFloat(padding)
        }
        return nil
    }
}

private struct StripStep {
    var index = 0
    var before: Workspace
    var command: StripCommand
    var returned: Bool?
    var session: StripSession

    var workspace: Workspace { session.workspace }
}

private let stripDisplays = [
    CGRect(x: 0, y: 0, width: 1600, height: 900),
    CGRect(x: 1600, y: -300, width: 1080, height: 1920),
    CGRect(x: -1280, y: 120, width: 1280, height: 800),
    CGRect(x: 3000, y: 25, width: 3440, height: 1415),
    CGRect(x: -640, y: -480, width: 640, height: 480),
]

private let stripGaps = [
    StripGaps(inner: 0, left: 0, right: 0),
    StripGaps(inner: 8, left: 8, right: 8),
    StripGaps(inner: 24, left: 24, right: 24),
    StripGaps(inner: 10, left: 0, right: 40),
    StripGaps(inner: 0, left: 30, right: 6),
    StripGaps(inner: 15, left: 50, right: 0),
]

private let stripWalls: [[Direction]] = [
    [], [.left], [.right], [.left, .right], [.up], [.down, .right], [.left, .right, .up, .down],
]

private let stripColumnWidths = [0.5, 0.49, 0.1, 1, 0.33, 0.8]

private let otherAlgorithms: [TilingAlgorithm] = [
    .dwindle(.tiles), .dwindle(.accordion), .master,
    .fixed(rows: 2, columns: 2, expand: .rows),
    .fixed(rows: 1, columns: 3, expand: .columns),
    .fixed(rows: 2, columns: 1, expand: .accordion),
]

private func stripScripts() -> Generator<StripScript, some SendableSequenceType> {
    let window = Gen.int(in: 0...7)
    let direction = oneOf(allDirections)
    let algorithm = Gen.frequency((3, Gen.always(TilingAlgorithm.scrolling)), (1, oneOf(otherAlgorithms)))
    let command = Gen.frequency(
        (6, Gen.always(StripCommand.insert)),
        (2, window.map { StripCommand.remove(windowAt: $0) }),
        (2, window.map { StripCommand.focus(windowAt: $0) }),
        (3, zip(direction, Gen.bool).map { StripCommand.focusToward($0, wrapping: $1) }),
        (3, direction.map { StripCommand.move($0) }),
        (3, direction.map { StripCommand.join($0) }),
        (3, zip(Gen.int(in: -2000...2000), oneOf([Orientation?.none, .horizontal, .vertical]))
            .map { StripCommand.resize(by: $0, along: $1) }),
        (1, zip(window, Gen.int(in: -1500...1500), oneOf([0, 0, -150, 150]), oneOf([[Direction](), [.left], [.right], [.down]]))
            .map { StripCommand.resizeTo(windowAt: $0, widthBy: $1, heightBy: $2, moving: $3) }),
        (1, oneOf([LayoutMode.tiles, .accordion]).map { StripCommand.setMode($0) }),
        (1, oneOf([ContainerOrientation.horizontal, .vertical, .auto]).map { StripCommand.setOrientation($0) }),
        (1, Gen.always(StripCommand.toggleFullscreen)),
        (1, Gen.always(StripCommand.balanceSizes)),
        (1, zip(window, window).map { StripCommand.swap(windowAt: $0, withWindowAt: $1) }),
        (1, Gen.always(StripCommand.flatten)),
        (1, window.map { StripCommand.replace(windowAt: $0) }),
        (1, algorithm.map { StripCommand.setAlgorithm($0) }),
        (1, oneOf(stripDisplays).map { StripCommand.setBounds($0) }),
        (1, oneOf(stripGaps).map { StripCommand.setGaps($0) }),
        (1, oneOf(stripWalls).map { StripCommand.setWalls($0) }),
        (1, oneOf(stripColumnWidths).map { StripCommand.setColumnWidth($0) }),
        (1, zip(window, oneOf([0, 300, 700, 2000]), oneOf([0, 0, 200, 1200]))
            .map { StripCommand.setMinimumSize(windowAt: $0, width: $1, height: $2) }),
        (1, oneOf([1, 0.6]).map { StripCommand.setFullscreenWidth($0) }),
        (1, oneOf([30, 0, 200]).map { StripCommand.setAccordionPadding($0) })
    )
    return zip(oneOf(stripDisplays), oneOf(stripGaps), oneOf(stripWalls), oneOf(stripColumnWidths), algorithm, command.array(of: 0...40))
        .map { StripScript(bounds: $0.0, gaps: $0.1, walls: $0.2, columnWidth: $0.3, algorithm: $0.4, commands: $0.5) }
}

private func isStack(_ column: Node) -> Bool {
    guard case .container(let stack) = column else { return false }
    return stack.orientation == .vertical && stack.children.allSatisfy { if case .window = $0 { true } else { false } }
}

private func bounding(_ column: Node, in frames: [WindowID: CGRect]) -> CGRect {
    column.windows.compactMap { frames[$0] }.reduce(CGRect.null) { $0.union($1) }
}

private func stateViolation(_ step: StripStep) -> String? {
    let workspace = step.workspace, windows = workspace.windows, tiled = step.session.tiled
    if windows.sorted() != tiled.sorted() { return "the tree holds \(windows), the tiled windows are \(tiled.sorted())" }
    if let focused = workspace.focused {
        if !windows.contains(focused) { return "focused window \(focused) is not in the tree" }
    } else if !windows.isEmpty {
        return "no window is focused among \(windows)"
    }
    if !workspace.scrollOffset.isFinite { return "scroll offset is \(workspace.scrollOffset)" }
    let strip = workspace.tiledLayout(), layout = workspace.layout()
    let sized = workspace.isScrolling && (workspace.minimumSizes.isEmpty || isPlainStrip(workspace))
    for (name, frames) in [("strip", strip.frames), ("layout", layout.frames)] {
        if Set(frames.keys) != tiled { return "\(name) frames for \(frames.keys.sorted()), the tiled windows are \(tiled.sorted())" }
        for (id, frame) in frames where !isFinite(frame) || (sized && !(frame.width >= 1 && frame.height >= 1)) {
            return "window \(id) has \(name) frame \(frame)"
        }
    }
    if layout.order.sorted() != windows.sorted() { return "stacking order \(layout.order) is not the windows \(windows)" }
    if let fullscreen = workspace.fullscreen {
        if layout.order.first != fullscreen { return "fullscreen window \(fullscreen) is not frontmost in \(layout.order)" }
        let whole = workspace.gaps.inset(workspace.bounds), frame = layout.frames[fullscreen]!
        let width = workspace.fullscreenWidth < 1 ? (whole.width * workspace.fullscreenWidth).rounded() : whole.width
        if frame.width != width || abs(frame.midX - whole.midX) > 1 || frame.minY != whole.minY || frame.height != whole.height {
            return "fullscreen window \(fullscreen) at \(frame) is not \(width) wide and centred in \(whole)"
        }
    }
    return nil
}

private func widthViolation(_ step: StripStep) -> String? {
    let workspace = step.workspace
    for (id, share) in workspace.columnWidths {
        if !step.session.tiled.contains(id) { return "a column width is kept for window \(id), which is not tiled" }
        if !(share >= Workspace.minimumColumnWidth && share <= 1) { return "window \(id) has column width \(share)" }
    }
    guard workspace.isScrolling else { return nil }
    for (index, column) in workspace.root.children.enumerated() {
        let shares = column.windows.map { workspace.columnWidths[$0] }
        if shares.contains(nil) { return "column \(index) holds \(column.windows) with widths \(shares)" }
        if Set(shares).count > 1 { return "column \(index) holds \(column.windows) with different widths \(shares)" }
    }
    return nil
}

private func stripViolation(_ step: StripStep) -> String? {
    let workspace = step.workspace
    guard workspace.isScrolling else { return nil }
    let frames = workspace.tiledLayout().frames, area = workspace.gaps.inset(workspace.bounds)
    var previous: CGRect?
    for (index, column) in workspace.root.children.enumerated() {
        let rect = bounding(column, in: frames), ids = column.windows
        if rect.minY < area.minY - 1 || rect.maxY > area.maxY + 1 {
            return "column \(index) at \(rect) leaves the rows \(area.minY)...\(area.maxY)"
        }
        if let previous, abs(rect.minX - previous.maxX - workspace.gaps.horizontal) > 1 {
            return "column \(index) at \(rect) is not an inner gap right of column \(index - 1) at \(previous)"
        }
        previous = rect
        if isStack(column), let different = ids.first(where: { frames[$0]!.minX != rect.minX || frames[$0]!.width != rect.width }) {
            return "window \(different) at \(frames[different]!) does not span its column \(rect)"
        }
        if case .container(let container) = column, hasAccordion(container) { continue }
        for (offset, first) in ids.enumerated() {
            for second in ids[(offset + 1)...] {
                let shared = frames[first]!.intersection(frames[second]!)
                if !shared.isNull, shared.width > 1, shared.height > 1 {
                    return "windows \(first) and \(second) of column \(index) overlap by \(shared)"
                }
            }
        }
    }
    guard let columns = workspace.root.children.first.map({ bounding($0, in: frames) })?.union(previous ?? .null) else { return nil }
    let (left, right) = (columns.minX - area.minX, area.maxX - columns.maxX)
    if left > 1 || right > 1, abs(left - right) > 2 {
        return "the columns span \(columns.minX)...\(columns.maxX), neither centred in nor covering \(area.minX)...\(area.maxX)"
    }
    return nil
}

private func viewViolation(_ workspace: Workspace) -> String? {
    guard workspace.isScrolling, let focused = workspace.focused, let index = workspace.root.path(of: focused)?.first else { return nil }
    let frames = workspace.tiledLayout().frames, rect = bounding(workspace.root.children[index], in: frames)
    let strip = workspace.stripArea, whole = workspace.gaps.inset(workspace.bounds), gap = workspace.gaps.horizontal
    let insets = (index > 0 ? gap / 2 : 0) + (index < workspace.root.children.count - 1 ? gap / 2 : 0)
    if rect.width + insets <= strip.width - 1 {
        if rect.minX < whole.minX - 1 || rect.maxX > whole.maxX + 1 {
            return "the focused window \(focused)'s column at \(rect) is not whole inside \(whole)"
        }
        if !workspace.isInView(focused) { return "the focused window \(focused) at \(frames[focused]!) is not in view" }
    } else if rect.width + insets > strip.width + 1 {
        let covers = rect.minX <= strip.minX + 1 && rect.maxX >= strip.maxX - 1
        let inside = rect.minX >= whole.minX - 1 && rect.maxX <= whole.maxX + 1
        if !covers && !inside { return "the focused window \(focused)'s wide column at \(rect) neither covers \(strip) nor fits \(whole)" }
    }
    return nil
}

private func parkingViolation(_ step: StripStep) -> String? {
    let workspace = step.workspace
    guard workspace.isScrolling, workspace.root.children.count > 1 else { return nil }
    let strip = workspace.tiledLayout().frames, layout = workspace.layout()
    let bounds = workspace.bounds, peek = Workspace.peek
    let leftWall = workspace.walls.contains(.left), rightWall = workspace.walls.contains(.right)
    for id in workspace.windows where id != workspace.fullscreen {
        let from = strip[id]!, to = layout.frames[id]!
        if to.size != from.size || to.minY != from.minY { return "parking window \(id) changed \(from) to \(to)" }
        let peeks = from.minX <= bounds.maxX - peek && from.maxX >= bounds.minX + peek
        let inside = from.minX >= bounds.minX && from.maxX <= bounds.maxX
        if to != from, inside || (peeks && !leftWall && !rightWall) { return "window \(id) is on screen at \(from), yet parked at \(to)" }
        if !leftWall, to.maxX < bounds.minX + peek { return "window \(id) at \(to) shows less than the peek on the left of \(bounds)" }
        if !rightWall, to.minX > bounds.maxX - peek { return "window \(id) at \(to) shows less than the peek on the right of \(bounds)" }
        if leftWall, to.minX < bounds.minX { return "window \(id) at \(to) hangs over the left wall of \(bounds)" }
        if rightWall, to.width <= bounds.width, to.maxX > bounds.maxX {
            return "window \(id) at \(to) hangs over the right wall of \(bounds)"
        }
    }
    return nil
}

private func commandViolation(_ step: StripStep) -> String? {
    var before = step.before
    let after = step.workspace
    guard before.isScrolling else { return nil }
    switch step.command {
    case .insert:
        let id = step.session.nextID - 1, place = before.focused.flatMap { before.root.path(of: $0)?.first }.map { $0 + 1 }
        if after.focused != id { return "the new window \(id) is not focused" }
        if after.root.path(of: id) != [place ?? before.root.children.count] {
            return "the new window \(id) is at \(after.root.path(of: id)!), not right of the focused column"
        }
        if after.columnWidths[id] != before.columnWidth {
            return "the new column is \(String(describing: after.columnWidths[id])) wide, the default is \(before.columnWidth)"
        }
    case .balanceSizes:
        if let (id, share) = after.columnWidths.first(where: { $1 != after.columnWidth }) {
            return "balanced, window \(id) has column width \(share)"
        }
    default:
        break
    }
    guard let returned = step.returned else { return nil }
    switch step.command {
    case .resize:
        before.isFullscreen = false
        if !returned, after != before { return "resize returned false and changed the workspace" }
        if returned, after.tiledLayout() == before.tiledLayout() { return "resize returned true and changed no frame" }
    case .resizeTo(_, _, let height, _):
        guard height == 0 else { return nil }
        if !returned, after.layout() != before.layout() { return "resize to a size returned false and changed the layout" }
    case .move, .join:
        before.isFullscreen = false
        if after.windows.sorted() != before.windows.sorted() { return "the windows went from \(before.windows) to \(after.windows)" }
        if after.focused != before.focused {
            return "focus went from \(String(describing: before.focused)) to \(String(describing: after.focused))"
        }
        if !returned, after != before { return "returned false and changed the workspace" }
        if returned, after.root == before.root { return "returned true and left the tree as it was" }
        guard returned, let focused = before.focused, let column = before.root.path(of: focused)?.first else { return nil }
        if case .join(let direction) = step.command, direction.orientation == .horizontal {
            let share = before.columnWidths[before.root.children[column + (direction.isForward ? 1 : -1)].windows[0]]
            if after.columnWidths[focused] != share {
                return "the joined column is \(String(describing: share)) wide, the window \(String(describing: after.columnWidths[focused]))"
            }
        } else if after.columnWidths != before.columnWidths {
            return "the column widths went from \(before.columnWidths) to \(after.columnWidths)"
        }
    case .focusToward:
        if !returned, after != before { return "focus returned false and changed the workspace" }
        if returned, after.focused == before.focused { return "focus returned true and kept the focus" }
        guard returned, let focused = after.focused, let index = before.root.path(of: focused)?.first else { return nil }
        let (old, new) = (before.tiledLayout().frames, after.tiledLayout().frames), strip = before.stripArea
        let target = bounding(before.root.children[index], in: old), gap = before.gaps.horizontal
        let (lead, trail) = (index > 0 ? gap / 2 : 0, index < before.root.children.count - 1 ? gap / 2 : 0)
        guard target.minX - lead >= strip.minX, target.maxX + trail <= strip.maxX else { return nil }
        for column in before.root.children where !bounding(column, in: old).isClose(to: bounding(column, in: new), within: 1) {
            return "focusing window \(focused), already in view at \(target), scrolled the strip"
        }
    case .swap(let first, let second):
        if after.focused != before.focused {
            return "focus went from \(String(describing: before.focused)) to \(String(describing: after.focused))"
        }
        if !returned, after != before { return "swap returned false and changed the workspace" }
        guard returned, before.minimumSizes.isEmpty, !hasAccordion(before.root),
              let first = step.session.window(at: first), let second = step.session.window(at: second) else { return nil }
        let (old, new) = (before.tiledLayout().frames, after.tiledLayout().frames)
        for id in before.windows {
            let place = id == first ? second : id == second ? first : id
            if abs(new[id]!.width - old[place]!.width) > 1 || abs(new[id]!.height - old[place]!.height) > 1 {
                return "after the swap window \(id) is \(new[id]!.size), the tile it took was \(old[place]!.size)"
            }
        }
    default:
        break
    }
    return nil
}

private func isPlainStrip(_ workspace: Workspace) -> Bool {
    workspace.root.children.allSatisfy { column in
        if case .window = column { true } else { isStack(column) }
    }
}

private func navigationViolation(_ step: StripStep) -> String? {
    let workspace = step.workspace
    guard workspace.isScrolling, let focused = workspace.focused, let column = workspace.root.path(of: focused)?.first else { return nil }
    let windows = workspace.windows, columns = workspace.root.children
    var neighbours: [Direction: WindowID] = [:]
    for direction in allDirections {
        let neighbour = workspace.neighbor(of: focused, direction)
        neighbours[direction] = neighbour
        if workspace.swipeTarget(direction) != neighbour { return "the swipe target .\(direction) is not the neighbour" }
        if let neighbour, neighbour == focused || !windows.contains(neighbour) {
            return "neighbour .\(direction) of \(focused) is \(neighbour)"
        }
        guard let edge = workspace.edgeWindow(direction) else { return "no edge window .\(direction) among \(windows)" }
        if !windows.contains(edge) { return "edge window .\(direction) is \(edge), not in \(windows)" }
    }
    if !columns[0].windows.contains(workspace.edgeWindow(.left)!) { return "the left edge window is not in the first column" }
    if !columns[columns.count - 1].windows.contains(workspace.edgeWindow(.right)!) {
        return "the right edge window is not in the last column"
    }
    guard isPlainStrip(workspace) else { return nil }
    for (direction, other) in [(Direction.left, column - 1), (.right, column + 1)] {
        let neighbour = neighbours[direction]
        guard columns.indices.contains(other) else {
            if let neighbour { return "neighbour .\(direction) of \(focused) at the end of the strip is \(neighbour)" }
            continue
        }
        guard let neighbour, columns[other].windows.contains(neighbour) else {
            return "neighbour .\(direction) of \(focused) in column \(column) is \(String(describing: neighbour)), not in column \(other)"
        }
        var there = workspace
        guard there.focus(direction), there.focus(direction.opposite) else { return "focus .\(direction) then back failed from \(focused)" }
        if there.focused != focused { return "focus .\(direction) then back went from \(focused) to \(there.focused!)" }
    }
    return nil
}

private let roundTripAlgorithms: [TilingAlgorithm] = [
    .dwindle(.tiles), .dwindle(.accordion), .fixed(rows: 2, columns: 2, expand: .rows), .master,
]

private func roundTripViolation(_ step: StripStep) -> String? {
    let workspace = step.workspace
    guard workspace.isScrolling else { return nil }
    let algorithm = roundTripAlgorithms[step.index % roundTripAlgorithms.count]
    do {
        var back = workspace
        back.setAlgorithm(algorithm)
        if back.focused != workspace.focused { return "switching to \(algorithm) moved the focus to \(String(describing: back.focused))" }
        back.setAlgorithm(.scrolling)
        if back.focused != workspace.focused {
            return "switching to \(algorithm) and back moved the focus to \(String(describing: back.focused))"
        }
        if back.windows.sorted() != workspace.windows.sorted() { return "switching to \(algorithm) and back left \(back.windows)" }
        if algorithm != .master, !workspace.isFixedTree, back.windows != workspace.windows {
            return "switching to \(algorithm) and back reordered \(workspace.windows) to \(back.windows)"
        }
        if back.root.children.contains(where: { if case .container = $0 { true } else { false } }) {
            return "switching to \(algorithm) and back left a shared column"
        }
        if back.columnWidths != workspace.columnWidths { return "switching to \(algorithm) and back changed the column widths" }
        if let violation = viewViolation(back) { return "after switching to \(algorithm) and back, \(violation)" }
    }
    var flat = workspace
    flat.flatten()
    if flat.focused != workspace.focused || flat.columnWidths != workspace.columnWidths {
        return "flatten changed the focus or column widths"
    }
    if !workspace.isFixedTree, flat.windows != workspace.windows { return "flatten reordered \(workspace.windows) to \(flat.windows)" }
    return nil
}

private func recordFirstStripViolation(in script: StripScript, _ violation: (StripStep) -> String?) {
    var session = StripSession(script)
    for (index, command) in script.commands.enumerated() {
        var step = session.run(command)
        step.index = index
        if let violation = violation(step) {
            Issue.record("After step \(index + 1), \(command): \(violation)")
            return
        }
    }
}

struct ScrollingPropertyTests {
    @Test func `Scrolling sessions keep the windows, finite frames and one width per column`() async {
        await propertyCheck(count: 500, input: stripScripts()) { script in
            recordFirstStripViolation(in: script) { stateViolation($0) ?? widthViolation($0) }
        }
    }

    @Test func `Columns keep strip order an inner gap apart and their windows inside them`() async {
        await propertyCheck(count: 1000, input: stripScripts()) { script in
            recordFirstStripViolation(in: script, stripViolation)
        }
    }

    @Test func `The focused column is in view after every command`() async {
        await propertyCheck(count: 1000, input: stripScripts()) { script in
            recordFirstStripViolation(in: script) { viewViolation($0.workspace) }
        }
    }

    @Test func `Parked windows keep a peek on screen and stop at walls`() async {
        await propertyCheck(count: 1000, input: stripScripts()) { script in
            recordFirstStripViolation(in: script, parkingViolation)
        }
    }

    @Test func `Strip commands return whether anything changed and keep the windows and focus`() async {
        await propertyCheck(count: 1000, input: stripScripts()) { script in
            recordFirstStripViolation(in: script, commandViolation)
        }
    }

    @Test func `Neighbours, swipe targets and edge windows follow the columns`() async {
        await propertyCheck(count: 300, input: stripScripts()) { script in
            recordFirstStripViolation(in: script, navigationViolation)
        }
    }

    @Test func `Leaving scrolling and coming back keeps the order, focus and column widths`() async {
        await propertyCheck(count: 500, input: stripScripts()) { script in
            recordFirstStripViolation(in: script, roundTripViolation)
        }
    }
}
