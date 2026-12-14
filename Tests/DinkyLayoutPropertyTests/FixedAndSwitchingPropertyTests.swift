import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private enum Edit: Sendable {
    case insert
    case remove(windowAt: Int)
    case focus(windowAt: Int)
    case focusToward(Direction, wrapping: Bool)
    case move(Direction)
    case swap(windowAt: Int, withWindowAt: Int)
    case replace(windowAt: Int)
    case resize(by: Int, along: Orientation?)
    case balanceSizes
    case toggleFullscreen
    case join(Direction)
    case split(windowAt: Int, withWindowAt: Int, on: Direction)
    case setMode(LayoutMode)
    case setOrientation(ContainerOrientation)
    case flatten
    case setAlgorithm(TilingAlgorithm)
}

private struct Plan: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gaps: Gaps
    var autoOrientAccordions: Bool
    var algorithm: TilingAlgorithm
    var edits: [Edit]

    var description: String {
        let gaps = "gaps h\(gaps.horizontal) v\(gaps.vertical) t\(gaps.top) b\(gaps.bottom) l\(gaps.left) r\(gaps.right)"
        let setup = "bounds \(bounds), \(gaps), auto accordions \(autoOrientAccordions), \(algorithm)"
        return ([setup] + edits.map { "\($0)" }).joined(separator: "; ")
    }

    var emptyWorkspace: Workspace {
        var workspace = Workspace(bounds: bounds, gaps: gaps, autoOrientAccordions: autoOrientAccordions, algorithm: algorithm)
        workspace.loneWindowWidth = 0.5
        return workspace
    }
}

private struct Grid: Equatable {
    var reservedRows: Int
    var reservedColumns: Int
    var expand: FixedExpansion
    var columns: [[[WindowID]]]

    init(rows: Int, columns: Int, expand: FixedExpansion, filledWith ids: [WindowID] = []) {
        reservedRows = rows
        reservedColumns = columns
        self.expand = expand
        self.columns = Array(repeating: Array(repeating: [], count: rows), count: columns)
        for id in ids { insert(id) }
    }

    init?(_ algorithm: TilingAlgorithm, filledWith ids: [WindowID] = []) {
        guard case .fixed(let rows, let columns, let expand) = algorithm else { return nil }
        self.init(rows: rows, columns: columns, expand: expand, filledWith: ids)
    }

    var rowCount: Int { columns[0].count }
    var cellCount: Int { columns.count * rowCount }
    var windows: [WindowID] { columns.flatMap { $0.flatMap { $0 } } }
    var cellsAsFilled: [[WindowID]] {
        (0..<rowCount).flatMap { row in columns.prefix(reservedColumns).map { $0[row] } }
            + columns.dropFirst(reservedColumns).flatMap { $0 }
    }
    var fillOrder: [WindowID] { cellsAsFilled.flatMap { $0 } }
    var hasNoHoles: Bool { !cellsAsFilled.drop(while: { !$0.isEmpty }).contains { !$0.isEmpty } }

    var shape: String {
        let columns = columns.map { column in
            let cells = column.map { cell in
                switch cell.count {
                case 0: "h[]"
                case 1: "\(cell[0])"
                default: "ah[" + cell.map { "\($0)" }.joined(separator: " ") + "]"
                }
            }
            return "v[" + cells.joined(separator: " ") + "]"
        }
        return "h[" + columns.joined(separator: " ") + "]"
    }

    func cell(of id: WindowID) -> (column: Int, row: Int)? {
        for (column, cells) in columns.enumerated() {
            if let row = cells.firstIndex(where: { $0.contains(id) }) { return (column, row) }
        }
        return nil
    }

    mutating func insert(_ id: WindowID) {
        for row in 0..<rowCount {
            if let column = columns.firstIndex(where: { $0[row].isEmpty }) {
                columns[column][row] = [id]
                return
            }
        }
        switch expand {
        case .columns:
            columns.append([[id]] + Array(repeating: [], count: rowCount - 1))
        case .rows:
            for column in columns.indices { columns[column].append(column == 0 ? [id] : []) }
        case .accordion:
            columns[columns.count - 1][rowCount - 1].append(id)
        }
    }

