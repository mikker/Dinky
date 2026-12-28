import CoreGraphics
import Testing
@testable import DinkyLayout

/// The gutter parked windows show in, either side of the columns.
private let peek = Workspace.peek

/// A scrolling workspace with windows 1...n inserted in order, so n is focused and in view. Its columns go
/// between 0 and 1000, inside the gutters, when it has no gaps or walls.
private func strip(_ n: Int, width: Double = 0.5, gaps: Gaps = .zero, walls: Set<Direction> = []) -> Workspace {
    var ws = Workspace(bounds: rect(-peek, 0, 1000 + 2 * peek, 600), gaps: gaps, algorithm: .scrolling)
    ws.columnWidth = width
    ws.walls = walls
    for id in 0..<n { ws.insert(WindowID(id + 1)) }
    return ws
}

/// Left edges of the windows as the strip lays them out, on screen or not.
private func lefts(_ ws: Workspace) -> [CGFloat] {
    let frames = ws.tiledLayout().frames
    return ws.windows.map { frames[$0]!.minX }
}

struct ScrollingGeometryTests {
    @Test func `A lone column fills the screen`() {
        #expect(strip(1).layout().frames[1] == rect(-peek, 0, 1000 + 2 * peek, 600))
    }

    @Test func `Columns that fit are centred`() {
        let ws = strip(2, width: 0.49)
        #expect(ws.layout().frames[1] == rect(10, 0, 490, 600))
        #expect(ws.layout().frames[2] == rect(500, 0, 490, 600))
    }

    @Test func `Inner and outer gaps match on both sides`() {
        let ws = strip(2, width: 0.49, gaps: Gaps(all: 10))
        #expect(ws.layout().frames[1] == rect(15, 10, 480, 580))
        #expect(ws.layout().frames[2] == rect(505, 10, 480, 580))
    }

    @Test func `A new column opens right of the focused one and scrolls into view`() {
        var ws = strip(3)
        #expect(lefts(ws) == [-475, 25, 525], "the last column reaches into the empty gutter")
        ws.focus(1)
        ws.insert(4)
        #expect(ws.windows == [1, 4, 2, 3])
        #expect(lefts(ws) == [-25, 475, 975, 1475])
    }

    @Test func `Focusing scrolls as little as shows the column`() {
        var ws = strip(4)
        #expect(lefts(ws) == [-975, -475, 25, 525])
        ws.focus(.left)
        #expect(lefts(ws) == [-975, -475, 25, 525], "already in view")
        ws.focus(.left)
        #expect(lefts(ws) == [-500, 0, 500, 1000])
        ws.focus(.right)
        #expect(lefts(ws) == [-500, 0, 500, 1000], "already in view")
    }

    @Test func `Scrolled out windows hang off the edge with a sliver showing`() {
        var ws = strip(4)
        ws.focus(2)
        let frames = ws.layout().frames
        #expect(frames[1]!.maxX == 0, "peek showing, in the left gutter")
        #expect(frames[2]!.minX == 0)
        #expect(frames[4]!.minX == 1000, "peek showing, in the right gutter")
    }

    @Test func `Closing a column left of the focused one keeps the focused one in view`() {
        var ws = strip(4)
        ws.focus(2)
        #expect(lefts(ws) == [-500, 0, 500, 1000])
        ws.remove(1)
        #expect(ws.focused == 2)
        #expect(lefts(ws) == [-25, 475, 975], "the first column reaches into the empty gutter")
        #expect(ws.isInView(2))
    }

    @Test func `A column split into columns by a layout command keeps the focused one in view`() {
        var ws = strip(3)
        ws.join(.left)
        #expect(lefts(ws) == [0, 500, 500])
        ws.setOrientation(.horizontal)
        #expect(shape(ws.root) == "h[1 2 3]")
        #expect(lefts(ws) == [-475, 25, 525])
        #expect(ws.isInView(3))
    }

    @Test func `Columns keep an inner gap from the slivers`() {
        var ws = strip(4, gaps: Gaps(all: 10))
        ws.focus(2)
        let frames = ws.layout().frames
        #expect(frames[1]!.maxX == 0)
        #expect(frames[2]!.minX == 10)
        #expect(frames[3]!.maxX == 990)
        #expect(frames[4]!.minX == 1000)
    }

