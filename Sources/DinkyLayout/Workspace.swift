import CoreGraphics

/// How new windows are placed in a workspace. Dwindle carries the root's layout mode.
public enum TilingAlgorithm: Equatable, Sendable {
    case dwindle(LayoutMode)
    case fixed(rows: Int, columns: Int, expand: FixedExpansion)
    /// A strip of columns wider than the screen, scrolled to the focused one. See Scrolling.swift.
    case scrolling
    /// A master window on one side and a stack of the others beside it. See Master.swift.
    case master
}

public enum FixedExpansion: Equatable, Sendable {
    case rows, columns, accordion
}

/// One workspace's tiling state: the tree, focus, fullscreen and the geometry settings used to lay it out.
public struct Workspace: Equatable, Sendable {
    /// The workspace's visible rect on its display, top-left origin.
    public var bounds: CGRect { didSet { if bounds != oldValue { revealFocused() } } }
    public var gaps: Gaps { didSet { if gaps != oldValue { revealFocused() } } }
    public var accordionPadding: CGFloat { didSet { if accordionPadding != oldValue { revealFocused() } } }
    /// Whether a container switching to accordion follows its longer side (`auto`), unless a `layout` command
    /// chose its orientation.
    public var autoOrientAccordions: Bool
    public private(set) var algorithm: TilingAlgorithm
    /// The tree. The root is always a container, possibly empty.
    public internal(set) var root: Container
    /// The focused window, if any.
    public internal(set) var focused: WindowID?
    /// Whether the focused window is shown fullscreen over the tree. Focusing another window or any layout
    /// command ends it.
    var isFullscreen = false
    /// The window shown fullscreen over the tree, if any.
    public var fullscreen: WindowID? { isFullscreen ? focused : nil }
    /// The share of the width inside the outer gaps a fullscreen window takes, centred. 1 fills the width.
    public var fullscreenWidth = 1.0
    /// A lone window's share, or nil to keep using the fullscreen width.
    public var loneWindowWidth: Double?
    /// Sizes windows refused to go below. Tiles grow to them when their siblings can give the space.
    public var minimumSizes: [WindowID: CGSize] = [:] { didSet { if minimumSizes != oldValue { revealFocused() } } }
    /// Scrolling: the width of a new column, as a share of the width inside the outer gaps.
    public var columnWidth = 0.5
    /// Scrolling: each window's column width, as a share. Every window of a column has its column's width.
    var columnWidths: [WindowID: Double] = [:]
    /// Scrolling: how far the strip is scrolled, in points from its start. The layout clamps it.
    var scrollOffset: CGFloat = 0
    /// Scrolling: the edges of `bounds` with another display beyond them, where a window cannot hang over.
    public var walls: Set<Direction> = [] { didSet { if walls != oldValue { revealFocused() } } }
    /// Master: the master window's share of the width inside the outer gaps while the stack is open.
    public var masterSize = 0.6
    /// Master: the side the master window takes. See `setMasterSide(_:)`.
    public private(set) var masterSide = MasterSide.left
    /// Master: how the stack shows its windows, kept while it is closed.
    var stackMode = LayoutMode.tiles
    /// Master: the stack mode the config asks for. See `setConfiguredStackMode(_:)`.
    var configuredStackMode = LayoutMode.tiles
    var stackOrientation = ContainerOrientation.vertical
    /// The algorithm a `layout` command switched to, kept over the config's. Nil follows the config.
    public var chosenAlgorithm: TilingAlgorithm?

    /// An empty workspace laid out by `algorithm`. A dwindle accordion root with `autoOrientAccordions` starts
    /// `auto`, as a container switched to accordion would, so it runs top to bottom on a tall display.
    public init(bounds: CGRect, gaps: Gaps = .zero, accordionPadding: CGFloat = 30, autoOrientAccordions: Bool = false,
                algorithm: TilingAlgorithm = .dwindle(.tiles)) {
        self.bounds = bounds
        self.gaps = gaps
        self.accordionPadding = accordionPadding
        self.autoOrientAccordions = autoOrientAccordions
        self.algorithm = algorithm
        switch algorithm {
        case .dwindle(let mode):
            root = Container(mode == .accordion && autoOrientAccordions ? .auto : .horizontal, mode)
        case .fixed(let rows, let columns, _):
            precondition(rows > 0 && columns > 0)
            root = Self.fixedRoot(rows: rows, columns: columns)
        case .scrolling, .master:
            root = Container(.horizontal)
        }
    }

