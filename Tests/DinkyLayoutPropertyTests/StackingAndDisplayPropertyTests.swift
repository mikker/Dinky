import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private func sharesArea(_ first: CGRect, _ second: CGRect) -> Bool {
    max(first.minX, second.minX) < min(first.maxX, second.maxX)
        && max(first.minY, second.minY) < min(first.maxY, second.maxY)
}

private func extent(_ rect: CGRect, along axis: Orientation) -> CGFloat {
    axis == .horizontal ? rect.width : rect.height
}

private struct StackModel {
    let frames: [WindowID: CGRect]
    let order: [WindowID]
    let cells: [[WindowID]]

    init(_ layout: Layout) {
        let frames = layout.frames, order = layout.order
        let xs = Set(frames.values.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = Set(frames.values.flatMap { [$0.minY, $0.maxY] }).sorted()
        var cells: [[WindowID]] = []
        for (left, right) in zip(xs, xs.dropFirst()) {
            for (top, bottom) in zip(ys, ys.dropFirst()) {
                let stacked = order.filter { id in
                    guard let frame = frames[id] else { return false }
                    return frame.minX <= left && right <= frame.maxX && frame.minY <= top && bottom <= frame.maxY
                }
                if !stacked.isEmpty { cells.append(stacked) }
            }
        }
        self.frames = frames
        self.order = order
        self.cells = cells
    }

    var overlapping: [WindowID] {
        order.filter { id in frames.contains { $0.key != id && sharesArea($0.value, frames[id]!) } }
    }

    var hasOverlaps: Bool { !overlapping.isEmpty }

    var visible: Set<WindowID> { Set(cells.map { $0[0] }) }

    var foreground: [WindowID] {
        let stack = overlapping
        return stack.enumerated().filter { index, id in
            !stack[..<index].contains { sharesArea(frames[$0]!, frames[id]!) }
        }.map(\.element)
    }

    func coveredForeground(in onScreen: [WindowID]) -> WindowID? {
        foreground.first { front in
            guard let position = onScreen.firstIndex(of: front) else { return true }
            return onScreen[..<position].contains { frames[$0].map { sharesArea($0, frames[front]!) } ?? false }
        }
    }

    func misorderedCell(in onScreen: [WindowID]) -> [WindowID]? {
        let position = Dictionary(onScreen.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return cells.first { cell in
            guard cell.count > 1 else { return false }
            guard let top = position[cell[0]] else { return true }
            return cell.dropFirst().contains { position[$0].map { $0 < top } ?? false }
        }
    }

    func fewestRaises(current: [WindowID]) -> [WindowID] {
        guard coveredForeground(in: current) != nil else { return [] }
        let stack = overlapping
        let count = (0...stack.count).first { misorderedCell(in: raising(stack.prefix($0).reversed(), in: current)) == nil }!
        return stack.prefix(count).reversed()
    }
}

private func raising(_ raises: [WindowID], in onScreen: [WindowID]) -> [WindowID] {
    raises.reversed() + onScreen.filter { !raises.contains($0) }
}

private func raisesViolation(_ layout: Layout, current: [WindowID]) -> String? {
    let model = StackModel(layout), raises = layout.raises(current: current)
    let stack = model.overlapping
    if raises.reversed() != Array(stack.prefix(raises.count)) {
        return "raises \(raises) are not the front of the overlapping windows \(stack), back to front"
    }
    let raised = raising(raises, in: current)
    if let covered = model.coveredForeground(in: raised) {
        return "after raising \(raises) the stack is \(raised), which covers foreground window \(covered)"
    }
    if !raises.isEmpty, let cell = model.misorderedCell(in: raised) {
        return "after raising \(raises) the stack is \(raised), which shows \(cell) in the wrong order"
    }
    if !layout.raises(current: raised).isEmpty {
        return "after raising \(raises) the stack is \(raised), which asks for \(layout.raises(current: raised)) again"
    }
    let fewest = model.fewestRaises(current: current)
    if stack.allSatisfy(current.contains), raises != fewest { return "raises \(raises), the fewest that work are \(fewest)" }
    return nil
}

private struct StackCase: Sendable, CustomStringConvertible {
    var frames: [CGRect]
    var keys: [Int]
    var onScreen: [WindowID]

    var layout: Layout {
        let ids = frames.indices.map { WindowID($0 + 1) }
        let order = ids.sorted { (keys[Int($0) - 1], $0) < (keys[Int($1) - 1], $1) }
        return Layout(frames: Dictionary(uniqueKeysWithValues: zip(ids, frames)), order: order)
    }

    var description: String {
        let frames = frames.enumerated().map { "\($0 + 1): \($1)" }.joined(separator: ", ")
        return "frames [\(frames)], order \(layout.order), on screen \(onScreen)"
    }
}

private func distinct(_ ids: [Int]) -> [WindowID] {
    var seen = Set<Int>()
    return ids.filter { seen.insert($0).inserted }.map { WindowID($0) }
}

private var stackCases: Generator<StackCase, some SendableSequenceType> {
    let length = Gen.int(in: 0...5), position = Gen.int(in: 0...6)
    let window = zip(position, position, length, length, Gen.int(in: 0...9))
    return zip(window.array(of: 0...7), Gen.int(in: 1...9).array(of: 0...12)).map { windows, onScreen in
        StackCase(frames: windows.map { CGRect(x: $0.0, y: $0.1, width: $0.2, height: $0.3) }, keys: windows.map(\.4),
                  onScreen: distinct(onScreen))
    }
}

private struct RectPair: Sendable, CustomStringConvertible {
    var rect: CGRect
    var other: CGRect
    var description: String { "\(rect) minus \(other)" }
}

private var rectPairs: Generator<RectPair, some SendableSequenceType> {
    let quarter = Gen.int(in: -8...24).map { CGFloat($0) / 4 }, length = Gen.int(in: 0...24).map { CGFloat($0) / 4 }
    return zip(quarter, quarter, length, length, zip(quarter, quarter, length, length)).map {
        RectPair(rect: CGRect(x: $0, y: $1, width: $2, height: $3),
                 other: CGRect(x: $4.0, y: $4.1, width: $4.2, height: $4.3))
    }
}

private func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }

private struct AccordionCase: Sendable, CustomStringConvertible {
    var count: Int
    var active: Int
    var rect: CGRect
    var padding: CGFloat
    var orientation: ContainerOrientation
    var minimum: CGFloat

