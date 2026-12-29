import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private struct FitCase: Sendable, CustomStringConvertible {
    var total: Int
    var weights: [Int]
    var minimums: [Int]

    var description: String { "total \(total), weights \(weights), minimums \(minimums)" }
}

private enum TreeBlueprint: Sendable {
    case leaf
    case branch(orientation: Orientation, mode: LayoutMode, weights: [Int], children: [TreeBlueprint])

    func build(nextID: inout WindowID) -> Node {
        switch self {
        case .leaf:
            defer { nextID += 1 }
            return .window(nextID)
        case .branch(let orientation, let mode, let weights, let children):
            var container = Container(ContainerOrientation(orientation), mode, children.map { $0.build(nextID: &nextID) })
            let sum = weights.reduce(0, +)
            if sum > 0 { container.setRatios(weights.map { Double($0) / Double(sum) }) }
            return .container(container)
        }
    }
}

private struct TreeCase: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gaps: Gaps
    var padding: CGFloat
    var root: Container
    var minimums: [WindowID: CGSize]

    var description: String {
        let mins = minimums.keys.sorted().map { "\($0):(\(Int(minimums[$0]!.width))x\(Int(minimums[$0]!.height)))" }.joined(separator: ",")
        return "bounds \(bounds), gaps h\(Int(gaps.horizontal))/v\(Int(gaps.vertical)), pad \(Int(padding)), \(shape(root)), mins [\(mins)]"
    }
}

private enum MinimumCommand: Sendable {
    case insert
    case remove(windowAt: Int)
    case focus(windowAt: Int)
    case move(Direction)
    case join(Direction)
    case split(windowAt: Int, withWindowAt: Int, on: Direction)
    case swap(windowAt: Int, withWindowAt: Int)
    case resize(by: Int, along: Orientation?)
    case resizeTo(windowAt: Int, width: Int, height: Int, moving: Direction?)
    case setMode(LayoutMode)
    case setOrientation(ContainerOrientation)
    case balanceSizes
    case flatten
    case toggleFullscreen
    case setMinimumSize(windowAt: Int, width: Int, height: Int)
    case clearMinimumSizes
    case setBounds(CGRect)
}

private struct MinimumScript: Sendable, CustomStringConvertible {
    var bounds: CGRect
    var gaps: Gaps
    var padding: CGFloat
    var autoOrientAccordions: Bool
    var algorithm: TilingAlgorithm
    var commands: [MinimumCommand]

    var description: String {
        let header = "bounds \(bounds), gaps h\(Int(gaps.horizontal))/v\(Int(gaps.vertical)) o\(Int(gaps.left))/\(Int(gaps.top)), pad \(Int(padding)), auto \(autoOrientAccordions), \(algorithm)"
        return ([header] + commands.map { "\($0)" }).joined(separator: "; ")
    }
}

private func hasAutoOrientation(_ container: Container) -> Bool {
    container.orientation == .auto || container.children.contains {
        if case .container(let child) = $0 { hasAutoOrientation(child) } else { false }
    }
}

private func axisExtent(_ rect: CGRect, along axis: Orientation) -> CGFloat {
    axis == .horizontal ? rect.width : rect.height
}

private func knownMinimum(_ size: CGSize?, along axis: Orientation) -> CGFloat {
    size.map { axis == .horizontal ? $0.width : $0.height } ?? 0
}

private func hasNegativeGapBudget(_ root: Container, layout: Layout, gaps: Gaps) -> Bool {
    layout.containerRects.contains { path, rect in
        let container = root.container(at: path)
        guard container.mode == .tiles, container.children.count > 1 else { return false }
        let axis = container.axis(in: rect)
        return axisExtent(rect, along: axis) < gaps.inner(axis) * CGFloat(container.children.count - 1)
    }
}