    @Test func `The columns in view stay a gap from their neighbours, slack or not`() {
        var ws = strip(3, width: 0.49, gaps: Gaps(all: 10))
        var frames = ws.layout().frames
        #expect(frames[1]!.maxX == 40, "the slack widens the sliver")
        #expect(frames[2]!.minX == 50)
        #expect(frames[3]!.maxX == 1015, "the end column reaches the outer gap")
        ws.focus(1)
        frames = ws.layout().frames
        #expect(frames[1]!.minX == -15)
        #expect(frames[3]!.minX - frames[2]!.maxX == 10)
    }

    @Test func `At a wall scrolled out windows stay on screen behind the ones in view`() {
        var ws = strip(4, walls: [.left, .right])
        ws.focus(2)
        let layout = ws.layout()
        #expect(layout.frames[2]!.minX == -peek, "no gutter at a wall")
        #expect(layout.frames[1]!.minX == -peek)
        #expect(layout.frames[4]!.minX == 500)
        #expect(layout.order == [2, 3, 1, 4])
    }

    @Test func `Partly visible columns stay where the strip puts them`() {
        var ws = strip(3, width: 0.4)
        ws.focus(1)
        #expect(ws.layout().frames[3]!.minX == 775)
        #expect(!ws.isInView(3))
        #expect(ws.isInView(2))
    }

    @Test func `A column grows to its windows minimum width`() {
        var ws = strip(2)
        ws.minimumSizes[1] = CGSize(width: 700, height: 0)
        ws.focus(1)
        #expect(ws.layout().frames[1]!.width == 700)
        #expect(lefts(ws) == [-25, 675])
    }

    @Test func `Closing the last column scrolls back`() {
        var ws = strip(3)
        ws.remove(3)
        #expect(ws.focused == 2)
        #expect(lefts(ws) == [0, 500])
    }

    @Test func `A tab replacing a wide window leaves the focused column in view`() {
        var ws = strip(4)
        ws.minimumSizes[1] = CGSize(width: 700, height: 0)
        ws.focus(2)
        #expect(lefts(ws) == [-700, 0, 500, 1000])
        ws.replace(1, with: 9)
        #expect(lefts(ws) == [-500, 0, 500, 1000])
        #expect(ws.isInView(2))
    }

    @Test(arguments: [CGSize?.none, CGSize(width: 600, height: 0)])
    func `A tab replacing the focused window keeps its column's width and place`(minimum: CGSize?) {
        var ws = strip(3)
        #expect(ws.resize(by: 300) == true)
        if let minimum { ws.minimumSizes[3] = minimum }
        #expect(lefts(ws) == [-775, -275, 225])
        ws.replace(3, with: 9)
        #expect(ws.windows == [1, 2, 9])
        #expect(lefts(ws) == [-775, -275, 225])
        #expect(ws.tiledLayout().frames[9]!.width == 800)
        #expect(ws.isInView(9))
    }

    @Test func `A focused column growing to its minimum width stays in view`() {
        var ws = strip(3)
        ws.minimumSizes[3] = CGSize(width: 700, height: 0)
        #expect(lefts(ws) == [-675, -175, 325])
        #expect(ws.isInView(3))
    }

    @Test func `A narrower display keeps the focused column in view`() {
        var ws = strip(5)
        ws.focus(2)
        #expect(lefts(ws) == [-500, 0, 500, 1000, 1500])
        ws.bounds = rect(-peek, 0, 600 + 2 * peek, 600)
        #expect(lefts(ws) == [-300, 0, 300, 600, 900])
        #expect(ws.isInView(2))
    }

    @Test func `Narrower gaps keep the focused column in view`() {
        var ws = strip(4, gaps: Gaps(all: 40))
        ws.gaps = .zero
        #expect(lefts(ws) == [-975, -475, 25, 525])
        #expect(ws.isInView(4))
    }

    @Test func `Wider accordion peeks keep the focused column in view`() {
        var ws = strip(3)
        ws.join(.left)
        ws.setLayout(.accordion, .horizontal)
        ws.minimumSizes[2] = CGSize(width: 480, height: 0)
        #expect(shape(ws.root) == "h[1 ah[2 3]]")
        ws.accordionPadding = 200
        #expect(ws.tiledLayout().frames[3] == rect(545, 0, 480, 600))
        #expect(ws.isInView(3))
    }

    @Test func `A display appearing beside this one keeps the focused column in view`() {
        var ws = strip(3)
        ws.walls = [.right]
        #expect(ws.isInView(3))
        #expect(ws.layout().frames[3] == ws.tiledLayout().frames[3], "in view, so not parked at the wall")
    }

