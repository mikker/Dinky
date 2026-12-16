import Testing
@testable import DinkyConfig

struct WorkspacePlanTests {
    private static func display(_ uuid: String, _ name: String, main: Bool, count: Int) -> PlanDisplay {
        PlanDisplay(uuid: uuid, monitor: Monitor(name: name, isMain: main, count: count))
    }

    @Test func `Fallback patterns and main`() {
        let plan = WorkspacePlan(count: 3, assignments: [2: [.name("dell"), .name("lg")], 3: [.name("dell")]])
        let displays = [Self.display("M", "Built-in", main: true, count: 2),
                        Self.display("G", "LG UltraFine", main: false, count: 2)]
        #expect(plan.homes(displays) == [1: "M", 2: "G", 3: "M"])
    }

    @Test func `No workspaces have no homes`() {
        #expect(WorkspacePlan(count: 0, assignments: [:]).homes([Self.display("M", "Built-in", main: true, count: 1)]).isEmpty)
    }

    @Test func `No displays have no homes`() {
        #expect(WorkspacePlan(count: 3, assignments: [:]).homes([]).isEmpty)
    }
}
