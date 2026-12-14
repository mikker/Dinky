import PropertyBased
import Testing
@testable import DinkyCommands

private let layoutNames: [LayoutName] = [.tiles, .accordion, .horizontal, .vertical, .auto, .hTiles, .vTiles, .hAccordion,
                                         .vAccordion, .floating, .tiling]

struct LayoutCyclePropertyTests {
    @Test func `Distinct layouts cycle through every name and back`() async {
        let cycles = zip(Gen.int(in: 1...layoutNames.count), Gen.int(in: 0...Int.max), Gen.int(in: 0...layoutNames.count - 1))
        await propertyCheck(count: 1000, input: cycles) { count, order, start in
            let names = Array(arranged(layoutNames, by: order).prefix(count))
            var current = names[start % count], visited: [LayoutName] = []
            for _ in names {
                current = nextLayout(in: names, current: [current])
                visited.append(current)
            }
            #expect(visited.last == names[start % count])
            #expect(Set(visited) == Set(names))
        }
    }

    @Test func `A state none of the layouts describes gets the first`() async {
        let name = oneOf(layoutNames)
        await propertyCheck(count: 1000, input: zip(name.array(of: 1...5), name.array(of: 0...4))) { names, current in
            let undescribed = current.filter { !names.contains($0) }
            #expect(nextLayout(in: names, current: undescribed) == names[0])
        }
    }
}