    var container: Container {
        var container = Container(orientation, .accordion, (1...count).map { .window(WindowID($0)) })
        container.active = active % count
        return container
    }

    var description: String {
        "\(count) windows, active \(active % count), in \(rect), padding \(padding), \(orientation), window 1 minimum \(minimum)"
    }
}

private var accordionCases: Generator<AccordionCase, some SendableSequenceType> {
    let origin = Gen.int(in: -50...50), length = Gen.int(in: 1...200).map { $0 * 6 }
    return zip(Gen.int(in: 1...7), Gen.int(in: 0...6), zip(origin, origin, length, length),
               oneOf([CGFloat(30), 0, 1, 45, 400]), oneOf([ContainerOrientation.horizontal, .vertical, .auto]),
               oneOf([CGFloat(0), 0, 200, 900, 5000])).map {
        AccordionCase(count: $0, active: $1, rect: CGRect(x: $2.0, y: $2.1, width: $2.2, height: $2.3),
                      padding: $3, orientation: $4, minimum: $5)
    }
}

private func accordionViolation(_ accordion: AccordionCase) -> String? {
    let container = accordion.container, rect = accordion.rect, axis = container.axis(in: rect)
    let ids = (1...accordion.count).map { WindowID($0) }, active = ids[container.activeIndex]
    var layout = Layout()
    container.layout(in: rect, gaps: .zero, padding: accordion.padding,
                     minimums: [1: CGSize(width: accordion.minimum, height: accordion.minimum)], into: &layout)
    if layout.order.sorted() != ids { return "order \(layout.order) is not the windows \(ids)" }
    let distances = layout.order.map { (abs(Int($0) - Int(active)), $0) }
    if zip(distances, distances.dropFirst()).contains(where: { $0 >= $1 }) {
        return "order \(layout.order) does not go by distance from the active window \(active), lower index first"
    }
    let whole = extent(rect, along: axis), fits = accordion.minimum < whole
    func start(_ id: WindowID) -> CGFloat { axis == .horizontal ? layout.frames[id]!.minX : layout.frames[id]!.minY }
    func end(_ id: WindowID) -> CGFloat { axis == .horizontal ? layout.frames[id]!.maxX : layout.frames[id]!.maxY }
    for id in ids {
        let frame = layout.frames[id]!, length = extent(frame, along: axis)
        if !rect.insetBy(dx: -0.001, dy: -0.001).contains(frame) { return "window \(id) at \(frame) leaves \(rect)" }
        if extent(frame, along: axis.opposite) != extent(rect, along: axis.opposite) { return "window \(id) at \(frame) does not span \(rect)" }
        if length < whole / 3 - 0.001 { return "window \(id) at \(frame) has less than a third of \(rect)" }
        if fits, length < accordion.minimum - 0.001 { return "window \(id) at \(frame) is below the minimum \(accordion.minimum)" }
        if !fits, frame != rect { return "window \(id) at \(frame) keeps a peek though the minimum does not fit" }
    }
    let peeks = fits && accordion.padding > 0
    let neighbours = [container.activeIndex - 1, container.activeIndex + 1].filter(ids.indices.contains).map { ids[$0] }
    let visible = StackModel(layout).visible, expected = Set(peeks ? neighbours + [active] : [active])
    if visible != expected { return "windows \(visible.sorted()) show, expected \(expected.sorted())" }
    guard peeks else { return nil }
    let widths = neighbours.map { $0 < active ? start(active) - start($0) : end($0) - end(active) }
    if widths.contains(where: { !($0 > 0 && $0 <= accordion.padding + 0.001) }) || abs((widths.max() ?? 0) - (widths.min() ?? 0)) > 0.001 {
        return "neighbours \(neighbours) peek out by \(widths), padding is \(accordion.padding)"
    }
    return nil
}

private struct Display: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var inner: CGFloat = 0
    var outer: CGFloat = 0
    var padding: CGFloat = 30
    var walls: [Direction] = []

