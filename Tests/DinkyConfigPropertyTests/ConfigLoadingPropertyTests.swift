import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private enum ValueKind: Sendable {
    case boolean, integer, float, string, array, table, date, malformed
}

private struct Value: Sendable {
    var kind: ValueKind
    var toml: String
}

private struct Setting: Sendable {
    var header: String
    var key: String
    var accepts: Set<ValueKind>
    var valid: [String]
    var required = false

    var path: String {
        let table = header.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .replacingOccurrences(of: "'", with: "")
        let prefix = header.hasPrefix("[[") ? "\(table)[0]" : table
        return prefix.isEmpty ? key : "\(prefix).\(key)"
    }
}

private let booleans = ["true", "false"]
private let widths = ["1", "1.0", "0.1", "0.55"]
private let layouts = ["'tiles'", "'dwindle'", "'accordion'", "'scrolling'", "'master'"]
private let commands = ["'focus left'", "['layout floating', 'mode main']"]
private let patterns = ["'main'", "'secondary'", "['dell', 'lg']"]
private let regexes = ["'^Document'", "'(?i)settings$'", "'a|b'", "'日本語'"]
private let sides = ["'both'", "'left'", "'right'"]
private let gapSizes = ["8", "0", "-4"]

private func selectors(_ header: String) -> [Setting] {
    [
        Setting(header: header, key: "app-id", accepts: [.string], valid: ["'com.apple.Music'", "''"]),
        Setting(header: header, key: "app-id-regex", accepts: [.string], valid: regexes),
        Setting(header: header, key: "app-name", accepts: [.string], valid: regexes),
        Setting(header: header, key: "title", accepts: [.string], valid: regexes),
        Setting(header: header, key: "window-identifier", accepts: [.string], valid: regexes),
        Setting(header: header, key: "exclude-window-identifier", accepts: [.string], valid: regexes),
        Setting(header: header, key: "kind", accepts: [.string], valid: ["'normal'", "'dialog'", "'sheet'", "'panel'"]),
    ]
}

private func widthSettings(_ header: String) -> [Setting] {
    [
        Setting(header: header, key: "fullscreen-width", accepts: [.integer, .float], valid: widths),
        Setting(header: header, key: "lone-window-width", accepts: [.integer, .float], valid: widths),
    ]
}

private func gapSettings(_ header: String) -> [Setting] {
    [
        Setting(header: header, key: "inner", accepts: [.integer, .table],
                valid: gapSizes + ["{ horizontal = 8, vertical = 6 }", "{ vertical = -1 }", "{}"]),
        Setting(header: header, key: "outer", accepts: [.integer, .table],
                valid: gapSizes + ["{ top = 44, bottom = 8, left = 8, right = 8 }", "{ left = -8 }", "{}"]),
    ]
}

private func masterSettings(_ header: String) -> [Setting] {
    [
        Setting(header: header, key: "size", accepts: [.integer, .float], valid: ["0.6", "0.1", "0.9"]),
        Setting(header: header, key: "side", accepts: [.string], valid: ["'left'", "'right'", "'center'"]),
        Setting(header: header, key: "stack-layout", accepts: [.string], valid: ["'tiles'", "'accordion'"]),
    ]
}

