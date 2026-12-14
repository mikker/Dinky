import DinkyLayout
import PropertyBased
@testable import DinkyCommands

struct Spelling: Sendable, CustomStringConvertible {
    var command: Command
    var words: [String]
    var format: [Format.Part]?

    var line: String { Command.line(words) }
    var description: String { "\(words)" }
}

struct FormatSpelling: Sendable, CustomStringConvertible {
    var string = ""
    var parts: [Format.Part] = []

    init(writing parts: [Format.Part]) {
        for part in parts {
            switch part {
            case .variable(let name):
                string += "%{\(name)}"
                self.parts.append(part)
            case .text(let text):
                string += text
                if case .text(let before) = self.parts.last {
                    self.parts[self.parts.count - 1] = .text(before + text)
                } else {
                    self.parts.append(part)
                }
            }
        }
    }

    var description: String { string.debugDescription }
}

let inkPieces = ["a", "Z", "7", "'", "\"", "-", "--", "%", "}", "|", "=", "$", "\\", "é", "\u{301}", "🙂", "\u{200D}"]
let spacePieces = [" ", "\t", "\n", "\r\n", "\u{A0}", "\u{3000}"]
let freePieces = inkPieces + spacePieces + ["{"]
let plainPieces = ["a", "Z", "7", ".", "%", "|", "é", "🙂", " "]

func oneOf<Value: Sendable>(_ values: [Value]) -> Generator<Value, some SendableSequenceType> {
    Gen.int(in: values.indices).map { values[$0] }
}

func text(_ pieces: [String], of count: ClosedRange<Int>) -> Generator<String, some SendableSequenceType> {
    oneOf(pieces).array(of: count).map { $0.joined() }
}

func arranged<Item>(_ items: [Item], by code: Int) -> [Item] {
    var pool = items, code = code, result: [Item] = []
    while !pool.isEmpty {
        let count = pool.count
        result.append(pool.remove(at: code % count))
        code /= count
    }
    return result
}

func formats(variables: [String], text pieces: [String]) -> Generator<FormatSpelling, some SendableSequenceType> {
    let names = variables + Format.special
    let part = Gen.frequency(
        (1, text(pieces.filter { !$0.contains("{") }, of: 1...3).map { Format.Part.text($0) }),
        (1, oneOf(names).map { Format.Part.variable($0) })
    )
    return part.array(of: 0...5).map { FormatSpelling(writing: $0) }
}

func parsing(_ line: String) -> Result<Command, CommandError> {
    do {
        return .success(try Command.parse(line))
    } catch {
        return .failure(error)
    }
}

func withoutFormat(_ command: Command) -> (command: Command, format: [Format.Part]?) {
    switch command {
    case .listWindows(var query):
        let parts = query.format.parts
        query.format = WindowQuery().format
        return (.listWindows(query), parts)
    case .listWorkspaces(var query):
        let parts = query.format.parts
        query.format = WorkspaceQuery().format
        return (.listWorkspaces(query), parts)
    case .listMonitors(var query):
        let parts = query.format.parts
        query.format = MonitorQuery().format
        return (.listMonitors(query), parts)
    default:
        return (command, nil)
    }
}

private struct YesNo: Sendable {
    var value: Bool
    var words: [String]
}

private func yesNo(_ flag: String) -> Generator<YesNo?, some SendableSequenceType> {
    oneOf([nil, YesNo(value: true, words: [flag]), YesNo(value: true, words: [flag, "yes"]), YesNo(value: false, words: [flag, "no"])])
}

private func numbers() -> Generator<Int, some SendableSequenceType> {
    Gen.frequency((3, Gen.int(in: 1...12)), (1, Gen.int(in: 1...Int.max)))
}

private func windowIDs() -> Generator<UInt32?, some SendableSequenceType> {
    Gen.frequency((2, Gen<UInt32>.value(in: 1...99_999)), (1, Gen<UInt32>.value(in: 1...UInt32.max))).optional(valueRate: 0.4)
}

private func targeted(_ name: String, _ command: Command, _ groups: [[String]], window: UInt32?, order: Int) -> Spelling {
    let flag = window.map { [["--window-id", "\($0)"]] } ?? []
    return Spelling(command: window.map { .targetWindow($0, command) } ?? command,
                    words: [name] + arranged(groups + flag, by: order).flatMap { $0 })
}

private func workspaceTargets() -> Generator<(WorkspaceTarget, String), some SendableSequenceType> {
    Gen.frequency(
        (2, numbers().map { (WorkspaceTarget.number($0), "\($0)") }),
        (1, oneOf([(WorkspaceTarget.prev, "prev"), (.next, "next")]))
    )
}

private let directions: [(Direction, String)] = [(.left, "left"), (.down, "down"), (.up, "up"), (.right, "right")]

