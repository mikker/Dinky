import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct Screen: Sendable {
    var uuid: String
    var name: String
    var isMain: Bool
    var spaces: [UInt64]
    var current: UInt64
}

private struct Scenario: Sendable, CustomStringConvertible {
    var count: Int
    var assignments: [Int: [String]]
    var screens: [Screen]
    var binding: [Int: UInt64]
    var occupied: Set<UInt64>
    var preserving: Set<UInt64>
    var manageSpaces: Bool
    var shuffle: [Int]

    var description: String {
        let screens = screens.map { "\($0.uuid) '\($0.name)'\($0.isMain ? " main" : "") \($0.spaces) showing \($0.current)" }
        return "\(count) workspaces, assigned \(assignments.sorted { $0.key < $1.key }), on \(screens), bound \(binding.sorted { $0.key < $1.key }), "
            + "windows on \(occupied.sorted()), preserving \(preserving.sorted()), \(manageSpaces ? "managing" : "not managing") Spaces, "
            + "shuffle \(shuffle)"
    }
}

private let screenNames = ["Built-in Retina Display", "DELL U2723QE", "LG UltraFine"]
private let patternTexts = ["main", "secondary", "dell", "lg", "built-in", "projector"]

private func scenarios() -> Generator<Scenario, some SendableSequenceType> {
    let spaceCounts = Gen.frequency((1, Gen.always(0)), (9, Gen.int(in: 1...5))).array(of: 0...3)
    let assignment = zip(Gen.int(in: 1...8), oneOf(patternTexts).array(of: 0...2))
    let bound = zip(Gen.int(in: -1...9), Gen.int(in: 0...17))
    let spaces = Gen.int(in: 1...17).array(of: 0...8)
    return zip(Gen.int(in: 0...7), assignment.array(of: 0...4), spaceCounts, Gen.int(in: 0...3), Gen.int(in: 0...4),
               bound.array(of: 0...8), spaces, spaces, Gen.bool(0.8), Gen.int(in: 0...5).array(of: 15))
        .map { count, assignments, spaceCounts, main, current, bound, occupied, preserving, manageSpaces, shuffle in
            var next: UInt64 = 1
            let screens = spaceCounts.enumerated().map { index, spaceCount in
                let spaces = (0..<spaceCount).map { _ in defer { next += 1 }; return next }
                return Screen(uuid: ["A", "B", "C"][index], name: screenNames[index], isMain: index == main, spaces: spaces,
                              current: spaces.isEmpty ? 0 : spaces[current % spaces.count])
            }
            return Scenario(count: count, assignments: Dictionary(assignments, uniquingKeysWith: { $1 }), screens: screens,
                            binding: Dictionary(bound.map { ($0, UInt64($1)) }, uniquingKeysWith: { $1 }),
                            occupied: Set(occupied.map(UInt64.init)), preserving: Set(preserving.map(UInt64.init)),
                            manageSpaces: manageSpaces, shuffle: shuffle)
        }
}

private func pattern(_ text: String) -> MonitorPattern {
    switch text {
    case "main": .main
    case "secondary": .secondary
    default: .name(text)
    }
}

private func matches(_ text: String, _ screen: Screen, of count: Int) -> Bool {
    switch text {
    case "main": screen.isMain
    case "secondary": count == 2 && !screen.isMain
    default: screen.name.lowercased().contains(text)
    }
}

private struct World {
    var plan: WorkspacePlan
    var screens: [Screen]
    var binding: [Int: UInt64]
    var windows: [UInt64: Int]
    var preserving: Set<UInt64>
    var manageSpaces: Bool
    var nextSpace: UInt64 = 100
    var actions: [PlanAction] = []

    init(_ scenario: Scenario) {
        plan = WorkspacePlan(count: scenario.count, assignments: scenario.assignments.mapValues { $0.map(pattern) })
        screens = scenario.screens
        binding = scenario.binding
        let existing = Set(scenario.screens.flatMap(\.spaces))
        windows = Dictionary(uniqueKeysWithValues: scenario.occupied.intersection(existing).map { ($0, Int($0)) })
        preserving = scenario.preserving
        manageSpaces = scenario.manageSpaces
    }

    var displays: [PlanDisplay] {
        screens.map {
            PlanDisplay(uuid: $0.uuid, monitor: Monitor(name: $0.name, isMain: $0.isMain, count: screens.count), spaces: $0.spaces,
                        current: $0.current)
        }
    }

