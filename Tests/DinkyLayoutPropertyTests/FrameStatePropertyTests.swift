import CoreGraphics
import Foundation
import PropertyBased
import Testing
@testable import DinkyLayout

private func members(of mask: Int) -> [Int] {
    (1...4).filter { mask & (1 << ($0 - 1)) != 0 }
}

private let subsets = Gen.int(in: 0..<16)

private struct Script<Step: Sendable & CustomStringConvertible>: Sendable, CustomStringConvertible {
    var steps: [Step]

    var description: String { steps.map(\.description).joined(separator: "; ") }
}

private enum StateChange: Sendable, CustomStringConvertible, CaseIterable {
    case layout, overview, restoration

    var state: FrameWrites.State {
        switch self {
        case .layout: .layout
        case .overview: .overview
        case .restoration: .restoration
        }
    }

    var description: String { "\(state)" }
}

private enum LayoutStep: Sendable, CustomStringConvertible {
    case dirty(Int)
    case pause(interrupted: Int)
    case resume
    case take(visible: Int, existing: Int)

    var description: String {
        switch self {
        case .dirty(let trees): "dirty \(members(of: trees))"
        case .pause(let interrupted): "pause \(members(of: interrupted))"
        case .resume: "resume"
        case .take(let visible, let existing): "take visible \(members(of: visible)) existing \(members(of: existing))"
        }
    }
}

private enum PassStep: Sendable, CustomStringConvertible {
    case begin(windows: Int)
    case forget(window: Int)
    case ask(passesBack: Int, windows: Int)

    var description: String {
        switch self {
        case .begin(let windows): "begin \(members(of: windows))"
        case .forget(let window): "forget \(window)"
        case .ask(let passesBack, let windows): "ask \(passesBack) back for \(members(of: windows))"
        }
    }
}

private enum RestoreStep: Sendable, CustomStringConvertible {
    case remember(window: Int, position: Int)
    case keep(windows: Int)
    case clear

    var description: String {
        switch self {
        case .remember(let window, let position): "remember \(window) at \(position)"
        case .keep(let windows): "keep \(members(of: windows))"
        case .clear: "clear"
        }
    }
}

private struct FrameEvent: Sendable, CustomStringConvertible {
    var tile: Int
    var resting: Bool
    var eligible: Bool

    var description: String { "tile \(tile)\(resting ? " resting" : "")\(eligible ? "" : " ineligible")" }
}

private let positions = [
    WindowPosition(frame: CGRect(x: 0, y: 0, width: 600, height: 600), spaceID: 7),
    WindowPosition(frame: CGRect(x: 50, y: 0, width: 600, height: 600), spaceID: 7),
    WindowPosition(frame: CGRect(x: 0, y: 0, width: 600, height: 600), spaceID: 8),
]

private let tiles = [
    CGRect(x: 0, y: 0, width: 500, height: 500),
    CGRect(x: 500, y: 0, width: 500, height: 500),
    CGRect(x: 0, y: 0, width: 500, height: 1000),
]

private func trees(_ mask: Int) -> Set<UInt64> { Set(members(of: mask).map { UInt64($0) }) }

private func windows(_ mask: Int) -> [WindowID] { members(of: mask).map { WindowID($0) } }

struct FrameWritesPropertyTests {
    @Test func `A permit works until the state next changes, and never in overview`() async {
        let scripts = Gen.int(in: StateChange.allCases.indices).map { StateChange.allCases[$0] }.array(of: 0...30)
            .map { Script(steps: $0) }
        await propertyCheck(count: 1000, input: scripts) { script in
            let writes = FrameWrites()
            var state = FrameWrites.State.layout, changes = 0
            var issued: [(permit: Int, changes: Int)] = []
            if let permit = writes.permit { issued.append((permit, changes)) }
            for (step, change) in script.steps.enumerated() {
                let next = change.state
                let changed = writes.transition(to: next)
                guard changed == (next != state) else {
                    Issue.record("Step \(step + 1): going from \(state) to \(next) reported \(changed)")
                    return
                }
                if changed { changes += 1 }
                state = next
                let permit = writes.permit
                guard (permit == nil) == (state == .overview) else {
                    Issue.record("Step \(step + 1): the permit in \(state) is \(String(describing: permit))")
                    return
                }
                if let permit { issued.append((permit, changes)) }
                if state == .overview, let allowed = (-1...changes + 1).first(where: writes.allows) {
                    Issue.record("Step \(step + 1): \(allowed) is allowed in overview")
                    return
                }
                for held in issued {
                    let current = held.changes == changes && state != .overview
                    guard writes.allows(held.permit) == current else {
                        Issue.record("Step \(step + 1): permit \(held.permit) from \(changes - held.changes) changes ago is \(current ? "refused" : "allowed") in \(state)")
                        return
                    }
                }
            }
        }
    }
}