    @Test func `Unchanged geometry properties do not scroll the strip`() {
        var ws = strip(4)
        ws.focus(1)
        ws.scrollOffset = 975
        #expect(!ws.isInView(1))

        let current = ws
        ws.bounds = current.bounds
        #expect(ws.scrollOffset == 975, "bounds")
        ws.gaps = current.gaps
        #expect(ws.scrollOffset == 975, "gaps")
        ws.accordionPadding = current.accordionPadding
        #expect(ws.scrollOffset == 975, "accordionPadding")
        ws.minimumSizes = current.minimumSizes
        ws.minimumSizes[1] = nil
        #expect(ws.scrollOffset == 975, "minimumSizes")
        ws.walls = current.walls
        #expect(ws.scrollOffset == 975, "walls")
    }

    @Test func `The strip stays the root with one column left`() {
        var ws = strip(2)
        ws.join(.left)
        #expect(shape(ws.root) == "h[v[1 2]]")
        #expect(ws.layout().frames[1] == rect(-peek, 0, 1000 + 2 * peek, 300))
    }
}

struct ScrollingStackingTests {
    /// The joined column and right-hand display from #84. The focused first column does not overlap anything;
    /// both halves of the next column must stay above the two columns parked against the right edge.
    private func joinedColumnLayout() -> Layout {
        var ws = Workspace(bounds: rect(64, 30, 2944, 1662), gaps: Gaps(all: 24), algorithm: .scrolling)
        ws.columnWidth = 0.49
        ws.walls = [.right]
        ws.insert(94)
        ws.insert(6063)
        ws.insert(6172)
        ws.join(.left)
        ws.insert(6286)
        ws.insert(5161)
        ws.focus(94)
        return ws.layout()
    }

    @Test func `Both windows in a joined column rise above parked columns`() {
        let layout = joinedColumnLayout()
        #expect(layout.order == [94, 6172, 6063, 6286, 5161])
        #expect(layout.frames[6063] == rect(1513, 54, 1389, 795))
        #expect(layout.frames[6172] == rect(1513, 873, 1389, 795))
        #expect(layout.raises(current: [6286, 6172, 5161, 94, 6063]) == [6063, 6172])
    }

    @Test(arguments: [WindowID(6063), 6172])
    func `One raised half does not leave the other behind parked columns`(raised: WindowID) {
        let layout = joinedColumnLayout()
        let covered: WindowID = raised == 6063 ? 6172 : 6063
        var current: [WindowID] = [94, raised, 6286, 5161, covered]
        let raises = layout.raises(current: current)
        #expect(raises.contains(covered))
        for id in raises {
            current.removeAll { $0 == id }
            current.insert(id, at: 0)
        }
        for visible: WindowID in [6063, 6172] {
            for parked: WindowID in [6286, 5161] {
                #expect(current.firstIndex(of: visible)! < current.firstIndex(of: parked)!)
            }
        }
        #expect(layout.raises(current: current).isEmpty, "a repaired stack needs no more raises")
    }

    @Test func `Correct joined columns do not raise just to reorder parked windows`() {
        let layout = joinedColumnLayout()
        #expect(layout.raises(current: [94, 6063, 6172, 5161, 6286]).isEmpty)
    }

    private func leftWallStrip() -> Workspace {
        var ws = Workspace(bounds: rect(0, 30, 1024, 681), gaps: Gaps(all: 8), algorithm: .scrolling)
        ws.columnWidth = 0.29
        ws.walls = [.left]
        for id: WindowID in 1...4 { ws.insert(id) }
        ws.focus(1); ws.resize(by: 420)
        ws.focus(2); ws.resize(by: 10)
        ws.focus(3); ws.resize(by: 222)
        ws.focus(4); ws.resize(by: 360)
        ws.focus(2)
        return ws
    }

    @Test func `A column parked at a left wall stays behind visible columns to the right`() {
        let layout = leftWallStrip().layout()
        #expect(layout.frames[1] == rect(0, 38, 702, 665))
        #expect(layout.frames[2] == rect(12, 38, 288, 665))
        #expect(layout.frames[3] == rect(308, 38, 500, 665))
        #expect(layout.frames[4] == rect(816, 38, 642, 665))
        #expect(layout.order == [2, 3, 4, 1])
        #expect(layout.raises(current: [2, 3, 4, 1]).isEmpty)
        #expect(layout.raises(current: [2, 1, 3, 4]) == [3, 2])
        #expect(layout.raises(current: [2, 3, 1, 4]).isEmpty)
        #expect(layout.raises(current: [3, 4, 1, 2]) == [2])
    }