    var occupied: Set<UInt64> { Set(windows.keys) }
    var spaces: Set<UInt64> { Set(screens.flatMap(\.spaces)) }

    func bindingViolation(_ binding: [Int: UInt64]) -> String? {
        if let number = binding.keys.first(where: { $0 < 1 || $0 > plan.count }) {
            return "workspace \(number) of \(plan.count) is bound"
        }
        if let space = binding.values.first(where: { !spaces.contains($0) }) { return "Space \(space) is bound but gone" }
        if Set(binding.values).count != binding.count { return "two workspaces share a Space in \(binding)" }
        return nil
    }

    mutating func step() -> (violation: String?, done: Bool) {
        let step = plan.step(displays, binding: binding, occupied: occupied, preserving: preserving, manageSpaces: manageSpaces)
        if let violation = bindingViolation(step.binding) { return (violation, true) }
        binding = step.binding
        guard let action = step.action else { return (nil, true) }
        actions.append(action)
        switch action {
        case .create(let uuid):
            guard manageSpaces else { return ("created a Space without managing them", true) }
            guard let index = screens.firstIndex(where: { $0.uuid == uuid }) else { return ("created a Space on \(uuid)", true) }
            screens[index].spaces.append(nextSpace)
            nextSpace += 1
        case .move(let from, let to):
            guard spaces.contains(from), spaces.contains(to), from != to else { return ("moved from \(from) to \(to)", true) }
            guard windows[to] == nil else { return ("moved windows onto Space \(to), which has windows", true) }
            guard binding.values.contains(to) else { return ("moved windows to Space \(to), which no workspace is on", true) }
            windows[to] = windows.removeValue(forKey: from)
        case .remove(let space):
            guard manageSpaces else { return ("removed a Space without managing them", true) }
            guard let index = screens.firstIndex(where: { $0.spaces.contains(space) }) else { return ("removed missing Space \(space)", true) }
            if binding.values.contains(space) { return ("removed Space \(space), which a workspace is on", true) }
            if windows[space] != nil { return ("removed Space \(space), which has windows", true) }
            if screens[index].spaces.count == 1 { return ("removed the last Space of display \(screens[index].uuid)", true) }
            screens[index].spaces.removeAll { $0 == space }
            if screens[index].current == space { screens[index].current = screens[index].spaces[0] }
        }
        return (nil, false)
    }

    mutating func settle() -> String? {
        let limit = 3 * max(plan.count, 0) + spaces.count + 10
        for _ in 0..<limit {
            let (violation, done) = step()
            if let violation { return "\(violation) after \(actions)" }
            if done { return nil }
        }
        return "no fixed point after \(limit) steps: \(actions)"
    }
}

private func expectedHomes(_ scenario: Scenario) -> [Int: String] {
    let screens = scenario.screens
    guard let main = screens.first(where: \.isMain) ?? screens.first else { return [:] }
    var homes: [Int: String] = [:]
    for number in stride(from: 1, through: scenario.count, by: 1) {
        let assigned = (scenario.assignments[number] ?? []).lazy.compactMap { text in
            screens.first { matches(text, $0, of: screens.count) }
        }.first
        homes[number] = (assigned ?? main).uuid
    }
    return homes
}

private func settledViolation(_ world: World, _ scenario: Scenario) -> String? {
    let homes = expectedHomes(scenario)
    let bound = Set(world.binding.values)
    guard world.manageSpaces else {
        for screen in world.screens {
            let free = screen.spaces.filter { !bound.contains($0) }
            guard !free.isEmpty else { continue }
            for number in homes.keys.sorted() where homes[number] == screen.uuid {
                let space = world.binding[number]
                guard space == nil || !screen.spaces.contains(space!) else { continue }
                let hasWindows = space.map { world.windows[$0] != nil } ?? false
                if !hasWindows || free.contains(where: { world.windows[$0] == nil }) {
                    return "workspace \(number) stayed off display \(screen.uuid) despite free Spaces \(free)"
                }
            }
        }
        return nil
    }
    if !world.screens.isEmpty, let number = homes.keys.sorted().first(where: { world.binding[$0] == nil }) {
        return "workspace \(number) has no Space"
    }
    for screen in world.screens {
        let here = world.binding.filter { screen.spaces.contains($0.value) }
        if let stray = here.keys.sorted().first(where: { homes[$0] != screen.uuid }) {
            return "workspace \(stray) is on display \(screen.uuid), its home is \(homes[stray] ?? "nowhere")"
        }
        let ordered = here.filter { !world.preserving.contains($0.value) }.sorted { $0.key < $1.key }
            .map { screen.spaces.firstIndex(of: $0.value)! }
        if ordered != ordered.sorted() { return "the workspaces on display \(screen.uuid) are out of order: \(world.binding)" }
        let leftover = screen.spaces.filter { !bound.contains($0) && world.windows[$0] == nil }
        if !here.isEmpty, !leftover.isEmpty { return "empty Spaces \(leftover) are left on display \(screen.uuid)" }
        if leftover.count > 1 { return "display \(screen.uuid) without workspaces keeps \(leftover)" }
    }
    return nil
}

