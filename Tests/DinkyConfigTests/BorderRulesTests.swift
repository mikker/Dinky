import Testing
@testable import DinkyConfig

struct BorderRulesTests {
    private func style(_ borders: Borders, identifier: String? = "Settings", title: String = "Untitled",
                       kind: WindowKind? = .normal, app: String? = "com.example.editor") -> BorderStyle? {
        borders.style(bundleID: app, appName: "Editor", title: title, kind: kind, identifier: identifier)
    }

    private func decorates(_ borders: Borders, identifier: String? = "Settings", title: String = "Untitled",
                           kind: WindowKind? = .normal, app: String? = "com.example.editor") -> Bool {
        borders.decorates(bundleID: app, appName: "Editor", title: title, kind: kind, identifier: identifier)
    }

    @Test func defaultAndLastMatchWins() throws {
        #expect(decorates(Borders()))
        let borders = try Config.parse("""
        [[borders.rules]]
        app-id = 'com.example.editor'
        enabled = false
        [[borders.rules]]
        window-identifier = '^Document$'
        enabled = true
        """).borders
        #expect(!decorates(borders))
        #expect(decorates(borders, identifier: "DOCUMENT"))
        #expect(!decorates(borders, identifier: nil))
        #expect(decorates(borders, app: "com.other.editor"))
    }

    @Test func sharesAllSelectorsWithPlacementRules() throws {
        let selectors = """
        app-id = 'com.example.editor'
        app-id-regex = '^com\\.example'
        app-name = '^editor$'
        title = '^Untitled$'
        kind = 'normal'
        window-identifier = 'settings'
        exclude-window-identifier = '^Inspector$'
        """
        let config = try Config.parse("""
        [[rules]]
        \(selectors)
        run = 'layout floating'
        [[borders.rules]]
        \(selectors)
        enabled = false
        """)
        #expect(config.rules[0].match == config.borders.rules[0].match)
        #expect(!decorates(config.borders))
        #expect(decorates(config.borders, title: "Document"))
        #expect(decorates(config.borders, kind: .dialog))
        #expect(decorates(config.borders, kind: nil))
        #expect(decorates(config.borders, identifier: nil))
        #expect(decorates(config.borders, identifier: "Inspector"))
    }

    @Test func globalAndAppVetoCannotBeOverridden() throws {
        var borders = try Config.parse("""
        [[borders.rules]]
        enabled = true
        """).borders
        borders.excludeApps = ["com.example.editor"]
        #expect(!decorates(borders))
        #expect(decorates(borders, app: nil))
        borders.enabled = false
        #expect(!decorates(borders, app: nil))
    }

    @Test func missingIdentifierDoesNotTriggerExclusion() throws {
        let borders = try Config.parse("""
        [[borders.rules]]
        exclude-window-identifier = '^Document$'
        enabled = false
        """).borders
        #expect(!decorates(borders, identifier: nil))
        #expect(decorates(borders, identifier: "Document"))
    }

    @Test func widthAndActiveWidthResolution() throws {
        let defaults = Borders()
        #expect(style(defaults) == BorderStyle(width: 4, activeWidth: 4))

        let topLevel = try Config.parse("""
        [borders]
        width = 1.5
        active-width = 4
        """).borders
        #expect(style(topLevel) == BorderStyle(width: 1.5, activeWidth: 4))

        let rules = try Config.parse("""
        [borders]
        width = 1
        active-width = 4

        [[borders.rules]]
        app-id = 'com.example.width-only'
        width = 2

        [[borders.rules]]
        app-id = 'com.example.active-only'
        active-width = 6

        [[borders.rules]]
        app-id = 'com.example.both'
        width = 0
        active-width = 3

        [[borders.rules]]
        app-id = 'com.example.disabled'
        enabled = false
        width = 2
        active-width = 5

        [[borders.rules]]
        app-id = 'com.example.reenabled'
        enabled = false

        [[borders.rules]]
        app-id = 'com.example.reenabled'
        width = 2.5
        """).borders

        #expect(style(rules, app: "com.other.app") == BorderStyle(width: 1, activeWidth: 4))
        // Rule setting only width overrides both inactive and active width to that width.
        #expect(style(rules, app: "com.example.width-only") == BorderStyle(width: 2, activeWidth: 2))
        // Rule setting only active-width keeps top-level width for inactive windows.
        #expect(style(rules, app: "com.example.active-only") == BorderStyle(width: 1, activeWidth: 6))
        // Rule setting both supports width = 0 for active-only borders on matching windows.
        #expect(style(rules, app: "com.example.both") == BorderStyle(width: 0, activeWidth: 3))
        // enabled = false still disables borders even when widths are present.
        #expect(style(rules, app: "com.example.disabled") == nil)
        // Last matching rule wins: a later width-only rule implies enabled = true.
        #expect(style(rules, app: "com.example.reenabled") == BorderStyle(width: 2.5, activeWidth: 2.5))
    }

    @Test func rejectsMissingActionCommandsAndInvalidPatternsOrWidths() {
        assertError("[[borders.rules]]\ntitle = 'Settings'", path: "borders.rules[0]", contains: "missing")
        assertError("[[borders.rules]]\nenabled = false\nrun = 'layout floating'",
                    path: "borders.rules[0].run", contains: "unknown")
        for key in ["width", "active-width"] {
            assertError("[[borders.rules]]\n\(key) = -1",
                        path: "borders.rules[0].\(key)", contains: "finite number, 0 or more")
            assertError("[[borders.rules]]\n\(key) = nan",
                        path: "borders.rules[0].\(key)", contains: "finite number, 0 or more")
            assertError("[[borders.rules]]\n\(key) = inf",
                        path: "borders.rules[0].\(key)", contains: "finite number, 0 or more")
        }
        for key in ["app-id-regex", "app-name", "title", "window-identifier", "exclude-window-identifier"] {
            assertError("[[borders.rules]]\nenabled = false\n\(key) = '['",
                        path: "borders.rules[0].\(key)", contains: "not a valid regex")
        }
    }

    @Test func onlyDecorationChangesSkipWindowUpdates() throws {
        let previous = Config()
        #expect(previous.requiresWindowUpdate(comparedTo: previous))
        var changed = try Config.parse("[[borders.rules]]\nenabled = false")
        changed.borders.enabled = false
        changed.borders.width = 8
        changed.borders.activeWidth = 10
        changed.borders.excludeApps = ["com.example.editor"]
        #expect(!changed.requiresWindowUpdate(comparedTo: previous))
        changed.workspaces += 1
        #expect(changed.requiresWindowUpdate(comparedTo: previous))
        changed = previous
        changed.gaps = try Config.parse("[gaps]\ninner = 10").gaps
        #expect(changed.requiresWindowUpdate(comparedTo: previous))
    }
}
