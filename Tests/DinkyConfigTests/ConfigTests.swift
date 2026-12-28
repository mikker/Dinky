import Foundation
import Testing
@testable import DinkyConfig

struct ConfigTests {
    @Test func `The configuration page shows the default config as dinky writes it`() throws {
        let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/configuration.md")
        let text = try String(contentsOf: page, encoding: .utf8)
        let section = try #require(text.range(of: "## Default config\n"))
        let open = try #require(text.range(of: "```toml\n", range: section.upperBound..<text.endIndex))
        let close = try #require(text.range(of: "\n```", range: open.upperBound..<text.endIndex))
        #expect(String(text[open.upperBound..<close.lowerBound]) == Config.defaultTOML)
    }

    private func expectedMaster(size: Double, side: MasterSide) -> Master {
        var master = Master()
        master.size = size
        master.side = side
        return master
    }

    @Test func `Default config loads`() throws {
        let config = try Config.parse(Config.defaultTOML)
        #expect(config == Config.default)
        #expect(config.startAtLogin)
        #expect(config.workspaces == 5)
        #expect(config.defaultLayout == .tiles)
        #expect(config.defaultTiling)
        #expect(config.followAppActivation == FollowAppActivation())
        #expect(config.floatWindowsWithoutFullscreen)
        #expect(config.accordion.padding == 30)
        #expect(config.accordion.orientation == .auto)
        #expect(config.gaps == Gaps())
        #expect(config.displays == [])
        #expect(config.borders.enabled)
        #expect(config.borders.width == 4)
        #expect(config.borders.activeColor == Color(red: 0xE1 / 255, green: 0xE3 / 255, blue: 0xE4 / 255))
        #expect(config.hooks == Hooks())
        #expect(config.rules.count == 1)
        #expect(config.rules[0].match.appId == "com.apple.systempreferences")
        #expect(config.rules[0].run == ["layout floating"])
        #expect(Set(config.modes.keys) == ["main", "service"])
        let main = config.modes["main"]!.bindings
        #expect(try main[KeyCombo("ctrl-left")]?.commands == ["workspace prev"])
        #expect(try main[KeyCombo("alt-9")]?.commands == ["workspace 9"])
        #expect(try main[KeyCombo("alt-shift-9")]?.commands == ["move-window-to-workspace 9"])
        #expect(try main[KeyCombo("alt-k")]?.commands == ["focus up"])
        #expect(try main[KeyCombo("alt-shift-l")]?.commands == ["move right"])
        #expect(try main[KeyCombo("alt-shift-semicolon")]?.commands == ["mode service"])
        #expect(main.count == 37)
        #expect(try config.modes["service"]!.bindings[KeyCombo("esc")]?.commands == ["reload-config", "mode main"])
        #expect(try config.modes["service"]!.bindings[KeyCombo("alt-shift-j")]?.commands == ["join-with down", "mode main"])
    }

    @Test func `Shipped file is the defaults plus rules and bindings`() throws {
        var shipped = Config.default
        shipped.rules = []
        shipped.modes = [:]
        #expect(shipped == Config(), "a key left out of a user's file must mean what the shipped file says")
    }

    @Test func `Empty config uses defaults`() throws {
        #expect(try Config.parse("") == Config())
    }

