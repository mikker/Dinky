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

    @Test func offscreenWindowsKeepTheirBadgeAcrossSwitchesAndRenumbering() {
        var window = Window(identity: .init(id: 1, pid: 42, firstSeen: .distantPast),
                            appName: "Editor", bundleID: nil, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                            spaceID: 31, isOrderedIn: true, isDocument: true, isVisible: true)
        let binding: [Int: UInt64] = [3: 31, 4: 47]
        #expect(menuBarOccupancy(windows: [window], binding: binding) == [3])
        window.isVisible = false
        #expect(!window.isNormal)
        let occupied = menuBarOccupancy(windows: [window], binding: binding)
        let items = menuBarItems(mode: .nonEmpty, count: 4, focused: 4, visible: [4],
                                 occupied: occupied, menuBar: MenuBar())
        #expect(items.map(\.number) == [3, 4])
        window.isDocument = false
        #expect(menuBarOccupancy(windows: [window], binding: [2: 31]) == [2])
        window.spaceID = 47
        #expect(menuBarOccupancy(windows: [window], binding: binding) == [4])
        #expect(menuBarOccupancy(windows: [], binding: binding).isEmpty)
    }

    @Test func ignoresOrderedOutMinimizedAndUnassignedWindows() {
        var window = Window(identity: .init(id: 1, pid: 42, firstSeen: .distantPast),
                            appName: "Editor", bundleID: nil, spaceID: 31, isDocument: true)
        let binding: [Int: UInt64] = [3: 31]
        #expect(menuBarOccupancy(windows: [window], binding: binding).isEmpty)
        window.isOrderedIn = true
        window.isMinimized = true
        #expect(menuBarOccupancy(windows: [window], binding: binding).isEmpty)
        window.isMinimized = false
        window.spaceID = 0
        #expect(menuBarOccupancy(windows: [window], binding: binding).isEmpty)
        window.spaceID = 31
        window.level = 1
        #expect(menuBarOccupancy(windows: [window], binding: binding).isEmpty)
        window.level = 0
        window.isDocument = false
        #expect(menuBarOccupancy(windows: [window], binding: binding).isEmpty)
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
