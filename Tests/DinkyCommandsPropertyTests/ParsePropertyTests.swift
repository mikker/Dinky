import DinkyLayout
import PropertyBased
import Testing
@testable import DinkyCommands

private struct Number: Sendable, CustomStringConvertible {
    var text: String
    var value: Int?

    init(_ value: Int) {
        text = "\(value)"
        self.value = value
    }

    init(outOfRange text: String) {
        self.text = text
    }

    var description: String { text }
}

private func numbers() -> Generator<Number, some SendableSequenceType> {
    let anchors = [0, Int(UInt32.max), Int.max - 3, Int.min + 3]
    let padding = String(repeating: "0", count: 20)
    return Gen.frequency(
        (3, zip(oneOf(anchors), Gen.int(in: -3...3)).map { Number($0.0 + $0.1) }),
        (2, Gen.int(in: -100_000...100_000).map { Number($0) }),
        (2, Gen.int(in: Int.min...Int.max).map { Number($0) }),
        (1, Gen<UInt64>.value(in: UInt64(Int.max) + 1...UInt64.max).map { Number(outOfRange: "\($0)") }),
        (1, Gen<UInt64>.value(in: UInt64(Int.max) + 2...UInt64.max).map { Number(outOfRange: "-\($0)") }),
        (1, Gen.int(in: 1...Int.max).map { Number(outOfRange: "\($0)" + padding) }),
        (1, Gen.int(in: 1...Int.max).map { Number(outOfRange: "-\($0)" + padding) })
    )
}

private func placements(of number: Number) -> [(line: String, expected: Command?)] {
    let text = number.text, value = number.value
    let counting = value.flatMap { $0 >= 1 ? $0 : nil }
    var monitor = WindowQuery(), workspace = WindowQuery(), display = WorkspaceQuery()
    if let counting {
        monitor.monitors = [.number(counting)]
        workspace.workspaces = [.number(counting)]
        display.monitors = [.number(counting)]
    }
    let signed = text.hasPrefix("-") ? text : "+" + text
    return [
        ("workspace \(text)", counting.map { .workspace(.number($0)) }),
        ("move-window-to-workspace \(text) --follow", counting.map { .moveWindowToWorkspace(.number($0), follow: true) }),
        ("focus-monitor \(text)", counting.map { .focusMonitorNumber($0) }),
        ("layout tiles --window-id \(text)", counting.flatMap { UInt32(exactly: $0) }.map { .targetWindow($0, .layout([.tiles])) }),
        ("list-windows --monitor \(text)", counting.map { _ in .listWindows(monitor) }),
        ("list-windows --workspace \(text)", counting.map { _ in .listWindows(workspace) }),
        ("list-workspaces --monitor \(text)", counting.map { _ in .listWorkspaces(display) }),
        ("resize width \(signed.dropFirst())", nil),
    ] + (value == 0 ? [] : [("resize smart \(signed)", value.map { .resize(.smart, by: $0) })])
}

private let junkWords = ["bogus", "--bogus", "-", "--", "", " ", "0", "-1", "1.5", "🙂", "--folow", "-follow", "follow",
                         "--window", "--Window-Id", "LEFT", "--help", "-h"]

private let flags = ["--follow", "--window-id", "--boundaries", "--boundaries-action", "--wrap-around", "--all", "--focused",
                     "--monitor", "--workspace", "--visible", "--empty", "--app-bundle-id", "--app-id", "--format", "--current"]

private func takesFreeText(_ command: Command) -> Bool {
    switch command {
    case .mode, .execAndForget: true
    default: false
    }
}

private let vocabulary = Command.all.map(\.name) + flags + [
    "prev", "next", "left", "down", "up", "right", "workspace", "all-monitors-outer-frame", "stop", "fail",
    "wrap-around-the-workspace", "wrap-around-all-monitors", "monitor-lazy-center", "window-lazy-center", "smart", "width",
    "height", "tiles", "accordion", "horizontal", "vertical", "auto", "h_tiles", "v_tiles", "h_accordion", "v_accordion",
    "floating", "tiling", "dwindle", "master", "scrolling", "on", "off", "toggle", "focused", "visible", "all", "yes", "no",
    "main", "%{window-id}", "%{workspace}", "%{monitor-id}", "%{right-padding}", "%{", "%{}", "%{nope}",
]