private func fitViolation(_ testCase: FitCase) -> String? {
    let total = CGFloat(testCase.total)
    let weightSum = CGFloat(testCase.weights.reduce(0, +))
    let sizes = testCase.weights.map { total * CGFloat($0) / weightSum }
    let minimums = testCase.minimums.map(CGFloat.init)
    let result = fit(sizes, minimums: minimums, total: total)

    if result.count != sizes.count { return "expected \(sizes.count) entries, got \(result.count)" }
    if result.contains(where: { !$0.isFinite || $0 < -1e-9 }) { return "non-finite or negative entry in \(result)" }
    if minimums.reduce(0, +) > total { return result == sizes ? nil : "infeasible minimums changed \(sizes) to \(result)" }
    for i in result.indices where result[i] < minimums[i] {
        return "entry \(i) is \(result[i]), below minimum \(minimums[i]) in \(result)"
    }
    if abs(result.reduce(0, +) - total) > 1e-6 { return "sum \(result.reduce(0, +)) differs from \(total)" }
    let free = result.indices.filter { result[$0] > minimums[$0] + 1e-9 && sizes[$0] > 0 }
    if let anchor = free.first {
        for i in free.dropFirst() where abs(result[i] / sizes[i] - result[anchor] / sizes[anchor]) > 1e-6 {
            return "unpinned entries \(anchor) and \(i) lost proportionality: \(result)"
        }
    }
    let again = fit(result, minimums: minimums, total: total)
    for i in result.indices where abs(again[i] - result[i]) > 1e-9 {
        return "fit is not idempotent at \(i): \(result[i]) vs \(again[i])"
    }
    return nil
}

private func containerLocalMinimumViolation(
    _ root: Container, layout: Layout, gaps: Gaps, padding: CGFloat, minimums: [WindowID: CGSize]
) -> String? {
    for (path, rect) in layout.containerRects {
        let container = root.container(at: path)
        guard !container.children.isEmpty else { continue }
        let axis = container.axis(in: rect), gap = gaps.inner(axis), extent = axisExtent(rect, along: axis)
        let required: [CGFloat]
        switch container.mode {
        case .tiles:
            let available = extent - gap * CGFloat(container.children.count - 1)
            required = container.tileMinimums(along: axis, available: available, gap: gap,
                                              padding: padding, minimums: minimums)
            if available > 0 {
                let rendered = container.renderedRatios(available: available, minimums: required)
                if abs(rendered.reduce(0, +) - 1) > 1e-6 { return "renderedRatios \(rendered) at \(path) do not sum to 1" }
                for i in container.children.indices where required[i] > 0
                    && rendered[i] * Double(available) + 1e-9 < Double(required[i]) {
                    return "renderedRatios[\(i)] at \(path) gives \(rendered[i] * Double(available)), below \(required[i])"
                }
            }
        case .accordion:
            let hard = container.children.map { $0.minimumExtent(axis, gap: gap, padding: 0, minimums) }
            guard (hard.max() ?? 0) <= extent else { continue }
            required = hard
        }
        for i in container.children.indices where required[i] > 0 {
            let childRect: CGRect? = switch container.children[i] {
            case .window(let id): layout.frames[id]
            case .container: layout.containerRects[path + [i]]
            }
            guard let childRect else { return "missing rect for child \(path + [i])" }
            let actual = axisExtent(childRect, along: axis)
            if actual + 1e-9 < required[i] {
                return "\(container.mode) child \(path + [i]) got \(actual) along \(axis), below minimum \(required[i]) in \(rect)"
            }
        }
    }
    return nil
}