    var gaps: Gaps { Gaps(horizontal: inner, vertical: inner, top: outer, bottom: outer, left: outer, right: outer) }
    var description: String { "bounds \(bounds), inner gap \(inner), outer gap \(outer), padding \(padding), walls \(walls)" }
}

private enum Step: Sendable {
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
    case setMasterSide(MasterSide)
    case resizeTo(windowAt: Int, widthChange: Int, heightChange: Int, moving: [Direction])
    case setMinimumSize(windowAt: Int, width: CGFloat, height: CGFloat)
    case setWidths(fullscreen: Double, lone: Double?)
    case setDisplay(Display)
}

private struct Script: Sendable, CustomStringConvertible {
    var display: Display
    var columnWidth: Double = 0.5
    var algorithm: TilingAlgorithm
    var autoOrientAccordions: Bool
    var steps: [Step]
    var onScreen: [Int]

    var description: String {
        let width = columnWidth == 0.5 ? "" : ", column width \(columnWidth)"
        return (["\(display)\(width), \(algorithm), auto-orient \(autoOrientAccordions), on screen \(onScreen)"] + steps.map { "\($0)" })
            .joined(separator: "; ")
    }
}

private let unknownWindow: WindowID = 4_000_000

private struct Session {
    var workspace: Workspace
    var tiled: Set<WindowID> = []
    var nextID: WindowID = 1

