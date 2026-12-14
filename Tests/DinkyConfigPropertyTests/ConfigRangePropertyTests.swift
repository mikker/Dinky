import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct Ranged: Sendable {
    var lines: [String] = []
    var key: String
    var path: String
    var range: ClosedRange<Double>
    var wholeNumbers = false
    var value: @Sendable (Config) -> Double?
}

private func widths(_ header: String?, _ path: String, fullscreen: @escaping @Sendable (Config) -> Double?,
                    lone: @escaping @Sendable (Config) -> Double?) -> [Ranged] {
    let lines = header.map { [$0] } ?? []
    return [
        Ranged(lines: lines, key: "fullscreen-width", path: path + "fullscreen-width", range: 0.1...1, value: fullscreen),
        Ranged(lines: lines, key: "lone-window-width", path: path + "lone-window-width", range: 0.1...1, value: lone),
    ]
}

private let fixedWorkspace = ["[workspace.2]", "layout = 'fixed'"]
private let borderRule = ["[[borders.rules]]"]
private let unbounded = Double.greatestFiniteMagnitude

private let ranged: [Ranged] = widths(nil, "", fullscreen: { $0.fullscreenWidth }, lone: { $0.loneWindowWidth })
    + widths("[display.main]", "display.main.", fullscreen: { $0.displays[0].fullscreenWidth },
             lone: { $0.displays[0].loneWindowWidth })
    + widths("[workspace.2]", "workspace.2.", fullscreen: { $0.workspaceLayouts[2]?.fullscreenWidth },
             lone: { $0.workspaceLayouts[2]?.loneWindowWidth })
    + widths("[workspace.2.display.main]", "workspace.2.display.main.",
             fullscreen: { $0.workspaceLayouts[2]?.displays[0].settings.fullscreenWidth },
             lone: { $0.workspaceLayouts[2]?.displays[0].settings.loneWindowWidth })
    + [
        Ranged(key: "workspaces", path: "workspaces", range: 1...unbounded, wholeNumbers: true) { Double($0.workspaces) },
        Ranged(lines: ["[scrolling]"], key: "column-width", path: "scrolling.column-width", range: 0.1...1) {
            $0.scrolling.columnWidth
        },
        Ranged(lines: ["[master]"], key: "size", path: "master.size", range: 0.1...0.9) { $0.master.size },
        Ranged(lines: ["[animations]"], key: "duration-ms", path: "animations.duration-ms", range: 0...1000, wholeNumbers: true) {
            Double($0.animations.durationMs)
        },
        Ranged(lines: ["[focus-follows-mouse]"], key: "delay-ms", path: "focus-follows-mouse.delay-ms", range: 0...unbounded,
               wholeNumbers: true) { Double($0.focusFollowsMouse.delayMs) },
        Ranged(lines: ["[drag]"], key: "split-delay-ms", path: "drag.split-delay-ms", range: 0...unbounded, wholeNumbers: true) {
            Double($0.drag.splitDelayMs)
        },
        Ranged(lines: fixedWorkspace, key: "rows", path: "workspace.2.rows", range: 1...unbounded, wholeNumbers: true) {
            ($0.workspaceLayouts[2]?.rows).map(Double.init)
        },
        Ranged(lines: fixedWorkspace, key: "columns", path: "workspace.2.columns", range: 1...unbounded, wholeNumbers: true) {
            ($0.workspaceLayouts[2]?.columns).map(Double.init)
        },
        Ranged(lines: ["[borders]"], key: "active-width", path: "borders.active-width", range: 0...unbounded) {
            $0.borders.activeWidth
        },
        Ranged(lines: borderRule, key: "width", path: "borders.rules[0].width", range: 0...unbounded) { $0.borders.rules[0].width },
        Ranged(lines: borderRule, key: "active-width", path: "borders.rules[0].active-width", range: 0...unbounded) {
            $0.borders.rules[0].activeWidth
        },
    ]

private struct Written: Sendable, CustomStringConvertible {
    var setting: Ranged
    var number: Double?
    var toml: String

    var description: String { toml.debugDescription }
}