private func treeMinimumViolation(
    _ root: Container, area: CGRect, layout: Layout, gaps: Gaps, padding: CGFloat, minimums: [WindowID: CGSize]
) -> String? {
    for (id, frame) in layout.frames {
        if !isFinite(frame) { return "window \(id) has non-finite frame \(frame)" }
        if !area.contains(frame) { return "window \(id) at \(frame) leaves area \(area)" }
    }
    if !hasAccordion(root), !hasNegativeGapBudget(root, layout: layout, gaps: gaps) {
        let ids = layout.frames.keys.sorted()
        for (i, first) in ids.enumerated() {
            for second in ids[(i + 1)...] {
                let shared = layout.frames[first]!.intersection(layout.frames[second]!)
                if !shared.isNull, shared.width > 0, shared.height > 0 {
                    return "tiles \(first) and \(second) overlap by \(shared)"
                }
            }
        }
    }
    if let local = containerLocalMinimumViolation(root, layout: layout, gaps: gaps, padding: padding, minimums: minimums) {
        return local
    }
    guard !hasAutoOrientation(root) else { return nil }
    let rootNode = Node.container(root)
    let tiers: [(name: String, padding: CGFloat, floor: CGFloat)] = [
        ("hard", 0, 0), ("preferred", padding, Container.usableExtent),
    ] + (hasAccordion(root) ? [] : [("visible", 0, 1)])
    for axis in [Orientation.horizontal, .vertical] {
        let gap = gaps.inner(axis), available = axisExtent(area, along: axis)
        for tier in tiers {
            let needed = rootNode.minimumExtent(axis, gap: gap, padding: tier.padding, floor: tier.floor, minimums)
            guard needed <= available else { continue }
            for (id, frame) in layout.frames {
                let known = knownMinimum(minimums[id], along: axis)
                let required = known > 0 ? known : tier.floor
                let actual = axisExtent(frame, along: axis)
                if required > 0, actual + 1e-9 < required {
                    return "window \(id) got \(actual) along \(axis), below \(tier.name) minimum \(required) (tree needs \(needed) of \(available))"
                }
            }
        }
    }
    return nil
}

private let testDisplays: [CGRect] = [
    CGRect(x: 1024, y: 30, width: 1280, height: 770),
    CGRect(x: 0, y: 0, width: 1001, height: 701),
    CGRect(x: -1280, y: 0, width: 1280, height: 800),
    CGRect(x: 0, y: 0, width: 1600, height: 900),
    CGRect(x: 1600, y: -300, width: 1080, height: 1920),
    CGRect(x: 0, y: 0, width: 641, height: 481),
]

private let testGaps: [Gaps] = [
    .zero,
    Gaps(horizontal: 9, vertical: 9, top: 12, bottom: 12, left: 12, right: 12),
    Gaps(all: 8),
    Gaps(horizontal: 7, vertical: 11, top: 10, bottom: 5, left: 13, right: 12),
]

private let testPaddings: [CGFloat] = [0, 15, 30]

private func fitCases() -> Generator<FitCase, some SendableSequenceType> {
    let total = oneOf([1, 7, 100, 333, 623, 624, 1000, 1001, 1247, 1600])
    let entry = zip(Gen.frequency((1, Gen.always(0)), (4, Gen.int(in: 1...20))), Gen.int(in: 0...2000))
    return zip(total, Gen.int(in: 0...3), entry.array(of: 1...8)).map { total, mode, entries in
        let count = entries.count
        let rawWeights = entries.map(\.0), rawMins = entries.map { $0.1 % (total + 1) }
        let weights = rawWeights.contains(where: { $0 > 0 }) ? rawWeights : Array(repeating: 1, count: count)
        let weightSum = weights.reduce(0, +)
        var mins = Array(repeating: 0, count: count)
        switch mode {
        case 0, 1:
            var remaining = total
            for i in 0..<count {
                let take = remaining > 0 ? rawMins[i] % (remaining + 1) : 0
                mins[i] = take
                remaining -= take
            }
            if mode == 1 { mins[count - 1] += remaining }
        case 2:
            var budget = total
            for i in 0..<count {
                let share = Double(total * weights[i]) / Double(weightSum)
                let target = min(budget, Int(ceil(share)))
                mins[i] = rawMins[i].isMultiple(of: 2) ? target : 0
                budget -= mins[i]
            }
        default:
            mins = rawMins
        }
        return FitCase(total: total, weights: weights, minimums: mins)
    }
}

