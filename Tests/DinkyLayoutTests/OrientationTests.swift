import CoreGraphics
import Testing
@testable import DinkyLayout

/// `auto` orientation, `setOrientation` and accordions turning `auto`.
struct OrientationTests {
    /// h[1 v[2 3]] in 1000x600: the column on the right is 500x600, taller than wide. 3 is focused.
    func column(autoOrientAccordions: Bool = true) -> Workspace {
        var ws = workspace(3)
        ws.autoOrientAccordions = autoOrientAccordions
        return ws
    }

    @Test func `Auto resolves along the longer side`() {
        let c = Container(.auto)
        #expect(c.axis(in: rect(0, 0, 800, 600)) == .horizontal)
        #expect(c.axis(in: rect(0, 0, 600, 800)) == .vertical)
        #expect(c.axis(in: rect(0, 0, 600, 600)) == .horizontal)
    }

    @Test func `Auto tiles follow the workspace shape`() {
        var ws = workspace(2)
        ws.setOrientation(.auto)
        #expect(shape(ws.root) == "*[1 2]")
        #expect(ws.layout().frames[2] == rect(500, 0, 500, 600))
        ws.bounds = rect(0, 0, 600, 1000)
        #expect(ws.layout().frames[2] == rect(0, 500, 600, 500))
        #expect(ws.containerAxis(of: 2) == .vertical)
    }

    @Test func `A new accordion workspace on a tall display runs top to bottom`() {
        let tall = rect(0, 0, 600, 1000)
        var ws = Workspace(bounds: tall, autoOrientAccordions: true, algorithm: .dwindle(.accordion))
        ws.insert(1)
        ws.insert(2)
        #expect(shape(ws.root) == "a*[1 2]")
        #expect(ws.containerAxis(of: 2) == .vertical)
        #expect(ws.layout().frames[2] == rect(0, 30, 600, 970))
        var kept = Workspace(bounds: tall, autoOrientAccordions: false, algorithm: .dwindle(.accordion))
        kept.insert(1)
        #expect(shape(kept.root) == "ah[1]", "without auto orientation the root stays horizontal")
        #expect(shape(Workspace(bounds: tall, autoOrientAccordions: true).root) == "h[]", "tiles are unchanged")
    }

