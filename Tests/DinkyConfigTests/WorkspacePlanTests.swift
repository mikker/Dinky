import Testing
@testable import DinkyConfig

/// Runs plans against a simulated WindowServer: displays with Spaces, and windows per Space.
struct WorkspacePlanTests {
    private struct World {
        var displays: [PlanDisplay]
        var windows: [UInt64: Int] = [:]  // count per Space
        var binding: [Int: UInt64] = [:]
        var nextSpace: UInt64 = 1000
        var actions: [PlanAction] = []

        /// Steps until the plan is done, applying each action as WindowServer would.
        mutating func settle(_ plan: WorkspacePlan, limit: Int = 50, preserving: Set<UInt64> = [], manageSpaces: Bool = true) {
            for _ in 0..<limit {
                let step = plan.step(displays, binding: binding, occupied: Set(windows.filter { $0.value > 0 }.keys), preserving: preserving, manageSpaces: manageSpaces)
                binding = step.binding
                guard let action = step.action else { return }
                actions.append(action)
                switch action {
                case .create(let uuid):
                    let i = displays.firstIndex { $0.uuid == uuid }!
                    displays[i].spaces.append(nextSpace)
                    nextSpace += 1
                case .move(let from, let to):
                    windows[to, default: 0] += windows[from, default: 0]
                    windows[from] = 0
                case .remove(let space):
                    let i = displays.firstIndex { $0.spaces.contains(space) }!
                    displays[i].spaces.removeAll { $0 == space }
                    if displays[i].current == space { displays[i].current = displays[i].spaces[0] }
                }
            }
            Issue.record("no fixed point after \(limit) steps: \(actions)")
        }

        func spaces(_ uuid: String) -> [UInt64] { displays.first { $0.uuid == uuid }!.spaces }
        func numbers(on uuid: String) -> [Int] { spaces(uuid).compactMap { s in binding.first { $0.value == s }?.key } }
    }

    private static func display(_ uuid: String, _ name: String, main: Bool, count: Int, _ spaces: [UInt64]) -> PlanDisplay {
        PlanDisplay(uuid: uuid, monitor: Monitor(name: name, isMain: main, count: count), spaces: spaces, current: spaces[0])
    }

    private let fivePlusSide = WorkspacePlan(count: 5, assignments: [5: [.secondary]])

