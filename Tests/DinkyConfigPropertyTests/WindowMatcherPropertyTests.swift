import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct Selectors: Sendable {
    var appId, appIdRegex, appName, title, windowIdentifier, excludeWindowIdentifier, kind: String?

    var matcher: WindowMatcher {
        var matcher = WindowMatcher()
        matcher.appId = appId
        matcher.appIdRegex = appIdRegex
        matcher.appName = appName
        matcher.title = title
        matcher.windowIdentifier = windowIdentifier
        matcher.excludeWindowIdentifier = excludeWindowIdentifier
        matcher.kind = kind.flatMap(WindowKind.init)
        return matcher
    }

    var toml: [String] {
        [("app-id", appId), ("app-id-regex", appIdRegex), ("app-name", appName), ("title", title),
         ("window-identifier", windowIdentifier), ("exclude-window-identifier", excludeWindowIdentifier), ("kind", kind)]
            .compactMap { key, value in value.map { "\(key) = \(tomlString($0))" } }
    }
}

private struct Facts: Sendable {
    var appId, appName: String?
    var title: String
    var kind, identifier: String?
}

private let texts = ["", "com.apple.Music", "com.apple.finder", "org.example.Editor", "Music", "Finder", "Document 1",
                     "DocumentSettingsWindow", "settings", "日本語", "line one\nline two", "ÉCOLE", "I", "a.b"]
private let searches = ["^$", ".*", "music", "^com\\.apple\\.", "settings$", "^DocumentSettingsWindow$", "a|b", "[A-Z]+ \\d",
                        "(?-i)Music", "日本", "\\bDocument\\b", "x*", "(?=S)", "école", ".", "^line two$", "i"]
private let kinds = ["normal", "dialog", "sheet", "panel"]

private func selectors() -> Generator<Selectors, some SendableSequenceType> {
    let search = oneOf(searches).optional(valueRate: 0.3)
    return zip(oneOf(texts).optional(valueRate: 0.3), search, search, search, search, search, oneOf(kinds).optional(valueRate: 0.3))
        .map {
            Selectors(appId: $0, appIdRegex: $1, appName: $2, title: $3, windowIdentifier: $4, excludeWindowIdentifier: $5, kind: $6)
        }
}

private func facts() -> Generator<Facts, some SendableSequenceType> {
    let text = oneOf(texts)
    return zip(text.optional, text.optional, text, oneOf(kinds).optional, text.optional)
        .map { Facts(appId: $0, appName: $1, title: $2, kind: $3, identifier: $4) }
}

private func found(_ pattern: String?, in text: String?) -> Bool? {
    guard let pattern else { return nil }
    guard let text, let search = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return false }
    return search.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
}

private func expectedMatch(_ selectors: Selectors, _ facts: Facts) -> Bool {
    (selectors.appId == nil || selectors.appId == facts.appId) && (selectors.kind == nil || selectors.kind == facts.kind)
        && found(selectors.appIdRegex, in: facts.appId) ?? true && found(selectors.appName, in: facts.appName) ?? true
        && found(selectors.title, in: facts.title) ?? true && found(selectors.windowIdentifier, in: facts.identifier) ?? true
        && !(found(selectors.excludeWindowIdentifier, in: facts.identifier) ?? false)
}

private func matches(_ selectors: Selectors, _ facts: Facts) -> Bool {
    selectors.matcher.matches(appId: facts.appId, appName: facts.appName, title: facts.title,
                              kind: facts.kind.flatMap(WindowKind.init), windowIdentifier: facts.identifier)
}

private struct WrittenSelector: Sendable, CustomStringConvertible {
    var key: String
    var pattern: String
    var text: String

    var toml: String { "[[rules]]\n\(key) = \(tomlString(pattern))\nrun = 'layout floating'\n" }
    var description: String { "\(key) = \(pattern.debugDescription) against \(text.debugDescription)" }
}

private let patternPieces = ["(", ")", "[", "]", "{", "}", "*", "+", "?", "|", "\\", "^", "$", ".", "a", "b", "1", ",", "-", ":", "=",
                             "!", "<", ">", "é", "日", "\u{0}", "\n", "\"", "'", "#", " ", "(?i)", "\\p{L}", "{2,}", "(?<n>", "\\k<n>",
                             "\\1", "[[:alpha:]]", "\\Q", "\\E", "\\x{110000}", "\\u{", "(?#", "*+", "{99999}", "\\d", "\u{1F408}"]

private func writtenSelectors() -> Generator<WrittenSelector, some SendableSequenceType> {
    let key = oneOf(["app-id-regex", "app-name", "title", "window-identifier", "exclude-window-identifier"])
    let pattern = Gen.frequency((3, oneOf(patternPieces).array(of: 0...6).map { $0.joined() }), (1, oneOf(searches)))
    return zip(key, pattern, oneOf(texts)).map { WrittenSelector(key: $0, pattern: $1, text: $2) }
}