    /// All windows in tree order.
    public var windows: [WindowID] { Node.container(root).windows }

    /// Whether the window is tiled here.
    public func contains(_ id: WindowID) -> Bool { root.path(of: id) != nil }

    /// Insert a window and focus it. Fixed workspaces fill empty cells before expanding. If a tree command
    /// has changed the template structure, use the focused-leaf split instead of discarding the edits.
    public mutating func insert(_ id: WindowID) {
        guard !contains(id) else { return }
        if case .fixed(let rows, let columns, _) = algorithm, windows.isEmpty, !isFixedTree {
            root = Self.fixedRoot(rows: rows, columns: columns)
        }
        if case .fixed(_, _, let expansion) = algorithm, insertIntoFixed(id, expand: expansion) {
            return focus(id)
        }
        if isMaster, windows.isEmpty { root = Container(.horizontal) }
        if isMaster, insertIntoMaster(id) { return focus(id) }
        if isScrolling {
            insertColumn(id)
            return focus(id)
        }
        guard let focused, let path = root.path(of: focused) else {
            root.insert(.window(id), at: root.children.count)
            return focus(id)
        }
        let layout = tiledLayout(), leaf = layout.frames[focused] ?? gaps.inset(bounds)
        let axis: Orientation = leaf.width >= leaf.height ? .horizontal : .vertical
        let parentPath = Array(path.dropLast()), index = path.last!
        let joins = axisOfContainer(at: parentPath, in: layout) == axis || root.container(at: parentPath).children.count == 1
        root.modify(at: parentPath) { parent in
            if parent.children.count == 1, parent.orientation != .auto { parent.orientation = ContainerOrientation(axis) }
            if joins || parent.mode == .accordion {
                parent.insert(.window(id), at: index + 1)
            } else {
                parent.replace(at: index, with: .container(Container(ContainerOrientation(axis), .tiles, [.window(focused), .window(id)])))
            }
        }
        focus(id)
    }

    /// Remove a window. Its share goes to its siblings, redundant containers collapse.
    /// If it was focused, focus moves to the window that took its place.
    public mutating func remove(_ id: WindowID) {
        guard let path = root.path(of: id) else { return }
        if case .fixed = algorithm, isFixedTree {
            removeFixedWindow(at: path)
            trimEmptyOverflow()
        } else if isMasterTree {
            removeFromMaster(at: path)
        } else {
            root.modify(at: Array(path.dropLast())) { $0.remove(at: path.last!) }
            normalize()
        }
        if windows.isEmpty, case .fixed(let rows, let columns, _) = algorithm {
            root = Self.fixedRoot(rows: rows, columns: columns)
        }
        if windows.isEmpty, isMaster { root = Container(.horizontal) }
        columnWidths[id] = nil
        if focused == id {
            isFullscreen = false
            focused = nil
            if let next = root.mostRecentWindow ?? windows.first { focus(next) }
        } else {
            revealFocused()
        }
    }

    static var emptyCell: Node { .container(Container(.horizontal)) }

    mutating func removeFixedWindow(at path: [Int]) {
        let cell = Array(path.prefix(2))
        if path.count == 3, case .container(let stack) = root.node(at: cell) {
            root.modify(at: cell) { $0.remove(at: path[2]) }
            if stack.children.count == 2, case .container(let remaining) = root.node(at: cell) {
                root.modify(at: [cell[0]]) { $0.replace(at: cell[1], with: remaining.children[0]) }
            }
        } else {
            root.modify(at: [cell[0]]) { $0.replace(at: cell[1], with: Self.emptyCell) }
        }
    }

