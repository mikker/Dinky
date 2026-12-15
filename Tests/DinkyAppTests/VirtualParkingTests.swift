import CoreGraphics
import Testing
@testable import dinky

struct VirtualParkingTests {
    private let window = CGRect(x: 100, y: 80, width: 600, height: 400)

    private func display(_ uuid: String, x: CGFloat = 0, y: CGFloat = 0,
                         visibleArea: CGRect? = nil) -> Display {
        let frame = CGRect(x: x, y: y, width: 1000, height: 800)
        return Display(uuid: uuid, id: 1, frame: frame,
                       visibleArea: visibleArea ?? CGRect(x: x, y: y + 24, width: 1000, height: 720),
                       isMain: uuid == "main", spaces: [], userSpaces: [], currentSpaceID: 0)
    }

    @Test func prefersNegativeSourceAndAvoidsItsRightNeighbor() throws {
        let left = display("left", x: -1000, y: -200)
        let main = display("main")
        let plan = try #require(VirtualParking.plan(window, source: "left", displays: [main, left]))
        #expect(plan.displayUUID == "left")
        #expect(plan.frame.size == window.size)
        #expect(plan.frame.intersection(left.visibleArea) == CGRect(x: -1000, y: 542, width: 2, height: 2))
        #expect(plan.frame.intersection(main.frame).isEmpty)
        #expect(plan.accepts(plan.frame, displays: [left, main]))
    }

    @Test func stackedDisplaysForceFallbackEvenForOversizedWindows() throws {
        let top = display("top", y: -800)
        let main = display("main")
        let huge = CGRect(x: 0, y: 0, width: 9000, height: 5000)
        let plan = try #require(VirtualParking.plan(huge, source: "top", displays: [top, main]))
        #expect(plan.displayUUID == "main")
        #expect(plan.frame == CGRect(x: 998, y: 742, width: 9000, height: 5000))
        #expect(plan.frame.intersection(top.frame).isEmpty)
    }

    @Test func plansInsideVisibleAreaAcrossDockPositions() throws {
        let bottomDock = display("main", visibleArea: CGRect(x: 0, y: 24, width: 1000, height: 720))
        let autohideDock = display("main", visibleArea: CGRect(x: 0, y: 24, width: 1000, height: 776))
        let rightDock = display("main", visibleArea: CGRect(x: 0, y: 24, width: 920, height: 776))
        let leftDock = display("main", visibleArea: CGRect(x: 80, y: 24, width: 920, height: 776))
        let rightNeighbor = display("right", x: 1000, y: 0)

        let bottomPlan = try #require(VirtualParking.plan(window, source: "main", displays: [bottomDock]))
        #expect(bottomPlan.frame.origin == CGPoint(x: 998, y: 742))
        #expect(bottomPlan.frame.intersection(bottomDock.visibleArea) == CGRect(x: 998, y: 742, width: 2, height: 2))

        let autohidePlan = try #require(VirtualParking.plan(window, source: "main", displays: [autohideDock]))
        #expect(autohidePlan.frame.origin == CGPoint(x: 998, y: 798))
        #expect(autohidePlan.frame.intersection(autohideDock.visibleArea) == CGRect(x: 998, y: 798, width: 2, height: 2))

        let rightDockPlan = try #require(VirtualParking.plan(window, source: "main", displays: [rightDock]))
        #expect(rightDockPlan.frame.origin == CGPoint(x: 918, y: 798))
        #expect(rightDockPlan.frame.intersection(rightDock.visibleArea) == CGRect(x: 918, y: 798, width: 2, height: 2))

        // Right neighbor forces left-edge parking; left Dock shifts visibleArea.minX to 80.
        let leftDockPlan = try #require(VirtualParking.plan(window, source: "main", displays: [leftDock, rightNeighbor]))
        #expect(leftDockPlan.displayUUID == "main")
        #expect(leftDockPlan.frame.origin == CGPoint(x: 82 - window.width, y: 798))
        #expect(leftDockPlan.frame.intersection(leftDock.visibleArea) == CGRect(x: 80, y: 798, width: 2, height: 2))
        #expect(leftDockPlan.accepts(leftDockPlan.frame, displays: [leftDock, rightNeighbor]))
    }