private let settings: [Setting] = [
    Setting(header: "", key: "start-at-login", accepts: [.boolean], valid: booleans),
    Setting(header: "", key: "workspaces", accepts: [.integer], valid: ["5", "9", "12"]),
    Setting(header: "", key: "default-layout", accepts: [.string], valid: layouts + ["'fixed'"]),
    Setting(header: "", key: "default-tiling", accepts: [.boolean], valid: booleans),
    Setting(header: "", key: "follow-app-activation", accepts: [.boolean, .table],
            valid: booleans + ["{ enabled = false, exclude-apps = ['com.example.App'] }", "{}"]),
    Setting(header: "", key: "float-windows-without-fullscreen", accepts: [.boolean], valid: booleans),
] + widthSettings("") + [
    Setting(header: "[workspace.1]", key: "tiling", accepts: [.boolean], valid: booleans),
    Setting(header: "[workspace.1]", key: "layout", accepts: [.string], valid: layouts),
] + widthSettings("[workspace.1]") + masterSettings("[workspace.1.master]")
    + masterSettings("[workspace.1.display.built-in.master]") + [
    Setting(header: "[workspace.2]", key: "layout", accepts: [.string], valid: ["'fixed'"], required: true),
    Setting(header: "[workspace.2]", key: "columns", accepts: [.integer], valid: ["1", "2", "7"]),
    Setting(header: "[workspace.2]", key: "rows", accepts: [.integer], valid: ["1", "3"]),
    Setting(header: "[workspace.2]", key: "expand", accepts: [.string], valid: ["'rows'", "'columns'", "'accordion'"]),
    Setting(header: "[workspace.2.display.built-in]", key: "tiling", accepts: [.boolean], valid: booleans),
    Setting(header: "[workspace.2.display.built-in]", key: "columns", accepts: [.integer], valid: ["1", "4"]),
    Setting(header: "[workspace.2.display.built-in]", key: "rows", accepts: [.integer], valid: ["1", "2"]),
] + widthSettings("[workspace.2.display.built-in]") + [
    Setting(header: "[accordion]", key: "padding", accepts: [.integer], valid: ["30", "0", "-5"]),
    Setting(header: "[accordion]", key: "orientation", accepts: [.string], valid: ["'auto'", "'keep'"]),
    Setting(header: "[scrolling]", key: "column-width", accepts: [.integer, .float], valid: ["0.49", "0.1", "1"]),
] + masterSettings("[master]") + gapSettings("[gaps]") + widthSettings("[display.main]") + gapSettings("[display.main.gaps]")
    + widthSettings("[display.'DELL U3421WE']") + (1...5).map {
        Setting(header: "[workspace-to-display]", key: String($0), accepts: [.string, .array], valid: patterns)
    } + [
    Setting(header: "[borders]", key: "enabled", accepts: [.boolean], valid: booleans),
    Setting(header: "[borders]", key: "width", accepts: [.integer, .float], valid: ["4", "0", "2.5", "-2", "inf", "nan"]),
    Setting(header: "[borders]", key: "active-width", accepts: [.integer, .float], valid: ["4", "0", "0.5"]),
    Setting(header: "[borders]", key: "active-color", accepts: [.string], valid: ["'#e1e3e4'", "'#E1E3E480'"]),
    Setting(header: "[borders]", key: "inactive-color", accepts: [.string], valid: ["'#494d64'", "'#00000000'"]),
    Setting(header: "[borders]", key: "order", accepts: [.string], valid: ["'below'", "'above'"]),
    Setting(header: "[borders]", key: "exclude-apps", accepts: [.array], valid: ["[]", "['com.example.App', '']"]),
] + selectors("[[borders.rules]]") + [
    Setting(header: "[[borders.rules]]", key: "enabled", accepts: [.boolean], valid: booleans, required: true),
    Setting(header: "[[borders.rules]]", key: "width", accepts: [.integer, .float], valid: ["0", "2", "6.5"]),
    Setting(header: "[[borders.rules]]", key: "active-width", accepts: [.integer, .float], valid: ["0", "3"]),
    Setting(header: "[menu-bar]", key: "workspaces", accepts: [.string], valid: ["'current'", "'non-empty'", "'all'"]),
    Setting(header: "[menu-bar.labels]", key: "1", accepts: [.string], valid: ["'1'", "'dev'"]),
    Setting(header: "[menu-bar.labels]", key: "10", accepts: [.string], valid: ["'T'", "'0'"]),
    Setting(header: "[focus-follows-mouse]", key: "enabled", accepts: [.boolean], valid: booleans),
    Setting(header: "[focus-follows-mouse]", key: "delay-ms", accepts: [.integer], valid: ["0", "100"]),
    Setting(header: "[focus-follows-mouse]", key: "accordion-edges", accepts: [.boolean], valid: booleans),
    Setting(header: "[animations]", key: "enabled", accepts: [.boolean], valid: booleans),
    Setting(header: "[animations]", key: "duration-ms", accepts: [.integer], valid: ["0", "150", "1000"]),
    Setting(header: "[drag]", key: "placeholders", accepts: [.boolean], valid: booleans),
    Setting(header: "[drag]", key: "split-trigger", accepts: [.string],
            valid: ["'off'", "'hold'", "'alt'", "'ctrl'", "'cmd'", "'shift'"]),
    Setting(header: "[drag]", key: "split-delay-ms", accepts: [.integer], valid: ["0", "500"]),
] + ["alt", "ctrl", "cmd", "shift"].map {
    Setting(header: "[modifiers]", key: $0, accepts: [.string], valid: sides)
} + ["startup", "workspace-changed", "focus-changed", "focused-display-changed", "mode-changed", "display-changed"].map {
    Setting(header: "[hooks]", key: $0, accepts: [.string, .array], valid: commands + ["[]"])
} + selectors("[[rules]]") + [
    Setting(header: "[[rules]]", key: "run", accepts: [.string, .array], valid: commands, required: true),
] + ["alt-h", "ctrl-left", "hyper-1", "esc", "meh-page-up", "keypad-0"].map {
    Setting(header: "[mode.main]", key: $0, accepts: [.string, .array, .table],
            valid: commands + ["{ command = 'focus left', exclude-apps = ['com.example.App'] }"])
} + [
    Setting(header: "[mode.service]", key: "esc", accepts: [.string, .array, .table], valid: commands),
]

