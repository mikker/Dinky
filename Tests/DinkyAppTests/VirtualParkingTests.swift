import CoreGraphics
import Testing
@testable import dinky

struct VirtualParkingTests {
    private let window = CGRect(x: 100, y: 80, width: 600, height: 400)

    private func display(_ uuid: String, x: CGFloat = 0, y: CGFloat = 0) -> Display {
        Display(uuid: uuid, id: 1, frame: CGRect(x: x, y: y, width: 1000, height: 800),
                visibleArea: CGRect(x: x, y: y + 24, width: 1000, height: 720), isMain: uuid == "main",
                spaces: [], userSpaces: [], currentSpaceID: 0)
    }

    @Test func prefersNegativeSourceAndAvoidsItsRightNeighbor() throws {
        let left = display("left", x: -1000, y: -200)
        let main = display("main")
        let plan = try #require(VirtualParking.plan(window, source: "left", displays: [main, left]))
        #expect(plan.displayUUID == "left")
        #expect(plan.frame.size == window.size)
        #expect(plan.frame.intersection(left.frame) == CGRect(x: -1000, y: 598, width: 2, height: 2))
        #expect(plan.frame.intersection(main.frame).isEmpty)
        #expect(plan.accepts(plan.frame, displays: [left, main]))
    }

    @Test func stackedDisplaysForceFallbackEvenForOversizedWindows() throws {
        let top = display("top", y: -800)
        let main = display("main")
        let huge = CGRect(x: 0, y: 0, width: 9000, height: 5000)
        let plan = try #require(VirtualParking.plan(huge, source: "top", displays: [top, main]))
        #expect(plan.displayUUID == "main")
        #expect(plan.frame == CGRect(x: 998, y: 798, width: 9000, height: 5000))
        #expect(plan.frame.intersection(top.frame).isEmpty)
    }

    @Test func gapAllowsEdgeContactButNotOnePointOfLeakage() throws {
        let main = display("main")
        let across = display("across", x: 1598, y: 900)
        let plan = try #require(VirtualParking.plan(window, source: "main", displays: [across, main]))
        #expect(plan.frame.maxX == across.frame.minX)
        let closer = display("across", x: 1597, y: 900)
        #expect(!plan.accepts(plan.frame, displays: [main, closer]))
        let alternate = try #require(VirtualParking.plan(window, source: "main", displays: [main, closer]))
        #expect(alternate.frame.maxX == 2)
    }

    @Test func rejectsClampsResizeAndLostAnchor() throws {
        let screens = [display("main")]
        let plan = try #require(VirtualParking.plan(window, source: "main", displays: screens))
        #expect(!plan.accepts(plan.frame.offsetBy(dx: -1, dy: -1), displays: screens))
        #expect(!plan.accepts(plan.frame.offsetBy(dx: 0, dy: 2), displays: screens))
        #expect(!plan.accepts(plan.frame.insetBy(dx: 1, dy: 0), displays: screens))
        #expect(!plan.accepts(plan.frame, displays: []))
    }

    @Test func failsClosedWithoutAnExclusiveCorner() {
        let main = display("main")
        #expect(VirtualParking.plan(window, source: "main", displays: [main, display("mirror")]) == nil)
        #expect(VirtualParking.plan(window, source: "main", displays: []) == nil)
        for invalid in [CGRect.zero, .infinite, .null, CGRect(x: 0, y: 0, width: -10, height: 50)] {
            #expect(VirtualParking.plan(invalid, source: "main", displays: [main]) == nil)
            #expect(VirtualParking.restore(invalid, source: "main", displays: [main]) == nil)
        }
    }

    @Test func restorationTracksSourceThenFallsBackToMain() {
        let main = display("main")
        let moved = display("a", x: -1000, y: -800)
        let screens = [moved, main]
        #expect(VirtualParking.restore(window, source: "main", displays: screens) == window)
        #expect(VirtualParking.restore(window, source: "a", displays: screens) ==
                CGRect(x: -600, y: -456, width: 600, height: 400))
        let oversized = CGRect(x: -1500, y: -1000, width: 2000, height: 1500)
        #expect(VirtualParking.restore(oversized, source: "gone", displays: screens) == main.visibleArea)
        #expect(VirtualParking.restore(window, source: "gone", displays: []) == nil)
    }
}