    init(_ script: Script) {
        workspace = Workspace(bounds: script.display.bounds, gaps: script.display.gaps, accordionPadding: script.display.padding,
                              autoOrientAccordions: script.autoOrientAccordions, algorithm: script.algorithm)
        workspace.columnWidth = script.columnWidth
        workspace.walls = Set(script.display.walls)
    }

    func window(at index: Int) -> WindowID? {
        tiled.isEmpty ? nil : tiled.sorted()[index % tiled.count]
    }

    mutating func run(_ step: Step) {
        switch step {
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
        case .setMasterSide(let side):
            workspace.setMasterSide(side)
        case .resizeTo(let index, let widthChange, let heightChange, let moving):
            let id = index < 8 ? window(at: index) ?? unknownWindow : unknownWindow
            let frame = workspace.tiledLayout().frames[id] ?? .zero
            let size = CGSize(width: frame.width + CGFloat(widthChange), height: frame.height + CGFloat(heightChange))
            _ = workspace.resize(id, to: size, moving: Set(moving))
        case .setMinimumSize(let index, let width, let height):
            guard let id = window(at: index) else { return }
            workspace.minimumSizes[id] = width == 0 && height == 0 ? nil : CGSize(width: width, height: height)
        case .setWidths(let fullscreen, let lone):
            workspace.fullscreenWidth = fullscreen
            workspace.loneWindowWidth = lone
        case .setDisplay(let display):
            workspace.bounds = display.bounds
            workspace.gaps = display.gaps
            workspace.accordionPadding = display.padding
            workspace.walls = Set(display.walls)
        }
    }
}

private let movedEdges: [[Direction]] = [
    [], [.right], [.left], [.down], [.up], [.right, .down], [.right, .up], [.left, .down], [.left, .up],
]

private let desks = [
    Display(bounds: CGRect(x: 0, y: 0, width: 1600, height: 900)),
    Display(bounds: CGRect(x: 0, y: 0, width: 1600, height: 900), inner: 8, outer: 8),
    Display(bounds: CGRect(x: 1600, y: -300, width: 1080, height: 1920), inner: 24, outer: 24),
]

private let rearranged = desks + [
    Display(bounds: CGRect(x: 0, y: 0, width: 900, height: 1600), inner: 8, outer: 8),
    Display(bounds: CGRect(x: -2560, y: -1440, width: 2560, height: 1440), inner: 8, outer: 24, padding: 60),
    Display(bounds: CGRect(x: 300, y: 200, width: 640, height: 480), inner: 4, outer: 0, padding: 0),
    Display(bounds: CGRect(x: 0, y: 25, width: 1440, height: 875), inner: 0, outer: 12, padding: 300, walls: [.left]),
    Display(bounds: CGRect(x: -1080, y: 0, width: 1080, height: 1920), inner: 16, outer: 4, walls: [.right]),
    Display(bounds: CGRect(x: 0, y: 0, width: 5120, height: 1440), inner: 8, outer: 8, walls: [.left, .right]),
]

private let walledDisplays = [
    Display(bounds: CGRect(x: 0, y: 30, width: 1024, height: 681), inner: 8, outer: 8, walls: [.left]),
    Display(bounds: CGRect(x: -1080, y: 0, width: 1080, height: 1920), inner: 16, outer: 4, walls: [.right]),
    Display(bounds: CGRect(x: 0, y: 0, width: 1000, height: 600), inner: 0, outer: 0, walls: [.left, .right]),
    Display(bounds: CGRect(x: 0, y: 0, width: 1000, height: 600), inner: 0, outer: 0, padding: 200, walls: [.left, .right]),
    Display(bounds: CGRect(x: 0, y: 0, width: 1600, height: 900), inner: 8, outer: 8, walls: [.left, .right]),
    Display(bounds: CGRect(x: 0, y: 0, width: 1000, height: 600), inner: 0, outer: 30, walls: [.right]),
    Display(bounds: CGRect(x: 0, y: 0, width: 1600, height: 900), inner: 8, outer: 8),
]