private let nestedArray = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
private let nestedTable = String(repeating: "{ a = ", count: 40) + "1" + String(repeating: " }", count: 40)

private let values: [Value] = ["true", "false"].map { Value(kind: .boolean, toml: $0) }
    + ["0", "1", "-1", "7", "1000", "1001", "9223372036854775807", "-9223372036854775808", "0x10", "0o7", "0b1",
       "1_000", "+1", "-0"].map { Value(kind: .integer, toml: $0) }
    + ["0.0", "0.1", "0.09", "1.0", "1.01", "0.9", "0.91", "-0.5", "1.5", "1.1", "6.0", "1e308", "1e999", "4.9e-324",
       "0e0", "99999999999999999999", "nan", "+nan", "-nan", "inf", "+inf", "-inf"].map { Value(kind: .float, toml: $0) }
    + ["''", "'x'", "' '", "\"tiles\"", "'é🐈日本語'", "\"\\u0000\"", "\"a\\nb\"", "'''\nmulti\nline\n'''", "'('", "'['",
       "'\\'", "'#e1e3e4'", "'main'", "'\u{202E}'", "'" + String(repeating: "a", count: 5000) + "'"]
        .map { Value(kind: .string, toml: $0) }
    + ["[]", "[1]", "['a']", "['a', 1]", "[[]]", "[{}]", "['']", "[' ']", "['x', ['y']]", "[1.1]", "[1979-05-21]",
       nestedArray, "[" + String(repeating: "'a', ", count: 2000) + "]"].map { Value(kind: .array, toml: $0) }
    + ["{}", "{ a = 1 }", "{ enabled = true }", "{ command = 'x' }", "{ top = 1 }", nestedTable]
        .map { Value(kind: .table, toml: $0) }
    + ["1979-05-27", "1979-05-21", "07:32:00", "1979-05-27T07:32:00Z", "1979-05-21 07:32:01"]
        .map { Value(kind: .date, toml: $0) }
    + ["x", "t", "f", "n", "i", "+", "-", "_", "tt", "test", "banana", "1.1.1", "1__0", "0x", "01", "1.", ".5",
       "+-1", "tru", "1e", "'", "\"\\q\"", "", "1979-13-45", "0_", "[x]", "[+]", "[1,",
       "{ a = x }", "{ a = "].map { Value(kind: .malformed, toml: $0) }

private struct WrongValue: Sendable, CustomStringConvertible {
    var setting: Setting
    var value: Value
    var toml: String

    var description: String { "\(setting.path) = \(value.toml) in:\n\(toml)" }
}

private let included = Gen.bool(0.3).array(of: settings.count)
private let choices = Gen.int(in: 0...5).array(of: settings.count)