private let numberTexts = ["0", "1", "2", "-1", "+1", "+0", "-0", "007", "4294967295", "4294967296", "9223372036854775807",
                           "9223372036854775808", "-9223372036854775808", "-9223372036854775809",
                           "99999999999999999999999999999999", "+", "-", "1e3", "0x10", "1.5", "１", "+-1"]

struct Soup: Sendable, CustomStringConvertible {
    var words: [String]
    var quoted: Bool

    var line: String { quoted ? Command.line(words) : words.joined(separator: " ") }
    var description: String { line.debugDescription }
}

func soups() -> Generator<Soup, some SendableSequenceType> {
    let word = Gen.frequency(
        (6, oneOf(vocabulary)),
        (2, oneOf(numberTexts)),
        (2, text(freePieces, of: 0...3)),
        (1, Gen.int(in: 1...3000).map { String(repeating: "x", count: $0) })
    )
    return zip(oneOf(Command.all.map(\.name)).optional(valueRate: 0.8), word.array(of: 0...6), Gen.bool)
        .map { Soup(words: ($0.0.map { [$0] } ?? []) + $0.1, quoted: $0.2) }
}

struct ParsePropertyTests {
    @Test func `A command spelled as documented parses to that command`() async {
        let commands = spellings(text: freePieces).filter { if case .execAndForget = $0.command { false } else { true } }
        await propertyCheck(count: 1000, input: commands) { spelling in
            switch parsing(spelling.line) {
            case .success(let command):
                let parsed = withoutFormat(command)
                #expect(parsed.command == spelling.command)
                #expect(parsed.format == spelling.format)
            case .failure(let error):
                Issue.record("\(error.message)")
            }
        }
    }

    @Test func `A word that does not belong anywhere after the name is rejected`() async {
        let commands = spellings(text: plainPieces).filter { if case .execAndForget = $0.command { false } else { true } }
        await propertyCheck(count: 1000, input: zip(commands, oneOf(junkWords), Gen.int(in: 0...9))) { spelling, junk, place in
            var words = spelling.words
            words.insert(junk, at: 1 + place % words.count)
            let line = Command.line(words)
            #expect(throws: CommandError.self, "\(line.debugDescription) parsed") { try Command.parse(line) }
        }
    }

    @Test func `A misspelt flag is rejected`() async {
        let commands = spellings(text: plainPieces).filter { !takesFreeText($0.command) && $0.words.contains(where: flags.contains) }
        let slips = oneOf(["x", "s", "-", "="])
        await propertyCheck(count: 1000, input: zip(commands, Gen.int(in: 0...9), slips)) { spelling, place, slip in
            var words = spelling.words
            let written = words.indices.filter { flags.contains(words[$0]) }
            words[written[place % written.count]] += slip
            let line = Command.line(words)
            #expect(throws: CommandError.self, "\(line.debugDescription) parsed") { try Command.parse(line) }
        }
    }

    @Test func `A number in its range parses exactly and any other is rejected`() async {
        await propertyCheck(count: 1000, input: numbers()) { number in
            for (line, expected) in placements(of: number) {
                let parsed = try? Command.parse(line)
                if parsed != expected {
                    Issue.record("\(line) parsed as \(String(describing: parsed)), expected \(String(describing: expected))")
                    return
                }
            }
        }
    }

    @Test func `Any words parse or fail with an error that names the line`() async {
        await propertyCheck(count: 1000, input: soups()) { soup in
            let line = soup.line
            guard case .failure(let error) = parsing(line) else { return }
            #expect(error.input == line)
            if Command.words(line).isEmpty {
                #expect(error.message == "empty command")
            } else {
                #expect(error.message.contains("'\(line)'"))
            }
        }
    }
}