private func blueprintGenerator() -> Generator<TreeBlueprint, some SendableSequenceType> {
    let orientation = oneOf([Orientation.horizontal, .vertical])
    let mode = oneOf([LayoutMode.tiles, .tiles, .accordion])
    let weight = Gen.int(in: 1...8)
    let level1 = zip(orientation, mode, weight.array(of: 2...3)).map { axis, mode, weights in
        TreeBlueprint.branch(orientation: axis, mode: mode, weights: weights,
                             children: Array(repeating: .leaf, count: weights.count))
    }
    let child1 = Gen.frequency((2, Gen.always(TreeBlueprint.leaf)), (1, level1))
    let level2 = zip(orientation, mode, zip(weight, child1).array(of: 2...3)).map { axis, mode, entries in
        TreeBlueprint.branch(orientation: axis, mode: mode, weights: entries.map(\.0), children: entries.map(\.1))
    }
    let rootChild = Gen.frequency((2, Gen.always(TreeBlueprint.leaf)), (2, level1), (1, level2))
    return zip(orientation, mode, zip(weight, rootChild).array(of: 2...4)).map { axis, mode, entries in
        TreeBlueprint.branch(orientation: axis, mode: mode, weights: entries.map(\.0), children: entries.map(\.1))
    }
}

private func treeCases() -> Generator<TreeCase, some SendableSequenceType> {
    let minExtent = oneOf([0, 0, 50, 100, 115, 200, 311, 400, 500, 624, 900])
    return zip(oneOf(testDisplays), oneOf(testGaps), oneOf(testPaddings),
               blueprintGenerator(), zip(minExtent, minExtent).array(of: 36...36)).map { bounds, gaps, padding, blueprint, specs in
        var nextID: WindowID = 1
        guard case .container(var root) = blueprint.build(nextID: &nextID) else {
            preconditionFailure("blueprint root must be a container")
        }
        root.normalize()
        var minimums: [WindowID: CGSize] = [:]
        for i in 0..<Int(nextID - 1) {
            let (w, h) = specs[i]
            if w > 0 || h > 0 { minimums[WindowID(i + 1)] = CGSize(width: w, height: h) }
        }
        return TreeCase(bounds: bounds, gaps: gaps, padding: padding, root: root, minimums: minimums)
    }
}

private func nearHalfCases() -> Generator<TreeCase, some SendableSequenceType> {
    zip(
        oneOf([Orientation.horizontal, .vertical]),
        oneOf([CGFloat(0), 1024, -1000, -501]),
        Gen.int(in: 300...1400),
        oneOf([0, 1, 7, 8, 9, 12]),
        Gen.int(in: 2...4),
        Gen.int(in: 0...3),
        Gen.bool,
        Gen.int(in: 2...4),
        Gen.int(in: -1...2),
        oneOf(testPaddings)
    ).map { axis, origin, extent, gap, siblings, nestedSlot, nestedIsAccordion, nestedCount, offset, padding in
        let available = extent - gap * (siblings - 1)
        let targetNested = min(available, max(nestedCount * (gap + 1), Int(ceil(Double(available) / Double(siblings))) + offset))
        var nextID: WindowID = 1
        var minimums: [WindowID: CGSize] = [:]
        let innerAvailable = targetNested - gap * (nestedCount - 1)
        let nestedChildren: [Node] = (0..<nestedCount).map { i in
            let id = nextID
            nextID += 1
            let size = nestedIsAccordion ? targetNested
                : innerAvailable / nestedCount + (i == nestedCount - 1 ? innerAvailable % nestedCount : 0)
            minimums[id] = axis == .horizontal ? CGSize(width: size, height: 0) : CGSize(width: 0, height: size)
            return .window(id)
        }
        let nested = Container(ContainerOrientation(axis), nestedIsAccordion ? .accordion : .tiles, nestedChildren)
        let wrapper = Container(ContainerOrientation(axis.opposite), .tiles, [.container(nested)])
        let nestedIndex = nestedSlot % siblings
        let rootChildren: [Node] = (0..<siblings).map { i in
            if i == nestedIndex { return .container(wrapper) }
            defer { nextID += 1 }
            return .window(nextID)
        }
        let bounds = axis == .horizontal
            ? CGRect(x: origin, y: 0, width: CGFloat(extent), height: 700)
            : CGRect(x: 0, y: origin, width: 900, height: CGFloat(extent))
        let gaps = Gaps(horizontal: CGFloat(gap), vertical: CGFloat(gap), top: 0, bottom: 0, left: 0, right: 0)
        return TreeCase(bounds: bounds, gaps: gaps, padding: padding,
                        root: Container(ContainerOrientation(axis), .tiles, rootChildren), minimums: minimums)
    }
}