private let fixedSpellings: [Spelling] = [
    ("workspace-back-and-forth", Command.workspaceBackAndForth), ("fullscreen", .fullscreen),
    ("flatten-workspace-tree", .flattenWorkspaceTree), ("balance-sizes", .balanceSizes),
    ("swap-with-master", .swapWithMaster), ("retile", .retile), ("clear-minimum-sizes", .clearMinimumSizes),
    ("reload-config", .reloadConfig), ("debug-state", .debugState),
    ("list-modes", .listModes(current: false)), ("list-modes --current", .listModes(current: true)),
    ("enable on", .enable(.on)), ("enable off", .enable(.off)), ("enable toggle", .enable(.toggle)),
    ("move-mouse monitor-lazy-center", .moveMouse(.monitorLazyCenter)),
    ("move-mouse window-lazy-center", .moveMouse(.windowLazyCenter)),
    ("focus-monitor left", .focusMonitor(.left)), ("focus-monitor down", .focusMonitor(.down)),
    ("focus-monitor up", .focusMonitor(.up)), ("focus-monitor right", .focusMonitor(.right)),
    ("focus-monitor next", .focusMonitor(.next)), ("focus-monitor prev", .focusMonitor(.prev)),
].map { Spelling(command: $0.1, words: $0.0.split(separator: " ").map(String.init)) }

private func workspaceSpellings() -> Generator<Spelling, some SendableSequenceType> {
    Gen.frequency(
        (1, workspaceTargets().map { Spelling(command: .workspace($0.0), words: ["workspace", $0.1]) }),
        (2, zip(workspaceTargets(), Gen.bool, windowIDs(), Gen.int(in: 0...5)).map {
            targeted("move-window-to-workspace", .moveWindowToWorkspace($0.0.0, follow: $0.1),
                     [[$0.0.1]] + ($0.1 ? [["--follow"]] : []), window: $0.2, order: $0.3)
        }),
        (1, zip(oneOf([(DisplayTarget.prev, "prev"), (.next, "next")]), Gen.bool, windowIDs(), Gen.int(in: 0...5)).map {
            targeted("move-window-to-display", .moveWindowToDisplay($0.0.0, follow: $0.1),
                     [[$0.0.1]] + ($0.1 ? [["--follow"]] : []), window: $0.2, order: $0.3)
        }),
        (1, numbers().map { Spelling(command: .focusMonitorNumber($0), words: ["focus-monitor", "\($0)"]) })
    )
}

private func treeSpellings() -> Generator<Spelling, some SendableSequenceType> {
    let boundaries: [FocusBoundaries] = [.workspace, .allMonitorsOuterFrame]
    let actions: [BoundariesAction] = [.stop, .fail, .wrapAroundTheWorkspace, .wrapAroundAllMonitors]
    let dimensions: [ResizeDimension] = [.smart, .width, .height]
    let layouts: [LayoutName] = [.tiles, .accordion, .horizontal, .vertical, .auto, .hTiles, .vTiles, .hAccordion,
                                 .vAccordion, .floating, .tiling]
    let workspaceLayouts: [WorkspaceLayoutName] = [.dwindle, .master, .scrolling]
    let delta = Gen.frequency((3, Gen.int(in: -500...500)), (1, Gen.int(in: Int.min...Int.max)))
    return Gen.frequency(
        (3, zip(oneOf(directions), oneOf(boundaries), oneOf(actions), Gen.bool, Gen.bool, Gen.int(in: 0...5))
            .filter { $0.1 == .allMonitorsOuterFrame || $0.2 != .wrapAroundAllMonitors }
            .map { direction, boundaries, action, explicit, short, order in
                var groups = [[direction.1]]
                if boundaries != .workspace || explicit { groups.append(["--boundaries", boundaries.rawValue]) }
                if action == .wrapAroundTheWorkspace, short {
                    groups.append(["--wrap-around"])
                } else if action != .stop || explicit {
                    groups.append(["--boundaries-action", action.rawValue])
                }
                return Spelling(command: .focus(direction.0, boundaries: boundaries, action: action),
                                words: ["focus"] + arranged(groups, by: order).flatMap { $0 })
            }),
        (1, oneOf(directions).map { Spelling(command: .move($0.0), words: ["move", $0.1]) }),
        (1, oneOf(directions).map { Spelling(command: .joinWith($0.0), words: ["join-with", $0.1]) }),
        (2, zip(oneOf(dimensions), delta).map {
            Spelling(command: .resize($0.0, by: $0.1), words: ["resize", $0.0.rawValue, $0.1 < 0 ? "\($0.1)" : "+\($0.1)"])
        }),
        (2, zip(oneOf(layouts).array(of: 1...4), windowIDs(), Gen.int(in: 0...1)).map {
            targeted("layout", .layout($0.0), [$0.0.map(\.rawValue)], window: $0.1, order: $0.2)
        }),
        (2, zip(oneOf(workspaceLayouts).array(of: 1...4), windowIDs(), Gen.int(in: 0...1)).map {
            targeted("workspace-layout", .workspaceLayout($0.0), [$0.0.map(\.rawValue)], window: $0.1, order: $0.2)
        })
    )
}