private func document(_ included: [Bool], _ choices: [Int], replacing replaced: (index: Int, toml: String)? = nil) -> String {
    var headers = Set(settings.indices.filter { included[$0] || $0 == replaced?.index }.map { settings[$0].header })
    if headers.contains("[workspace.2.display.built-in]") { headers.insert("[workspace.2]") }
    var text = ""
    var header = ""
    for (index, setting) in settings.enumerated() where headers.contains(setting.header) {
        guard included[index] || setting.required || index == replaced?.index else { continue }
        if setting.header != header {
            header = setting.header
            text += "\(header)\n"
        }
        let toml = index == replaced?.index ? replaced!.toml : setting.valid[choices[index] % setting.valid.count]
        text += "\(setting.key) = \(toml)\n"
    }
    return text
}

private func wrongValues() -> Generator<WrongValue, some SendableSequenceType> {
    zip(included, choices, Gen.int(in: settings.indices), oneOf(values), Gen.bool)
        .map { included, choices, index, value, endsWithNewline in
            let toml = document(included, choices, replacing: (index, value.toml))
            return WrongValue(setting: settings[index], value: value, toml: endsWithNewline ? toml : String(toml.dropLast()))
        }
}

private func widthViolation(_ width: Double?, _ name: String) -> String? {
    guard let width, !(0.1...1).contains(width) else { return nil }
    return "\(name) is \(width)"
}

private func settingsViolation(_ settings: WorkspaceSettings, _ name: String) -> String? {
    if settings.rows < 1 || settings.columns < 1 { return "\(name) has \(settings.rows) rows, \(settings.columns) columns" }
    if let violation = widthViolation(settings.fullscreenWidth, "\(name) fullscreen-width")
        ?? widthViolation(settings.loneWindowWidth, "\(name) lone-window-width") { return violation }
    if let size = settings.master?.size, !(0.1...0.9).contains(size) { return "\(name) master.size is \(size)" }
    for display in settings.displays {
        if display.pattern == .name("") { return "\(name) has an empty display pattern" }
        if let violation = settingsViolation(display.settings, "\(name) on a display") { return violation }
    }
    return nil
}

private func matcherViolation(_ matcher: WindowMatcher, _ name: String) -> String? {
    for pattern in [matcher.appIdRegex, matcher.appName, matcher.title, matcher.windowIdentifier,
                    matcher.excludeWindowIdentifier].compactMap({ $0 })
    where (try? NSRegularExpression(pattern: pattern)) == nil {
        return "\(name) has the invalid regex '\(pattern)'"
    }
    return nil
}

private func commandsViolation(_ commands: [String], _ name: String, allowEmpty: Bool = false) -> String? {
    if commands.isEmpty, !allowEmpty { return "\(name) runs nothing" }
    if commands.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) { return "\(name) has a blank command" }
    return nil
}