private func minimumScripts() -> Generator<MinimumScript, some SendableSequenceType> {
    let window = Gen.int(in: 0...7), direction = oneOf(allDirections)
    let minDim = oneOf([0, 0, 80, 115, 250, 400, 500, 624, 900])
    let extent = oneOf([100, 300, 500, 700, 1000])
    let command = Gen.frequency(
        (4, Gen.always(MinimumCommand.insert)),
        (2, window.map { MinimumCommand.remove(windowAt: $0) }),
        (1, window.map { MinimumCommand.focus(windowAt: $0) }),
        (1, direction.map { MinimumCommand.move($0) }),
        (1, direction.map { MinimumCommand.join($0) }),
        (1, zip(window, window, direction).map { MinimumCommand.split(windowAt: $0, withWindowAt: $1, on: $2) }),
        (1, zip(window, window).map { MinimumCommand.swap(windowAt: $0, withWindowAt: $1) }),
        (2, zip(Gen.int(in: -800...800), oneOf([Orientation?.none, .horizontal, .vertical]))
            .map { MinimumCommand.resize(by: $0, along: $1) }),
        (1, zip(window, extent, extent, oneOf([Direction?.none] + allDirections))
            .map { MinimumCommand.resizeTo(windowAt: $0, width: $1, height: $2, moving: $3) }),
        (1, oneOf([LayoutMode.tiles, .accordion]).map { MinimumCommand.setMode($0) }),
        (1, oneOf([ContainerOrientation.horizontal, .vertical, .auto]).map { MinimumCommand.setOrientation($0) }),
        (1, Gen.always(MinimumCommand.balanceSizes)),
        (1, Gen.always(MinimumCommand.flatten)),
        (1, Gen.always(MinimumCommand.toggleFullscreen)),
        (4, zip(window, minDim, minDim).map { MinimumCommand.setMinimumSize(windowAt: $0, width: $1, height: $2) }),
        (1, Gen.always(MinimumCommand.clearMinimumSizes)),
        (1, oneOf(testDisplays).map { MinimumCommand.setBounds($0) })
    )
    return zip(oneOf(testDisplays), oneOf(testGaps), oneOf(testPaddings), Gen.bool,
               oneOf(onScreenAlgorithms), command.array(of: 0...35))
        .map { MinimumScript(bounds: $0.0, gaps: $0.1, padding: $0.2, autoOrientAccordions: $0.3, algorithm: $0.4, commands: $0.5) }
}

private struct MinimumSession {
    var workspace: Workspace
    var tiled: Set<WindowID> = []
    var nextID: WindowID = 1

    init(_ script: MinimumScript) {
        workspace = Workspace(bounds: script.bounds, gaps: script.gaps, accordionPadding: script.padding,
                              autoOrientAccordions: script.autoOrientAccordions, algorithm: script.algorithm)
    }

    func window(at index: Int) -> WindowID? { tiled.isEmpty ? nil : tiled.sorted()[index % tiled.count] }