    mutating func remove(_ id: WindowID) {
        guard let (column, row) = cell(of: id) else { return }
        columns[column][row].removeAll { $0 == id }
        trimEmptyOverflow()
    }

    mutating func trimEmptyOverflow() {
        switch expand {
        case .columns:
            while columns.count > reservedColumns, columns[columns.count - 1].allSatisfy(\.isEmpty) { columns.removeLast() }
        case .rows:
            while rowCount > reservedRows, columns.allSatisfy({ $0[rowCount - 1].isEmpty }) {
                for column in columns.indices { columns[column].removeLast() }
            }
        case .accordion:
            break
        }
    }

    mutating func move(_ id: WindowID, _ direction: Direction) {
        guard let (column, row) = cell(of: id) else { return }
        let (targetColumn, targetRow) = switch direction {
        case .left: (column - 1, row)
        case .right: (column + 1, row)
        case .up: (column, row - 1)
        case .down: (column, row + 1)
        }
        guard columns.indices.contains(targetColumn), (0..<rowCount).contains(targetRow) else { return }
        if let other = columns[targetColumn][targetRow].first { return swap(id, other) }
        columns[column][row].removeAll { $0 == id }
        columns[targetColumn][targetRow] = [id]
        trimEmptyOverflow()
    }

    mutating func swap(_ first: WindowID, _ second: WindowID) {
        columns = columns.map { column in
            column.map { cell in cell.map { $0 == first ? second : $0 == second ? first : $0 } }
        }
    }

    mutating func replace(_ old: WindowID, with new: WindowID) {
        columns = columns.map { column in column.map { cell in cell.map { $0 == old ? new : $0 } } }
    }
}

private struct Run {
    var workspace: Workspace
    var tiled: Set<WindowID> = []
    var nextID: WindowID = 1
    var grid: Grid?
    let maximumWindows: Int

    init(_ plan: Plan, maximumWindows: Int, modelsGrid: Bool = false) {
        workspace = plan.emptyWorkspace
        grid = modelsGrid ? Grid(plan.algorithm) : nil
        self.maximumWindows = maximumWindows
    }

    func window(at index: Int) -> WindowID? {
        tiled.isEmpty ? nil : tiled.sorted()[index % tiled.count]
    }

    mutating func apply(_ edit: Edit) {
        switch edit {
        case .insert:
            guard tiled.count < maximumWindows else { return }
            workspace.insert(nextID)
            grid?.insert(nextID)
            tiled.insert(nextID)
            nextID += 1
        case .remove(let index):
            guard let id = window(at: index) else { return }
            workspace.remove(id)
            grid?.remove(id)
            tiled.remove(id)
        case .focus(let index):
            guard let id = window(at: index) else { return }
            workspace.focus(id)
        case .focusToward(let direction, let wrapping):
            workspace.focus(direction, wrapping: wrapping)
        case .move(let direction):
            if let focused = workspace.focused { grid?.move(focused, direction) }
            workspace.move(direction)
        case .swap(let first, let second):
            guard let first = window(at: first), let second = window(at: second) else { return }
            workspace.swap(first, second)
            grid?.swap(first, second)
        case .replace(let index):
            guard let old = window(at: index) else { return }
            workspace.replace(old, with: nextID)
            grid?.replace(old, with: nextID)
            tiled.remove(old)
            tiled.insert(nextID)
            nextID += 1
        case .resize(let delta, let axis):
            workspace.resize(by: CGFloat(delta), along: axis)
        case .balanceSizes:
            workspace.balanceSizes()
        case .toggleFullscreen:
            workspace.toggleFullscreen()
        case .join(let direction):
            workspace.join(direction)
        case .split(let target, let moved, let side):
            guard let target = window(at: target), let moved = window(at: moved) else { return }
            workspace.split(target, with: moved, on: side)
        case .setMode(let mode):
            workspace.setMode(mode)
        case .setOrientation(let orientation):
            workspace.setOrientation(orientation)
        case .flatten:
            workspace.flatten()
            grid = grid.flatMap { Grid(workspace.algorithm, filledWith: $0.fillOrder) }
        case .setAlgorithm(let algorithm):
            let isSwitch = algorithm != workspace.algorithm
            workspace.setAlgorithm(algorithm)
            if isSwitch { grid = grid.flatMap { Grid(algorithm, filledWith: $0.fillOrder) } }
        }
    }
}

