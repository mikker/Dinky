import Foundation
import PropertyBased
import Testing

func oneOf<Element: Sendable>(_ elements: [Element]) -> Generator<Element, some SendableSequenceType> {
    Gen.int(in: elements.indices).map { elements[$0] }
}

func schemaPattern(_ definition: String) throws -> NSRegularExpression {
    let schema = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "docs/schemas/dinky.json")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: schema)) as? [String: Any]
    let definitions = json?["definitions"] as? [String: [String: Any]]
    return try NSRegularExpression(pattern: #require(definitions?[definition]?["pattern"] as? String))
}

func matchesWhole(_ pattern: NSRegularExpression, _ text: String) -> Bool {
    let whole = NSRange(text.startIndex..., in: text)
    return pattern.firstMatch(in: text, range: whole)?.range == whole
}

func tomlString(_ text: String) -> String {
    var toml = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": toml += "\\\""
        case "\\": toml += "\\\\"
        case " "..."~": toml.unicodeScalars.append(scalar)
        default: toml += "\\U" + String(repeating: "0", count: 8 - String(scalar.value, radix: 16).count) + String(scalar.value, radix: 16)
        }
    }
    return toml + "\""
}