private func violation(in config: Config) -> String? {
    if config.workspaces < 1 { return "\(config.workspaces) workspaces" }
    if let violation = widthViolation(config.fullscreenWidth, "fullscreen-width")
        ?? widthViolation(config.loneWindowWidth, "lone-window-width")
        ?? widthViolation(config.scrolling.columnWidth, "scrolling.column-width") { return violation }
    if !(0.1...0.9).contains(config.master.size) { return "master.size is \(config.master.size)" }
    if !(0...1000).contains(config.animations.durationMs) { return "animations.duration-ms is \(config.animations.durationMs)" }
    if config.focusFollowsMouse.delayMs < 0 { return "focus-follows-mouse.delay-ms is \(config.focusFollowsMouse.delayMs)" }
    if config.drag.splitDelayMs < 0 { return "drag.split-delay-ms is \(config.drag.splitDelayMs)" }
    for (number, settings) in config.workspaceLayouts {
        if number < 1 { return "workspace \(number) has settings" }
        if let violation = settingsViolation(settings, "workspace \(number)") { return violation }
    }
    for (number, patterns) in config.workspaceDisplays {
        if !(1...config.workspaces).contains(number) { return "workspace \(number) of \(config.workspaces) has a display" }
        if patterns.isEmpty || patterns.contains(.name("")) { return "workspace \(number) has an empty display pattern" }
    }
    for display in config.displays {
        if display.pattern == .name("") { return "a display table has an empty pattern" }
        if let violation = widthViolation(display.fullscreenWidth, "a display's fullscreen-width")
            ?? widthViolation(display.loneWindowWidth, "a display's lone-window-width") { return violation }
    }
    let borders = config.borders
    if !borders.width.isFinite { return "borders.width is \(borders.width)" }
    for width in [borders.activeWidth] + borders.rules.flatMap({ [$0.width, $0.activeWidth] }) {
        if let width, !(width.isFinite && width >= 0) { return "a border width is \(width)" }
    }
    for rule in borders.rules {
        if rule.enabled == nil, rule.width == nil, rule.activeWidth == nil { return "a border rule sets nothing" }
        if let violation = matcherViolation(rule.match, "a border rule") { return violation }
    }
    for (number, label) in config.menuBar.labels {
        if number < 1 { return "menu-bar.labels has workspace \(number)" }
        if label.isEmpty { return "menu-bar.labels.\(number) is empty" }
    }
    for rule in config.rules {
        if let violation = matcherViolation(rule.match, "a rule") ?? commandsViolation(rule.run, "a rule") { return violation }
    }
    let hooks = config.hooks
    for commands in [hooks.startup, hooks.workspaceChanged, hooks.focusChanged,
                     hooks.focusedDisplayChanged, hooks.modeChanged, hooks.displayChanged] {
        if let violation = commandsViolation(commands, "a hook", allowEmpty: true) { return violation }
    }
    for (name, mode) in config.modes {
        for (combo, binding) in mode.bindings {
            if KeyCombo.keyCodes[combo.key] == nil { return "mode \(name) binds the unknown key '\(combo.key)'" }
            if let violation = commandsViolation(binding.commands, "\(name) \(combo)") { return violation }
        }
    }
    return nil
}

private func recordViolation(parsing toml: String) {
    let lines = configLines(toml).count
    do throws(ConfigError) {
        let config = try Config.parse(toml)
        if let violation = violation(in: config) { Issue.record("Loaded with \(violation)") }
        for warning in config.warnings where warning.path.isEmpty || !(1...lines).contains(warning.line ?? 1) {
            Issue.record("Warning without a place in the file: \(warning)")
        }
    } catch {
        if error.message.isEmpty { Issue.record("Error without a message") }
        if let line = error.line, !(1...lines).contains(line) {
            Issue.record("Error on line \(line) of \(lines): \(error)")
        }
    }
}

private let headers = Array(Set(settings.map(\.header))).sorted() + [
    "[follow-app-activation]", "[display]", "[display.'']", "[workspace]", "[workspace.0]", "[workspace.01]",
    "[workspace.x]", "[workspace.1.display.'']", "[workspace.1.display.main.display.main]", "[mode]", "[mode.'']",
    "[mode.main.alt-h]", "[[mode.main]]", "[rules]", "[[borders]]", "[borders.rules]", "[gaps.inner]", "[gaps.outer]",
    "[[gaps]]", "[hooks.startup]", "[master]", "[unknown]", "[[unknown]]", "[a.b.c.d.e.f]",
    "[" + Array(repeating: "a", count: 40).joined(separator: ".") + "]",
]

private let keys = Array(Set(settings.map(\.key))).sorted() + [
    "gap", "\"\"", "'a.b'", "a.b.c", "1", "é", "workspaces", "enabled", "rules", "mode", "run",
    "orientation", "command", "exclude-apps", "horizontal", "vertical", "top", "bottom", "left", "right", "01", "'+1'",
    "6", "0", "-1", "shift-alt-h", "alt-ctrl-cmd-shift-1", "ALT-H", "alt-", "gaps.inner", "gaps.outer.top",
    "inner.horizontal", "outer.top", "display.main.gaps.inner", "9223372036854775808", "'" + String(repeating: "k", count: 3000) + "'",
]

private func anyValue() -> Generator<String, some SendableSequenceType> {
    Gen.frequency(
        (1, oneOf(values).map(\.toml)),
        (1, zip(oneOf(settings), Gen.int(in: 0...5)).map { $0.valid[$1 % $0.valid.count] })
    )
}