    @Test func `A column parked at a left wall stays behind stacked and accordion columns to the right`() {
        var ws = leftWallStrip()
        ws.focus(4)
        ws.join(.left)
        ws.focus(2)

        let stacked = ws.layout()
        #expect(stacked.order == [2, 4, 3, 1])
        #expect(stacked.raises(current: [2, 1, 4, 3]) == [3, 4, 2])

        ws.focus(4)
        ws.setMode(.accordion)
        ws.focus(2)
        let accordion = ws.layout()
        #expect(accordion.order == [2, 4, 3, 1])
        #expect(accordion.raises(current: [2, 1, 4, 3]) == [3, 4, 2])
    }

    @Test func `Fullscreen keeps the focused window first while parked columns stay behind visible ones`() {
        var ws = leftWallStrip()
        ws.toggleFullscreen()

        let layout = ws.layout()
        #expect(layout.order == [2, 3, 4, 1])
        #expect(layout.frames[2] == rect(8, 38, 1008, 665))
    }

    @Test func `A focused column clamped by a wall stays ahead of an unparked sliver`() {
        var ws = Workspace(
            bounds: rect(0, 0, 1000, 600),
            gaps: Gaps(horizontal: 0, vertical: 0, top: 0, bottom: 0, left: 30, right: 0),
            algorithm: .scrolling
        )
        ws.columnWidth = 0.4
        ws.walls = [.right]
        ws.insert(1)
        ws.insert(2)
        ws.minimumSizes[2] = CGSize(width: 980, height: 0)

        let single = ws.layout()
        #expect(single.frames[1] == rect(-363, 0, 388, 600))
        #expect(single.frames[2] == rect(20, 0, 980, 600))
        #expect(single.order == [2, 1])

        ws.insert(3)
        ws.join(.left)
        ws.focus(2)
        let stacked = ws.layout()
        #expect(shape(ws.root) == "h[1 v[2 3]]")
        #expect(stacked.frames[1] == rect(-363, 0, 388, 600))
        #expect(stacked.frames[2] == rect(20, 0, 980, 300))
        #expect(stacked.frames[3] == rect(20, 300, 980, 300))
        #expect(stacked.order == [2, 3, 1])
        #expect(stacked.raises(current: [2, 1, 3]) == [3, 2])
    }

    @Test func `A horizontal accordion straddling a wall keeps its active window on top`() {
        var ws = Workspace(bounds: rect(0, 0, 1000, 600), gaps: .zero, algorithm: .scrolling)
        ws.walls = [.left, .right]
        ws.insert(1)
        ws.insert(2)
        ws.insert(3)
        ws.join(.left)
        ws.setLayout(.accordion, .horizontal)
        ws.focus(1); ws.resize(by: -100)
        ws.focus(3); ws.resize(by: 120)
        ws.focus(1)

        let layout = ws.layout()
        #expect(shape(ws.root) == "h[1 ah[2 3]]")
        #expect(layout.frames[2] == rect(400, 0, 590, 600))
        #expect(layout.frames[3] == rect(410, 0, 590, 600))
        #expect(layout.order == [1, 3, 2])
    }

    @Test func `A horizontal accordion with a scrolled-off active window stays behind a partly visible column`() {
        var ws = Workspace(bounds: rect(0, 0, 1000, 600), gaps: .zero, algorithm: .scrolling)
        ws.walls = [.left, .right]
        ws.insert(1)
        ws.insert(2)
        ws.join(.left)
        ws.setLayout(.accordion, .horizontal)
        ws.insert(3)
        ws.insert(4)
        ws.focus(1); ws.resize(by: 100)
        ws.focus(3); ws.resize(by: -120)
        ws.focus(4); ws.resize(by: 100)
        ws.focus(3)
        ws.minimumSizes[4] = CGSize(width: 700, height: 0)

        let layout = ws.layout()
        #expect(shape(ws.root) == "h[ah[1 2] 3 4]")
        #expect(layout.frames[1] == rect(0, 0, 570, 600))
        #expect(layout.frames[2] == rect(0, 0, 570, 600))
        #expect(layout.frames[3] == rect(20, 0, 380, 600))
        #expect(layout.frames[4] == rect(300, 0, 700, 600))
        #expect(layout.order == [3, 4, 1, 2])
        #expect(layout.raises(current: [3, 4, 1, 2]).isEmpty)
        #expect(layout.raises(current: [1, 2, 3, 4]) == [4, 3])
    }