private struct Mix: Sendable {
    var algorithms = onScreenAlgorithms + [.scrolling]
    var displays = desks
    var columnWidths = [0.5]
    var resizeTo = 0.0
    var minimumSizes = 0.0
    var widths = 0.0
    var shares = [1.0]
    var displayChanges = 0.0
}

private func scripts(_ mix: Mix) -> Generator<Script, some SendableSequenceType> {
    let window = Gen.int(in: 0...7), anyWindow = Gen.int(in: 0...8)
    let direction = oneOf(allDirections), moving = oneOf(movedEdges)
    let change = Gen.int(in: -500...500), minimum = oneOf([CGFloat(0), 150, 400, 980, 5000])
    let share = oneOf(mix.shares)
    let step = Gen.frequency(
        (3, Gen.always(Step.insert)),
        (1, window.map { Step.remove(windowAt: $0) }),
        (1, window.map { Step.focus(windowAt: $0) }),
        (1, zip(direction, Gen.bool).map { Step.focusToward($0, wrapping: $1) }),
        (1, direction.map { Step.move($0) }),
        (1, direction.map { Step.join($0) }),
        (1, zip(Gen.int(in: -2000...2000), oneOf([Orientation?.none, .horizontal, .vertical]))
            .map { Step.resize(by: $0, along: $1) }),
        (1, oneOf([LayoutMode.accordion, .tiles]).map { Step.setMode($0) }),
        (1, oneOf([ContainerOrientation.horizontal, .vertical, .auto]).map { Step.setOrientation($0) }),
        (1, Gen.always(Step.toggleFullscreen)),
        (0.5, Gen.always(Step.balanceSizes)),
        (1, zip(window, window).map { Step.swap(windowAt: $0, withWindowAt: $1) }),
        (1, zip(window, window, direction).map { Step.split(windowAt: $0, withWindowAt: $1, on: $2) }),
        (0.5, Gen.always(Step.flatten)),
        (0.5, window.map { Step.replace(windowAt: $0) }),
        (0.5, oneOf(mix.algorithms).map { Step.setAlgorithm($0) }),
        (0.5, oneOf([MasterSide.left, .right, .center]).map { Step.setMasterSide($0) }),
        (mix.resizeTo, zip(anyWindow, change, change, Gen.int(in: 0...2), moving).map {
            Step.resizeTo(windowAt: $0, widthChange: $3 == 1 ? 0 : $1, heightChange: $3 == 0 ? 0 : $2, moving: $4)
        }),
        (mix.minimumSizes, zip(window, minimum, minimum).map { Step.setMinimumSize(windowAt: $0, width: $1, height: $2) }),
        (mix.widths, zip(share, Gen.bool, share).map { Step.setWidths(fullscreen: $0, lone: $1 ? $2 : nil) }),
        (mix.displayChanges, oneOf(mix.displays).map { Step.setDisplay($0) })
    )
    return zip(zip(oneOf(mix.displays), oneOf(mix.columnWidths)), oneOf(mix.algorithms), Gen.bool, step.array(of: 0...40), Gen.int(in: 0...9).array(of: 12))
        .map { Script(display: $0.0, columnWidth: $0.1, algorithm: $1, autoOrientAccordions: $2, steps: $3, onScreen: $4) }
}

private func consistencyViolation(_ session: Session) -> String? {
    workspaceConsistencyViolation(session.workspace, tiled: session.tiled, layout: session.workspace.layout())
}

private func stackingViolation(_ session: Session) -> String? {
    let workspace = session.workspace, layout = workspace.layout()
    if let focused = workspace.focused, let frame = layout.frames[focused] {
        for id in layout.order.prefix(while: { $0 != focused }) where sharesArea(layout.frames[id]!, frame) {
            return "window \(id) is in front of the focused window \(focused) in \(layout.order) and overlaps it"
        }
    }
    let ids = layout.order
    let overlaps = ids.indices.contains { first in
        ids[(first + 1)...].contains { sharesArea(layout.frames[ids[first]]!, layout.frames[$0]!) }
    }
    if layout.hasOverlaps != overlaps { return "hasOverlaps is \(layout.hasOverlaps), frames are \(layout.frames)" }
    if overlaps, workspace.fullscreen == nil, !workspace.isScrolling, !hasAccordion(workspace.root) {
        return "plain tiles overlap: \(layout.frames)"
    }
    return nil
}