private let directions: [Direction] = [.left, .right, .up, .down]
private let expansions: [FixedExpansion] = [.columns, .rows, .accordion]
private let treeAlgorithms: [TilingAlgorithm] = [.dwindle(.tiles), .dwindle(.accordion), .master]

private let displays = [
    CGRect(x: 0, y: 0, width: 1600, height: 900),
    CGRect(x: 1600, y: -300, width: 1080, height: 1920),
    CGRect(x: -1280, y: 120, width: 1280, height: 720),
]

private func pick<Value: Sendable>(_ values: [Value]) -> Generator<Value, some SendableSequenceType> {
    Gen.int(in: values.indices).map { values[$0] }
}

private var templates: Generator<TilingAlgorithm, some SendableSequenceType> {
    zip(Gen.int(in: 1...4), Gen.int(in: 1...4), pick(expansions))
        .map { TilingAlgorithm.fixed(rows: $0, columns: $1, expand: $2) }
}

private var gapSets: Generator<Gaps, some SendableSequenceType> {
    let points = pick([CGFloat(0), 4, 10, 16])
    return zip(points, points, points, points, points, points)
        .map { Gaps(horizontal: $0, vertical: $1, top: $2, bottom: $3, left: $4, right: $5) }
}

private func plans(
    algorithm: Generator<TilingAlgorithm, some SendableSequenceType>, edit: Generator<Edit, some SendableSequenceType>,
    length: ClosedRange<Int> = 0...40
) -> Generator<Plan, some SendableSequenceType> {
    zip(pick(displays), gapSets, Gen.bool, algorithm, edit.array(of: length))
        .map { Plan(bounds: $0, gaps: $1, autoOrientAccordions: $2, algorithm: $3, edits: $4) }
}

private var templateKeepingEdits: Generator<Edit, some SendableSequenceType> {
    let window = Gen.int(in: 0...19)
    return Gen.frequency(
        (8, Gen.always(Edit.insert)),
        (5, window.map { Edit.remove(windowAt: $0) }),
        (2, window.map { Edit.focus(windowAt: $0) }),
        (1, zip(pick(directions), Gen.bool).map { Edit.focusToward($0, wrapping: $1) }),
        (3, pick(directions).map { Edit.move($0) }),
        (2, zip(window, window).map { Edit.swap(windowAt: $0, withWindowAt: $1) }),
        (1, window.map { Edit.replace(windowAt: $0) }),
        (1, zip(Gen.int(in: -600...600), pick([Orientation?.none, .horizontal, .vertical]))
            .map { Edit.resize(by: $0, along: $1) }),
        (1, Gen.always(Edit.balanceSizes)),
        (1, Gen.always(Edit.toggleFullscreen)),
        (1, Gen.always(Edit.flatten)),
        (1, templates.map { Edit.setAlgorithm($0) })
    )
}

private var treeEdits: Generator<Edit, some SendableSequenceType> {
    let window = Gen.int(in: 0...9)
    return Gen.frequency(
        (6, Gen.always(Edit.insert)),
        (3, window.map { Edit.remove(windowAt: $0) }),
        (2, window.map { Edit.focus(windowAt: $0) }),
        (1, zip(pick(directions), Gen.bool).map { Edit.focusToward($0, wrapping: $1) }),
        (2, pick(directions).map { Edit.move($0) }),
        (2, pick(directions).map { Edit.join($0) }),
        (1, zip(window, window).map { Edit.swap(windowAt: $0, withWindowAt: $1) }),
        (2, zip(window, window, pick(directions)).map { Edit.split(windowAt: $0, withWindowAt: $1, on: $2) }),
        (1, window.map { Edit.replace(windowAt: $0) }),
        (1, zip(Gen.int(in: -600...600), pick([Orientation?.none, .horizontal, .vertical]))
            .map { Edit.resize(by: $0, along: $1) }),
        (1, pick([LayoutMode.tiles, .accordion]).map { Edit.setMode($0) }),
        (1, pick([ContainerOrientation.horizontal, .vertical, .auto]).map { Edit.setOrientation($0) }),
        (1, Gen.always(Edit.balanceSizes)),
        (1, Gen.always(Edit.toggleFullscreen))
    )
}