    @Test func `A partly visible column clamped by a wall stays ahead of a scrolled-off column at the opposite wall`() {
        var ws = Workspace(bounds: rect(0, 0, 1000, 600), gaps: .zero, algorithm: .scrolling)
        ws.walls = [.left, .right]
        ws.insert(1)
        ws.insert(2)
        ws.insert(3)
        ws.focus(1); ws.resize(by: 300)
        ws.focus(2); ws.resize(by: -100)
        ws.focus(3); ws.resize(by: 200)
        ws.focus(2)

        let layout = ws.layout()
        #expect(layout.frames[1] == rect(0, 0, 800, 600))
        #expect(layout.frames[2] == rect(0, 0, 400, 600))
        #expect(layout.frames[3] == rect(300, 0, 700, 600))
        #expect(layout.order == [2, 3, 1])
        #expect(layout.raises(current: [2, 3, 1]).isEmpty)
        #expect(layout.raises(current: [1, 2, 3]) == [3, 2])
    }
}

struct ScrollingCommandTests {
    @Test func `Move swaps a lone window's column with its neighbour, width and all`() {
        var ws = strip(3)
        ws.focus(1)
        #expect(ws.resize(by: 100) == true)
        #expect(ws.move(.right) == true)
        #expect(ws.windows == [2, 1, 3])
        var frames = ws.tiledLayout().frames
        #expect(frames[1]!.width == 600)
        #expect(frames[2]!.width == 500)
        #expect(ws.move(.left) == true)
        #expect(ws.windows == [1, 2, 3])
        frames = ws.tiledLayout().frames
        #expect(frames[1]!.width == 600)
        #expect(frames[2]!.width == 500)
        var single = strip(1)
        #expect(single.move(.right) == false)
    }

    @Test func `Move left or right takes a window out of a shared column`() {
        var ws = strip(3)
        ws.focus(2)
        ws.join(.left)
        #expect(shape(ws.root) == "h[v[1 2] 3]")
        #expect(ws.move(.right) == true)
        #expect(shape(ws.root) == "h[1 2 3]")
        ws.join(.left)
        #expect(ws.move(.left) == true)
        #expect(shape(ws.root) == "h[2 1 3]")
    }

    @Test func `Move up and down stay within the column`() {
        var ws = strip(2)
        ws.join(.left)
        #expect(ws.move(.up) == true)
        #expect(shape(ws.root) == "h[v[2 1]]")
        #expect(ws.move(.up) == false)
        #expect(shape(ws.root) == "h[v[2 1]]")
        var lone = strip(2)
        #expect(lone.move(.down) == false)
    }

    @Test func `Join takes the width of the column it joins`() {
        var ws = strip(3)
        ws.focus(3)
        #expect(ws.resize(by: 200) == true)
        ws.focus(2)
        #expect(ws.join(.right) == true)
        #expect(shape(ws.root) == "h[1 v[2 3]]")
        #expect(ws.tiledLayout().frames[2]!.width == 700)
    }

    @Test func `Join from deep in a column goes into the neighbouring column`() {
        var ws = strip(5)
        let nested = Container(.horizontal, .tiles, [.window(3), .window(4)])
        ws.root = Container(.horizontal, .tiles, [.window(1), .container(Container(.vertical, .tiles, [.window(2), .container(nested)])), .window(5)])
        ws.columnWidths[1] = 0.3
        ws.focus(4)
        #expect(ws.join(.left) == true)
        #expect(shape(ws.root) == "h[v[1 4] v[2 3] 5]")
        #expect(ws.tiledLayout().frames[4]!.width == 300, "the width of the column it joined")
    }

    @Test func `Swap trades two columns, each place keeping its width`() {
        var ws = strip(3)
        ws.focus(1)
        #expect(ws.resize(by: 100) == true)
        #expect(ws.swap(1, 3) == true)
        #expect(ws.windows == [3, 2, 1])
        #expect(ws.focused == 1)
        let frames = ws.tiledLayout().frames
        #expect(frames[3]!.width == 600)
        #expect(frames[1]!.width == 500)
    }

