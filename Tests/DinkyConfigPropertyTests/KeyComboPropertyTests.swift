import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private let modifierWords = ["alt", "ctrl", "cmd", "shift", "hyper", "meh"]

private func modifiers(_ word: String) -> KeyCombo.Modifiers {
    switch word {
    case "alt": .alt
    case "ctrl": .ctrl
    case "cmd": .cmd
    case "shift": .shift
    case "hyper": [.alt, .ctrl, .cmd, .shift]
    default: [.alt, .ctrl, .shift]
    }
}

private let keyNames = KeyCombo.keyCodes.keys.sorted()

private let unknownWords = ["", "A", "ALT", "Alt", "option", "super", "f0", "f21", "f", "page", "up", "keypad", "bracket",
                            "é", "１", " ", "h ", " h", "h\n", "10", "aa", "return", "escape", "delete", "plus", "_"]

private struct Written: Sendable, CustomStringConvertible {
    var combo: String

    var description: String { combo.debugDescription }
}

private func writtenCombos() -> Generator<Written, some SendableSequenceType> {
    let word = Gen.frequency(
        (3, oneOf(modifierWords)),
        (3, oneOf(keyNames)),
        (1, oneOf(unknownWords))
    )
    let uppercased = Gen.int(in: 0...40).optional(valueRate: 0.1)
    return zip(word.array(of: 0...4), oneOf(["-", "-", "-", "-", "", "--", "+", " "]), uppercased).map { words, separator, uppercased in
        var characters = Array(words.joined(separator: separator))
        if let uppercased, uppercased < characters.count {
            characters[uppercased] = Character(characters[uppercased].uppercased())
        }
        return Written(combo: String(characters))
    }
}

private struct Bindings: Sendable, CustomStringConvertible {
    var keys: [String]

    var toml: String { (["[mode.main]"] + keys.enumerated().map { "\($1) = 'workspace \($0)'" }).joined(separator: "\n") + "\n" }
    var description: String { toml }
}

private func bindings() -> Generator<Bindings, some SendableSequenceType> {
    zip(oneOf(modifierWords).array(of: 0...3), oneOf(Array(keyNames.prefix(4)))).array(of: 0...5).map { combos in
        let keys = combos.map { ($0 + [$1]).joined(separator: "-") }
        return Bindings(keys: keys.enumerated().filter { !keys[..<$0.offset].contains($0.element) }.map(\.element))
    }
}

struct KeyComboPropertyTests {
    @Test func `Any modifiers with any key print in canonical order and parse back`() async {
        await propertyCheck(count: 500, input: Gen.int(in: 0...15), oneOf(keyNames)) { modifiers, key in
            let combo = KeyCombo(modifiers: KeyCombo.Modifiers(rawValue: modifiers), key: key)
            let canonical = (["alt", "ctrl", "cmd", "shift"].enumerated().filter { modifiers & 1 << $0.offset != 0 }.map(\.element)
                + [key]).joined(separator: "-")
            #expect(combo.description == canonical)
            #expect((try? KeyCombo(canonical)) == combo)
        }
    }

    @Test func `Modifier order, repetition and shorthands do not change the combo`() async {
        await propertyCheck(count: 500, input: oneOf(modifierWords).array(of: 0...6), oneOf(keyNames)) { words, key in
            let expected = KeyCombo(modifiers: words.reduce(into: []) { $0.formUnion(modifiers($1)) }, key: key)
            #expect((try? KeyCombo((words + [key]).joined(separator: "-"))) == expected)
        }
    }

    @Test func `A combo parses exactly when the schema's key pattern accepts it`() async throws {
        let pattern = try schemaPattern("keyCombo")
        await propertyCheck(count: 1000, input: writtenCombos()) { written in
            let parsed = try? KeyCombo(written.combo)
            #expect((parsed != nil) == matchesWhole(pattern, written.combo))
            if let parsed {
                #expect(KeyCombo.keyCodes[parsed.key] != nil)
                #expect((try? KeyCombo(parsed.description)) == parsed)
            }
        }
    }

    @Test func `Every binding loads under its combo, and a combo bound twice is an error naming the later key`() async {
        await propertyCheck(count: 500, input: bindings()) { bindings in
            var expected: [KeyCombo: KeyBinding] = [:]
            var repeated: String?
            for (index, key) in bindings.keys.enumerated() where repeated == nil {
                let words = key.split(separator: "-").map(String.init)
                let combo = KeyCombo(modifiers: words.dropLast().reduce(into: []) { $0.formUnion(modifiers($1)) }, key: words.last!)
                if expected[combo] == nil { expected[combo] = KeyBinding(["workspace \(index)"]) } else { repeated = key }
            }
            do throws(ConfigError) {
                let mode = try Config.parse(bindings.toml).modes["main"]
                #expect(repeated == nil)
                #expect(mode?.bindings == expected)
            } catch {
                #expect(error.path == repeated.map { "mode.main.\($0)" })
                #expect(error.message.contains("is bound twice"))
            }
        }
    }
}
