import CoreGraphics
import DinkyPrivate
import Testing
@testable import dinky

struct SpaceDragTargetTests {
    private let frame = CGRect(x: -960, y: -240, width: 800, height: 500)

    @Test func boundedSearchStaysInsideGlobalTitlebarBand() {
        for width: CGFloat in [160, 800, 8000] {
            var window = frame
            window.size.width = width
            let points = SpaceDragTarget.candidates(window)
            #expect((2...14).contains(points.count))
            #expect(points.allSatisfy { SpaceDragTarget.inBand($0, frame: window) })
            #expect(points.contains { $0.x == window.minX + 88 })
            #expect(points.contains { $0.x == window.maxX - 24 })
        }
        for point in [CGPoint(x: -900, y: -228), CGPoint(x: -170, y: -228),
                      CGPoint(x: -600, y: -237), CGPoint(x: -600, y: -210)] {
            #expect(!SpaceDragTarget.inBand(point, frame: frame))
        }
    }

    @Test func onlyVisibleNormalDocuments() {
        var info = DinkyWindowInfo()
        info.exists = true
        info.windowID = 12
        info.pid = 123
        info.frame = frame
        info.isDocument = true
        info.isOrderedIn = true
        info.isVisible = true
        #expect(SpaceDragTarget.eligible(info))
        for key in [\DinkyWindowInfo.exists, \.isDocument, \.isVisible, \.isOrderedIn, \.isMinimized] {
            var invalid = info
            invalid[keyPath: key].toggle()
            #expect(!SpaceDragTarget.eligible(invalid))
        }
        info.level = 1
        #expect(!SpaceDragTarget.eligible(info))
        info.level = 0
        info.frame.size.width = 150
        #expect(!SpaceDragTarget.eligible(info))
    }

    @Test func windowHitIsNotTitlebarEvidence() {
        for point in SpaceDragTarget.candidates(frame) {
            #expect(!SpaceDragTarget.titleSurface(role: "AXWindow", marker: "AXStandardWindow",
                                                  frame: frame, window: frame, point: point, actions: []))
        }
    }

    @Test func titleSurfaceMustCoverTheCandidateAtTheWindowTop() {
        let point = CGPoint(x: frame.maxX - 24, y: frame.minY + 12)
        var bar = frame
        bar.size.height = 36
        func accepts(_ rect: CGRect) -> Bool {
            SpaceDragTarget.titleSurface(role: "AXToolbar", marker: nil, frame: rect, window: frame,
                                         point: point, actions: [])
        }
        #expect(accepts(bar))
        #expect(!accepts(bar.offsetBy(dx: 0, dy: 8)))
        #expect(!accepts(bar.insetBy(dx: 32, dy: 0)))
    }

    @Test func finderToolbarBackgroundOffersOnlyAContextMenu() {
        let window = CGRect(x: 592, y: 490, width: 920, height: 464)
        let toolbar = CGRect(x: 592, y: 490, width: 920, height: 52)
        func accepts(_ role: String, _ actions: [String], marker: String? = nil) -> Bool {
            SpaceDragTarget.titleSurface(role: role, marker: marker, frame: toolbar, window: window,
                                         point: CGPoint(x: 680, y: 502), actions: actions)
        }
        #expect(accepts("AXToolbar", ["AXShowMenu"]))
        #expect(!accepts("AXToolbar", ["AXShowMenu", "AXPress"]))
        #expect(!accepts("AXToolbar", ["AXCustomAction"]))
        #expect(!accepts("AXGroup", ["AXShowMenu"], marker: "AXTitleBar"))
        #expect(!accepts("AXButton", ["AXShowMenu"]))
        #expect(!accepts("AXWindow", ["AXShowMenu"]))
    }

    @Test func onlyBlankTitleSurfaces() {
        func accepts(_ role: String, marker: String? = nil, height: CGFloat = 42, actions: [String] = []) -> Bool {
            var bar = frame
            bar.size.height = height
            return SpaceDragTarget.titleSurface(role: role, marker: marker, frame: bar, window: frame,
                                                point: CGPoint(x: -500, y: -228), actions: actions)
        }
        #expect(accepts("AXToolbar"))
        #expect(accepts("AXGroup", marker: "AXTitleBar"))
        #expect(!accepts("AXWindow", marker: "AXStandardWindow"))
        #expect(!accepts("AXGroup", marker: "AXTitleBar", actions: ["AXPress"]))
        #expect(!accepts("AXToolbar", height: 500))
        #expect(!accepts("AXToolbar", actions: ["AXPress"]))
        for role in ["AXGroup", "AXButton", "AXRadioButton", "AXTabGroup", "AXTab", "AXStaticText",
                     "AXTextField", "AXTextArea", "AXWebArea", "AXUnknown"] {
            #expect(!accepts(role))
        }
    }
}
