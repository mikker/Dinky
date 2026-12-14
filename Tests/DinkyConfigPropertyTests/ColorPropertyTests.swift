import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct Written: Sendable, CustomStringConvertible {
    var colour: String

    var description: String { colour.debugDescription }
}

private let hexDigits = Array("0123456789abcdefABCDEF")
private let strayCharacters = Array("#gGxX +-_.,１Ａ\u{301}\n\u{0}é") + hexDigits

private func writtenColours() -> Generator<Written, some SendableSequenceType> {
    let edit = zip(Gen.int(in: 0...9), Gen.int(in: 0...2), oneOf(strayCharacters).array(of: 0...2))
    return zip(oneOf(hexDigits).array(of: 0...9), Gen.bool(0.9), edit.optional(valueRate: 0.5)).map { digits, hash, edit in
        var characters = (hash ? ["#"] : []) + digits
        if let (position, removed, inserted) = edit {
            let start = min(position, characters.count)
            characters.replaceSubrange(start..<min(start + removed, characters.count), with: inserted)
        }
        return Written(colour: String(characters))
    }
}

struct ColorPropertyTests {
    @Test func `Any hex colour in either case gives its components, opaque without an alpha`() async {
        let component = Gen.int(in: 0...255)
        await propertyCheck(count: 500, input: component.array(of: 3...4), Gen.bool.array(of: 8)) { components, uppercase in
            let digits = components.flatMap { [$0 / 16, $0 % 16] }.enumerated().map {
                let digit = String($1, radix: 16)
                return uppercase[$0] ? digit.uppercased() : digit
            }
            let expected = Color(red: Double(components[0]) / 255, green: Double(components[1]) / 255,
                                 blue: Double(components[2]) / 255, alpha: components.count == 4 ? Double(components[3]) / 255 : 1)
            #expect((try? Color(hex: "#" + digits.joined())) == expected)
        }
    }

    @Test func `A colour parses exactly when the schema's colour pattern accepts it`() async throws {
        let pattern = try schemaPattern("color")
        await propertyCheck(count: 1000, input: writtenColours()) { written in
            let parsed = try? Color(hex: written.colour)
            #expect((parsed != nil) == matchesWhole(pattern, written.colour))
            if let parsed {
                #expect([parsed.red, parsed.green, parsed.blue, parsed.alpha].allSatisfy { (0...1).contains($0) })
            }
        }
    }
}