    @Test func `Warnings record nested paths and source lines`() throws {
        let config = try Config.parse("[display.main.gaps]\ninner = -3\n")
        #expect(config.warnings == [ConfigWarning(path: "display.main.gaps.inner",
                                                "should be 0 or more; still read as -3", line: 2,
                                                fix: ConfigFix(replace: "-3", with: "0"))])
    }

    @Test func `Renamed keys keep loading`() throws {
        let old = try Config.parse("[master]\norientation = 'right'\n")
        #expect(old.master.side == .right)
        #expect(old.warnings == [ConfigWarning(
            path: "master.orientation",
            "renamed to 'side' in 0.23; the old name still works",
            line: 2,
            fix: ConfigFix(replace: "orientation", with: "side")
        )])

        let both = try Config.parse("[master]\norientation = 'left'\nside = 'right'\n")
        #expect(both.master.side == .right)
        #expect(both.warnings == [ConfigWarning(
            path: "master.orientation",
            "ignored: 'side' is set (renamed from 'orientation' in 0.23)",
            line: 2
        )])
    }

    @Test func `Invalid renamed choices report the key as written`() {
        assertError("[master]\norientation = 'sideways'\n", path: "master.orientation", line: 2,
                    contains: "'left', 'right', 'center'")
        assertError("[master] # the big window\r\norientation = 'sideways'\r\n", path: "master.orientation", line: 2,
                    contains: "'left', 'right', 'center'")
    }

    @Test(arguments: ["orientation = 'sideways'\nside = 'right'", "side = 'right'\norientation = 'sideways'"])
    func `The current key wins even when the ignored old value is invalid`(keys: String) throws {
        let config = try Config.parse("[master]\n\(keys)\n")
        #expect(config.master.side == .right)
        #expect(config.warnings.count == 1)
        #expect(config.warnings.first?.path == "master.orientation")
        #expect(config.warnings.first?.message.hasPrefix("ignored:") == true)
    }

    @Test func `Warnings and errors count a CRLF line break as one line`() throws {
        let config = try Config.parse("[master]\r\norientation = 'left'\r\n")
        #expect(config.warnings.map(\.line) == [2])
        assertError("[master]\r\nsize = 0.95\r\n", path: "master.size", line: 2, contains: "0.1 to 0.9")
        assertError("workspaces = 5\r\n\r\n[gaps]\r\nouter = 'wide'\r\n", path: "gaps.outer", line: 4, contains: "expected")
    }

    @Test func `Warnings and errors find their line under a table header with a comment`() throws {
        let config = try Config.parse("[master] # the big window\norientation = 'left'\n")
        #expect(config.warnings.map(\.line) == [2])
        assertError("[master]   # the big window\nsize = 0.95\n", path: "master.size", line: 2, contains: "0.1 to 0.9")
        assertError("[gaps]\ninner = 4\n[ master ] # ]\nsize = 0.95\n", path: "master.size", line: 4, contains: "0.1 to 0.9")
    }

    @Test func `Config lines break on CRLF, LF and CR only`() {
        #expect(configLines("a\r\nb\nc\rd\u{0C}e\u{2028}f") == ["a", "b", "c", "d\u{0C}e\u{2028}f"])
        #expect(configLines("x\n\n") == ["x", "", ""])
        #expect(configLines("") == [""])
    }

    @Test func `Warnings format suggestions and errors retain their location`() {
        let fix = ConfigFix(replace: "old-key", with: "new-key")
        #expect(ConfigWarning(path: "gaps.inner", "use the new key", line: 2, fix: fix).description ==
                "line 2, gaps.inner: use the new key (suggestion: replace 'old-key' with 'new-key')")
        #expect(ConfigError(path: "gaps.inner", "expected an integer", line: 2).description ==
                "line 2, gaps.inner: expected an integer")
    }

    @Test func `Configs without warnings stay equal to their defaults`() throws {
        #expect(try Config.parse(Config.defaultTOML).warnings == [])
        #expect(try Config.parse(Config.defaultTOML) == Config.default)
    }

    @Test func `Top-level keys`() throws {
        let config = try Config.parse("""
        start-at-login = false
        workspaces = 3
        default-layout = 'accordion'
        follow-app-activation = false
        float-windows-without-fullscreen = false
        """)
        #expect(!config.startAtLogin)
        #expect(config.workspaces == 3)
        #expect(config.defaultLayout == .accordion)
        #expect(!config.followAppActivation.enabled)
        #expect(!config.floatWindowsWithoutFullscreen)
        assertError("workspaces = 0\n", path: "workspaces", line: 1, contains: "at least 1")
        assertError("default-layout = 'stack'\n", path: "default-layout", line: 1, contains: "'tiles', 'dwindle', 'accordion', 'fixed', 'scrolling', 'master'")
    }

    @Test func `Workspace layouts`() throws {
        let config = try Config.parse("""
        default-tiling = false
        [workspace.2]
        tiling = true
        layout = 'fixed'
        columns = 2
        rows = 3
        expand = 'accordion'
        [workspace.3]
        layout = 'accordion'
        """)
        #expect(!config.settings(forWorkspace: 1).tiling)
        let fixed = config.settings(forWorkspace: 2)
        #expect(fixed.tiling)
        #expect(fixed.layout == .fixed)
        #expect(fixed.columns == 2)
        #expect(fixed.rows == 3)
        #expect(fixed.expand == .accordion)
        let accordion = config.settings(forWorkspace: 3)
        #expect(!accordion.tiling, "omitted keys inherit the top-level settings")
        #expect(accordion.layout == .accordion)
        #expect(accordion.rows == 1)
        #expect(accordion.columns == 1)
        #expect(accordion.expand == .columns)
        #expect(config.settings(forWorkspace: nil) == WorkspaceSettings(tiling: false, layout: .tiles),
                "an unnumbered workspace gets the top-level settings")
        assertError("[workspace.0]\nlayout = 'fixed'\n", path: "workspace.0", line: 1, contains: "positive workspace number")
        assertError("[workspace.2]\nlayout = 'fixed'\ncolumns = 0\n", path: "workspace.2.columns", line: 3, contains: "at least 1")
        assertError("[workspace.2]\nlayout = 'fixed'\nrows = 0\n", path: "workspace.2.rows", line: 3, contains: "at least 1")
        assertError("[workspace.2]\nlayout = 'dwindle'\ncolumns = 2\n", path: "workspace.2.columns", line: 3, contains: "only valid")
        assertError("[workspace.2]\ncolumns = 2\n", path: "workspace.2.columns", line: 2, contains: "only valid")
        let inherited = try Config.parse("default-layout = 'fixed'\n[workspace.2]\ncolumns = 3\n")
        #expect(inherited.settings(forWorkspace: 2).columns == 3)
        #expect(inherited.settings(forWorkspace: 2).rows == 1)
        let oneByOne = try Config.parse("[workspace.2]\nlayout = 'fixed'\n")
        #expect(oneByOne.settings(forWorkspace: 2).columns == 1)
        #expect(oneByOne.settings(forWorkspace: 2).rows == 1)
        assertError("[workspace.2]\nlayout = 'fixed'\nexpand = 'diagonal'\n", path: "workspace.2.expand", line: 3, contains: "'rows', 'columns', 'accordion'")
    }

    @Test func `Workspace settings per display`() throws {
        let config = try Config.parse("""
        [workspace.2]
        layout = 'fixed'
        columns = 2
        [workspace.2.display.built-in]
        layout = 'accordion'
        [workspace.2.display.main]
        rows = 2
        [workspace.2.display.'Built-in Retina']
        tiling = false
        [workspace.3.display.secondary]
        layout = 'scrolling'
        """)
        let ultrawide = Monitor(name: "DELL U3824DW", isMain: true, count: 2)
        let laptop = Monitor(name: "Built-in Retina Display", isMain: false, count: 2)
        let otherLaptop = Monitor(name: "Built-in Liquid Retina XDR Display", isMain: false, count: 2)
        #expect(config.settings(forWorkspace: 2).layout == .fixed, "without a display, the workspace's own")
        let main = config.settings(forWorkspace: 2, on: ultrawide)
        #expect((main.layout, main.columns, main.rows) == (.fixed, 2, 2), "omitted keys come from the workspace")
        #expect(config.settings(forWorkspace: 2, on: otherLaptop).layout == .accordion)
        #expect(!config.settings(forWorkspace: 2, on: laptop).tiling, "the longest name wins")
        #expect(config.settings(forWorkspace: 2, on: laptop).layout == .fixed, "and inherits from the workspace, not other displays")
        #expect(config.settings(forWorkspace: 3, on: laptop).layout == .scrolling)
        #expect(config.settings(forWorkspace: 3, on: ultrawide).layout == .tiles)
        #expect(config.settings(forWorkspace: 1, on: laptop) == config.settings(forWorkspace: 1))
        let ties = try Config.parse("[workspace.1.display.main]\nlayout = 'accordion'\n[workspace.1.display.secondary]\nlayout = 'fixed'\n")
        #expect(ties.settings(forWorkspace: 1, on: Monitor(name: "x", isMain: true, count: 1)).layout == .accordion)
        assertError("[workspace.2.display.main]\ncolumns = 2\n", path: "workspace.2.display.main.columns", line: 2, contains: "only valid")
        assertError("[workspace.2.display.main]\ngaps.inner = 2\n", path: "workspace.2.display.main.gaps", line: 2, contains: "unknown key")
        assertError("[workspace.2.display.main.display.dell]\nlayout = 'fixed'\n", path: "workspace.2.display.main.display",
                    line: 1, contains: "unknown key")
        assertError("[workspace.2.display.'']\nlayout = 'fixed'\n", path: "workspace.2.display", line: 1, contains: "can't be empty")
    }

    @Test func `Fullscreen width`() throws {
        #expect(try Config.parse("").fullscreenWidth(forWorkspace: 1) == 1)
        #expect(try Config.parse("fullscreen-width = 1\n").fullscreenWidth == 1, "an integer 1 is a number too")
        let config = try Config.parse("""
        fullscreen-width = 0.8
        [display.dell]
        fullscreen-width = 0.55
        [display.main]
        gaps.inner = 2
        [workspace.2]
        fullscreen-width = 0.7
        [workspace.2.display.built-in]
        fullscreen-width = 0.9
        [workspace.3]
        layout = 'accordion'
        [workspace.3.display.dell]
        fullscreen-width = 0.6
        """)
        let dell = Monitor(name: "DELL U3421WE", isMain: true, count: 2)
        let laptop = Monitor(name: "Built-in Retina Display", isMain: false, count: 2)
        #expect(config.fullscreenWidth(forWorkspace: 1) == 0.8, "the top-level value")
        #expect(config.fullscreenWidth(forWorkspace: 1, on: laptop) == 0.8)
        #expect(config.fullscreenWidth(forWorkspace: 1, on: dell) == 0.55, "a display table overrides it; one without the key does not")
        #expect(config.fullscreenWidth(forWorkspace: 2, on: dell) == 0.7, "a workspace table overrides the display's")
        #expect(config.fullscreenWidth(forWorkspace: 2, on: laptop) == 0.9, "and its own display table that")
        #expect(config.fullscreenWidth(forWorkspace: 3, on: laptop) == 0.8, "a workspace table without the key inherits")
        #expect(config.fullscreenWidth(forWorkspace: 3, on: dell) == 0.6)
        #expect(config.fullscreenWidth(forWorkspace: nil, on: dell) == 0.55)
        assertError("fullscreen-width = 0.0\n", path: "fullscreen-width", line: 1, contains: "0.1 to 1")
        assertError("fullscreen-width = 1.5\n", path: "fullscreen-width", line: 1, contains: "0.1 to 1")
        assertError("[display.main]\nfullscreen-width = 2.0\n", path: "display.main.fullscreen-width", line: 2, contains: "0.1 to 1")
        assertError("[workspace.2]\nfullscreen-width = 0.05\n", path: "workspace.2.fullscreen-width", line: 2, contains: "0.1 to 1")
        assertError("[workspace.2.display.main]\nfullscreen-width = 0.0\n", path: "workspace.2.display.main.fullscreen-width",
                    line: 2, contains: "0.1 to 1")
    }

    @Test func `Lone window width cascades independently`() throws {
        #expect(try Config.parse("").loneWindowWidth == nil)
        #expect(try Config.parse("").loneWindowWidth(forWorkspace: 1) == 1)
        #expect(Config.default.loneWindowWidth == nil)
        #expect(try Config.parse("lone-window-width = 1").loneWindowWidth == 1)
        #expect(try Config.parse("lone-window-width = 0.1").loneWindowWidth == 0.1)
        let config = try Config.parse("""
        fullscreen-width = 1.0
        lone-window-width = 0.75
        [display.main]
        lone-window-width = 0.6
        [display.dell]
        lone-window-width = 0.55
        [display.'dell u']
        gaps.inner = 2
        [workspace.2]
        lone-window-width = 0.7
        [workspace.2.display.built-in]
        lone-window-width = 0.9
        [workspace.3]
        fullscreen-width = 0.4
        [workspace.3.display.dell]
        lone-window-width = 0.8
        [workspace.4]
        lone-window-width = 0.65
        [workspace.4.display.main]
        fullscreen-width = 0.4
        """)
        let dell = Monitor(name: "DELL U3421WE", isMain: true, count: 2)
        let laptop = Monitor(name: "Built-in Retina Display", isMain: false, count: 2)
        #expect(config.loneWindowWidth(forWorkspace: 1) == 0.75)
        #expect(config.loneWindowWidth(forWorkspace: 1, on: laptop) == 0.75)
        #expect(config.loneWindowWidth(forWorkspace: nil, on: dell) == 0.55)
        #expect(config.loneWindowWidth(forWorkspace: 2, on: dell) == 0.7)
        #expect(config.loneWindowWidth(forWorkspace: 2, on: laptop) == 0.9)
        #expect(config.loneWindowWidth(forWorkspace: 3, on: laptop) == 0.75, "exhaust the lone-window cascade before falling back")
        #expect(config.loneWindowWidth(forWorkspace: 3, on: dell) == 0.8)
        #expect(config.loneWindowWidth(forWorkspace: 4, on: dell) == 0.65, "an omitted display key inherits its workspace's width")
        #expect(config.fullscreenWidth(forWorkspace: 1, on: dell) == 1)
    }

    @Test func `Lone window width falls back to resolved fullscreen width`() throws {
        let config = try Config.parse("""
        fullscreen-width = 0.8
        [display.main]
        fullscreen-width = 0.6
        [workspace.2]
        fullscreen-width = 0.7
        [workspace.2.display.main]
        fullscreen-width = 0.9
        """)
        let monitor = Monitor(name: "Built-in", isMain: true, count: 1)
        #expect(config.loneWindowWidth(forWorkspace: 1) == 0.8)
        #expect(config.loneWindowWidth(forWorkspace: nil, on: monitor) == 0.6)
        #expect(config.loneWindowWidth(forWorkspace: 2) == 0.7)
        #expect(config.loneWindowWidth(forWorkspace: 2, on: monitor) == 0.9)
    }

    @Test func `Lone window width validates every level`() {
        for prefix in ["", "display.main.", "workspace.2.", "workspace.2.display.main."] {
            let table = prefix.isEmpty ? "" : "[\(prefix.dropLast())]\n"
            for value in ["0.0", "1.5"] {
                assertError("\(table)lone-window-width = \(value)\n", path: "\(prefix)lone-window-width",
                            line: prefix.isEmpty ? 1 : 2, contains: "0.1 to 1")
            }
        }
    }

    @Test func `Unknown top-level key fails`() {
        assertError("workspaces = 3\ngap = 8\n", path: "gap", line: 2, contains: "unknown key")
        assertError("config-version = 1\n", path: "config-version", line: 1, contains: "unknown key")
        assertError("auto-reload-config = true\n", path: "auto-reload-config", line: 1, contains: "unknown key")
    }

    @Test func `Unknown key in table fails`() {
        assertError("[gaps]\ninner = 8\n\n[borders]\nwidht = 4\n", path: "borders.widht", line: 5, contains: "unknown key")
        assertError("[gaps]\nouter = { top = 8, tpo = 8 }\n", path: "gaps.outer.tpo", line: 2, contains: "unknown key")
        assertError("[[rules]]\napp-idd = 'x'\nrun = 'y'\n", path: "rules[0].app-idd", line: 2, contains: "unknown key")
        assertError("[switching]\nfollow-app-activation = true\n", path: "switching", line: 1, contains: "unknown key")
        assertError("[layout]\ndefault = 'tiles'\n", path: "layout", line: 1, contains: "unknown key")
        assertError("[borders]\nonly-apps = []\n", path: "borders.only-apps", line: 2, contains: "unknown key")
    }

    @Test func `Bad type fails`() {
        assertError("[gaps]\ninner = 'wide'\n", path: "gaps.inner", line: 2, contains: "expected an integer")
        assertError("workspaces = true\n", path: "workspaces", line: 1, contains: "expected an integer")
        assertError("gaps = 8\n", path: "gaps", line: 1, contains: "expected a table")
        assertError("[accordion]\norientation = 'sideways'\n", path: "accordion.orientation", line: 2, contains: "'auto', 'keep'")
    }

    @Test func `A bare word is not a value`() {
        for toml in ["default-layout = x\n", "default-layout = tiles\n", "[mode.main]\nalt-h = x\n",
                     "[borders]\nexclude-apps = [x]\n", "[[rules]]\ntitle = test\nrun = 'layout floating'\n"] {
            let error = #expect(throws: ConfigError.self, "\(toml)") { try Config.parse(toml) }
            if let error { #expect("\(error)".contains("Invalid value"), "\(error)") }
        }
    }

    @Test func `A number or date is not a string`() {
        assertError("[[rules]]\napp-id = 1.1\nrun = 'layout floating'\n", path: "rules[0].app-id", line: 2, contains: "expected a string")
        assertError("[[rules]]\ntitle = 1979-05-21\nrun = 'layout floating'\n", path: "rules[0].title", line: 2, contains: "expected a string")
        assertError("default-layout = nan\n", path: "default-layout", line: 1, contains: "expected a string")
        assertError("[borders]\nexclude-apps = [1.1]\n", path: "borders.exclude-apps", line: 2, contains: "expected a list of strings")
        assertError("[hooks]\nstartup = [1979-05-21]\n", path: "hooks.startup", line: 2, contains: "command string")
    }

    @Test func `A last line without a line break reads like any other`() throws {
        #expect(try Config.parse("[borders]\nwidth = 0").borders.width == 0)
        #expect(try Config.parse("[borders]\nactive-width = 0").borders.activeWidth == 0)
        assertError("fullscreen-width = 0", path: "fullscreen-width", line: 1, contains: "0.1 to 1")
        for toml in ["workspaces = +", "workspaces = -", "fullscreen-width = n", "fullscreen-width = +in"] {
            let error = #expect(throws: ConfigError.self, "\(toml)") { try Config.parse(toml) }
            if let error { #expect("\(error)".contains("(Line 1) Invalid value"), "\(error)") }
        }
    }

    @Test func `A config held in an NSString loads`() throws {
        let toml = NSString(string: "# café\nworkspaces = 3\n") as String
        #expect(try Config.parse(toml).workspaces == 3)
    }

    @Test func `Negative sizes load as written, with warnings`() throws {
        // Older dinky loaded these values as written, so they still do; the warning suggests 0.
        let inner = try Config.parse("[gaps]\ninner = -4\n")
        #expect(inner.gaps.inner == Inner(-4))
        #expect(inner.warnings == [ConfigWarning(path: "gaps.inner", "should be 0 or more; still read as -4", line: 2,
                                                  fix: ConfigFix(replace: "-4", with: "0"))])

        let innerTable = try Config.parse("[gaps]\ninner = { horizontal = 8, vertical = -1 }\n")
        #expect(innerTable.gaps.inner == Inner(horizontal: 8, vertical: -1))
        #expect(innerTable.warnings == [ConfigWarning(path: "gaps.inner.vertical", "should be 0 or more; still read as -1",
                                                       line: 2, fix: ConfigFix(replace: "-1", with: "0"))])

        let outer = try Config.parse("[gaps]\nouter = -8\n")
        #expect(outer.gaps.outer == Sides(-8))
        #expect(outer.warnings == [ConfigWarning(path: "gaps.outer", "should be 0 or more; still read as -8", line: 2,
                                                  fix: ConfigFix(replace: "-8", with: "0"))])

        let outerTable = try Config.parse("[gaps]\nouter = { top = 44, left = -8 }\n")
        #expect(outerTable.gaps.outer == Sides(top: 44, bottom: 8, left: -8, right: 8))
        #expect(outerTable.warnings == [ConfigWarning(path: "gaps.outer.left", "should be 0 or more; still read as -8",
                                                       line: 2, fix: ConfigFix(replace: "-8", with: "0"))])

        let display = try Config.parse("[display.main.gaps]\nouter = -8\n")
        let patch = display.displays[0].gaps
        #expect([patch.top, patch.bottom, patch.left, patch.right] == [-8, -8, -8, -8])
        #expect(display.warnings == [ConfigWarning(path: "display.main.gaps.outer", "should be 0 or more; still read as -8",
                                                   line: 2, fix: ConfigFix(replace: "-8", with: "0"))])

        let accordion = try Config.parse("[accordion]\npadding = -5\n")
        #expect(accordion.accordion.padding == -5)
        #expect(accordion.warnings == [ConfigWarning(path: "accordion.padding", "should be 0 or more; still read as -5",
                                                      line: 2, fix: ConfigFix(replace: "-5", with: "0"))])

        for (value, number) in [("-2", -2.0), ("-2.0", -2.0), ("-2.5", -2.5)] {
            let config = try Config.parse("[borders]\nwidth = \(value)\n")
            let written = number == -2.5 ? "-2.5" : "-2"
            #expect(config.borders.width == number)
            #expect(config.warnings == [ConfigWarning(path: "borders.width", "should be 0 or more; still read as \(written)",
                                                       line: 2, fix: ConfigFix(replace: written, with: "0"))])
        }

        // Suggestions describe replacement values for a person; they are not executable source edits.
        for (value, replacement) in [("inf", "inf"), ("+inf", "inf"), ("-inf", "-inf"),
                                     ("nan", "nan"), ("+nan", "nan"), ("-nan", "-nan")] {
            let config = try Config.parse("[borders]\nwidth = \(value)\n")
            #expect(config.borders.width == 4)
            #expect(config.warnings == [ConfigWarning(
                path: "borders.width",
                "must be a finite number, 0 or more; using the default, 4",
                line: 2,
                fix: ConfigFix(replace: replacement, with: "4")
            )])
        }
    }

    @Test func accordion() throws {
        let accordion = try Config.parse("[accordion]\npadding = 12\norientation = 'keep'\n").accordion
        #expect(accordion.padding == 12)
        #expect(accordion.orientation == .keep)
    }

    @Test func scrolling() throws {
        #expect(Config().scrolling.columnWidth == 0.49)
        #expect(try Config.parse("[scrolling]\ncolumn-width = 0.5\n").scrolling.columnWidth == 0.5)
        #expect(try Config.parse("default-layout = 'scrolling'\n").defaultLayout == .scrolling)
        assertError("[scrolling]\ncolumn-width = 1.5\n", path: "scrolling.column-width", line: 2, contains: "0.1 to 1")
    }

    @Test func master() throws {
        #expect(Config().master == Master())
        #expect(Config().master.size == 0.6)
        #expect(Config().master.side == .left)
        let master = try Config.parse("[master]\nsize = 0.55\nside = 'right'\n").master
        #expect(master.size == 0.55)
        #expect(master.side == .right)
        #expect(Config().master.stackLayout == .tiles)
        #expect(try Config.parse("[master]\nstack-layout = 'accordion'\n").master.stackLayout == .accordion)
        assertError("[master]\nstack-layout = 'scrolling'\n", path: "master.stack-layout", line: 2, contains: "'tiles', 'accordion'")
        #expect(try Config.parse("default-layout = 'master'\n").defaultLayout == .master)
        #expect(try Config.parse("[workspace.2]\nlayout = 'master'\n").workspaceLayouts[2]?.layout == .master)
        assertError("[master]\nsize = 0.95\n", path: "master.size", line: 2, contains: "0.1 to 0.9")
        assertError("[master]\nsize = nan\n", path: "master.size", line: 2, contains: "0.1 to 0.9")
        assertError("[master]\nside = 'top'\n", path: "master.side", line: 2, contains: "'left', 'right', 'center'")
    }

    @Test func `Master settings per workspace`() throws {
        let config = try Config.parse("""
        [master]
        size = 0.7
        side = 'right'
        [workspace.2.master]
        size = 0.5
        side = 'center'
        """)
        #expect(config.master(forWorkspace: 1) == expectedMaster(size: 0.7, side: .right))
        #expect(config.master(forWorkspace: 2) == expectedMaster(size: 0.5, side: .center))
    }

    @Test func `Master settings per workspace display`() throws {
        let config = try Config.parse("""
        [master]
        size = 0.7
        side = 'right'
        [workspace.2.master]
        side = 'center'
        [workspace.2.display.built-in.master]
        size = 0.4
        """)
        let laptop = Monitor(name: "Built-in Retina Display", isMain: false, count: 2)
        let ultrawide = Monitor(name: "DELL U3824DW", isMain: true, count: 2)
        // Each key comes from the nearest level that sets it: size from the display table, side from the workspace.
        #expect(config.master(forWorkspace: 2, on: laptop) == expectedMaster(size: 0.4, side: .center))
        #expect(config.master(forWorkspace: 2, on: ultrawide) == expectedMaster(size: 0.7, side: .center))
    }

    @Test func `Stack layout per workspace and display`() throws {
        let config = try Config.parse("""
        [master]
        stack-layout = 'accordion'
        [workspace.2.master]
        stack-layout = 'tiles'
        [workspace.2.display.built-in.master]
        stack-layout = 'accordion'
        [workspace.3.master]
        side = 'right'
        """)
        let laptop = Monitor(name: "Built-in Retina Display", isMain: false, count: 2)
        let ultrawide = Monitor(name: "DELL U3824DW", isMain: true, count: 2)
        #expect(config.master(forWorkspace: 1).stackLayout == .accordion)
        #expect(config.master(forWorkspace: 2, on: ultrawide).stackLayout == .tiles)
        #expect(config.master(forWorkspace: 2, on: laptop).stackLayout == .accordion)
        #expect(config.master(forWorkspace: 3).stackLayout == .accordion)
        assertError("[workspace.2.master]\nstack-layout = 'scrolling'\n", path: "workspace.2.master.stack-layout", line: 2,
                    contains: "'tiles', 'accordion'")
    }

    @Test func `Master settings validate every level`() {
        assertError("[workspace.2.master]\nsize = 0.95\n", path: "workspace.2.master.size", line: 2,
                    contains: "0.1 to 0.9")
        assertError("[workspace.2.display.main.master]\nunknown = true\n", path: "workspace.2.display.main.master.unknown",
                    line: 2, contains: "unknown key")
    }

    @Test func `Syntax error has line`() {
        let error = #expect(throws: ConfigError.self) {
            try Config.parse("workspaces = 5\n[gaps\n")
        }
        if let error { #expect("\(error)".contains("Line 2"), "\(error)") }
    }

    @Test func colours() throws {
        #expect(try Color(hex: "#ff000080") == Color(red: 1, green: 0, blue: 0, alpha: 128 / 255))
        #expect(try Color(hex: "#00FF00") == Color(red: 0, green: 1, blue: 0))
        for bad in ["e1e3e4", "#e1e3", "#e1e3e4g", "#+1e3e4", "0xff0000", "0x80ff0000"] {
            #expect(throws: ConfigError.self, "\(bad)") { try Color(hex: bad) }
        }
        assertError("[borders]\nactive-color = 'red'\n", path: "borders.active-color", line: 2, contains: "'red' is not a colour")
    }

    @Test func borders() throws {
        #expect(Config().borders.order == .below)
        #expect(Config().borders.activeWidth == nil)
        let borders = try Config.parse("""
        [borders]
        order = 'above'
        width = 2.5
        active-width = 4.5
        exclude-apps = ['com.apple.finder', 'com.apple.Terminal']
        """).borders
        #expect(borders.order == .above)
        #expect(borders.width == 2.5)
        #expect(borders.activeWidth == 4.5)
        #expect(borders.excludeApps == ["com.apple.finder", "com.apple.Terminal"])
        #expect(!borders.decorates(bundleID: "com.apple.finder"))
        #expect(borders.decorates(bundleID: "com.apple.TextEdit"))
        #expect(borders.decorates(bundleID: nil))
        let style = borders.style(bundleID: "com.apple.TextEdit", appName: "TextEdit", title: "", kind: .normal, identifier: nil)
        #expect(style == BorderStyle(width: 2.5, activeWidth: 4.5))
        #expect(style?.width(focused: true) == 4.5)
        #expect(style?.width(focused: false) == 2.5)

        let zeroInactive = try Config.parse("[borders]\nwidth = 0\nactive-width = 3\n").borders
        #expect(zeroInactive.width == 0)
        #expect(zeroInactive.activeWidth == 3)

        let zeroActive = try Config.parse("[borders]\nwidth = 2\nactive-width = 0\n").borders
        #expect(zeroActive.width == 2)
        #expect(zeroActive.activeWidth == 0)

        assertError("[borders]\nactive-width = -1\n", path: "borders.active-width", line: 2, contains: "finite number, 0 or more")
        assertError("[borders]\nactive-width = nan\n", path: "borders.active-width", line: 2, contains: "finite number, 0 or more")
        assertError("[borders]\nactive-width = inf\n", path: "borders.active-width", line: 2, contains: "finite number, 0 or more")
        assertError("[borders]\nactive-width = 'wide'\n", path: "borders.active-width", line: 2, contains: "expected a number")
        assertError("[borders]\norder = 'over'\n", path: "borders.order", line: 2, contains: "'below', 'above'")
        assertError("[borders]\nexclude-apps = 'com.apple.finder'\n", path: "borders.exclude-apps", line: 2, contains: "list of strings")
    }

    @Test func `Follow app activation`() throws {
        #expect(try Config.parse("").followAppActivation == FollowAppActivation())
        #expect(try Config.parse("follow-app-activation = true\n").followAppActivation.enabled)
        #expect(try !Config.parse("follow-app-activation = false\n").followAppActivation.enabled)

        let table = try Config.parse("""
        [follow-app-activation]
        enabled = false
        exclude-apps = ['com.synology.SynologyDrive', 'com.apple.TextEdit']
        """).followAppActivation
        #expect(!table.enabled)
        #expect(table.excludeApps == ["com.synology.SynologyDrive", "com.apple.TextEdit"])

        let excludeOnly = try Config.parse("""
        [follow-app-activation]
        exclude-apps = ['com.synology.SynologyDrive']
        """).followAppActivation
        #expect(excludeOnly.enabled)
        #expect(!excludeOnly.follows(bundleID: "com.synology.SynologyDrive"))
        #expect(excludeOnly.follows(bundleID: "com.apple.TextEdit"))
        #expect(excludeOnly.follows(bundleID: nil))

        assertError("follow-app-activation = 'yes'\n", path: "follow-app-activation", line: 1, contains: "true or false")
        assertError("[follow-app-activation]\nexclude-apps = 'com.apple.finder'\n", path: "follow-app-activation.exclude-apps", line: 2, contains: "list of strings")
        assertError("[follow-app-activation]\npaused = true\n", path: "follow-app-activation.paused", line: 2, contains: "unknown key")
    }

    @Test func `Binding values`() throws {
        let config = try Config.parse("""
        [mode.main]
        alt-a = 'workspace 1'
        alt-b = ['layout floating', 'mode main']
        ctrl-h = { command = 'focus left --wrap-around', exclude-apps = ['com.github.wez.wezterm', 'com.mitchellh.ghostty'] }
        ctrl-j = { command = ['focus down', 'retile'] }
        ctrl-k = { command = 'focus up' }

        [mode.resize]
        minus = 'resize smart -50'
        """)
        let main = config.modes["main"]!.bindings
        #expect(main[KeyCombo(modifiers: .alt, key: "a")] == KeyBinding(["workspace 1"]))
        #expect(main[KeyCombo(modifiers: .alt, key: "b")] == KeyBinding(["layout floating", "mode main"]))
        #expect(main[KeyCombo(modifiers: .ctrl, key: "h")] == KeyBinding(["focus left --wrap-around"],
                                                                         excludeApps: ["com.github.wez.wezterm", "com.mitchellh.ghostty"]))
        #expect(main[KeyCombo(modifiers: .ctrl, key: "j")] == KeyBinding(["focus down", "retile"]))
        #expect(main[KeyCombo(modifiers: .ctrl, key: "k")] == KeyBinding(["focus up"]))
        #expect(config.modes["resize"]!.bindings[KeyCombo(key: "minus")] == KeyBinding(["resize smart -50"]))
    }

    @Test func `Binding exclusions`() {
        let binding = KeyBinding(["focus left"], excludeApps: ["com.example.Terminal"])
        #expect(!binding.applies(to: "com.example.Terminal"))
        #expect(binding.applies(to: "com.apple.TextEdit"))
        #expect(binding.applies(to: nil))
        #expect(KeyBinding(["focus left"]).applies(to: "com.example.Terminal"))
    }

    @Test func `Bad binding values fail`() {
        assertError("[mode.main]\nalt-a = ''\n", path: "mode.main.alt-a", line: 2, contains: "can't be empty")
        assertError("[mode.main]\nalt-a = []\n", path: "mode.main.alt-a", line: 2, contains: "can't be empty")
        assertError("[mode.main]\nalt-a = 3\n", path: "mode.main.alt-a", line: 2, contains: "command string")
        assertError("[mode.main]\nalt-a = ['x', 3]\n", path: "mode.main.alt-a", line: 2, contains: "command string")
        assertError("[mode.main]\nalt-a = { exclude-apps = ['com.example.App'] }\n", path: "mode.main.alt-a.command", line: 2, contains: "missing, a binding table needs 'command'")
        assertError("[mode.main]\nalt-a = { command = 'x', ignored = true }\n", path: "mode.main.alt-a.ignored", line: 2, contains: "unknown key")
        assertError("[mode.main]\nalt-a = { command = 'x', exclude-apps = 'com.example.App' }\n", path: "mode.main.alt-a.exclude-apps", line: 2, contains: "list of strings")
        assertError("[mode.main]\nalt-a = { command = '' }\n", path: "mode.main.alt-a.command", line: 2, contains: "can't be empty")
        assertError("[mode.main]\nalt-super-a = 'x'\n", path: "mode.main.alt-super-a", line: 2, contains: "'alt-super-a'")
        assertError("[mode.main]\nalt-shift-a = 'x'\nshift-alt-a = 'y'\n", path: "mode.main.shift-alt-a", line: 3, contains: "bound twice")
        assertError("[mode.main]\nhyper-a = 'x'\nctrl-alt-cmd-shift-a = 'y'\n", path: "mode.main.ctrl-alt-cmd-shift-a", line: 3, contains: "bound twice")
        assertError("[mode.main.binding]\nalt-a = 'x'\n", path: "mode.main.binding", line: 1, contains: "unknown key 'binding'")
    }

    @Test func `Window rule round-trips`() throws {
        let config = try Config.parse("""
        [[rules]]
        app-id = 'com.apple.finder'
        app-name = 'find'
        title = '^Copy'
        kind = 'dialog'
        run = ['layout floating', 'move-window-to-workspace 2']

        [[rules]]
        run = 'layout tiling'
        """)
        var expected = WindowRule()
        expected.match.appId = "com.apple.finder"
        expected.match.appName = "find"
        expected.match.title = "^Copy"
        expected.match.kind = .dialog
        expected.run = ["layout floating", "move-window-to-workspace 2"]
        var second = WindowRule()
        second.run = ["layout tiling"]
        #expect(config.rules == [expected, second])

        #expect(expected.match.matches(appId: "com.apple.finder", appName: "Finder", title: "Copy 3 items", kind: .dialog))
        #expect(!expected.match.matches(appId: "com.apple.finder", appName: "Finder", title: "Copy 3 items", kind: .normal))
        #expect(!expected.match.matches(appId: "com.apple.finder", appName: "Finder", title: "Desktop", kind: .dialog))
        #expect(!expected.match.matches(appId: "com.apple.Safari", appName: "Finder", title: "Copy", kind: .dialog))
        #expect(second.match.matches(appId: nil, appName: nil, title: "", kind: .normal), "a rule with no conditions matches everything")
    }

    @Test func `Window rule matches the bundle ID by regex`() throws {
        let config = try Config.parse("""
        [[rules]]
        app-id-regex = '^co\\.ensili\\.'
        run = 'layout floating'

        [[rules]]
        app-id = 'co.ensili.Scrivener'
        app-id-regex = 'scrivener$'
        run = 'layout floating'
        """)
        var expected = WindowRule()
        expected.match.appIdRegex = "^co\\.ensili\\."
        expected.run = ["layout floating"]
        #expect(config.rules.first == expected)

        let prefix = config.rules[0], both = config.rules[1]
        #expect(prefix.match.matches(appId: "co.ensili.Scrivener", appName: "Scrivener", title: "", kind: .normal))
        #expect(prefix.match.matches(appId: "CO.Ensili.Other", appName: nil, title: "", kind: .normal), "case-insensitive")
        #expect(!prefix.match.matches(appId: "uk.co.ensili.x", appName: nil, title: "", kind: .normal), "anchored by the pattern")
        #expect(!prefix.match.matches(appId: nil, appName: "Scrivener", title: "", kind: .normal), "no bundle ID never matches")
        #expect(both.match.matches(appId: "co.ensili.Scrivener", appName: nil, title: "", kind: .normal))
        #expect(!both.match.matches(appId: "co.ensili.scrivener", appName: nil, title: "", kind: .normal), "app-id stays exact")
    }

    @Test func `Window rule unless-on-focused-workspace defaults false and parses booleans`() throws {
        let config = try Config.parse("""
        [[rules]]
        app-id = 'com.jetbrains.WebStorm'
        run = 'move-window-to-workspace 3 --follow'

        [[rules]]
        app-id = 'com.jetbrains.WebStorm'
        unless-on-focused-workspace = true
        run = 'move-window-to-workspace 3 --follow'

        [[rules]]
        app-id = 'com.jetbrains.WebStorm'
        unless-on-focused-workspace = false
        run = 'layout floating'
        """)
        #expect(!config.rules[0].unlessOnFocusedWorkspace)
        #expect(config.rules[1].unlessOnFocusedWorkspace)
        #expect(!config.rules[2].unlessOnFocusedWorkspace)
    }

    @Test func `Bad window rules fail`() {
        assertError("[[rules]]\napp-id = 'x'\n", path: "rules[0].run", line: 1, contains: "every rule needs 'run'")
        assertError("[[rules]]\ntitle = '('\nrun = 'x'\n", path: "rules[0].title", line: 2, contains: "not a valid regex")
        assertError("[[rules]]\napp-id-regex = '['\nrun = 'x'\n", path: "rules[0].app-id-regex", line: 2, contains: "not a valid regex")
        assertError("[[rules]]\nkind = 'popup'\nrun = 'x'\n", path: "rules[0].kind", line: 2, contains: "'normal', 'dialog', 'sheet', 'panel'")
        assertError("[[rules]]\nunless-on-focused-workspace = 'yes'\nrun = 'x'\n", path: "rules[0].unless-on-focused-workspace", line: 2, contains: "expected true or false")
        assertError("[[borders.rules]]\napp-id = 'x'\nunless-on-focused-workspace = true\nenabled = false\n", path: "borders.rules[0].unless-on-focused-workspace", line: 3, contains: "unknown key")
        assertError("[[rules]]\nif.app-id = 'x'\nrun = 'y'\n", path: "rules[0].if", line: 2, contains: "unknown key")
    }

    @Test func hooks() throws {
        #expect(Config.default.hooks == Hooks())
        let hooks = try Config.parse("""
        [hooks]
        startup = 'exec-and-forget brew services restart sketchybar'
        workspace-changed = ['exec-and-forget sketchybar --trigger workspace_change']
        focus-changed = []
        focused-display-changed = 'move-mouse monitor-lazy-center'
        mode-changed = ['exec-and-forget sketchybar --trigger mode_changed', 'retile']
        display-changed = 'layout accordion'
        """).hooks
        #expect(hooks.startup == ["exec-and-forget brew services restart sketchybar"])
        #expect(hooks.workspaceChanged == ["exec-and-forget sketchybar --trigger workspace_change"])
        #expect(hooks.focusChanged == [])
        #expect(hooks.focusedDisplayChanged == ["move-mouse monitor-lazy-center"])
        #expect(hooks.modeChanged == ["exec-and-forget sketchybar --trigger mode_changed", "retile"])
        #expect(hooks.displayChanged == ["layout accordion"])
        assertError("[hooks]\nmode-changed = [1]\n", path: "hooks.mode-changed", line: 2, contains: "command string")
        assertError("[hooks]\nstartup = ['']\n", path: "hooks.startup", line: 2, contains: "can't be empty")
        assertError("[hooks]\non-startup = 'x'\n", path: "hooks.on-startup", line: 2, contains: "unknown key")
        assertError("after-startup-command = ['x']\n", path: "after-startup-command", line: 1, contains: "unknown key")
    }

    @Test func `Focus follows mouse`() throws {
        let defaults = Config.default.focusFollowsMouse
        #expect(defaults == FocusFollowsMouse())
        #expect(!defaults.enabled)
        #expect(defaults.delayMs == 100)
        #expect(defaults.accordionEdges)
        let ffm = try Config.parse("""
        [focus-follows-mouse]
        enabled = true
        delay-ms = 0
        accordion-edges = false
        """).focusFollowsMouse
        #expect(ffm.enabled)
        #expect(ffm.delayMs == 0)
        #expect(!ffm.accordionEdges)
        assertError("[focus-follows-mouse]\ndelay-ms = -1\n", path: "focus-follows-mouse.delay-ms", line: 2, contains: "0 or more")
        assertError("[focus-follows-mouse]\naccordion = true\n", path: "focus-follows-mouse.accordion", line: 2, contains: "unknown key")
    }

    @Test func `Keys of native Spaces are unknown`() {
        assertError("follow-space-order = true\n", path: "follow-space-order", line: 1, contains: "unknown key")
        assertError("[swipe]\nenabled = true\n", path: "swipe", line: 1, contains: "unknown key")
        assertError("[hooks]\nworkspace-changing = []\n", path: "hooks.workspace-changing", line: 2, contains: "unknown key")
    }

    @Test func `Animations and drag`() throws {
        #expect(Config.default.animations == Animations())
        #expect(Config.default.drag == Drag())
        let config = try Config.parse("""
        [animations]
        enabled = false
        duration-ms = 300
        [drag]
        placeholders = false
        split-trigger = 'alt'
        split-delay-ms = 250
        """)
        #expect(!config.animations.enabled)
        #expect(config.animations.durationMs == 300)
        #expect(!config.drag.placeholders)
        #expect(config.drag.splitTrigger == .alt)
        #expect(config.drag.splitDelayMs == 250)
        assertError("[drag]\nsplit-trigger = 'option'\n", path: "drag.split-trigger", line: 2, contains: "not one of")
        assertError("[drag]\nsplit-delay-ms = -1\n", path: "drag.split-delay-ms", line: 2, contains: "0 or more")
        assertError("[animations]\nduration-ms = -1\n", path: "animations.duration-ms", line: 2, contains: "0 to 1000")
        assertError("[drag]\nghost = true\n", path: "drag.ghost", line: 2, contains: "unknown key")
    }

    @Test func `Modifier sides`() throws {
        #expect(Config.default.modifiers == ModifierSides())
        let config = try Config.parse("[modifiers]\nalt = 'left'\nshift = 'right'\n")
        #expect(config.modifiers.alt == .left)
        #expect(config.modifiers.ctrl == .both)
        #expect(config.modifiers.shift == .right)
        assertError("[modifiers]\nalt = 'up'\n", path: "modifiers.alt", line: 2, contains: "'both', 'left', 'right'")
        assertError("[modifiers]\nfn = 'left'\n", path: "modifiers.fn", line: 2, contains: "unknown key")
    }

    @Test func `Load from missing file fails`() {
        let error = #expect(throws: ConfigError.self) {
            try Config.load(from: URL(fileURLWithPath: "/nonexistent/dinky.toml"))
        }
        if let error { #expect("\(error)".contains("/nonexistent/dinky.toml")) }
    }
}