private func written() -> Generator<Written, some SendableSequenceType> {
    let wholeNumber = Gen.frequency(
        (3, Gen.int(in: -3...3)),
        (2, Gen.int(in: 997...1003)),
        (1, Gen.int(in: -100_000...100_000)),
        (1, oneOf([Int.min, Int.min + 1, Int.max - 1, Int.max]))
    )
    let fraction = Gen.frequency(
        (3, oneOf([0.1, 0.9, 1, 0])),
        (3, zip(oneOf([0.1, 0.9, 1, 0]), Gen.bool).map { $1 ? $0.nextUp : $0.nextDown }),
        (2, Gen.double(in: -1...2)),
        (1, oneOf([-unbounded, -1e9, -Double.leastNonzeroMagnitude, Double.leastNonzeroMagnitude, 1e9, unbounded]))
    )
    let text = Gen.frequency(
        (6, wholeNumber.map { (Double?.some(Double($0)), String($0), true) }),
        (6, fraction.map { (Double?.some($0), "\($0)", false) }),
        (1, oneOf(["nan", "-nan", "inf", "+inf", "-inf"]).map { (Double?.none, $0, false) })
    )
    return zip(oneOf(ranged), text).map { setting, text in
        let (number, toml, isWhole) = text
        let lines = setting.lines + ["\(setting.key) = \(toml)"]
        return Written(setting: setting, number: setting.wholeNumbers && !isWhole ? nil : number,
                       toml: lines.joined(separator: "\n") + "\n")
    }
}

private struct NegativeSize: Sendable, CustomStringConvertible {
    var lines: [String]
    var key: String
    var path: String
    var size: Int

    var toml: String { (lines + ["\(key) = \(size)"]).joined(separator: "\n") + "\n" }
    var description: String { toml.debugDescription }
}

private func sizes() -> Generator<NegativeSize, some SendableSequenceType> {
    let places: [(lines: [String], key: String, path: String)] = [
        (["[accordion]"], "padding", "accordion.padding"),
        (["[gaps]"], "inner", "gaps.inner"), (["[gaps]"], "outer", "gaps.outer"),
        (["[gaps]"], "inner.horizontal", "gaps.inner.horizontal"), (["[gaps]"], "inner.vertical", "gaps.inner.vertical"),
        (["[gaps]"], "outer.top", "gaps.outer.top"), (["[gaps]"], "outer.bottom", "gaps.outer.bottom"),
        (["[gaps]"], "outer.left", "gaps.outer.left"), (["[gaps]"], "outer.right", "gaps.outer.right"),
        (["[display.main.gaps]"], "inner", "display.main.gaps.inner"),
        (["[display.main.gaps]"], "outer.left", "display.main.gaps.outer.left"),
        (["[borders]"], "width", "borders.width"),
    ]
    let size = Gen.frequency((4, Gen.int(in: -3...3)), (2, Gen.int(in: -5000...5000)), (1, oneOf([Int.min, Int.max])))
    return zip(Gen.int(in: places.indices), size).map {
        NegativeSize(lines: places[$0].lines, key: places[$0].key, path: places[$0].path, size: $1)
    }
}

struct ConfigRangePropertyTests {
    @Test func `A number loads exactly when it is in its key's documented range, else the error names the key`() async {
        await propertyCheck(count: 1000, input: written()) { written in
            let setting = written.setting
            let line = setting.lines.count + 1
            do throws(ConfigError) {
                let config = try Config.parse(written.toml)
                guard let number = written.number, setting.range.contains(number) else {
                    Issue.record("Loaded as \(setting.value(config).map { "\($0)" } ?? "nothing")")
                    return
                }
                #expect(setting.value(config) == number)
                #expect(config.warnings.isEmpty)
            } catch {
                if let number = written.number, setting.range.contains(number) { Issue.record("\(error)") }
                #expect(error.path == setting.path)
                #expect(error.line == line)
                #expect(error.description.contains(setting.path))
            }
        }
    }

    @Test func `A negative gap, padding or border width loads as written with one warning naming the key`() async {
        await propertyCheck(count: 500, input: sizes()) { size in
            do throws(ConfigError) {
                let config = try Config.parse(size.toml)
                let expected = size.size < 0 ? [ConfigWarning(
                    path: size.path, "should be 0 or more; still read as \(size.size)", line: size.lines.count + 1,
                    fix: ConfigFix(replace: String(size.size), with: "0")
                )] : []
                #expect(config.warnings == expected)
                let gaps = config.displays.first?.gaps ?? GapsPatch()
                let read: [String: Int?] = [
                    "accordion.padding": config.accordion.padding,
                    "gaps.inner": config.gaps.inner.horizontal, "gaps.outer": config.gaps.outer.top,
                    "gaps.inner.horizontal": config.gaps.inner.horizontal, "gaps.inner.vertical": config.gaps.inner.vertical,
                    "gaps.outer.top": config.gaps.outer.top, "gaps.outer.bottom": config.gaps.outer.bottom,
                    "gaps.outer.left": config.gaps.outer.left, "gaps.outer.right": config.gaps.outer.right,
                    "display.main.gaps.inner": gaps.horizontal, "display.main.gaps.outer.left": gaps.left,
                ]
                if size.path == "borders.width" {
                    #expect(config.borders.width == Double(size.size))
                } else {
                    #expect(read[size.path] == size.size)
                }
            } catch {
                Issue.record("\(error)")
            }
        }
    }
}