    /// Reserved cells stay; trailing rows or columns created by overflow disappear once empty.
    mutating func trimEmptyOverflow() {
        guard case .fixed(let reservedRows, let reservedColumns, let expand) = algorithm else { return }
        switch expand {
        case .columns:
            while root.children.count > reservedColumns, root.children.last!.windows.isEmpty {
                root.remove(at: root.children.count - 1)
            }
        case .rows:
            while root.container(at: [0]).children.count > reservedRows {
                let last = root.container(at: [0]).children.count - 1
                guard root.children.indices.allSatisfy({ root.node(at: [$0, last]).windows.isEmpty }) else { break }
                for column in root.children.indices { root.modify(at: [column]) { $0.remove(at: last) } }
            }
        case .accordion: break
        }
    }

    private static func fixedColumn(rows: Int) -> Node {
        .container(Container(.vertical, .tiles, (0..<rows).map { _ in emptyCell }))
    }

    private static func fixedRoot(rows: Int, columns: Int) -> Container {
        Container(.horizontal, .tiles, (0..<columns).map { _ in fixedColumn(rows: rows) })
    }

    /// Recognize the template in the tree: its reserved columns and rows, and more of them only the way it
    /// expands. A manual tree command may break this shape; it must not be silently undone just because another
    /// window appeared.
    var isFixedTree: Bool {
        guard case .fixed(let rows, let columns, let expand) = algorithm,
              root.orientation == .horizontal, root.mode == .tiles,
              let first = root.children.first, case .container(let firstColumn) = first,
              !firstColumn.children.isEmpty else { return false }
        let (rowCount, columnCount) = (firstColumn.children.count, root.children.count)
        guard expand == .columns ? columnCount >= columns : columnCount == columns,
              expand == .rows ? rowCount >= rows : rowCount == rows else { return false }
        return root.children.allSatisfy { node in
            guard case .container(let column) = node, column.orientation == .vertical,
                  column.mode == .tiles, column.children.count == firstColumn.children.count else { return false }
            return column.children.allSatisfy { cell in
                switch cell {
                case .window: true
                case .container(let c): c.children.isEmpty || (c.mode == .accordion
                    && c.children.allSatisfy { if case .window = $0 { true } else { false } })
                }
            }
        }
    }

    /// Fill the first hole in row-major order, or add a row/column, or stack in the last cell.
    private mutating func insertIntoFixed(_ id: WindowID, expand: FixedExpansion) -> Bool {
        guard isFixedTree else { return false }
        let rows = root.container(at: [0]).children.count
        let columns = root.children.count
        for row in 0..<rows {
            for column in 0..<columns where root.node(at: [column, row]).windows.isEmpty {
                root.modify(at: [column]) { $0.replace(at: row, with: .window(id)) }
                return true
            }
        }
        switch expand {
        case .columns:
            root.insert(Self.fixedColumn(rows: rows), at: columns)
            root.modify(at: [columns]) { $0.replace(at: 0, with: .window(id)) }
        case .rows:
            for column in 0..<columns { root.modify(at: [column]) { $0.insert(Self.emptyCell, at: rows) } }
            root.modify(at: [0]) { $0.replace(at: rows, with: .window(id)) }
        case .accordion:
            let cell = [columns - 1, rows - 1]
            switch root.node(at: cell) {
            case .window(let existing):
                root.modify(at: [cell[0]]) { $0.replace(at: cell[1], with: .container(Container(.horizontal, .accordion, [.window(existing), .window(id)]))) }
            case .container:
                root.modify(at: cell) { $0.insert(.window(id), at: $0.children.count) }
            }
        }
        return true
    }

    private func fixedWindows(reservedColumns: Int) -> [WindowID] {
        let rows = root.container(at: [0]).children.count
        return (0..<rows).flatMap { row in
            root.children.indices.prefix(reservedColumns).flatMap { root.node(at: [$0, row]).windows }
        } + root.children.dropFirst(reservedColumns).flatMap(\.windows)
    }