private func accordionUnits(in container: Container) -> [WindowID: [WindowID]] {
    if container.mode == .accordion {
        let ids = Node.container(container).windows
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, ids) })
    }
    var units: [WindowID: [WindowID]] = [:]
    for case .container(let child) in container.children {
        units.merge(accordionUnits(in: child)) { first, _ in first }
    }
    return units
}

private func parkedStackingViolation(_ session: Session) -> String? {
    let workspace = session.workspace
    guard workspace.isScrolling else { return nil }
    let layout = workspace.layout(), strip = workspace.tiledLayout(), area = workspace.stripArea
    if let fullscreen = workspace.fullscreen, layout.order.first != fullscreen {
        return "fullscreen window \(fullscreen) is not frontmost in \(layout.order)"
    }
    let columnOf = Dictionary(uniqueKeysWithValues: workspace.root.children.enumerated().flatMap { index, child in
        child.windows.map { ($0, index) }
    })
    let focusedColumn = workspace.focused.flatMap { columnOf[$0] }
    let stripRank = Dictionary(uniqueKeysWithValues: strip.order.enumerated().map { ($1, $0) })
    let order = layout.order.filter { $0 != workspace.fullscreen }
    let units = accordionUnits(in: workspace.root)
    let unit = { (id: WindowID) in units[id] ?? [id] }
    let hasStripArea = area.width > 0 && area.height > 0
    let inView = { (id: WindowID) in
        hasStripArea && unit(id).allSatisfy { sharesArea(strip.frames[$0]!, area) }
    }
    let isUnshifted = { (id: WindowID) in
        unit(id).allSatisfy { layout.frames[$0] == strip.frames[$0] }
    }
    for first in order.indices {
        let front = order[first]
        for back in order[(first + 1)...] where sharesArea(layout.frames[front]!, layout.frames[back]!) {
            let sameStripOverlap = sharesArea(strip.frames[front]!, strip.frames[back]!)
            if sameStripOverlap || (columnOf[front] == focusedColumn && columnOf[back] == focusedColumn) {
                if stripRank[front]! > stripRank[back]! {
                    return "within column \(columnOf[front]!), \(front) precedes \(back) in \(layout.order), reversing strip order \(strip.order)"
                }
                continue
            }
            if columnOf[front] != focusedColumn && columnOf[back] == focusedColumn {
                return "window \(front) overlaps and precedes focused-column window \(back) in \(layout.order)"
            }
            let frontPrimary = columnOf[front] == focusedColumn || isUnshifted(front)
            if !frontPrimary && isUnshifted(back) {
                return "shifted window \(front) overlaps and precedes unshifted window \(back) in \(layout.order)"
            }
            if !frontPrimary && !inView(front) && inView(back) {
                return "scrolled-off window \(front) overlaps and precedes partly visible window \(back) in \(layout.order)"
            }
        }
    }
    return nil
}

private func onScreenOrder(of layout: Layout, keys: [Int]) -> [WindowID] {
    let key = { (id: WindowID) in keys[Int(id) % keys.count] }
    return (layout.order + [unknownWindow]).filter { key($0) > 0 }.sorted { (key($0), $0) < (key($1), $1) }
}

private func centringViolation(_ frame: CGRect, in whole: CGRect, share: Double) -> String? {
    let width = whole.width * min(share, 1)
    if abs(frame.width - width) > 0.5 { return "is \(frame.width) wide, \(share) of \(whole.width) is \(width)" }
    if abs(frame.midX - whole.midX) > 0.5 { return "at \(frame) is not centred in \(whole)" }
    if frame.minY != whole.minY || frame.height != whole.height { return "at \(frame) does not fill the height of \(whole)" }
    return nil
}