private struct BorderRuleSettings: Sendable {
    var selectors: Selectors
    var enabled: Bool?
    var width, activeWidth: Int?
}

private struct BorderSettings: Sendable, CustomStringConvertible {
    var enabled: Bool
    var width: Int
    var activeWidth: Int?
    var excludeApps: [String]
    var rules: [BorderRuleSettings]
    var window: Facts

    var toml: String {
        var lines = ["[borders]", "enabled = \(enabled)", "width = \(width)", "exclude-apps = [\(excludeApps.map(tomlString).joined(separator: ", "))]"]
        if let activeWidth { lines.append("active-width = \(activeWidth)") }
        for rule in rules {
            lines.append("[[borders.rules]]")
            lines += rule.selectors.toml
            lines += [rule.enabled.map { "enabled = \($0)" }, rule.width.map { "width = \($0)" },
                      rule.activeWidth.map { "active-width = \($0)" }].compactMap { $0 }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    var description: String { "\(window) with:\n\(toml)" }
}

private func borderSettings() -> Generator<BorderSettings, some SendableSequenceType> {
    let width = Gen.int(in: 0...9)
    let rule = zip(selectors(), Gen.bool.optional(valueRate: 0.5), width.optional(valueRate: 0.5), width.optional(valueRate: 0.5))
        .map { selectors, enabled, width, activeWidth in
            BorderRuleSettings(selectors: selectors, enabled: enabled ?? (width == nil && activeWidth == nil ? true : nil),
                               width: width, activeWidth: activeWidth)
        }
    return zip(Gen.bool(0.9), width, width.optional, oneOf(texts).array(of: 0...2), rule.array(of: 0...4), facts())
        .map { BorderSettings(enabled: $0, width: $1, activeWidth: $2, excludeApps: $3, rules: $4, window: $5) }
}

struct WindowMatcherPropertyTests {
    @Test func `A window matches exactly when every supplied selector does and the exclusion does not`() async {
        await propertyCheck(count: 1000, input: selectors(), facts()) { selectors, facts in
            #expect(matches(selectors, facts) == expectedMatch(selectors, facts))
        }
    }

    @Test func `A fact no selector reads does not change the match`() async {
        await propertyCheck(count: 1000, input: selectors(), facts(), facts()) { selectors, facts, other in
            var changed = facts
            if selectors.appId == nil, selectors.appIdRegex == nil { changed.appId = other.appId }
            if selectors.appName == nil { changed.appName = other.appName }
            if selectors.title == nil { changed.title = other.title }
            if selectors.kind == nil { changed.kind = other.kind }
            if selectors.windowIdentifier == nil, selectors.excludeWindowIdentifier == nil { changed.identifier = other.identifier }
            #expect(matches(selectors, changed) == matches(selectors, facts))
        }
    }

    @Test func `A rule's regex loads as written and searches without trapping when it is valid, else the error names its selector`() async {
        await propertyCheck(count: 500, input: writtenSelectors()) { written in
            let valid = (try? NSRegularExpression(pattern: written.pattern, options: .caseInsensitive)) != nil
            do throws(ConfigError) {
                let rule = try Config.parse(written.toml).rules[0]
                #expect(valid)
                var expected = WindowMatcher()
                switch written.key {
                case "app-id-regex": expected.appIdRegex = written.pattern
                case "app-name": expected.appName = written.pattern
                case "title": expected.title = written.pattern
                case "window-identifier": expected.windowIdentifier = written.pattern
                default: expected.excludeWindowIdentifier = written.pattern
                }
                #expect(rule.match == expected)
                _ = rule.match.matches(appId: written.text, appName: written.text, title: written.text, kind: nil,
                                       windowIdentifier: written.text)
            } catch {
                #expect(!valid)
                #expect(error.path == "rules[0].\(written.key)")
                #expect(error.message.contains("is not a valid regex"))
            }
        }
    }

    @Test func `The last matching border rule decides, and the switch and excluded apps veto it`() async {
        await propertyCheck(count: 500, input: borderSettings()) { settings in
            let borders: Borders
            do {
                borders = try Config.parse(settings.toml).borders
            } catch {
                Issue.record("\(error)")
                return
            }
            let window = settings.window
            let style = borders.style(bundleID: window.appId, appName: window.appName, title: window.title,
                                      kind: window.kind.flatMap(WindowKind.init), identifier: window.identifier)
            let rule = settings.rules.last { expectedMatch($0.selectors, window) }
            let vetoed = !settings.enabled || window.appId.map(settings.excludeApps.contains) ?? false
            guard !vetoed, rule?.enabled ?? true else {
                #expect(style == nil)
                return
            }
            let width = rule?.width ?? settings.width
            let activeWidth = rule?.activeWidth ?? rule?.width ?? settings.activeWidth ?? settings.width
            #expect(style == BorderStyle(width: Double(width), activeWidth: Double(activeWidth)))
        }
    }
}