    /// Switch algorithms. Changing the template deliberately rearranges the existing windows once. Leaving master
    /// for a dwindle tree, the windows keep the stack's mode: they were shown that way, so the switch does not
    /// surprise with the config's.
    public mutating func setAlgorithm(_ new: TilingAlgorithm) {
        guard algorithm != new else { return }
        var ids = orderedWindows
        if case .master = new, !isMaster { ids = takeOverForMaster(ids) }
        let mode: LayoutMode? = if case .dwindle = new, isMaster { stackMode } else { nil }
        algorithm = new
        rebuild(ids, mode: mode)
    }

    /// Move the master to `side`, keeping it, the stack and the stack's mode.
    public mutating func setMasterSide(_ side: MasterSide) {
        guard masterSide != side else { return }
        let ids = orderedWindows
        masterSide = side
        if isMaster { rebuild(ids) }
    }

    /// The windows in the order their layout fills it: a fixed template's row by row with any overflow columns
    /// after it, the master first, else tree order.
    private var orderedWindows: [WindowID] {
        if case .fixed(_, let columns, _) = algorithm, isFixedTree { return fixedWindows(reservedColumns: columns) }
        return isMasterTree ? masterOrder : windows
    }

    /// Lay `ids` out afresh in the configured layout, in order, keeping the focus. A dwindle tree takes `mode`
    /// over the configured one.
    private mutating func rebuild(_ ids: [WindowID], mode: LayoutMode? = nil) {
        switch algorithm {
        case .dwindle(let configured):
            let mode = mode ?? configured
            root = Container(mode == .accordion && autoOrientAccordions ? .auto : .horizontal, mode, ids.map(Node.window))
        case .fixed(let rows, let columns, let expand):
            root = Self.fixedRoot(rows: rows, columns: columns)
            for id in ids { _ = insertIntoFixed(id, expand: expand) }
        case .scrolling:
            root = Container(.horizontal, .tiles, ids.map(Node.window))
            for id in ids { columnWidths[id] = columnWidths[id] ?? columnWidth }
        case .master:
            root = Container(.horizontal)
            for id in ids { _ = insertIntoMaster(id) }
        }
        if let focused { focus(focused) }
    }

    /// Put `new` in `old`'s place, keeping its size, focus and fullscreen: another tab of the same native tab group
    /// became the one shown. Does nothing if `old` is not here or `new` already is.
    public mutating func replace(_ old: WindowID, with new: WindowID) {
        guard let path = root.path(of: old), !contains(new) else { return }
        root.modify(at: Array(path.dropLast())) { $0.replace(at: path.last!, with: .window(new)) }
        if focused == old { focused = new }
        columnWidths[new] = columnWidths.removeValue(forKey: old)
        minimumSizes[old] = nil
    }

    /// Undo every tree edit: the windows go back into the configured layout, in order, with equal ratios.
    public mutating func flatten() {
        isFullscreen = false
        rebuild(orderedWindows)
    }

    /// Focus a window and mark it most recent along its path, so accordions show it on top.
    /// Ends fullscreen unless it is the fullscreen window.
    public mutating func focus(_ id: WindowID) {
        guard let path = root.path(of: id) else { return }
        if focused != id { isFullscreen = false }
        focused = id
        for depth in path.indices {
            root.modify(at: Array(path.prefix(depth))) { $0.active = path[depth] }
        }
        reveal(id)
    }

    /// Focus the neighbour in `direction`. At the edge, `wrapping` focuses the window at the opposite edge
    /// instead. Returns false when there is nothing to focus.
    @discardableResult
    public mutating func focus(_ direction: Direction, wrapping: Bool = false) -> Bool {
        guard let focused,
              let target = neighbor(of: focused, direction) ?? (wrapping ? edgeWindow(direction.opposite) : nil),
              target != focused else { return false }
        focus(target)
        return true
    }

