import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct NamedDisplay: Sendable, CustomStringConvertible {
    var name: String
    var pattern: String

    var description: String { "'\(pattern)' on '\(name)'" }
}

private func flippingCase(_ text: String, _ flips: [Bool]) -> String {
    String(zip(text, flips).map { character, flips in
        guard flips, character.isASCII else { return character }
        return Character(character.isUppercase ? character.lowercased() : character.uppercased())
    })
}

private func namedDisplays() -> Generator<NamedDisplay, some SendableSequenceType> {
    let names = ["Built-in Retina Display", "PHILIPS FTV", "DELL U3421WE", "LG UltraFine", "Écran intégré", "iiyama PL2792Q", "디스플레이 1"]
    let others = ["x", "dell ", "built in", "ecran", "ı", "İ", "PL2792Q ", "1 ", "philips", "BUILT-IN", "ultrafine", "IIYAMA"]
    return zip(oneOf(names), Gen.int(in: 0...10), Gen.int(in: 1...12), Gen.bool.array(of: 12), oneOf(others).optional(valueRate: 0.3))
        .map { name, start, length, flips, other in
            let characters = Array(name)
            let part = String(characters[min(start, characters.count - 1)...].prefix(length))
            return NamedDisplay(name: name, pattern: other ?? flippingCase(part, flips))
        }
}

struct DisplayPatternPropertyTests {
    @Test func `A name pattern matches a display exactly when it is part of the name, whatever its case or the system's language`() async {
        await propertyCheck(count: 500, input: namedDisplays()) { display in
            let monitor = Monitor(name: display.name, isMain: true, count: 1)
            #expect(MonitorPattern.name(display.pattern).matches(monitor) == display.name.lowercased().contains(display.pattern.lowercased()))
        }
    }
}