private enum DisplacedEvent: Sendable {
    case displaysChanged
    case arranged(enabled: Bool, completed: Bool)
}

struct WorkspacePlanPropertyTests {
    @Test func `Every workspace lives on the display its first matching pattern names, else the main one`() async {
        await propertyCheck(count: 500, input: scenarios()) { scenario in
            let world = World(scenario)
            #expect(world.plan.homes(world.displays) == expectedHomes(scenario))
        }
    }

    @Test func `Steps reach a fixed point with every workspace on its own Space, never mixing windows`() async {
        await propertyCheck(count: 500, input: scenarios()) { scenario in
            var world = World(scenario)
            let windows = world.windows.values.sorted()
            if let violation = world.settle() ?? settledViolation(world, scenario) {
                Issue.record("\(violation)")
                return
            }
            #expect(world.windows.values.sorted() == windows)
            if !world.manageSpaces {
                #expect(world.screens.map(\.spaces) == scenario.screens.map(\.spaces))
            }
            let (binding, spaces, count) = (world.binding, world.screens.map(\.spaces), world.actions.count)
            #expect(world.settle() == nil)
            #expect(world.binding == binding)
            #expect(world.screens.map(\.spaces) == spaces)
            #expect(world.actions.count == count)
        }
    }

    @Test func `Renumbering after a reorder keeps every Space and leaves the plan nothing to do`() async {
        await propertyCheck(count: 500, input: scenarios()) { scenario in
            var world = World(scenario)
            world.preserving = []
            world.manageSpaces = true
            if let violation = world.settle() {
                Issue.record("\(violation)")
                return
            }
            for index in world.screens.indices {
                var spaces = world.screens[index].spaces
                for (position, offset) in scenario.shuffle.prefix(spaces.count).enumerated() {
                    spaces.swapAt(position, (position + offset) % spaces.count)
                }
                world.screens[index].spaces = spaces
            }
            let renumbered = world.plan.renumbered(world.displays, binding: world.binding)
            #expect(renumbered.keys.sorted() == world.binding.keys.sorted())
            #expect(renumbered.values.sorted() == world.binding.values.sorted())
            #expect(world.plan.renumbered(world.displays, binding: renumbered) == renumbered)
            world.binding = renumbered
            let (windows, count) = (world.windows, world.actions.count)
            #expect(world.settle() == nil)
            #expect(world.binding == renumbered)
            #expect(world.actions.count == count)
            #expect(world.windows == windows)
        }
    }

    @Test func `Displaced windows return only after a completed arrangement while enabled, once`() async {
        let event = Gen.frequency(
            (1, Gen.always(DisplacedEvent.displaysChanged)),
            (2, zip(Gen.bool, Gen.bool).map { DisplacedEvent.arranged(enabled: $0, completed: $1) })
        )
        await propertyCheck(count: 300, input: event.array(of: 0...20)) { events in
            var displaced = DisplacedWindows()
            var changed = false
            for event in events {
                switch event {
                case .displaysChanged:
                    displaced.displaysChanged()
                    changed = true
                case .arranged(let enabled, let completed):
                    let expected: DisplacedWindows.Outcome = !changed ? .nothing : enabled && completed ? .returnThem : .leaveThem
                    #expect(displaced.arranged(enabled: enabled, completed: completed) == expected)
                    changed = false
                }
                #expect(displaced.pending == changed)
            }
        }
    }
}