    /// The window snapped to the `side` edge: containers along that axis give their first or last child,
    /// the others their most recently focused one. Adapted from AeroSpace's findLeafWindowRecursive(snappedTo:).
    public func edgeWindow(_ side: Direction) -> WindowID? {
        if case .fixed = algorithm, isFixedTree {
            // A boundary cell may be empty. Find the outermost occupied one instead of descending into a hole.
            let frames = tiledLayout().frames
            let focusedFrame = focused.flatMap { frames[$0] }
            func rank(_ frame: CGRect) -> (CGFloat, CGFloat) {
                let edge: CGFloat = switch side {
                case .left: frame.minX
                case .right: -frame.maxX
                case .up: frame.minY
                case .down: -frame.maxY
                }
                let across = side.orientation == .horizontal
                    ? abs(frame.midY - (focusedFrame?.midY ?? bounds.midY))
                    : abs(frame.midX - (focusedFrame?.midX ?? bounds.midX))
                return (edge, across)
            }
            return frames.keys.min { a, b in
                let first = rank(frames[a]!), second = rank(frames[b]!)
                return first == second ? a < b : first < second
            }
        }
        let layout = tiledLayout()
        var container = root, path: [Int] = []
        while !container.children.isEmpty {
            let index = axisOfContainer(at: path, in: layout) != side.orientation ? container.activeIndex
                : side.isForward ? container.children.count - 1 : 0
            switch container.children[index] {
            case .window(let id): return id
            case .container(let c): (container, path) = (c, path + [index])
            }
        }
        return nil
    }

    /// Give every container in the tree equal ratios.
    public mutating func balanceSizes() {
        isFullscreen = false
        if isMasterTree { balanceMaster() } else { root.balance() }
        for id in columnWidths.keys { columnWidths[id] = columnWidth }
        revealFocused()
    }

    /// The window's parent container, nil if the window is not here.
    public func container(of id: WindowID) -> Container? {
        root.path(of: id).map { root.container(at: Array($0.dropLast())) }
    }

    /// The axis of the window's parent container, `auto` resolved, nil if the window is not here.
    public func containerAxis(of id: WindowID) -> Orientation? {
        root.path(of: id).map { axisOfContainer(at: Array($0.dropLast())) }
    }

    /// The container `layout` commands change for the window, with the axis it runs along now: its parent, or in
    /// a master layout the stack, as it shows or will open. Nil if the window is not here.
    public func layoutContainer(of id: WindowID) -> (container: Container, axis: Orientation)? {
        guard let path = root.path(of: id) else { return nil }
        let containerPath = isMasterTree ? stackPath : Array(path.dropLast())
        guard let containerPath else {
            let stack = Container(stackOrientation, stackMode)
            return (stack, stack.axis(in: gaps.inset(bounds)))
        }
        return (root.container(at: containerPath), axisOfContainer(at: containerPath))
    }

    /// The axis the container at `path` runs along now, `auto` resolved from the rectangle it is laid out in,
    /// so minimum sizes count as they do on screen.
    func axisOfContainer(at path: [Int]) -> Orientation {
        axisOfContainer(at: path, in: tiledLayout())
    }

    /// The axis of the container at `path` in `layout`, for callers asking about several containers at once.
    func axisOfContainer(at path: [Int], in layout: Layout) -> Orientation {
        root.container(at: path).axis(in: rect(at: path, in: layout))
    }

    /// The rectangle the container at `path` is laid out in, gaps and minimum sizes applied.
    func rect(at path: [Int], in layout: Layout) -> CGRect {
        layout.containerRects[path] ?? gaps.inset(bounds)
    }

    /// Set the layout mode of the focused window's parent container. Ratios are kept, so tiles come back as they were.
    public mutating func setMode(_ mode: LayoutMode) { setLayout(mode, nil) }

    /// Set the orientation of the focused window's parent container, and remember that it was chosen.
    public mutating func setOrientation(_ orientation: ContainerOrientation) { setLayout(nil, orientation) }