struct PendingLayoutsPropertyTests {
    @Test func `Each dirty tree is taken once, when its Space is visible and no overview is open`() async {
        let step = Gen.frequency(
            (3, subsets.map { LayoutStep.dirty($0) }),
            (1, subsets.map { LayoutStep.pause(interrupted: $0) }),
            (1, Gen.always(LayoutStep.resume)),
            (4, zip(subsets, subsets).map { LayoutStep.take(visible: $0, existing: $1) })
        )
        await propertyCheck(count: 1000, input: step.array(of: 0...30).map { Script(steps: $0) }) { script in
            var layouts = PendingLayouts()
            var waiting: Set<UInt64> = [], overview = false
            for (number, step) in script.steps.enumerated() {
                switch step {
                case .dirty(let changed):
                    layouts.dirty.formUnion(trees(changed))
                    waiting.formUnion(trees(changed))
                case .pause(let interrupted):
                    layouts.pause(trees(interrupted))
                    waiting.formUnion(trees(interrupted))
                    overview = true
                case .resume:
                    let snapped = layouts.resume()
                    overview = false
                    guard snapped == waiting else {
                        Issue.record("Step \(number + 1): resume returned \(snapped.sorted()), \(waiting.sorted()) are waiting")
                        return
                    }
                case .take(let visible, let existing):
                    let taken = layouts.take(visible: trees(visible), existing: trees(existing))
                    let ready = overview ? [] : waiting.intersection(trees(visible)).intersection(trees(existing))
                    guard taken == ready else {
                        Issue.record("Step \(number + 1): took \(taken.sorted()), \(ready.sorted()) were ready")
                        return
                    }
                    if !overview { waiting = waiting.intersection(trees(existing)).subtracting(trees(visible)) }
                }
                guard layouts.dirty == waiting else {
                    Issue.record("Step \(number + 1): \(layouts.dirty.sorted()) are dirty, \(waiting.sorted()) are waiting")
                    return
                }
            }
        }
    }
}

struct LatestPassesPropertyTests {
    @Test func `A pass is the latest for its windows until a later pass includes one of them`() async {
        let step = Gen.frequency(
            (3, subsets.map { PassStep.begin(windows: $0) }),
            (1, Gen.int(in: 1...4).map { PassStep.forget(window: $0) }),
            (4, zip(Gen.int(in: 0...6), subsets).map { PassStep.ask(passesBack: $0, windows: $1) })
        )
        await propertyCheck(count: 1000, input: step.array(of: 0...30).map { Script(steps: $0) }) { script in
            let passes = LatestPasses()
            var newest = 0
            var including: [WindowID: [Int]] = [:]
            for (number, step) in script.steps.enumerated() {
                switch step {
                case .begin(let mask):
                    let pass = passes.begin(windows(mask))
                    guard pass > newest else {
                        Issue.record("Step \(number + 1): pass \(pass) began after pass \(newest)")
                        return
                    }
                    newest = pass
                    for id in windows(mask) { including[id, default: []].append(pass) }
                case .forget(let window):
                    passes.forget(WindowID(window))
                    including[WindowID(window)] = nil
                case .ask(let passesBack, let mask):
                    let pass = max(0, newest - passesBack)
                    let superseded = windows(mask).contains { including[$0, default: []].contains { $0 > pass } }
                    guard passes.isLatest(pass, for: windows(mask)) == !superseded else {
                        Issue.record("Step \(number + 1): pass \(pass) of \(newest) is \(superseded ? "" : "not ")the latest for \(windows(mask))")
                        return
                    }
                }
            }
        }
    }