private func monitorSpecs() -> Generator<[(MonitorSpec, String)], some SendableSequenceType> {
    Gen.frequency(
        (1, oneOf([(MonitorSpec.focused, "focused"), (.all, "all")])),
        (1, numbers().map { (MonitorSpec.number($0), "\($0)") })
    ).array(of: 1...3)
}

private func workspaceSpecs() -> Generator<[(WorkspaceSpec, String)], some SendableSequenceType> {
    Gen.frequency(
        (1, oneOf([(WorkspaceSpec.focused, "focused"), (.visible, "visible")])),
        (1, numbers().map { (WorkspaceSpec.number($0), "\($0)") })
    ).array(of: 1...3)
}

private func querySpellings(text pieces: [String]) -> Generator<Spelling, some SendableSequenceType> {
    let workspaces = zip(
        Gen.int(in: 0...3), monitorSpecs(), yesNo("--visible"), yesNo("--empty"),
        formats(variables: WorkspaceQuery.variables, text: pieces).optional(valueRate: 0.5), Gen.int(in: 0...23)
    ).map { scope, monitors, visible, empty, format, order in
        var query = WorkspaceQuery(), groups: [[String]] = []
        switch scope {
        case 1:
            query.monitors = [.all]
            groups.append(["--all"])
        case 2:
            query.monitors = monitors.map(\.0)
            groups.append(["--monitor"] + monitors.map(\.1))
        case 3:
            query.visible = true
            groups.append(["--focused"])
        default:
            break
        }
        if scope != 3, let visible {
            query.visible = visible.value
            groups.append(visible.words)
        }
        if let empty {
            query.empty = empty.value
            groups.append(empty.words)
        }
        if let format { groups.append(["--format", format.string]) }
        return Spelling(command: .listWorkspaces(query), words: ["list-workspaces"] + arranged(groups, by: order).flatMap { $0 },
                        format: format?.parts ?? query.format.parts)
    }
    let windows = zip(
        Gen.int(in: 0...2), monitorSpecs(), workspaceSpecs().array(of: 0...2), Gen.bool,
        zip(oneOf(["--app-bundle-id", "--app-id"]), text(pieces, of: 0...3)).optional(valueRate: 0.4),
        formats(variables: WindowQuery.variables, text: pieces).optional(valueRate: 0.5), Gen.int(in: 0...119)
    ).map { scope, monitors, workspaces, focused, app, format, order in
        var query = WindowQuery(), groups: [[String]] = []
        if scope == 1 {
            query.monitors = [.all]
            groups.append(["--all"])
        } else if scope == 2 {
            query.monitors = monitors.map(\.0)
            groups.append(["--monitor"] + monitors.map(\.1))
        }
        if !workspaces.isEmpty {
            query.workspaces = workspaces.flatMap { $0.map(\.0) }
            groups.append(workspaces.flatMap { ["--workspace"] + $0.map(\.1) })
        }
        if focused {
            query.focused = true
            groups.append(["--focused"])
        }
        if let app {
            query.appBundleID = app.1
            groups.append([app.0, app.1])
        }
        if let format { groups.append(["--format", format.string]) }
        return Spelling(command: .listWindows(query), words: ["list-windows"] + arranged(groups, by: order).flatMap { $0 },
                        format: format?.parts ?? query.format.parts)
    }
    let monitors = zip(
        oneOf(["list-monitors", "list-displays"]), yesNo("--focused"),
        formats(variables: MonitorQuery.variables, text: pieces).optional(valueRate: 0.5), Gen.int(in: 0...1)
    ).map { name, focused, format, order in
        var query = MonitorQuery(), groups: [[String]] = []
        if let focused {
            query.focused = focused.value
            groups.append(focused.words)
        }
        if let format { groups.append(["--format", format.string]) }
        return Spelling(command: .listMonitors(query), words: [name] + arranged(groups, by: order).flatMap { $0 },
                        format: format?.parts ?? query.format.parts)
    }
    return Gen.frequency((1, workspaces), (1, windows), (1, monitors))
}

private func shellTexts() -> Generator<String, some SendableSequenceType> {
    zip(oneOf(inkPieces + ["{"]), text(freePieces, of: 0...5)).map { $0.0 + $0.1 }
}

func spellings(text pieces: [String]) -> Generator<Spelling, some SendableSequenceType> {
    Gen.frequency(
        (2, oneOf(fixedSpellings)),
        (3, workspaceSpellings()),
        (4, treeSpellings()),
        (4, querySpellings(text: pieces)),
        (1, text(pieces, of: 0...4).map { Spelling(command: .mode($0), words: ["mode", $0]) }),
        (1, shellTexts().map { Spelling(command: .execAndForget($0), words: ["exec-and-forget", $0]) })
    )
}