    /// Set the mode, the orientation or both of the parent container of `window` (the focused one by default),
    /// then tidy the tree once, so the container is not merged into its parent halfway. Focus stays where it is.
    /// With `autoOrientAccordions`, a container becoming an accordion turns `auto` unless a command chose its
    /// orientation, and remembers its previous orientation so switching back to tiles restores it.
    public mutating func setLayout(_ mode: LayoutMode?, _ orientation: ContainerOrientation?, of window: WindowID? = nil) {
        isFullscreen = false
        if isMasterTree { return setStackLayout(mode, orientation) }
        // The strip itself stays a row of columns; a window alone in its column has no container to change.
        guard let window = window ?? focused, let path = root.path(of: window), !(isScrolling && path.count == 1) else { return }
        root.modify(at: Array(path.dropLast())) { c in
            if let mode {
                if mode == .accordion, c.mode != .accordion, orientation == nil, autoOrientAccordions, !c.orientationChosen {
                    c.orientationBeforeAccordion = c.orientation
                    c.orientation = .auto
                } else if mode == .tiles, c.mode == .accordion, let saved = c.orientationBeforeAccordion {
                    c.orientation = saved
                    c.orientationBeforeAccordion = nil
                }
                c.mode = mode
            }
            if let orientation {
                c.orientation = orientation
                c.orientationChosen = true
                c.orientationBeforeAccordion = nil
            }
        }
        normalize()
        if let focused { reveal(focused) }
    }

    /// Toggle fullscreen for the focused window. The tree is not changed.
    public mutating func toggleFullscreen() {
        if focused != nil { isFullscreen.toggle() }
    }

    /// Frames and stacking for every window. A fullscreen window covers the bounds minus outer gaps, narrowed to
    /// `fullscreenWidth` and centred, and comes first; a lone window uses `loneWindowWidth` when set.
    /// Scrolled-out windows are parked where macOS lets them be, see `parked(_:)`.
    public func layout() -> Layout {
        var result = tiledLayout()
        if isScrolling { result.frames = result.frames.mapValues(parked) }
        let whole = gaps.inset(bounds)
        if let fullscreen {
            result.frames[fullscreen] = narrowed(whole, to: fullscreenWidth)
            result.order = [fullscreen] + result.order.filter { $0 != fullscreen }
        } else if result.frames.count == 1, let (id, frame) = result.frames.first, frame.isClose(to: whole, within: 1) {
            // Alone and filling the workspace; a fixed grid's lone window keeps its cell.
            result.frames[id] = narrowed(frame, to: loneWindowWidth ?? fullscreenWidth)
        }
        return result
    }

    /// Keep the window centred within its original frame when narrowing it.
    private func narrowed(_ frame: CGRect, to share: Double) -> CGRect {
        guard share < 1 else { return frame }
        let width = (frame.width * share).rounded()
        return CGRect(x: frame.minX + ((frame.width - width) / 2).rounded(), y: frame.minY, width: width, height: frame.height)
    }

    /// The layout ignoring fullscreen, used for geometry questions.
    func tiledLayout() -> Layout {
        if isScrolling { return stripLayout() }
        var result = Layout()
        root.layout(in: gaps.inset(bounds), gaps: gaps, padding: accordionPadding, minimums: minimumSizes, into: &result)
        return result
    }

    /// Tidy the tree after an edit, and unwrap a root whose only child is a container. A tree still in its fixed
    /// template is left as it is: tidying would drop its reserved empty cells and unwrap its one-cell columns, so an
    /// edit that keeps the shape, such as reorienting an overflow accordion or a `layout` that changes nothing,
    /// would lose the template. A master-shaped tree is left too: tidying would unwrap a stack of one window, or
    /// splice a stack of horizontal tiles into the root row.
    mutating func normalize() {
        if case .fixed = algorithm, isFixedTree { return }
        if isMasterTree { return }
        root.normalize()
        // The strip stays the root even with one column left.
        if !isScrolling, root.children.count == 1, case .container(let only) = root.children[0] { root = only }
    }
}