private var columnBuildingEdits: Generator<Edit, some SendableSequenceType> {
    Gen.frequency(
        (5, Gen.always(Edit.insert)),
        (3, Gen.int(in: 0...5).map { Edit.focus(windowAt: $0) }),
        (3, pick(directions).map { Edit.join($0) }),
        (1, pick(directions).map { Edit.move($0) }),
        (1, Gen.int(in: 0...5).map { Edit.remove(windowAt: $0) })
    )
}

private var anyAlgorithm: Generator<TilingAlgorithm, some SendableSequenceType> {
    Gen.frequency((1, templates), (1, pick(treeAlgorithms + [.scrolling])))
}

private var switchingEdits: Generator<Edit, some SendableSequenceType> {
    Gen.frequency(
        (3, treeEdits),
        (1, Gen.always(Edit.flatten)),
        (2, anyAlgorithm.map { Edit.setAlgorithm($0) })
    )
}

private func shape(_ container: Container) -> String {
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

private func allRatios(_ container: Container) -> [Double] {
    container.ratios + container.children.flatMap { node in
        if case .container(let child) = node { allRatios(child) } else { [Double]() }
    }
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

private func sameTree(_ first: Container, _ second: Container) -> Bool {
    let (firstRatios, secondRatios) = (allRatios(first), allRatios(second))
    return shape(first) == shape(second) && firstRatios.count == secondRatios.count
        && zip(firstRatios, secondRatios).allSatisfy { abs($0 - $1) <= 1e-9 }
}

private func consistencyViolation(_ run: Run, _ layout: Layout) -> String? {
    let workspace = run.workspace, windows = workspace.windows
    if windows.sorted() != run.tiled.sorted() {
        return "the tree holds \(windows), the tiled windows are \(run.tiled.sorted())"
    }
    if let focused = workspace.focused {
        if !windows.contains(focused) { return "focused window \(focused) is not in the tree" }
    } else if !windows.isEmpty {
        return "no window is focused among \(windows)"
    }
    if let violation = ratioViolation(workspace.root) { return violation }
    if Set(layout.frames.keys) != run.tiled {
        return "frames for \(layout.frames.keys.sorted()), the tiled windows are \(run.tiled.sorted())"
    }
    if layout.order.sorted() != windows.sorted() { return "stacking order \(layout.order) is not the windows \(windows)" }
    for (id, frame) in layout.frames where frame.isNull || frame.isInfinite || frame.width.isNaN || frame.height.isNaN {
        return "window \(id) has frame \(frame)"
    }
    return nil
}

private func hasAccordion(_ container: Container) -> Bool {
    container.mode == .accordion || container.children.contains {
        if case .container(let child) = $0 { hasAccordion(child) } else { false }
    }
}

private func areaViolation(_ workspace: Workspace, _ layout: Layout) -> String? {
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

private func cellGeometryViolation(_ workspace: Workspace, _ grid: Grid, _ layout: Layout) -> String? {
    guard workspace.fullscreen == nil else { return nil }
    let frames = layout.frames
    for (id, frame) in frames where !(frame.width >= 1 && frame.height >= 1) { return "window \(id) has frame \(frame)" }
    let placed = grid.windows.compactMap { id in grid.cell(of: id).map { (id: id, cell: $0) } }
    for first in placed {
        for second in placed {
            guard let a = frames[first.id], let b = frames[second.id] else { return "a window of the grid has no frame" }
            if first.cell.column < second.cell.column, a.maxX > b.minX + 1 {
                return "window \(first.id) at \(a) is not left of \(second.id) at \(b), a column further right"
            }
            if first.cell.column == second.cell.column, first.cell.row < second.cell.row, a.maxY > b.minY + 1 {
                return "window \(first.id) at \(a) is not above \(second.id) at \(b), a row further down"
            }
        }
    }
    if placed.count == 1, grid.cellCount > 1, frames[placed[0].id] != workspace.tiledLayout().frames[placed[0].id] {
        return "the lone window left its cell for \(frames[placed[0].id]!)"
    }
    return nil
}

private func templateViolation(_ run: Run, _ grid: Grid, _ layout: Layout) -> String? {
    let workspace = run.workspace
    if shape(workspace.root) != grid.shape { return "the tree is \(shape(workspace.root)), the grid should be \(grid.shape)" }
    if !workspace.isFixedTree { return "\(shape(workspace.root)) is not recognized as the template" }
    if let violation = cellGeometryViolation(workspace, grid, layout) { return violation }

    var listed = workspace
    listed.setAlgorithm(.dwindle(.tiles))
    if listed.windows != grid.fillOrder { return "switching away lists \(listed.windows), the grid fills as \(grid.fillOrder)" }

    var visited = workspace
    visited.insert(run.nextID)
    visited.remove(run.nextID)
    if !sameTree(visited.root, workspace.root) {
        return "a window opening and closing left \(shape(visited.root)) \(allRatios(visited.root))"
            + " from \(shape(workspace.root)) \(allRatios(workspace.root))"
    }

    var flattened = workspace
    flattened.flatten()
    let rebuilt = Grid(workspace.algorithm, filledWith: grid.fillOrder)!
    if shape(flattened.root) != rebuilt.shape { return "flatten gave \(shape(flattened.root)), a rebuild is \(rebuilt.shape)" }
    if grid.hasNoHoles, rebuilt != grid { return "flatten moved the windows of a grid without holes to \(rebuilt.shape)" }
    return nil
}

private func emptiedViolation(_ run: Run, _ plan: Plan, isRestored: (_ emptied: Workspace, _ fresh: Workspace) -> Bool) -> String? {
    var emptied = run.workspace
    for id in run.tiled.sorted() { emptied.remove(id) }
    var fresh = plan.emptyWorkspace
    fresh.setAlgorithm(emptied.algorithm)
    return isRestored(emptied, fresh) ? nil : "closing every window left \(shape(emptied.root)), focus \(emptied.focused as Any)"
}

private func hasItsEmptyTree(_ emptied: Workspace, _ fresh: Workspace) -> Bool {
    switch emptied.algorithm {
    case .fixed, .master: emptied.root == fresh.root && emptied.focused == nil && emptied.fullscreen == nil
    case .dwindle, .scrolling: emptied.windows.isEmpty && emptied.focused == nil && emptied.fullscreen == nil
    }
}

private func reservedCellsViolation(_ workspace: Workspace) -> String? {
    guard case .fixed(let rows, let columns, let expand) = workspace.algorithm, workspace.isFixedTree else { return nil }
    let columnCount = workspace.root.children.count, rowCount = workspace.root.container(at: [0]).children.count
    let keepsColumns = expand == .columns ? columnCount >= columns : columnCount == columns
    let keepsRows = expand == .rows ? rowCount >= rows : rowCount == rows
    return keepsColumns && keepsRows ? nil
        : "\(shape(workspace.root)) is taken for a template of \(columns) columns and \(rows) rows expanding by \(expand)"
}

private func dwindleTwin(of run: Run) -> Run {
    let workspace = run.workspace
    var twin = run
    twin.workspace = Workspace(bounds: workspace.bounds, gaps: workspace.gaps, accordionPadding: workspace.accordionPadding,
                               autoOrientAccordions: workspace.autoOrientAccordions, algorithm: .dwindle(.tiles))
    twin.workspace.loneWindowWidth = workspace.loneWindowWidth
    twin.workspace.root = workspace.root
    twin.workspace.focused = workspace.focused
    twin.workspace.isFullscreen = workspace.isFullscreen
    return twin
}

private func keptEditsViolation(from before: Run, to after: Run, _ edit: Edit, _ layout: Layout) -> String? {
    guard !before.workspace.isFixedTree, !before.workspace.windows.isEmpty, !after.workspace.windows.isEmpty else { return nil }
    var twin = dwindleTwin(of: before)
    twin.apply(edit)
    if case .insert = edit, twin.workspace.root != after.workspace.root {
        return "the window opened in \(shape(after.workspace.root)), the focused tile splits to \(shape(twin.workspace.root))"
    }
    return twin.workspace.layout() == layout ? nil
        : "the edit gave \(shape(after.workspace.root)), on a plain tree it gives \(shape(twin.workspace.root))"
}

private func fillOrder(_ workspace: Workspace) -> [WindowID] {
    if case .fixed(_, let reserved, _) = workspace.algorithm, workspace.isFixedTree {
        let cells = workspace.root.children.map { node in
            if case .container(let column) = node { column.children.map(\.windows) } else { [[WindowID]]() }
        }
        return (0..<(cells.first?.count ?? 0)).flatMap { row in cells.prefix(reserved).flatMap { $0[row] } }
            + cells.dropFirst(reserved).flatMap { $0.flatMap { $0 } }
    }
    return workspace.isMasterTree ? workspace.masterOrder : workspace.windows
}

private func freshlyBuiltViolation(_ workspace: Workspace, mode: LayoutMode? = nil) -> String? {
    let ids = fillOrder(workspace)
    let expected: Container
    switch workspace.algorithm {
    case .dwindle(let configured):
        let mode = mode ?? configured
        expected = Container(mode == .accordion && workspace.autoOrientAccordions ? .auto : .horizontal, mode, ids.map(Node.window))
    case .scrolling:
        expected = Container(.horizontal, .tiles, ids.map(Node.window))
    case .fixed, .master:
        var fresh = Workspace(bounds: workspace.bounds, gaps: workspace.gaps, autoOrientAccordions: workspace.autoOrientAccordions,
                              algorithm: workspace.algorithm)
        fresh.stackMode = workspace.stackMode
        fresh.stackOrientation = workspace.stackOrientation
        for id in ids { fresh.insert(id) }
        expected = fresh.root
    }
    return sameTree(workspace.root, expected) ? nil
        : "the tree is \(shape(workspace.root)) \(allRatios(workspace.root)), built afresh it is \(shape(expected)) \(allRatios(expected))"
}

private func switchViolation(from before: Workspace, to after: Workspace, _ edit: Edit) -> String? {
    switch edit {
    case .setAlgorithm(let algorithm):
        if algorithm == before.algorithm { return after == before ? nil : "switching to the same layout changed the workspace" }
        if after.algorithm != algorithm { return "the layout is \(after.algorithm)" }
        var expected = fillOrder(before)
        if case .master = algorithm, let focused = before.focused { expected = [focused] + expected.filter { $0 != focused } }
        if fillOrder(after) != expected { return "the windows fill the layout as \(fillOrder(after)), they were \(expected)" }
        if after.focused != before.focused { return "focus went from \(before.focused as Any) to \(after.focused as Any)" }
        let leavesMaster = if case .dwindle = algorithm { before.isMaster } else { false }
        return freshlyBuiltViolation(after, mode: leavesMaster ? before.stackMode : nil)
    case .flatten:
        if fillOrder(after) != fillOrder(before) {
            return "the windows fill the layout as \(fillOrder(after)), they were \(fillOrder(before))"
        }
        if after.focused != before.focused { return "focus went from \(before.focused as Any) to \(after.focused as Any)" }
        var again = after
        again.flatten()
        if again != after { return "flattening twice gave \(shape(again.root)) after \(shape(after.root))" }
        return freshlyBuiltViolation(after)
    default:
        return nil
    }
}

private func showsAccordions(_ algorithm: TilingAlgorithm) -> Bool {
    switch algorithm {
    case .dwindle(.accordion), .fixed(_, _, .accordion): true
    case .dwindle, .fixed, .scrolling, .master: false
    }
}

private func masterKeepsItsShape(_ built: Workspace, through detour: TilingAlgorithm) -> Bool {
    let masterStaysFirst = built.focused == fillOrder(built).first
    if built.isMaster { return masterStaysFirst && built.stackMode == .tiles && !showsAccordions(detour) }
    return detour != .master || (masterStaysFirst && !hasAccordion(built.root))
}

private func roundTripViolation(_ built: Workspace, through detour: TilingAlgorithm) -> String? {
    guard masterKeepsItsShape(built, through: detour) else { return nil }
    var returned = built
    returned.setAlgorithm(detour)
    returned.setAlgorithm(built.algorithm)
    if returned.root != built.root { return "back from \(detour) the tree is \(shape(returned.root)), it was \(shape(built.root))" }
    return returned.layout() == built.layout() ? nil : "back from \(detour) the frames changed"
}

private func recordFirstViolation(
    in plan: Plan, maximumWindows: Int, modelsGrid: Bool = false,
    emptiedIsRestored: (Workspace, Workspace) -> Bool = { $0 == $1 },
    _ violation: (_ before: Run, _ after: Run, Edit, Layout) -> String?
) {
    var run = Run(plan, maximumWindows: maximumWindows, modelsGrid: modelsGrid)
    for (step, edit) in plan.edits.enumerated() {
        let before = run
        run.apply(edit)
        let layout = run.workspace.layout()
        if let violation = consistencyViolation(run, layout) ?? violation(before, run, edit, layout) {
            Issue.record("After step \(step + 1), \(edit): \(violation)")
            return
        }
    }
    if let violation = emptiedViolation(run, plan, isRestored: emptiedIsRestored) { Issue.record("\(violation)") }
}

struct FixedAndSwitchingPropertyTests {
    @Test func `A fixed grid keeps its template, fills holes row by row and expands as configured`() async {
        await propertyCheck(count: 120, input: plans(algorithm: templates, edit: templateKeepingEdits)) { plan in
            recordFirstViolation(in: plan, maximumWindows: 20, modelsGrid: true) { _, run, _, layout in
                areaViolation(run.workspace, layout) ?? templateViolation(run, run.grid!, layout)
            }
        }
    }

    @Test func `Tree edits on a fixed grid are kept until the workspace empties`() async {
        await propertyCheck(count: 300, input: plans(algorithm: templates, edit: treeEdits)) { plan in
            recordFirstViolation(in: plan, maximumWindows: 10) { before, run, edit, layout in
                areaViolation(run.workspace, layout) ?? reservedCellsViolation(run.workspace)
                    ?? keptEditsViolation(from: before, to: run, edit, layout)
            }
        }
    }

    @Test func `Switching layouts and flattening rebuild the windows in their order and keep the focus`() async {
        await propertyCheck(count: 150, input: plans(algorithm: anyAlgorithm, edit: switchingEdits)) { plan in
            recordFirstViolation(in: plan, maximumWindows: 10, emptiedIsRestored: hasItsEmptyTree) { before, run, edit, _ in
                var flattened = run.workspace
                flattened.flatten()
                return switchViolation(from: before.workspace, to: run.workspace, edit)
                    ?? switchViolation(from: run.workspace, to: flattened, .flatten)
            }
        }
    }

    @Test func `Flattening or switching a tree that is not a fixed grid keeps its windows in tree order`() async {
        let algorithms: [TilingAlgorithm] = [.dwindle(.tiles), .dwindle(.accordion), .scrolling]
        let input = plans(algorithm: pick(algorithms), edit: columnBuildingEdits, length: 0...12)
        await propertyCheck(count: 1000, input: input, pick(algorithms)) { plan, other in
            recordFirstViolation(in: plan, maximumWindows: 6, emptiedIsRestored: hasItsEmptyTree) { _, run, _, _ in
                var flattened = run.workspace, switched = run.workspace
                flattened.flatten()
                switched.setAlgorithm(other)
                let windows = run.workspace.windows
                if flattened.windows != windows { return "flattening \(shape(run.workspace.root)) gave \(shape(flattened.root))" }
                return switched.windows == windows ? nil : "\(shape(run.workspace.root)) switched to \(shape(switched.root))"
            }
        }
    }

    @Test func `Switching to another layout and back restores a freshly built one`() async {
        await propertyCheck(count: 1000, input: plans(algorithm: anyAlgorithm, edit: switchingEdits), anyAlgorithm) { plan, detour in
            var run = Run(plan, maximumWindows: 10)
            for edit in plan.edits { run.apply(edit) }
            run.workspace.flatten()
            if let violation = roundTripViolation(run.workspace, through: detour) { Issue.record("\(violation)") }
        }
    }
}