    @Test func acceptsBorderlessExactAndTitlebarYClamping() throws {
        let screens = [display("main")]
        let plan = try #require(VirtualParking.plan(window, source: "main", displays: screens))
        // Borderless: exact readback (0px clamp)
        #expect(plan.accepts(plan.frame, displays: screens))
        // Standard titled window: 32px upward Y-clamp from visibleArea.maxY (744 - 32 = 712)
        let standardClamped = CGRect(x: plan.frame.minX, y: screens[0].visibleArea.maxY - 32,
                                     width: window.width, height: window.height)
        #expect(plan.accepts(standardClamped, displays: screens))
        // Unified toolbar window (Finder/Safari): 52px upward Y-clamp (744 - 52 = 692)
        let toolbarClamped = CGRect(x: plan.frame.minX, y: screens[0].visibleArea.maxY - 52,
                                    width: window.width, height: window.height)
        #expect(plan.accepts(toolbarClamped, displays: screens))
    }

    @Test func rejectsXSnapResizeYOutOfBoundsAndClampedMultiDisplayLeak() throws {
        let main = display("main")
        let screens = [main]
        let plan = try #require(VirtualParking.plan(window, source: "main", displays: screens))
        // AppKit 40px inward X snap
        #expect(!plan.accepts(plan.frame.offsetBy(dx: -40, dy: 0), displays: screens))
        // Above visibleArea.minY
        #expect(!plan.accepts(CGRect(x: plan.frame.minX, y: main.visibleArea.minY - 1,
                                     width: window.width, height: window.height), displays: screens))
        // Multi-display leak introduced only when AppKit clamps Y upward:
        // neighbor ends at y = 720, so unclamped y = 742 clears it, but 52px-clamped y = 692 leaks.
        let neighbor = Display(uuid: "neighbor", id: 2,
                               frame: CGRect(x: 1000, y: 0, width: 1000, height: 720),
                               visibleArea: CGRect(x: 1000, y: 24, width: 1000, height: 696),
                               isMain: false, spaces: [], userSpaces: [], currentSpaceID: 0)
        let multi = [main, neighbor]
        let multiPlan = try #require(VirtualParking.plan(window, source: "main", displays: multi))
        #expect(multiPlan.displayUUID == "main")
        #expect(multiPlan.frame.origin == CGPoint(x: 998, y: 742))
        #expect(multiPlan.accepts(multiPlan.frame, displays: multi))
        let clampedLeak = CGRect(x: multiPlan.frame.minX, y: main.visibleArea.maxY - 52,
                                 width: window.width, height: window.height)
        #expect(!multiPlan.accepts(clampedLeak, displays: multi))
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

    /// Parking only moves a window: its app, or a resize still landing, may give it another size meanwhile.
    /// What must hold is that exactly the corner shows, and nothing on another display.
    @Test func acceptsAnySizeThatStillShowsExactlyTheCorner() throws {
        let main = display("main")
        let plan = try #require(VirtualParking.plan(window, source: "main", displays: [main]))
        for size in [CGSize(width: 1200, height: 400), CGSize(width: 300, height: 200), CGSize(width: 600, height: 402)] {
            #expect(plan.accepts(CGRect(origin: plan.frame.origin, size: size), displays: [main]), "\(size)")
            #expect(plan.accepts(CGRect(x: plan.frame.minX, y: plan.frame.minY - 30, width: size.width,
                                        height: size.height), displays: [main]), "\(size)")
        }
        #expect(!plan.accepts(CGRect(origin: plan.frame.origin, size: CGSize(width: 1, height: 400)), displays: [main]))
        // Parked left of the main display, the window's width decides how much shows: none of it may differ.
        let right = display("right", x: 1000)
        let left = try #require(VirtualParking.plan(window, source: "main", displays: [main, right]))
        #expect(left.frame.maxX == 2)
        #expect(left.accepts(left.frame, displays: [main, right]))
        for width in [window.width + 1, window.width - 1, window.width + 2] {
            #expect(!left.accepts(CGRect(origin: left.frame.origin, size: CGSize(width: width, height: 400)),
                                  displays: [main, right]), "\(width)")
        }
        #expect(left.accepts(CGRect(origin: left.frame.origin, size: CGSize(width: window.width, height: 402)),
                             displays: [main, right]))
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