private func fragment() -> Generator<String, some SendableSequenceType> {
    Gen.frequency(
        (2, oneOf(headers)),
        (8, zip(oneOf(keys), anyValue()).map { "\($0) = \($1)" }),
        (2, zip(oneOf(settings), anyValue()).map { "\($0.header)\n\($0.key) = \($1)" }),
        (1, oneOf(["", "# comment", "\r", " ", "=", "[", "]", "[[", "''", "\"", "'''", "\u{0}", "\u{FEFF}", "a = 1 b = 2"]))
    )
}

private func mixedDocuments() -> Generator<String, some SendableSequenceType> {
    zip(fragment().array(of: 0...12), Gen.bool, Gen.int(in: 0...400).optional(valueRate: 0.2))
        .map { lines, endsWithNewline, cut in
            let toml = lines.joined(separator: "\n") + (endsWithNewline ? "\n" : "")
            return cut.map { String(toml.prefix($0)) } ?? toml
        }
}

private let defaultLines = Config.defaultTOML.components(separatedBy: "\n")
private let assignmentLines = defaultLines.indices.filter {
    !defaultLines[$0].hasPrefix("#") && defaultLines[$0].contains(" = ")
}

private func mutatedDefaults() -> Generator<String, some SendableSequenceType> {
    zip(zip(oneOf(assignmentLines), anyValue()).array(of: 1...4), Gen.int(in: 0...defaultLines.count).optional(valueRate: 0.2))
        .map { replacements, cut in
            var lines = defaultLines
            for (index, value) in replacements {
                lines[index] = lines[index].components(separatedBy: " = ")[0] + " = " + value
            }
            return lines.prefix(cut ?? lines.count).joined(separator: "\n")
        }
}

private let defaultCharacters = Array(Config.defaultTOML)
private let insertions = ["", "[", "]", "{", "}", "=", "'", "\"", "#", ".", ",", "\n", "\r\n", "\\", "+", "-", "_", "0", "x",
                          "é", "\u{0}", "\t", "'''", "\"\"\"", " = ", "[[", "]]"]

private func editedDefaults() -> Generator<String, some SendableSequenceType> {
    zip(Gen.int(in: 0..<defaultCharacters.count), Gen.int(in: 0...3), oneOf(insertions)).array(of: 1...4).map { edits in
        var characters = defaultCharacters
        for (position, removed, insertion) in edits {
            let start = min(position, characters.count)
            characters.replaceSubrange(start..<min(start + removed, characters.count), with: insertion)
        }
        return String(characters)
    }
}

struct ConfigLoadingPropertyTests {
    @Test func `A document of valid settings loads`() async {
        await propertyCheck(count: 200, input: zip(included, choices).map { document($0, $1) }) { toml in
            do {
                let config = try Config.parse(toml)
                if let violation = violation(in: config) { Issue.record("Loaded with \(violation)") }
            } catch {
                Issue.record("\(error)")
            }
        }
    }

    @Test func `A value of the wrong type is an error naming its key`() async {
        await propertyCheck(count: 500, input: wrongValues()) { wrong in
            let accepted = wrong.setting.accepts.contains(wrong.value.kind)
            do throws(ConfigError) {
                let config = try Config.parse(wrong.toml)
                if !accepted { Issue.record("Loaded") }
                if let violation = violation(in: config) { Issue.record("Loaded with \(violation)") }
            } catch {
                let path = wrong.setting.path
                if !accepted, wrong.value.kind != .malformed, error.path != path, !error.path.hasPrefix("\(path).") {
                    Issue.record("The error names '\(error.path)': \(error)")
                }
            }
        }
    }

    @Test func `Any mix of tables, keys and values loads or fails with an error`() async {
        await propertyCheck(count: 500, input: mixedDocuments()) { recordViolation(parsing: $0) }
    }

    @Test func `The default config with any values replaced loads or fails with an error`() async {
        await propertyCheck(count: 100, input: mutatedDefaults()) { recordViolation(parsing: $0) }
    }

    @Test func `The default config with any characters edited loads or fails with an error`() async {
        await propertyCheck(count: 100, input: editedDefaults()) { recordViolation(parsing: $0) }
    }
}
