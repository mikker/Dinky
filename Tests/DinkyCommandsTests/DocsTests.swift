import Foundation
import Testing
@testable import DinkyCommands

/// docs/commands.md is written by hand; `Command.all` owns the names, the docs the prose. These keep them in step.
struct DocsTests {
    private static let commands: String = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/commands.md")
        return try! String(contentsOf: url, encoding: .utf8)
    }()

    /// The contents of every `backticked` span and `<code>` element in `text`. A table cell writes code that has a
    /// `|` in it as `<code>`, with `&#124;` for the pipe, since kramdown keeps the backslash of `\|` in a code span.
    private static func spans(_ text: some StringProtocol) -> [String] {
        let backticked = text.split(separator: "`", omittingEmptySubsequences: false).enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        let elements = String(text).matches(of: #/<code>(.*?)</code>/#).map { match in
            [("&#124;", "|"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")].reduce(String(match.1)) { $0.replacing($1.0, with: $1.1) }
        }
        return backticked + elements
    }

    @Test func `Command table lists every command`() {
        // The first table's rows, up to the first line that isn't one.
        let rows = Self.commands.split(separator: "\n").drop { !$0.hasPrefix("|") }.prefix { $0.hasPrefix("|") }
        let names = rows.flatMap { row in
            // Cells split at pipes; a command's alternatives are `&#124;` inside `<code>`.
            let firstCell = row.split(separator: "|", omittingEmptySubsequences: false)[1]
            return Self.spans(firstCell).map { String($0.prefix { $0 != " " }) }
        }
        #expect(!names.isEmpty)
        #expect(Set(names) == Set(Command.all.map(\.name)))
    }

    @Test func `Every format variable is documented`() {
        let documented = Set(Self.spans(Self.commands))
        for name in WorkspaceQuery.variables + WindowQuery.variables + MonitorQuery.variables + Format.special {
            #expect(documented.contains(name) || documented.contains("%{\(name)}"), "\(name)")
        }
    }

    @Test func `Window targeting syntax stays in the help and manual`() {
        let targets: Set<String> = ["move-window-to-workspace", "move-window-to-display", "layout", "workspace-layout"]
        let manual = Self.spans(Self.commands)
        for doc in Command.all {
            #expect(doc.syntax.contains("--window-id <id>") == targets.contains(doc.name))
            if targets.contains(doc.name) {
                #expect(manual.contains { $0.hasPrefix("\(doc.name) ") && $0.contains("--window-id <id>") })
            }
        }
    }
}
