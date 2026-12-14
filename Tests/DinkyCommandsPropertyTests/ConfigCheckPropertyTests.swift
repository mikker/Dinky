import DinkyConfig
import PropertyBased
import Testing
@testable import DinkyCommands

private let modeNames = ["main", "resize", "service"]
private let keys = ["a", "b", "c", "d"]
private let hookNames = ["startup", "workspace-changing", "workspace-changed", "focus-changed", "focused-display-changed",
                         "mode-changed", "display-changed"]

private struct CommandSites: Sendable, CustomStringConvertible {
    var modes: [[[String]]?]
    var rules: [[String]]
    var hooks: [[String]]

    var description: String { "modes \(modes), rules \(rules), hooks \(hooks)" }

    var present: [String] { modeNames.indices.filter { modes[$0] != nil }.map { modeNames[$0] } }

    var places: [(place: String, commands: [String])] {
        let bindings = modeNames.indices.flatMap { index in
            (modes[index] ?? []).enumerated().map { ("mode.\(modeNames[index]).alt-\(keys[$0.offset])", $0.element) }
        }
        return bindings + rules.enumerated().map { ("rules[\($0.offset)].run", $0.element) }
            + hooks.enumerated().map { ("hooks.\(hookNames[$0.offset])", $0.element) }
    }

    func config() throws -> Config {
        var config = Config()
        for (index, bindings) in modes.enumerated() {
            guard let bindings else { continue }
            var mode = Mode()
            for (key, commands) in zip(keys, bindings) {
                mode.bindings[try KeyCombo("alt-\(key)")] = KeyBinding(commands)
            }
            config.modes[modeNames[index]] = mode
        }
        config.rules = rules.map { commands in
            var rule = WindowRule()
            rule.run = commands
            return rule
        }
        config.hooks.startup = hooks[0]
        config.hooks.workspaceChanging = hooks[1]
        config.hooks.workspaceChanged = hooks[2]
        config.hooks.focusChanged = hooks[3]
        config.hooks.focusedDisplayChanged = hooks[4]
        config.hooks.modeChanged = hooks[5]
        config.hooks.displayChanged = hooks[6]
        return config
    }

    func isRefused(_ text: String) -> Bool {
        guard let command = try? Command.parse(text) else { return true }
        if case .mode(let name) = command { return !present.contains(name) }
        return false
    }
}

private func commandSites() -> Generator<CommandSites, some SendableSequenceType> {
    let command = Gen.frequency(
        (3, spellings(text: freePieces).map(\.line)),
        (2, soups().map(\.line)),
        (2, oneOf(["mode main", "mode resize", "mode service", "mode nope", "mode", "mode ''"]))
    )
    let commands = command.array(of: 0...2)
    return zip(commands.array(of: 0...keys.count).optional().array(of: modeNames.count), commands.array(of: 0...3),
               commands.array(of: hookNames.count))
        .map { CommandSites(modes: $0.0, rules: $0.1, hooks: $0.2) }
}

struct ConfigCheckPropertyTests {
    @Test func `Every command a config runs that would be refused is an error at its place, in order`() async {
        await propertyCheck(count: 200, input: commandSites()) { sites in
            let findings = checkConfig(try sites.config())
            let warnings = findings.prefix { $0.level == .warning }, errors = findings.dropFirst(warnings.count)
            #expect(warnings.count == (sites.present.contains("main") ? 0 : 1))
            let refused = sites.places.flatMap { site in site.commands.filter(sites.isRefused).map { _ in site.place } }
            #expect(errors.map(\.level) == refused.map { _ in .error })
            for (finding, place) in zip(errors, refused) where !finding.message.hasPrefix("\(place): ") {
                Issue.record("expected an error at \(place), found \(finding.message.debugDescription)")
                return
            }
        }
    }
}