private func widthViolation(_ session: Session) -> String? {
    let workspace = session.workspace, layout = workspace.layout(), windows = workspace.windows
    let whole = workspace.gaps.inset(workspace.bounds)
    for (id, frame) in layout.frames where !(frame.width > 0 && frame.height > 0) { return "window \(id) has frame \(frame)" }
    if let fullscreen = workspace.fullscreen, let frame = layout.frames[fullscreen] {
        if layout.order.first != fullscreen { return "fullscreen window \(fullscreen) is not first in \(layout.order)" }
        if let violation = centringViolation(frame, in: whole, share: workspace.fullscreenWidth) {
            return "fullscreen window \(fullscreen) \(violation)"
        }
        var windowed = workspace
        windowed.toggleFullscreen()
        let tiles = windowed.layout()
        for id in windows where id != fullscreen && layout.frames[id] != tiles.frames[id] {
            return "fullscreen moved window \(id) from \(String(describing: tiles.frames[id])) to \(String(describing: layout.frames[id]))"
        }
        if layout.order.filter({ $0 != fullscreen }) != tiles.order.filter({ $0 != fullscreen }) {
            return "fullscreen reordered \(tiles.order) to \(layout.order)"
        }
    } else if windows.count == 1, let frame = layout.frames[windows[0]] {
        let share = workspace.loneWindowWidth ?? workspace.fullscreenWidth
        let cell = workspace.tiledLayout().frames[windows[0]] ?? .null
        if case .fixed = workspace.algorithm, workspace.isFixedTree, !cell.isClose(to: whole, within: 1) {
            if frame != cell { return "the lone window of a fixed grid left its cell \(cell) for \(frame)" }
        } else if let violation = centringViolation(frame, in: whole, share: share) {
            return "lone window \(violation)"
        }
    }
    return nil
}

private func areaViolation(_ session: Session) -> String? {
    guard !session.workspace.isScrolling else { return nil }
    return areaViolation(session.workspace, session.workspace.layout())
}

@discardableResult
private func recordFirstViolation(in script: Script, _ violation: (Session) -> String?) -> Session? {
    var session = Session(script)
    for (index, step) in script.steps.enumerated() {
        session.run(step)
        if let violation = violation(session) {
            Issue.record("After step \(index + 1), \(step): \(violation)")
            return nil
        }
    }
    return session
}

private struct DisplayAreas: Sendable, CustomStringConvertible {
    var frame: CGRect
    var visible: CGRect
    var dockAutohides: Bool
    var description: String { "frame \(frame), visible \(visible), Dock auto-hides \(dockAutohides)" }
}

private var displayAreas: Generator<DisplayAreas, some SendableSequenceType> {
    let origin = Gen.int(in: -3000...3000), length = Gen.int(in: 1...3000), inset = Gen.int(in: 0...100)
    return zip(origin, origin, length, length, zip(inset, inset, inset, inset), Gen.bool).map { x, y, width, height, insets, autohides in
        let frame = CGRect(x: x, y: y, width: width, height: height)
        let left = width * insets.0 / 200, right = width * insets.1 / 200
        let top = height * insets.2 / 200, bottom = height * insets.3 / 200
        let visible = CGRect(x: x + left, y: y + top, width: width - left - right, height: height - top - bottom)
        return DisplayAreas(frame: frame, visible: visible, dockAutohides: autohides)
    }
}

struct StackingPropertyTests {
    @Test func `hasOverlaps is true exactly when two frames share area`() async {
        await propertyCheck(count: 1000, input: stackCases) { stack in
            let layout = stack.layout
            #expect(layout.hasOverlaps == StackModel(layout).hasOverlaps)
        }
    }

    @Test func `Raises are the fewest windows from the front that put overlapping windows in order`() async {
        await propertyCheck(count: 1000, input: stackCases) { stack in
            if let violation = raisesViolation(stack.layout, current: stack.onScreen) { Issue.record("\(violation)") }
        }
    }