    @Test func `Manual desktop management numbers available Spaces without creating or removing any`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3])])
        world.settle(WorkspacePlan(count: 5, assignments: [:]), manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2, 3: 3])
        #expect(world.actions.isEmpty)

        world.settle(WorkspacePlan(count: 2, assignments: [:]), manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2])
        #expect(world.spaces("L") == [1, 2, 3])
        #expect(world.actions.isEmpty)
    }

    @Test func `Missing desktops on one display do not block numbering the next display`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 2, [1]),
                                     Self.display("R", "External", main: false, count: 2, [4, 5])])
        let plan = WorkspacePlan(count: 5, assignments: [4: [.secondary], 5: [.secondary]])
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 4: 4, 5: 5])
        #expect(world.actions.isEmpty)

        world.displays[0].spaces += [2, 3]
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2, 3: 3, 4: 4, 5: 5])
        #expect(world.actions.isEmpty)
    }

    @Test func `Manual management still moves a workspace to an existing desktop on its assigned display`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 2, [1, 2]),
                                     Self.display("R", "External", main: false, count: 2, [4])],
                          windows: [2: 3], binding: [1: 1, 2: 2])
        world.settle(WorkspacePlan(count: 2, assignments: [2: [.secondary]]), manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 4])
        #expect(world.actions == [.move(from: 2, to: 4)])
        #expect(world.windows[4] == 3)
        #expect(world.spaces("L") == [1, 2])
    }

    @Test func `Manual management keeps a workspace on its old desktop until an empty destination exists`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 2, [1, 2]),
                                     Self.display("R", "External", main: false, count: 2, [4])],
                          windows: [2: 3, 4: 1], binding: [1: 1, 2: 2])
        let plan = WorkspacePlan(count: 2, assignments: [2: [.secondary]])
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2])
        #expect(world.actions.isEmpty)

        world.displays[1].spaces.append(5)
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 5])
        #expect(world.actions == [.move(from: 2, to: 5)])
        #expect(world.spaces("R") == [4, 5])
    }

    @Test func `Manual management binds a waiting workspace to an earlier free desktop when no later one exists`() {
        var world = World(displays: [Self.display("D", "Dell", main: true, count: 1, [3, 1, 2])],
                          windows: [3: 2], binding: [1: 1, 2: 2])
        let plan = WorkspacePlan(count: 3, assignments: [:])
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2, 3: 3])
        #expect(world.actions.isEmpty)

        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2, 3: 3])
        #expect(world.actions.isEmpty)

        world.displays[0].spaces.append(4)
        world.settle(WorkspacePlan(count: 4, assignments: [:]), manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2, 3: 3, 4: 4])
        #expect(world.actions.isEmpty)
        #expect(world.windows[3] == 2)
    }

    @Test func `Space management keeps numeric order instead of taking an earlier free desktop`() {
        let plan = WorkspacePlan(count: 3, assignments: [:])

        var empty = World(displays: [Self.display("D", "Dell", main: true, count: 1, [3, 1, 2])],
                          binding: [1: 1, 2: 2])
        empty.settle(plan, manageSpaces: true)
        #expect(empty.actions == [.create(display: "D"), .remove(space: 3)])
        #expect(empty.binding == [1: 1, 2: 2, 3: 1000])
        #expect(empty.numbers(on: "D") == [1, 2, 3])

        empty.actions = []
        empty.settle(plan, manageSpaces: true)
        #expect(empty.binding == [1: 1, 2: 2, 3: 1000])
        #expect(empty.actions.isEmpty)

        var occupied = World(displays: [Self.display("D", "Dell", main: true, count: 1, [3, 1, 2])],
                             windows: [3: 1], binding: [1: 1, 2: 2])
        occupied.settle(plan, manageSpaces: true)
        #expect(occupied.actions == [.create(display: "D")])
        #expect(occupied.binding == [1: 1, 2: 2, 3: 1000])
        #expect(occupied.spaces("D") == [3, 1, 2, 1000])
        #expect(occupied.numbers(on: "D") == [1, 2, 3])
        #expect(occupied.windows[3] == 1)
    }

    @Test func `Manual management moves a workspace to an earlier empty desktop without touching occupied ones`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 2, [7, 1]),
                                     Self.display("R", "External", main: false, count: 2, [4])],
                          windows: [4: 3, 7: 1], binding: [1: 1, 2: 4])
        let plan = WorkspacePlan(count: 2, assignments: [:])
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 4])
        #expect(world.actions.isEmpty)
        #expect(world.windows == [4: 3, 7: 1])

        world.displays[0].spaces = [7, 8, 1]
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 8])
        #expect(world.actions == [.move(from: 4, to: 8)])
        #expect(world.windows[7] == 1)
        #expect(world.windows[8] == 3)

        world.actions = []
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 8])
        #expect(world.actions.isEmpty)
    }

    @Test func `Manual management keeps existing bindings on their display stable`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [9, 2, 1, 10])],
                          windows: [1: 1, 2: 1], binding: [1: 1, 2: 2])
        let plan = WorkspacePlan(count: 2, assignments: [:])
        world.settle(plan, manageSpaces: false)
        #expect(world.binding == [1: 1, 2: 2])
        #expect(world.actions.isEmpty)
        #expect(world.windows == [1: 1, 2: 1])
    }

    @Test func `Manual management reuses a desktop freed on another display in the same pass`() {
        let plan = WorkspacePlan(count: 3, assignments: [2: [.name("Extra")]])

        let ordered = [Self.display("L", "Built-in", main: true, count: 2, [1, 2]),
                       Self.display("X", "Extra", main: false, count: 2, [3])]
        let orderedStep = plan.step(ordered, binding: [1: 1, 2: 2], occupied: [], manageSpaces: false)
        #expect(orderedStep == PlanStep(binding: [1: 1, 2: 3, 3: 2], action: nil))
        #expect(plan.step(ordered, binding: orderedStep.binding, occupied: [], manageSpaces: false) == orderedStep)

        let earlier = [Self.display("L", "Built-in", main: true, count: 2, [2, 1]),
                       Self.display("X", "Extra", main: false, count: 2, [3])]
        let earlierStep = plan.step(earlier, binding: [1: 1, 2: 2], occupied: [], manageSpaces: false)
        #expect(earlierStep == PlanStep(binding: [1: 1, 2: 3, 3: 2], action: nil))
        #expect(plan.step(earlier, binding: earlierStep.binding, occupied: [], manageSpaces: false) == earlierStep)

        let preferOrdered = [Self.display("D", "Dell", main: true, count: 2, [3, 1, 2]),
                             Self.display("X", "Extra", main: false, count: 2, [5])]
        let preferStep = plan.step(preferOrdered, binding: [1: 1, 2: 2], occupied: [3], manageSpaces: false)
        #expect(preferStep == PlanStep(binding: [1: 1, 2: 5, 3: 2], action: nil))
        #expect(plan.step(preferOrdered, binding: preferStep.binding, occupied: [3], manageSpaces: false) == preferStep)
    }

    @Test func `Space management reuses an in-order freed desktop in the same pass and ignores earlier ones`() {
        let plan = WorkspacePlan(count: 3, assignments: [2: [.name("Extra")]])

        let ordered = [Self.display("L", "Built-in", main: true, count: 2, [1, 2]),
                       Self.display("X", "Extra", main: false, count: 2, [3])]
        let step = plan.step(ordered, binding: [1: 1, 2: 2], occupied: [], manageSpaces: true)
        #expect(step == PlanStep(binding: [1: 1, 2: 3, 3: 2], action: nil))
        #expect(plan.step(ordered, binding: step.binding, occupied: [], manageSpaces: true) == step)

        var earlier = World(displays: [Self.display("L", "Built-in", main: true, count: 2, [2, 1]),
                                       Self.display("X", "Extra", main: false, count: 2, [3])],
                            binding: [1: 1, 2: 2])
        earlier.settle(plan, manageSpaces: true)
        #expect(earlier.actions == [.create(display: "L"), .remove(space: 2)])
        #expect(earlier.binding == [1: 1, 2: 3, 3: 1000])
        #expect(earlier.numbers(on: "L") == [1, 3])
        #expect(earlier.numbers(on: "X") == [2])
    }

    @Test func `Startup binds workspaces to Spaces in order`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3])])
        world.windows = [1: 2, 3: 1]
        world.settle(fivePlusSide)
        #expect(world.actions == [.create(display: "L"), .create(display: "L")])
        #expect(world.numbers(on: "L") == [1, 2, 3, 4, 5])
        #expect(world.binding[1] == 1)
        #expect(world.binding[3] == 3)
    }

    @Test func `Docking moves the assigned workspace and removes its old Space`() {
        // Undocked: five Spaces on the laptop, workspace 5 with windows. Docked in clamshell: the laptop's Spaces
        // move to the new main display, and the side display arrives with a Space of its own.
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3, 4, 5])])
        world.windows = [1: 1, 5: 2]
        world.settle(fivePlusSide)
        #expect(world.actions == [])

        world.displays = [Self.display("P", "PG27UCDM", main: true, count: 2, [1, 2, 3, 4, 5]),
                          Self.display("S", "LS24D60xU", main: false, count: 2, [9])]
        world.settle(fivePlusSide)
        #expect(world.actions == [.move(from: 5, to: 9), .remove(space: 5)])
        #expect(world.numbers(on: "P") == [1, 2, 3, 4])
        #expect(world.numbers(on: "S") == [5])
        #expect(world.windows[9] == 2)
    }

    @Test func `Undocking keeps the merged Space and puts it back in order`() {
        var world = World(displays: [Self.display("P", "PG27UCDM", main: true, count: 2, [1, 2, 3, 4]),
                                     Self.display("S", "LS24D60xU", main: false, count: 2, [9])])
        world.windows = [9: 2]
        world.settle(fivePlusSide)
        #expect(world.numbers(on: "S") == [5])

        // macOS merges the side display's Space onto the laptop, not necessarily at the end.
        world.actions = []
        world.displays = [Self.display("L", "Built-in", main: true, count: 1, [1, 9, 2, 3, 4])]
        world.settle(fivePlusSide)
        #expect(world.actions == [.create(display: "L"), .move(from: 9, to: 1000), .remove(space: 9)])
        #expect(world.numbers(on: "L") == [1, 2, 3, 4, 5])
        #expect(world.windows[1000] == 2)
    }

    @Test func `Windows never move onto a leftover Space with windows`() {
        var world = World(displays: [Self.display("P", "PG27UCDM", main: true, count: 2, [1, 2, 3, 4]),
                                     Self.display("S", "LS24D60xU", main: false, count: 2, [9])])
        world.windows = [9: 2]
        world.settle(fivePlusSide)
        // A leftover Space with windows (X = 50) sits on the laptop when workspace 5's Space merges mid-list.
        world.actions = []
        world.displays = [Self.display("L", "Built-in", main: true, count: 1, [1, 9, 2, 3, 4, 50])]
        world.windows[50] = 1
        world.settle(fivePlusSide)
        #expect(world.actions == [.create(display: "L"), .move(from: 9, to: 1000), .remove(space: 9)])
        #expect(world.windows[50] == 1, "the leftover keeps its own window")
        #expect(world.windows[1000] == 2)
        #expect(world.numbers(on: "L") == [1, 2, 3, 4, 5])
    }

    @Test func `Undocking with the merged Space at the end moves nothing`() {
        var world = World(displays: [Self.display("P", "PG27UCDM", main: true, count: 2, [1, 2, 3, 4]),
                                     Self.display("S", "LS24D60xU", main: false, count: 2, [9])])
        world.settle(fivePlusSide)
        world.actions = []
        world.displays = [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3, 4, 9])]
        world.settle(fivePlusSide)
        #expect(world.actions == [])
        #expect(world.binding[5] == 9)
    }

    @Test func `Undocking preserves surviving built-in workspaces in either merged order`() {
        let plan = WorkspacePlan(count: 9, assignments: Dictionary(uniqueKeysWithValues: (6...9).map { ($0, [.name("built-in")]) }))
        for merged: [UInt64] in [[6, 7, 8, 9, 1, 2, 3, 4, 5], [1, 2, 3, 4, 5, 6, 7, 8, 9], [6, 1, 7, 2, 8, 3, 9, 4, 5]] {
            var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, merged)])
            let original = Dictionary(uniqueKeysWithValues: (1...9).map { ($0, UInt64($0)) })
            world.binding = original
            world.windows = [6: 1, 8: 2]
            world.settle(plan, preserving: [6, 7, 8, 9])
            world.settle(plan, preserving: [6, 7, 8, 9]) // subsequent arrangement must not undo it
            #expect(world.binding == original)
            #expect(world.actions.isEmpty)
            #expect(world.windows == [6: 1, 8: 2])
            #expect(plan.renumbered(world.displays, binding: original, preserving: [6, 7, 8, 9]) == original)
        }
    }

    @Test func `Preservation does not override a new display assignment`() {
        let plan = WorkspacePlan(count: 2, assignments: [2: [.secondary]])
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 2, [2, 1]),
                                     Self.display("D", "Dell", main: false, count: 2, [3])])
        world.binding = [1: 1, 2: 2]
        world.windows = [2: 1]
        world.settle(plan, preserving: [2])
        #expect(world.binding == [1: 1, 2: 3])
        #expect(world.actions == [.move(from: 2, to: 3), .remove(space: 2)])
    }

    @Test func `Fallback patterns and main`() {
        let plan = WorkspacePlan(count: 3, assignments: [2: [.name("dell"), .name("lg")], 3: [.name("dell")]])
        let displays = [Self.display("M", "Built-in", main: true, count: 2, [1]),
                        Self.display("G", "LG UltraFine", main: false, count: 2, [2])]
        #expect(plan.homes(displays) == [1: "M", 2: "G", 3: "M"])
    }

    @Test func `Display without workspaces keeps one Space`() {
        var world = World(displays: [Self.display("M", "Built-in", main: true, count: 2, [1, 2]),
                                     Self.display("T", "Projector", main: false, count: 2, [7, 8, 9])])
        world.displays[1].current = 8
        world.windows = [9: 1]
        world.settle(WorkspacePlan(count: 2, assignments: [:]))
        #expect(world.actions == [.remove(space: 7)], "the current Space stays, the one with windows is left alone")
        #expect(world.spaces("T") == [8, 9])
        #expect(world.numbers(on: "T") == [])
    }

    @Test func `Fewer workspaces removes empty Spaces and leaves ones with windows`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3, 4, 5])])
        world.windows = [4: 1]
        world.settle(WorkspacePlan(count: 5, assignments: [:]))
        world.settle(WorkspacePlan(count: 3, assignments: [:]))
        #expect(world.actions == [.remove(space: 5)])
        #expect(world.spaces("L") == [1, 2, 3, 4])
        #expect(world.numbers(on: "L") == [1, 2, 3])
    }

    @Test func `Stale and duplicate bindings are dropped`() {
        let plan = WorkspacePlan(count: 2, assignments: [:])
        let displays = [Self.display("L", "Built-in", main: true, count: 1, [1, 2])]
        let step = plan.step(displays, binding: [1: 2, 2: 2, 7: 1, 3: 99], occupied: [])
        #expect(step.binding == [1: 2], "workspace 2 must get a Space after workspace 1's; there is none yet")
        #expect(step.action == .create(display: "L"))
    }

    @Test func `No workspaces plans nothing`() {
        let plan = WorkspacePlan(count: 0, assignments: [:])
        let displays = [Self.display("L", "Built-in", main: true, count: 1, [1])]
        #expect(plan.homes(displays).isEmpty)
        #expect(plan.step(displays, binding: [1: 1], occupied: []) == PlanStep(binding: [:], action: nil))
    }

    @Test func `Redocking is stable`() {
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3, 4, 5])])
        world.windows = [5: 1]
        world.settle(fivePlusSide)
        for _ in 0..<3 {
            world.displays = [Self.display("P", "PG27UCDM", main: true, count: 2, world.spaces(world.displays[0].uuid)),
                              Self.display("S", "LS24D60xU", main: false, count: 2, [world.nextSpace])]
            world.nextSpace += 1
            world.settle(fivePlusSide)
            #expect(world.numbers(on: "P") == [1, 2, 3, 4])
            #expect(world.numbers(on: "S") == [5])
            let side = world.spaces("S")
            world.displays = [Self.display("L", "Built-in", main: true, count: 1, world.spaces("P") + side)]
            world.settle(fivePlusSide)
            #expect(world.numbers(on: "L") == [1, 2, 3, 4, 5])
            #expect(world.windows[world.binding[5]!] == 1, "workspace 5's window travels with it")
        }
    }

    @Test func `Following the Space order renumbers without moving windows`() {
        let plan = WorkspacePlan(count: 5, assignments: [:])
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3, 4, 5])])
        world.windows = [1: 1, 3: 2]
        world.settle(plan)
        // Dragged to the front in Mission Control, Space 3 becomes the first.
        world.displays[0].spaces = [3, 1, 2, 4, 5]
        world.binding = plan.renumbered(world.displays, binding: world.binding)
        #expect(world.binding == [1: 3, 2: 1, 3: 2, 4: 4, 5: 5])
        #expect(plan.renumbered(world.displays, binding: world.binding) == world.binding, "already in order")
        world.settle(plan)
        #expect(world.actions == [], "the next arrangement has nothing to move")
        #expect(world.windows == [1: 1, 3: 2])
    }

    @Test func `Without following, a reordered Space's windows go back to its number's place`() {
        let plan = WorkspacePlan(count: 5, assignments: [:])
        var world = World(displays: [Self.display("L", "Built-in", main: true, count: 1, [1, 2, 3, 4, 5])])
        world.windows = [3: 2]
        world.settle(plan)
        world.displays[0].spaces = [3, 1, 2, 4, 5]
        world.settle(plan)
        #expect(world.numbers(on: "L") == [1, 2, 3, 4, 5])
        #expect(world.windows[world.binding[3]!] == 2, "workspace 3's windows are third again")
        #expect(world.binding[3] != 3)
    }

    @Test func `Following the Space order keeps each display's numbers`() {
        var world = World(displays: [Self.display("P", "PG27UCDM", main: true, count: 2, [1, 2, 3, 4]),
                                     Self.display("S", "LS24D60xU", main: false, count: 2, [9])])
        world.settle(fivePlusSide)
        world.displays[0].spaces = [4, 3, 2, 1]
        #expect(fivePlusSide.renumbered(world.displays, binding: world.binding) == [1: 4, 2: 3, 3: 2, 4: 1, 5: 9])

        // Space 2 dragged onto the side display: workspace 2 lives on the main one, so it keeps its number there
        // and the plan puts it back on the main display, as without following.
        world.displays[0].spaces = [1, 3, 4]
        world.displays[1].spaces = [2, 9]
        world.binding = [1: 1, 2: 2, 3: 3, 4: 4, 5: 9]
        #expect(fivePlusSide.renumbered(world.displays, binding: world.binding) == world.binding)
        world.settle(fivePlusSide)
        #expect(world.numbers(on: "P") == [1, 2, 3, 4])
        #expect(world.numbers(on: "S") == [5])
    }
}