    mutating func run(_ command: MinimumCommand) {
        switch command {
        case .insert: workspace.insert(nextID); tiled.insert(nextID); nextID += 1
        case .remove(let index): guard let id = window(at: index) else { return }; workspace.remove(id); tiled.remove(id)
        case .focus(let index): guard let id = window(at: index) else { return }; workspace.focus(id)
        case .move(let direction): workspace.move(direction)
        case .join(let direction): workspace.join(direction)
        case .split(let target, let moved, let side):
            guard let target = window(at: target), let moved = window(at: moved) else { return }
            workspace.split(target, with: moved, on: side)
        case .swap(let first, let second):
            guard let first = window(at: first), let second = window(at: second) else { return }
            workspace.swap(first, second)
        case .resize(let delta, let axis): workspace.resize(by: CGFloat(delta), along: axis)
        case .resizeTo(let index, let width, let height, let edge):
            guard let id = window(at: index) else { return }
            workspace.resize(id, to: CGSize(width: width, height: height), moving: edge.map { [$0] } ?? [])
        case .setMode(let mode): workspace.setMode(mode)
        case .setOrientation(let orientation): workspace.setOrientation(orientation)
        case .balanceSizes: workspace.balanceSizes()
        case .flatten: workspace.flatten()
        case .toggleFullscreen: workspace.toggleFullscreen()
        case .setMinimumSize(let index, let width, let height):
            guard let id = window(at: index) else { return }
            workspace.minimumSizes[id] = width == 0 && height == 0 ? nil : CGSize(width: width, height: height)
        case .clearMinimumSizes: workspace.minimumSizes = [:]
        case .setBounds(let bounds): workspace.bounds = bounds
        }
    }
}

private func checkTreeCase(_ testCase: TreeCase) {
    let area = testCase.gaps.inset(testCase.bounds)
    var layout = Layout()
    testCase.root.layout(in: area, gaps: testCase.gaps, padding: testCase.padding,
                         minimums: testCase.minimums, into: &layout)
    if let violation = treeMinimumViolation(testCase.root, area: area, layout: layout,
                                            gaps: testCase.gaps, padding: testCase.padding,
                                            minimums: testCase.minimums) {
        Issue.record("\(violation)")
    }
}

struct MinimumSizePropertyTests {
    @Test func `fit raises every tile to its minimum when the minimums fit`() async {
        await propertyCheck(count: 500, input: fitCases()) { testCase in
            if let violation = fitViolation(testCase) { Issue.record("\(violation)") }
        }
    }

    @Test func `Nested tile and accordion trees honor every fitting window minimum and stay in bounds`() async {
        await propertyCheck(count: 500, input: treeCases(), perform: checkTreeCase)
    }

    @Test func `Nested container near half a point below its minimum keeps its children's minimums`() async {
        await propertyCheck(count: 400, input: nearHalfCases(), perform: checkTreeCase)
    }

    @Test func `Workspace sessions with minimum sizes keep layouts consistent, bounded and respecting fitting minimums`() async {
        await propertyCheck(count: 400, input: minimumScripts()) { script in
            var session = MinimumSession(script)
            for (step, command) in script.commands.enumerated() {
                session.run(command)
                let workspace = session.workspace, layout = workspace.layout()
                let tiled = workspace.tiledLayout(), area = workspace.gaps.inset(workspace.bounds)
                let violation = workspaceConsistencyViolation(workspace, tiled: session.tiled, layout: layout)
                    ?? areaViolation(workspace, layout)
                    ?? treeMinimumViolation(workspace.root, area: area, layout: tiled,
                                            gaps: workspace.gaps, padding: workspace.accordionPadding,
                                            minimums: workspace.minimumSizes)
                if let violation {
                    Issue.record("After step \(step + 1), \(command): \(violation)")
                    return
                }
            }
        }
    }
}
