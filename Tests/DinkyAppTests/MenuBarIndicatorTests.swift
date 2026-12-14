import AppKit
import DinkyConfig
import Testing
@testable import dinky

struct MenuBarIndicatorTests {
    @Test func currentModeProducesNoBadgeItems() {
        let items = menuBarItems(
            mode: .current,
            count: 5,
            focused: 2,
            visible: [2],
            occupied: [1, 2, 3],
            menuBar: MenuBar()
        )
        #expect(items.isEmpty)
    }

    @Test func nonEmptyModeIncludesOccupiedAndFocusedWithLabels() {
        var menuBar = MenuBar()
        menuBar.workspaces = .nonEmpty
        menuBar.labels = [10: "T"]

        let items = menuBarItems(
            mode: .nonEmpty,
            count: 10,
            focused: 4,
            visible: [1, 4],
            occupied: [1, 3, 10],
            menuBar: menuBar
        )

        #expect(items == [
            MenuBarBadgeItem(number: 1, label: "1", isFocused: false, isVisible: true, isOccupied: true),
            MenuBarBadgeItem(number: 3, label: "3", isFocused: false, isVisible: false, isOccupied: true),
            MenuBarBadgeItem(number: 4, label: "4", isFocused: true, isVisible: true, isOccupied: false),
            MenuBarBadgeItem(number: 10, label: "T", isFocused: false, isVisible: false, isOccupied: true),
        ])
    }

    @Test func allModeIncludesEveryWorkspaceInOrder() {
        var menuBar = MenuBar()
        menuBar.workspaces = .all

        let items = menuBarItems(
            mode: .all,
            count: 3,
            focused: 2,
            visible: [2],
            occupied: [1],
            menuBar: menuBar
        )

        #expect(items.map(\.number) == [1, 2, 3])
        #expect(items[0].isOccupied && !items[0].isFocused)
        #expect(items[1].isFocused && !items[1].isOccupied)
        #expect(!items[2].isOccupied && !items[2].isFocused)
    }

    @Test func workspaceSymbolNamesMatchExpectedLabels() {
        #expect(workspaceSymbolName(for: "1", isFocused: true) == "1.square.fill")
        #expect(workspaceSymbolName(for: "1", isFocused: false) == "1.square")
        #expect(workspaceSymbolName(for: "T", isFocused: true) == "t.square.fill")
        #expect(workspaceSymbolName(for: "T", isFocused: false) == "t.square")
        #expect(workspaceSymbolName(for: "10", isFocused: false) == "10.square")
        #expect(workspaceSymbolName(for: "dev", isFocused: true) == nil)
        #expect(workspaceSymbolName(for: "51", isFocused: false) == nil)
    }

    @Test func badgeImageIsTemplateAndWidensForTroubleIndicator() {
        let items = [
            MenuBarBadgeItem(number: 1, label: "1", isFocused: false, isVisible: false, isOccupied: true),
            MenuBarBadgeItem(number: 10, label: "T", isFocused: true, isVisible: true, isOccupied: true),
        ]
        let normal = renderMenuBarBadges(items: items, trouble: false)
        let warning = renderMenuBarBadges(items: items, trouble: true)

        #expect(normal.isTemplate)
        #expect(warning.isTemplate)
        #expect(normal.size.height == 22)
        #expect(normal.size.width > 40)
        #expect(warning.size.width > normal.size.width)
    }

    private static let mainDisplay = Display(
        uuid: "main", id: 1,
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleArea: CGRect(x: 0, y: 25, width: 1440, height: 875),
        isMain: true,
        spaces: [100], userSpaces: [100], currentSpaceID: 100
    )

    private static let sideDisplay = Display(
        uuid: "side", id: 2,
        frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
        visibleArea: CGRect(x: 1440, y: 25, width: 1920, height: 1055),
        isMain: false,
        spaces: [200], userSpaces: [200], currentSpaceID: 200
    )

    private func makeWindow(id: UInt32, pid: pid_t = 42, app: String = "Editor") -> Window {
        Window(
            identity: .init(id: id, pid: pid, firstSeen: .distantPast),
            appName: app,
            bundleID: nil,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            spaceID: 100,
            isOrderedIn: true,
            isDocument: true,
            isVisible: true
        )
    }

    @Test func virtualWorkspaceOccupancyTracksAdmittedMovedAndForgottenWindows() throws {
        var config = Config()
        config.workspaces = 4
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [Self.mainDisplay], config: config, name: { $0.uuid })

        let w1 = makeWindow(id: 1, app: "Browser")
        let w2 = makeWindow(id: 2, app: "Editor")
        virtual.admit(w1.identity, on: Self.mainDisplay) // workspace 1
        _ = try virtual.show(3)
        virtual.admit(w2.identity, on: Self.mainDisplay) // workspace 3
        _ = try virtual.show(1) // workspace 3 is now hidden/parked

        let occupied = menuBarOccupancy(windows: [w1, w2], virtual: virtual)
        #expect(occupied == [1, 3])
        let items = menuBarItems(mode: .nonEmpty, count: config.workspaces, focused: 1,
                                 visible: Set(virtual.visibleKeys.map(Int.init)),
                                 occupied: occupied, menuBar: MenuBar())
        #expect(items.map(\.number) == [1, 3])

        _ = try virtual.move(w2.identity, to: 4, follow: false)
        #expect(menuBarOccupancy(windows: [w1, w2], virtual: virtual) == [1, 4])

        virtual.forget(w1.identity)
        #expect(menuBarOccupancy(windows: [w1, w2], virtual: virtual) == [4])
        #expect(menuBarOccupancy(windows: [], virtual: virtual).isEmpty)
    }

    @Test func ignoresMinimizedOrderedOutNonNormalAndUnadmittedWindows() throws {
        var config = Config()
        config.workspaces = 3
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [Self.mainDisplay], config: config, name: { $0.uuid })

        var window = makeWindow(id: 1)
        let unadmitted = makeWindow(id: 2)
        virtual.admit(window.identity, on: Self.mainDisplay)
        #expect(menuBarOccupancy(windows: [window, unadmitted], virtual: virtual) == [1])

        window.isMinimized = true
        #expect(menuBarOccupancy(windows: [window], virtual: virtual).isEmpty)
        window.isMinimized = false

        window.isOrderedIn = false
        #expect(menuBarOccupancy(windows: [window], virtual: virtual).isEmpty)
        window.isOrderedIn = true

        window.isVisible = false
        #expect(menuBarOccupancy(windows: [window], virtual: virtual).isEmpty)
        window.isVisible = true

        window.level = 1
        #expect(menuBarOccupancy(windows: [window], virtual: virtual).isEmpty)
        window.level = 0

        window.isDocument = false
        #expect(menuBarOccupancy(windows: [window], virtual: virtual).isEmpty)
    }

    @Test func multiDisplayVisibleKeysMarkSecondaryDisplayVisibleNotFocused() throws {
        let config = try Config.parse("""
        workspaces = 4
        [workspace-to-display]
        2 = 'side'
        """)
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: [Self.mainDisplay, Self.sideDisplay], config: config, name: { $0.uuid })

        let wSide = makeWindow(id: 10)
        virtual.admit(wSide.identity, on: Self.sideDisplay) // workspace 2
        _ = try virtual.show(3) // workspace 3 active on main; workspace 2 remains visible on side

        let focused = virtual.current(on: Self.mainDisplay).map(Int.init)
        let visible = Set(virtual.visibleKeys.map(Int.init))
        let occupied = menuBarOccupancy(windows: [wSide], virtual: virtual)
        let items = menuBarItems(mode: .nonEmpty, count: config.workspaces, focused: focused,
                                 visible: visible, occupied: occupied, menuBar: MenuBar())
        #expect(items == [
            MenuBarBadgeItem(number: 2, label: "2", isFocused: false, isVisible: true, isOccupied: true),
            MenuBarBadgeItem(number: 3, label: "3", isFocused: true, isVisible: true, isOccupied: false),
        ])
    }

    @Test func lastSymbolFitsWhenAFifthBadgeAppears() {
        var menu = MenuBar()
        menu.labels = [10: "T"]
        func image(_ focus: Int) -> NSImage {
            let items = menuBarItems(mode: .nonEmpty, count: 10, focused: focus, visible: [focus],
                                     occupied: [1, 2, 3, 10], menuBar: menu)
            return renderMenuBarBadges(items: items, trouble: false)
        }
        let four = image(3), five = image(4)
        #expect(five.size.width == four.size.width + 23)
        let last = CGRect(x: five.size.width - 23, y: 1, width: 20, height: 20)
        let symbol = centeredRect(for: CGSize(width: 25, height: 24), in: last)
        #expect(symbol.minX >= 0 && symbol.maxX <= five.size.width)
        #expect(symbol.size == CGSize(width: 25, height: 24))
    }
}