    @Test func `Subtracting a rect leaves disjoint parts covering the rest`() async {
        await propertyCheck(count: 1000, input: rectPairs) { pair in
            let parts = pair.rect.subtracting(pair.other)
            #expect(parts.count <= 4)
            #expect(parts.allSatisfy { pair.rect.contains($0) && !sharesArea($0, pair.other) })
            #expect(parts.indices.allSatisfy { first in parts[(first + 1)...].allSatisfy { !sharesArea(parts[first], $0) } })
            #expect(parts.map(area).reduce(0, +) == area(pair.rect) - area(pair.rect.intersection(pair.other)))
        }
    }

    @Test func `An accordion shows its active window and lets only the neighbours peek out`() async {
        await propertyCheck(count: 1000, input: accordionCases) { accordion in
            if let violation = accordionViolation(accordion) { Issue.record("\(violation)") }
        }
    }

    @Test func `Command sequences never put a window over the focused one, and plain tiles never overlap`() async {
        await propertyCheck(count: 300, input: scripts(Mix())) { script in
            recordFirstViolation(in: script) { consistencyViolation($0) ?? stackingViolation($0) }
        }
    }

    @Test func `Raises put any on-screen order of a workspace's windows right`() async {
        await propertyCheck(count: 300, input: scripts(Mix())) { script in
            var session = Session(script)
            for step in script.steps { session.run(step) }
            let layout = session.workspace.layout()
            if let violation = raisesViolation(layout, current: onScreenOrder(of: layout, keys: script.onScreen)) {
                Issue.record("\(violation), frames \(layout.frames), order \(layout.order)")
            }
        }
    }

    @Test func `Parked scrolling columns stay behind unparked columns and raises put them in order`() async {
        let mix = Mix(
            algorithms: [.scrolling],
            displays: walledDisplays,
            columnWidths: [0.25, 0.29, 0.35, 0.5, 0.7, 0.8],
            resizeTo: 1,
            minimumSizes: 1,
            widths: 1,
            shares: [1, 0.5],
            displayChanges: 2
        )
        await propertyCheck(count: 300, input: scripts(mix)) { script in
            guard let session = recordFirstViolation(in: script, {
                consistencyViolation($0) ?? stackingViolation($0) ?? parkedStackingViolation($0)
            }) else { return }
            let layout = session.workspace.layout()
            if let violation = raisesViolation(layout, current: onScreenOrder(of: layout, keys: script.onScreen)) {
                Issue.record("\(violation), frames \(layout.frames), order \(layout.order)")
            }
        }
    }
}

struct DisplayPropertyTests {
    @Test func `Fullscreen and lone windows take their share of the width, centred`() async {
        let mix = Mix(widths: 3, shares: [1, 0.1, 0.33, 0.55, 0.75, 0.999], displayChanges: 1)
        await propertyCheck(count: 300, input: scripts(mix)) { script in
            recordFirstViolation(in: script) { consistencyViolation($0) ?? widthViolation($0) }
        }
    }

    @Test func `Tiles stay inside the workspace area when the display changes`() async {
        let mix = Mix(displays: rearranged, resizeTo: 1, minimumSizes: 1, displayChanges: 4)
        await propertyCheck(count: 300, input: scripts(mix)) { script in
            recordFirstViolation(in: script) { consistencyViolation($0) ?? areaViolation($0) }
        }
    }

    @Test func `The tiling area stays inside the display and holds its visible area`() async {
        await propertyCheck(count: 1000, input: displayAreas) { display in
            let area = tilingArea(frame: display.frame, visible: display.visible, dockAutohides: display.dockAutohides)
            #expect(display.frame.contains(area) && area.contains(display.visible))
            #expect(area.minY == display.visible.minY)
            if display.dockAutohides {
                #expect(area.minX == display.frame.minX && area.maxX == display.frame.maxX && area.maxY == display.frame.maxY)
            } else {
                #expect(area == display.visible)
            }
        }
    }
}
