import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private let edges = ["horizontal", "vertical", "top", "bottom", "left", "right"]

private struct Overrides: Sendable {
    var pattern: String
    var gaps: [Int?]
    var gapsForm: Int
    var fullscreenWidth: Int?
    var loneWindowWidth: Int?
}

private struct Screen: Sendable {
    var name: String
    var isMain: Bool
    var count: Int
}

private struct Cascade: Sendable, CustomStringConvertible {
    var gaps: [Int?]
    var gapsForm: Int
    var fullscreenWidth: Int?
    var loneWindowWidth: Int?
    var displays: [Overrides]
    var workspace: Overrides?
    var workspaceDisplays: [Overrides]
    var screen: Screen

    var toml: String {
        var lines = widthLines(fullscreenWidth, loneWindowWidth)
        lines += gapLines(gaps, form: gapsForm, table: "gaps")
        for display in displays {
            lines.append("[display.'\(display.pattern)']")
            lines += widthLines(display.fullscreenWidth, display.loneWindowWidth)
            lines += gapLines(display.gaps, form: display.gapsForm, table: "display.'\(display.pattern)'.gaps")
        }
        if let workspace {
            lines.append("[workspace.3]")
            lines += widthLines(workspace.fullscreenWidth, workspace.loneWindowWidth)
        }
        for display in workspaceDisplays {
            lines.append("[workspace.3.display.'\(display.pattern)']")
            lines += widthLines(display.fullscreenWidth, display.loneWindowWidth)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    var description: String { "on \(screen):\n\(toml)" }
}

private func width(_ tenths: Int?) -> Double? {
    tenths.map { Double($0) / 10 }
}

private func widthLines(_ fullscreenWidth: Int?, _ loneWindowWidth: Int?) -> [String] {
    [fullscreenWidth.map { "fullscreen-width = \(width($0)!)" }, loneWindowWidth.map { "lone-window-width = \(width($0)!)" }]
        .compactMap { $0 }
}

private func gapLines(_ gaps: [Int?], form: Int, table: String) -> [String] {
    let inner = Array(gaps[..<2]), outer = Array(gaps[2...])
    func group(_ name: String, _ values: [Int?], _ names: [String]) -> [String] {
        let set = zip(names, values).compactMap { name, value in value.map { (name, $0) } }
        if set.isEmpty { return [] }
        if set.count == values.count, Set(set.map(\.1)).count == 1, form % 2 == 0 { return ["\(name) = \(set[0].1)"] }
        if form % 3 == 0 { return ["\(name) = { " + set.map { "\($0) = \($1)" }.joined(separator: ", ") + " }"] }
        return set.map { "\(name).\($0) = \($1)" }
    }
    let lines = group("inner", inner, Array(edges[..<2])) + group("outer", outer, Array(edges[2...]))
    return lines.isEmpty ? [] : ["[\(table)]"] + lines
}

private func cascades() -> Generator<Cascade, some SendableSequenceType> {
    let gaps = Gen.frequency(
        (2, Gen.int(in: -20...60).optional(valueRate: 0.4).array(of: 6)),
        (1, Gen.int(in: -20...60).map { [Int?](repeating: $0, count: 6) })
    )
    let tenths = Gen.int(in: 1...10).optional(valueRate: 0.4)
    let pattern = oneOf(["main", "secondary", "dell", "DELL U27", "built-in", "retina display", "lg", "l"])
    let overrides = zip(pattern, gaps, Gen.int(in: 0...5), tenths, tenths)
        .map { Overrides(pattern: $0, gaps: $1, gapsForm: $2, fullscreenWidth: $3, loneWindowWidth: $4) }
    let distinct = overrides.array(of: 0...4).map { tables in
        tables.enumerated().filter { index, table in !tables[..<index].contains { $0.pattern == table.pattern } }.map(\.element)
    }
    let screen = zip(oneOf(["DELL U2723QE", "Built-in Retina Display", "LG UltraFine", ""]), Gen.bool, Gen.int(in: 1...3))
        .map { Screen(name: $0, isMain: $1, count: $2) }
    return zip(gaps, Gen.int(in: 0...5), tenths, tenths, distinct, overrides.optional, distinct, screen).map {
        Cascade(gaps: $0, gapsForm: $1, fullscreenWidth: $2, loneWindowWidth: $3, displays: $4, workspace: $5,
                workspaceDisplays: $6, screen: $7)
    }
}

private func matches(_ pattern: String, _ screen: Screen) -> Bool {
    switch pattern {
    case "main": screen.isMain
    case "secondary": screen.count == 2 && !screen.isMain
    default: screen.name.lowercased().contains(pattern.lowercased())
    }
}

private func specificity(_ pattern: String) -> Int {
    pattern == "main" || pattern == "secondary" ? -1 : pattern.count
}

private func matching(_ tables: [Overrides], _ screen: Screen) -> [Overrides]? {
    let matching = tables.filter { matches($0.pattern, screen) }.sorted { specificity($0.pattern) < specificity($1.pattern) }
    return Set(matching.map { specificity($0.pattern) }).count == matching.count ? matching : nil
}

struct DisplayCascadePropertyTests {
    @Test func `Gaps and widths on a display come from the most specific table that sets them`() async {
        await propertyCheck(count: 500, input: cascades()) { cascade in
            let config: Config
            do {
                config = try Config.parse(cascade.toml)
            } catch {
                Issue.record("\(error)")
                return
            }
            let screen = cascade.screen
            let monitor = Monitor(name: screen.name, isMain: screen.isMain, count: screen.count)
            guard let displays = matching(cascade.displays, screen),
                  let workspaceDisplays = matching(cascade.workspaceDisplays, screen) else { return }

            let general = cascade.gaps.map { $0 ?? 8 }
            let expected = edges.indices.map { edge in displays.last { $0.gaps[edge] != nil }?.gaps[edge] ?? general[edge] }
            let gaps = config.gaps(for: monitor)
            #expect([gaps.inner.horizontal, gaps.inner.vertical, gaps.outer.top, gaps.outer.bottom, gaps.outer.left,
                     gaps.outer.right] == expected)
            #expect(config.gaps == Gaps(inner: Inner(horizontal: general[0], vertical: general[1]),
                                        outer: Sides(top: general[2], bottom: general[3], left: general[4], right: general[5])))

            let onDisplay = workspaceDisplays.last
            let fullscreen = width(onDisplay?.fullscreenWidth ?? cascade.workspace?.fullscreenWidth
                ?? displays.last { $0.fullscreenWidth != nil }?.fullscreenWidth ?? cascade.fullscreenWidth) ?? 1
            let lone = width(onDisplay?.loneWindowWidth ?? cascade.workspace?.loneWindowWidth
                ?? displays.last { $0.loneWindowWidth != nil }?.loneWindowWidth ?? cascade.loneWindowWidth) ?? fullscreen
            #expect(config.fullscreenWidth(forWorkspace: 3, on: monitor) == fullscreen)
            #expect(config.loneWindowWidth(forWorkspace: 3, on: monitor) == lone)

            let unnumbered = width(displays.last { $0.fullscreenWidth != nil }?.fullscreenWidth ?? cascade.fullscreenWidth) ?? 1
            #expect(config.fullscreenWidth(forWorkspace: nil, on: monitor) == unnumbered)
            #expect(config.fullscreenWidth(forWorkspace: 4, on: monitor) == unnumbered)
            #expect(config.loneWindowWidth(forWorkspace: 4, on: monitor)
                == width(displays.last { $0.loneWindowWidth != nil }?.loneWindowWidth ?? cascade.loneWindowWidth) ?? unnumbered)
        }
    }
}