    @Test func `Passes begun on several threads get distinct numbers and one latest pass per window`() async {
        let thread = subsets.array(of: 1...8)
        await propertyCheck(count: 100, input: thread.array(of: 2...4)) { threads in
            let rounds = 40
            let passes = LatestPasses()
            let lock = NSLock()
            nonisolated(unsafe) var begun: [(pass: Int, windows: [WindowID])] = []
            DispatchQueue.concurrentPerform(iterations: threads.count) { thread in
                var mine: [(pass: Int, windows: [WindowID])] = []
                for _ in 0..<rounds {
                    for mask in threads[thread] { mine.append((passes.begin(windows(mask)), windows(mask))) }
                }
                lock.withLock { begun += mine }
            }
            guard Set(begun.map(\.pass)).count == begun.count else {
                Issue.record("Passes \(begun.map(\.pass).sorted()) share a number")
                return
            }
            for id in (1...4).map({ WindowID($0) }) {
                let including = begun.filter { $0.windows.contains(id) }.map(\.pass)
                let latest = including.filter { passes.isLatest($0, for: [id]) }
                guard latest == [including.max()].compactMap({ $0 }) else {
                    Issue.record("Passes \(including.sorted()) include window \(id), the latest for it are \(latest)")
                    return
                }
            }
        }
    }
}

struct FailedRestoresPropertyTests {
    @Test func `Only a window a failed restore left elsewhere than it is now was moved by hand`() async {
        let step = Gen.frequency(
            (4, zip(Gen.int(in: 1...4), Gen.int(in: positions.indices)).map { RestoreStep.remember(window: $0, position: $1) }),
            (2, subsets.map { RestoreStep.keep(windows: $0) }),
            (1, Gen.always(RestoreStep.clear))
        )
        await propertyCheck(count: 1000, input: step.array(of: 0...30).map { Script(steps: $0) }) { script in
            var failed = FailedRestores()
            var left: [WindowID: Int] = [:]
            for (number, step) in script.steps.enumerated() {
                switch step {
                case .remember(let window, let position):
                    failed.remember(WindowID(window), at: positions[position])
                    left[WindowID(window)] = position
                case .keep(let mask):
                    failed.keep(Set(windows(mask)))
                    left = left.filter { windows(mask).contains($0.key) }
                case .clear:
                    failed.clear()
                    left = [:]
                }
                guard failed.ids == Set(left.keys) else {
                    Issue.record("Step \(number + 1): remembers \(failed.ids.sorted()), failed restores left \(left.keys.sorted())")
                    return
                }
                for id in (1...5).map({ WindowID($0) }) {
                    for now in positions.indices {
                        let moved = left[id].map { $0 != now } ?? false
                        guard failed.movedByHand(id, now: positions[now]) == moved else {
                            Issue.record("Step \(number + 1): window \(id) at position \(now) is \(moved ? "not " : "")moved by hand, left at \(String(describing: left[id]))")
                            return
                        }
                    }
                }
            }
        }
    }
}

struct FrameRecoveryPropertyTests {
    @Test func `Three corrections per tile until the window rests, whatever ineligible events come between`() async {
        let event = zip(Gen.int(in: tiles.indices), Gen.bool(0.2), Gen.bool(0.7))
            .map { FrameEvent(tile: $0, resting: $1, eligible: $2) }
        await propertyCheck(count: 1000, input: event.array(of: 0...40).map { Script(steps: $0) }) { script in
            var recovery = FrameRecovery()
            var counted: [FrameEvent] = []
            for (number, event) in script.steps.enumerated() {
                let reapply = recovery.shouldReapply(tile: tiles[event.tile], resting: event.resting, eligible: event.eligible)
                var expected = false
                if event.eligible {
                    counted.append(event)
                    let sinceReset = counted.indices.reversed().first { index in
                        counted[index].resting || index == 0 || counted[index - 1].tile != counted[index].tile
                    }!
                    let spent = counted[sinceReset...].filter { !$0.resting }.count
                    expected = !event.resting && spent <= 3
                }
                guard reapply == expected else {
                    Issue.record("Event \(number + 1), \(event): \(reapply ? "corrected" : "left alone")")
                    return
                }
            }
        }
    }
}
