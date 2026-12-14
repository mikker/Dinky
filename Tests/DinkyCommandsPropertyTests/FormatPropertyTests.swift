import PropertyBased
import Testing
@testable import DinkyCommands

private let columnVariables = ["a", "b", "c"]

private struct Table: Sendable, CustomStringConvertible {
    var columns: [[Format.Part]]
    var rows: [[String: String]]

    var format: String {
        columns.map { FormatSpelling(writing: $0).string }.joined(separator: "%{right-padding}")
    }

    var description: String { "\(format.debugDescription) with \(rows)" }

    func cell(_ column: [Format.Part], of row: [String: String]) -> String {
        column.map { part in
            switch part {
            case .text(let text): text
            case .variable("newline"): "\n"
            case .variable("tab"): "\t"
            case .variable(let name): row[name] ?? ""
            }
        }.joined()
    }

    var expected: String {
        let cells = rows.map { row in columns.map { cell($0, of: row) } }
        return cells.map { row in
            row.enumerated().map { index, cell in
                guard index < row.count - 1 else { return cell }
                let width = cells.map { $0[index].count }.max() ?? 0
                return cell + String(repeating: " ", count: width - cell.count)
            }.joined()
        }.joined(separator: "\n")
    }
}

private func tables() -> Generator<Table, some SendableSequenceType> {
    let part = Gen.frequency(
        (2, text(inkPieces + spacePieces, of: 1...3).map { Format.Part.text($0) }),
        (3, oneOf(columnVariables + ["newline", "tab"]).map { Format.Part.variable($0) })
    )
    let row = text(freePieces, of: 0...4).optional().array(of: columnVariables.count).map { values in
        Dictionary(uniqueKeysWithValues: zip(columnVariables, values).compactMap { name, value in value.map { (name, $0) } })
    }
    return zip(part.array(of: 0...3).array(of: 1...4), row.array(of: 0...5)).map { Table(columns: $0.0, rows: $0.1) }
}

struct FormatPropertyTests {
    @Test func `A format parses into the text and variables it was written from`() async {
        let variables = WindowQuery.variables
        await propertyCheck(count: 1000, input: formats(variables: variables, text: inkPieces + spacePieces)) { written in
            let format = try Format(written.string, variables: variables)
            #expect(format.parts == written.parts)
        }
    }

    @Test func `A format with an unknown or unclosed variable is rejected with a message naming it`() async {
        let variables = MonitorQuery.variables
        let unknown = oneOf(WindowQuery.variables.filter { !variables.contains($0) } + ["", " ", "Monitor-Id", "monitor-id ", "%{tab"])
        let formats = formats(variables: variables, text: inkPieces + spacePieces)
        await propertyCheck(count: 1000, input: zip(formats, formats, unknown, Gen.bool)) { before, after, name, closed in
            let unclosed = String(String.UnicodeScalarView(after.string.unicodeScalars.filter { $0 != "}" }))
            let string = before.string + "%{" + name + (closed ? "}" : "") + unclosed
            let error = #expect(throws: CommandError.self, "\(string.debugDescription) parsed") {
                try Format(string, variables: variables)
            }
            let expected = closed ? "unknown format variable '%{\(name)}'" : "unclosed '%{'"
            #expect(error?.message.contains(expected) == true, "\(error?.message ?? "")")
        }
    }

    @Test func `Rendering pads each column to its widest value`() async {
        await propertyCheck(count: 1000, input: tables()) { table in
            let format = try Format(table.format, variables: columnVariables)
            #expect(format.render(table.rows) == table.expected)
        }
    }
}