    @Test func `Accordion in a tall column peeks top and bottom`() {
        var ws = column()
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "h[1 a*[2 3]]")
        #expect(ws.layout().frames[2] == rect(500, 0, 500, 570))
        #expect(ws.layout().frames[3] == rect(500, 30, 500, 570))
    }

    @Test func `Resizing past square flips an auto accordion`() {
        var ws = column()
        ws.setMode(.accordion)
        #expect(ws.resize(by: 200) == true)
        #expect(ws.containerAxis(of: 3) == .horizontal)
        #expect(ws.layout().frames[3] == rect(330, 0, 670, 600))
    }

    @Test func `Auto follows the laid out rect when a minimum holds the column back`() {
        var ws = column()
        ws.setMode(.accordion)
        ws.minimumSizes = [1: CGSize(width: 450, height: 0)]
        #expect(ws.resize(by: 200) == true)
        #expect(ws.containerAxis(of: 3) == .vertical)
        #expect(ws.layout().frames[3] == rect(450, 30, 550, 570))
    }

    /// h[1 *[2 3]] with 1 held at 450: the column is laid out 550x600, though its ratio alone would make it 700x600.
    @Test func `Every command sees a held back auto column as vertical`() {
        var ws = column()
        #expect(ws.resize(by: 200, along: .horizontal) == true)
        ws.setOrientation(.auto)
        ws.minimumSizes = [1: CGSize(width: 450, height: 0)]
        #expect(shape(ws.root) == "h[1 *[2 3]]")
        #expect(ws.containerAxis(of: 3) == .vertical)
        #expect(ws.edgeWindow(.up) == 2)
        #expect(ws.resize(by: 50, along: .vertical) == true)
        #expect(ws.layout().frames[3] == rect(450, 250, 550, 350))
        ws.insert(4)
        #expect(shape(ws.root) == "h[1 *[2 h[3 4]]]", "3 is 550x350, so it splits side by side")
    }

    @Test func `Explicit orientation is not changed by layout`() {
        var ws = column(autoOrientAccordions: false)
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "h[1 av[2 3]]")
        ws.resize(by: 200)
        #expect(ws.containerAxis(of: 3) == .vertical)
        #expect(ws.layout().frames[3] == rect(300, 30, 700, 570))
    }

    @Test func `An orientation chosen by command survives the switch to accordion`() {
        var ws = column()
        ws.setOrientation(.vertical)
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "h[1 av[2 3]]")
    }

    @Test func `An orientation chosen by command survives merging into the parent`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        ws.insert(3)
        #expect(shape(ws.root) == "v[h[2 3] 1]")
        ws.setOrientation(.vertical)
        #expect(shape(ws.root) == "v[2 3 1]")
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "av[2 3 1]", "auto would run along the longer side, left to right")
    }

    @Test func `An orientation chosen by command survives a later merge into the parent`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        ws.insert(3)
        ws.insert(4)
        ws.focus(3)
        ws.join(.left)
        ws.setOrientation(.vertical)
        #expect(shape(ws.root) == "v[h[v[2 3] 4] 1]")
        ws.remove(4)
        #expect(shape(ws.root) == "v[2 3 1]")
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "av[2 3 1]")
    }

    @Test func `Mode and orientation together do not merge halfway`() {
        var ws = column()
        ws.setLayout(.accordion, .horizontal)
        #expect(shape(ws.root) == "h[1 ah[2 3]]")
    }

    @Test func `Setting the parents orientation merges into it`() {
        var ws = column()
        ws.setOrientation(.horizontal)
        #expect(shape(ws.root) == "h[1 2 3]")
    }

    @Test func `Neighbours follow the resolved axis`() {
        var ws = column()
        ws.setOrientation(.auto)
        ws.focus(2)
        #expect(ws.neighbor(of: 2, .down) == 3)
        #expect(ws.resize(by: 200, along: .horizontal) == true)
        #expect(ws.neighbor(of: 2, .right) == 3)
        #expect(ws.neighbor(of: 2, .down) == nil)
    }

    @Test func `Neighbours follow the axis an auto container shows inside an accordion`() {
        var ws = workspace(3, algorithm: .dwindle(.accordion))
        ws.join(.left)
        ws.setOrientation(.auto)
        #expect(shape(ws.root) == "ah[1 *[2 3]]")
        #expect(ws.layout().frames[2] == rect(30, 0, 485, 600))
        #expect(ws.layout().frames[3] == rect(515, 0, 485, 600))
        #expect(ws.neighbor(of: 3, .left) == 2)
        #expect(ws.neighbor(of: 3, .up) == nil)
        #expect(ws.neighbor(of: 2, .right) == 3)
        #expect(ws.neighbor(of: 2, .left) == 1)
    }

    @Test func `Neighbours follow the axis a held back auto column shows`() {
        var ws = column()
        #expect(ws.resize(by: 200, along: .horizontal) == true)
        ws.setOrientation(.auto)
        ws.minimumSizes = [1: CGSize(width: 450, height: 0)]
        #expect(ws.containerAxis(of: 3) == .vertical)
        #expect(ws.neighbor(of: 3, .up) == 2)
        #expect(ws.neighbor(of: 3, .left) == 1)
        #expect(ws.neighbor(of: 2, .down) == 3)
        #expect(ws.neighbor(of: 2, .right) == nil)
    }

    @Test func `Neighbours follow the axis of a nested auto container`() {
        var ws = workspace(3, algorithm: .dwindle(.accordion))
        ws.join(.left)
        ws.setLayout(.accordion, .auto)
        ws.insert(4)
        ws.join(.left)
        ws.setOrientation(.auto)
        #expect(shape(ws.root) == "ah[1 a*[2 *[3 4]]]")
        #expect(ws.layout().frames[3] == rect(60, 0, 470, 600))
        #expect(ws.layout().frames[4] == rect(530, 0, 470, 600))
        #expect(ws.neighbor(of: 4, .left) == 3)
        #expect(ws.neighbor(of: 4, .up) == nil)
        #expect(ws.neighbor(of: 3, .right) == 4)
        #expect(ws.neighbor(of: 3, .left) == 2)
        #expect(ws.neighbor(of: 3, .up) == nil)
        #expect(ws.neighbor(of: 2, .left) == 1)
    }

    @Test func `Returning from an auto accordion restores the original tile axis`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        #expect(shape(ws.root) == "v[2 1]")
        let before = ws.layout()
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "a*[2 1]")
        #expect(ws.containerAxis(of: 2) == .horizontal)
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "v[2 1]")
        #expect(ws.layout() == before)
        // Restoring leaves orientation unchosen, so a second round still auto-orients and restores.
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "a*[2 1]")
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "v[2 1]")
    }

    @Test func `Returning from an auto accordion on a tall display restores horizontal tiles`() {
        var ws = workspace(2, bounds: rect(0, 0, 600, 1000))
        ws.autoOrientAccordions = true
        ws.move(.left)
        #expect(shape(ws.root) == "h[2 1]")
        let before = ws.layout()
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "a*[2 1]")
        #expect(ws.containerAxis(of: 2) == .vertical)
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "h[2 1]")
        #expect(ws.layout() == before)
    }

    @Test func `Nested column restores its tile axis after an auto accordion flipped past square`() {
        var ws = column()
        ws.setMode(.accordion)
        #expect(ws.resize(by: 200) == true)
        #expect(ws.containerAxis(of: 3) == .horizontal)
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "h[1 v[2 3]]")
    }

    @Test func `Repeating accordion mode keeps the saved tile axis`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        ws.setMode(.accordion)
        ws.setMode(.accordion)
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "v[2 1]")
    }

    @Test func `Explicit orientation set during an auto accordion wins on return to tiles`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        ws.setMode(.accordion)
        ws.setOrientation(.horizontal)
        #expect(shape(ws.root) == "ah[2 1]")
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "h[2 1]")
        // And the explicit choice is kept on a later switch back to accordion.
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "ah[2 1]")
    }

    @Test func `Explicit auto orientation set during an auto accordion stays auto in tiles`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        ws.setMode(.accordion)
        ws.setOrientation(.auto)
        ws.setMode(.tiles)
        #expect(shape(ws.root) == "*[2 1]")
    }

    @Test func `Explicit mode and orientation leaving an auto accordion uses the requested axis`() {
        var ws = workspace(2)
        ws.autoOrientAccordions = true
        ws.move(.up)
        ws.setMode(.accordion)
        ws.setLayout(.tiles, .horizontal)
        #expect(shape(ws.root) == "h[2 1]")
        ws.setMode(.accordion)
        #expect(shape(ws.root) == "ah[2 1]")
    }
}
