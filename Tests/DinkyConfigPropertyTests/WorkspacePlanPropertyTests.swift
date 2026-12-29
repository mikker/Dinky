import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct Screen: Sendable {
    var uuid: String
    var name: String
    var isMain: Bool
}

private struct Scenario: Sendable, CustomStringConvertible {
    var count: Int
    var assignments: [Int: [String]]
    var screens: [Screen]

    var description: String {
        let screens = screens.map { "\($0.uuid) '\($0.name)'\($0.isMain ? " main" : "")" }
        return "\(count) workspaces, assigned \(assignments.sorted { $0.key < $1.key }), on \(screens)"
    }
}

private let screenNames = ["Built-in Retina Display", "DELL U2723QE", "LG UltraFine"]
private let patternTexts = ["main", "secondary", "dell", "lg", "built-in", "projector"]

private func scenarios() -> Generator<Scenario, some SendableSequenceType> {
    let assignment = zip(Gen.int(in: 1...8), oneOf(patternTexts).array(of: 0...2))
    return zip(Gen.int(in: 0...7), assignment.array(of: 0...4), Gen.int(in: 0...3), Gen.int(in: 0...3))
        .map { count, assignments, screenCount, main in
            let screens = (0..<screenCount).map { index in
                Screen(uuid: ["A", "B", "C"][index], name: screenNames[index], isMain: index == main)
            }
            return Scenario(count: count, assignments: Dictionary(assignments, uniquingKeysWith: { $1 }), screens: screens)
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

struct WorkspacePlanPropertyTests {
    @Test func `Every workspace lives on the display its first matching pattern names, else the main one`() async {
        await propertyCheck(count: 500, input: scenarios()) { scenario in
            let plan = WorkspacePlan(count: scenario.count, assignments: scenario.assignments.mapValues { $0.map(pattern) })
            let displays = scenario.screens.map {
                PlanDisplay(uuid: $0.uuid, monitor: Monitor(name: $0.name, isMain: $0.isMain, count: scenario.screens.count))
            }
            #expect(plan.homes(displays) == expectedHomes(scenario))
        }
    }
}
