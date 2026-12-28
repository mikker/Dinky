import Testing
@testable import DinkyConfig

struct MenuBarConfigTests {
    @Test func defaultsMatchCurrentBehaviour() throws {
        let config = try Config.parse("")
        #expect(config.menuBar.workspaces == .current)
        #expect(config.menuBar.labels.isEmpty)
        #expect(config.menuBar.label(for: 3) == "3")
    }

    @Test func parsesModesAndLabels() throws {
        let config = try Config.parse("""
        workspaces = 10

        [menu-bar]
        workspaces = 'non-empty'

        [menu-bar.labels]
        10 = 'T'
        """)
        #expect(config.menuBar.workspaces == .nonEmpty)
        #expect(config.menuBar.labels == [10: "T"])
        #expect(config.menuBar.label(for: 10) == "T")
        #expect(config.menuBar.label(for: 2) == "2")

        let all = try Config.parse("[menu-bar]\nworkspaces = 'all'\n")
        #expect(all.menuBar.workspaces == .all)
    }

    @Test func labelPastTheLastWorkspaceParses() throws {
        #expect(try Config.parse("workspaces = 5\n[menu-bar.labels]\n6 = 'T'\n").menuBar.labels == [6: "T"])
    }

    @Test func rejectsInvalidValues() {
        #expect(throws: ConfigError.self) {
            _ = try Config.parse("[menu-bar]\nworkspaces = 'occupied'\n")
        }
        #expect(throws: ConfigError.self) {
            _ = try Config.parse("workspaces = 5\n[menu-bar.labels]\n0 = 'T'\n")
        }
        #expect(throws: ConfigError.self) {
            _ = try Config.parse("workspaces = 5\n[menu-bar.labels]\n01 = 'A'\n")
        }
        #expect(throws: ConfigError.self) {
            _ = try Config.parse("workspaces = 5\n[menu-bar.labels]\n1 = ''\n")
        }
        #expect(throws: ConfigError.self) {
            _ = try Config.parse("[menu-bar]\nunknown = true\n")
        }
    }

    @Test func menuBarOnlyChangeSkipsWindowUpdate() throws {
        let before = try Config.parse("workspaces = 10\n")
        let after = try Config.parse("""
        workspaces = 10

        [menu-bar]
        workspaces = 'non-empty'

        [menu-bar.labels]
        10 = 'T'
        """)
        #expect(!after.requiresWindowUpdate(comparedTo: before))

        let layoutChanged = try Config.parse("""
        workspaces = 10
        default-layout = 'master'

        [menu-bar]
        workspaces = 'non-empty'
        """)
        #expect(layoutChanged.requiresWindowUpdate(comparedTo: before))
    }

    @Test func reloadingLabelsAndBordersPreservesWindowArrangement() throws {
        let before = try Config.parse("[menu-bar.labels]\n1 = 'A'")
        var after = before
        after.menuBar.labels[1] = "B"
        #expect(!after.requiresWindowUpdate(comparedTo: before))
        after.borders.enabled.toggle()
        #expect(!after.requiresWindowUpdate(comparedTo: before))
        #expect(after.requiresWindowUpdate(comparedTo: after))
        after.workspaces += 1
        #expect(after.requiresWindowUpdate(comparedTo: before))
    }
}