    @Test func `Swap with a stacked column keeps both columns' widths`() {
        var ws = strip(3)
        ws.join(.left)
        #expect(ws.resize(by: 100) == true)
        #expect(ws.swap(1, 2) == true)
        #expect(shape(ws.root) == "h[2 v[1 3]]")
        var frames = ws.tiledLayout().frames
        #expect(frames[2]!.width == 500)
        #expect(frames[1]!.width == 600)
        #expect(frames[3]!.width == 600)
        #expect(ws.swap(1, 3) == true)
        #expect(shape(ws.root) == "h[2 v[3 1]]")
        #expect(ws.tiledLayout().frames[3]!.width == 600)
        ws.remove(3)
        frames = ws.tiledLayout().frames
        #expect(frames[2]!.width == 500)
        #expect(frames[1]!.width == 600)
    }

    @Test func `Resizing width changes the column, height the stack`() {
        var ws = strip(2)
        #expect(ws.resize(by: 100, along: .horizontal) == true)
        #expect(ws.tiledLayout().frames[2]!.width == 600)
        #expect(ws.resize(by: 100, along: .vertical) == false, "a lone window has no stack")
        ws.join(.left)
        #expect(ws.resize(by: 60, along: .vertical) == true)
        #expect(ws.tiledLayout().frames[2]!.height == 360)
    }

    @Test func `A lone column cannot be resized out of sight`() {
        var ws = strip(1)
        #expect(ws.resize(by: 100) == false)
        ws.insert(2)
        #expect(ws.tiledLayout().frames[1]!.width == 500)
    }

    @Test func `Dragging an edge sets the column width`() {
        var ws = strip(2)
        #expect(ws.resize(2, to: CGSize(width: 400, height: 600), moving: [.left]) == true)
        #expect(ws.tiledLayout().frames[2]!.width == 400)
    }

    @Test func `Dragging an edge where the gaps leave the strip no width keeps the frames finite`() {
        var ws = Workspace(bounds: rect(0, 0, 60, 600), gaps: Gaps(horizontal: 0, vertical: 0, top: 0, bottom: 0, left: 30, right: 30),
                           algorithm: .scrolling)
        ws.insert(1)
        ws.insert(2)
        ws.minimumSizes[1] = CGSize(width: 150, height: 0)
        #expect(ws.tiledLayout().frames[1]!.width == 150)
        #expect(ws.resize(1, to: CGSize(width: 0, height: 600), moving: [.right]) == false)
        #expect(ws.layout().frames.values.allSatisfy { $0.minX.isFinite && $0.width.isFinite })
    }

    @Test func `Resizing a column where the gaps leave the strip no width keeps the frames finite`() {
        var ws = Workspace(bounds: rect(0, 0, 60, 600), gaps: Gaps(horizontal: 0, vertical: 0, top: 0, bottom: 0, left: 30, right: 30),
                           algorithm: .scrolling)
        ws.insert(1)
        ws.insert(2)
        #expect(ws.resize(by: 0, along: .horizontal) == false)
        #expect(ws.resize(by: 100, along: .horizontal) == false)
        #expect(ws.layout().frames.values.allSatisfy { $0.minX.isFinite && $0.width.isFinite })
    }

    @Test func `Balance resets every column to the default width`() {
        var ws = strip(2)
        ws.resize(by: 200)
        ws.balanceSizes()
        #expect(lefts(ws) == [0, 500])
    }

    @Test func `Flatten gives every window a column of its own`() {
        var ws = strip(3)
        ws.join(.left)
        ws.flatten()
        #expect(shape(ws.root) == "h[1 2 3]")
    }

    @Test func `Flatten keeps columns of equal height in order`() {
        var ws = strip(4)
        ws.join(.left)
        ws.focus(2)
        ws.join(.left)
        #expect(shape(ws.root) == "h[v[1 2] v[3 4]]")
        ws.flatten()
        #expect(shape(ws.root) == "h[1 2 3 4]")
    }

    @Test func `Layout commands leave the strip alone`() {
        var ws = strip(2)
        ws.setMode(.accordion)
        ws.setOrientation(.vertical)
        #expect(shape(ws.root) == "h[1 2]")
        ws.join(.left)
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "h[av[1 2]]")
    }

    @Test func `Switching to scrolling keeps the windows in order`() {
        var ws = workspace(3)
        ws.columnWidth = 0.5
        ws.setAlgorithm(.scrolling)
        #expect(shape(ws.root) == "h[1 2 3]")
        #expect(lefts(ws) == [-425, 50, 525], "columns 475 wide between the gutters")
    }
}
