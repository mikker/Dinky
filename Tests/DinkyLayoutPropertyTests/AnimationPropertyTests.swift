import CoreGraphics
import PropertyBased
import Testing
@testable import DinkyLayout

private struct Glide: Sendable, CustomStringConvertible {
    var response: Double
    var damping: Double
    var start: CGRect
    var targets: [CGRect]
    var stepsBetweenTargets: Int
    var dt: Double
    var timeout: Double

    var spring: Spring { Spring(response: response, damping: damping) }

    var description: String {
        "spring(response: \(response), damping: \(damping)), dt \(dt), timeout \(timeout), from \(start) to \(targets), retargeting every \(stepsBetweenTargets) steps"
    }
}

private struct Pull: Sendable, CustomStringConvertible {
    var response: Double
    var damping: Double
    var start: Double
    var target: Double
    var dts: [Double]

    var description: String {
        "spring(response: \(response), damping: \(damping)) from \(start) to \(target) in steps of \(dts)"
    }
}

private let wholeRects = zip(Gen.int(in: -3000...6000), Gen.int(in: -3000...6000), Gen.int(in: 1...4000), Gen.int(in: 1...4000))
    .map { CGRect(x: $0, y: $1, width: $2, height: $3) }

private let halfPointRects = zip(Gen.int(in: -6000...12000), Gen.int(in: -6000...12000), Gen.int(in: 2...8000), Gen.int(in: 2...8000))
    .map { CGRect(x: Double($0) / 2, y: Double($1) / 2, width: Double($2) / 2, height: Double($3) / 2) }

private func glides(
    rects: Generator<CGRect, some SendableSequenceType>, damping: ClosedRange<Double>, targets: ClosedRange<Int>
) -> Generator<Glide, some SendableSequenceType> {
    zip(Gen.double(in: 0...1), Gen.double(in: damping), rects, rects.array(of: targets), Gen.int(in: 1...20),
        zip(Gen.double(in: 1.0 / 240...1.0 / 30), Gen.double(in: 0.25...4)))
        .map { Glide(response: $0, damping: $1, start: $2, targets: $3, stepsBetweenTargets: $4, dt: $5.0, timeout: $5.1) }
}

private struct Neighbours: Sendable, CustomStringConvertible {
    var response: Double
    var dt: Double
    var splits: [[Int]]
    var stepsBetweenTargets: Int

    func frames(at index: Int) -> (left: CGRect, right: CGRect) {
        let split = splits[index]
        return (CGRect(x: split[0], y: 0, width: split[1], height: 500), CGRect(x: split[0] + split[1], y: 0, width: split[2], height: 500))
    }

    var description: String {
        "spring(response: \(response), damping: 0.9), dt \(dt), left edge, left width and right width \(splits), retargeting every \(stepsBetweenTargets) steps"
    }
}

private func rounded(_ rect: CGRect) -> CGRect {
    CGRect(x: rect.minX.rounded(), y: rect.minY.rounded(), width: rect.width.rounded(), height: rect.height.rounded())
}

private func components(_ rect: CGRect) -> [CGFloat] { [rect.minX, rect.minY, rect.width, rect.height] }

private func isWhole(_ rect: CGRect) -> Bool {
    components(rect).allSatisfy { $0.isFinite && $0 == $0.rounded() }
}

struct AnimationPropertyTests {
    @Test func `A glide stays on whole points and lands exactly on its last target within the timeout`() async {
        await propertyCheck(count: 500, input: glides(rects: halfPointRects, damping: 0.3...2, targets: 1...3)) { glide in
            var animation = FrameAnimation(from: glide.start, to: glide.targets[0])
            for target in glide.targets.dropLast() {
                animation.retarget(target)
                for _ in 0..<glide.stepsBetweenTargets { _ = animation.step(glide.spring, dt: glide.dt, timeout: glide.timeout) }
                guard isWhole(animation.frame) else {
                    Issue.record("On the way to \(target) the frame is \(animation.frame)")
                    return
                }
            }
            let last = glide.targets.last!, before = animation.frame
            animation.retarget(last)
            guard animation.frame == before else {
                Issue.record("Retargeting moved the frame from \(before) to \(animation.frame)")
                return
            }
            let limit = Int((glide.timeout / glide.dt).rounded(.up)) + 1
            var steps = 0
            while !animation.step(glide.spring, dt: glide.dt, timeout: glide.timeout) {
                steps += 1
                guard isWhole(animation.frame) else {
                    Issue.record("After \(steps) steps the frame is \(animation.frame)")
                    return
                }
                guard steps < limit else {
                    Issue.record("Still moving after \(steps) steps of \(glide.dt) s")
                    return
                }
            }
            guard animation.frame == rounded(last) else {
                Issue.record("Came to rest at \(animation.frame)")
                return
            }
            let rest = animation.frame
            guard animation.step(glide.spring, dt: glide.dt, timeout: glide.timeout), animation.frame == rest else {
                Issue.record("Moved again after coming to rest, to \(animation.frame)")
                return
            }
        }
    }

    @Test func `A move from rest keeps the window's size, whatever the spring`() async {
        await propertyCheck(count: 500, input: glides(rects: halfPointRects, damping: 0.3...2, targets: 1...3)) { glide in
            let size = rounded(glide.start).size
            var animation = FrameAnimation(from: glide.start, to: glide.start)
            for target in glide.targets {
                animation.retarget(CGRect(origin: target.origin, size: glide.start.size))
                for step in 1...glide.stepsBetweenTargets {
                    _ = animation.step(glide.spring, dt: glide.dt, timeout: glide.timeout)
                    guard animation.frame.size == size else {
                        Issue.record("Step \(step) towards \(target.origin) made the window \(animation.frame.size)")
                        return
                    }
                }
            }
        }
    }

    @Test func `Without overshoot in the spring, a glide from rest never leaves the span between start and target`() async {
        await propertyCheck(count: 500, input: glides(rects: wholeRects, damping: 1...3, targets: 1...1)) { glide in
            let start = components(glide.start), target = components(glide.targets[0])
            var animation = FrameAnimation(from: glide.start, to: glide.targets[0])
            var previous = start, steps = 0, done = false
            while !done, steps < 2000 {
                done = animation.step(glide.spring, dt: glide.dt, timeout: glide.timeout)
                steps += 1
                let now = components(animation.frame)
                for index in 0..<4 {
                    let inside = (min(start[index], target[index])...max(start[index], target[index])).contains(now[index])
                    let closer = abs(now[index] - target[index]) <= abs(previous[index] - target[index])
                    guard inside, closer else {
                        Issue.record("Step \(steps): component \(index) went from \(previous[index]) to \(now[index]) between \(start[index]) and \(target[index])")
                        return
                    }
                }
                previous = now
            }
        }
    }

    @Test func `One step as long as the timeout lands the window`() async {
        let input = zip(glides(rects: halfPointRects, damping: 0...3, targets: 1...1), Gen.double(in: 1...3))
        await propertyCheck(count: 200, input: input) { glide, stretch in
            var animation = FrameAnimation(from: glide.start, to: glide.targets[0])
            for _ in 0..<glide.stepsBetweenTargets { _ = animation.step(glide.spring, dt: glide.dt, timeout: glide.timeout) }
            let landed = animation.step(glide.spring, dt: glide.timeout * stretch, timeout: glide.timeout)
            guard landed, animation.frame == rounded(glide.targets[0]) else {
                Issue.record("\(landed ? "Landed" : "Still moving") at \(animation.frame)")
                return
            }
        }
    }

    @Test func `A spring stays bounded for any step length and never overshoots when damped fully`() async {
        let pulls = zip(Gen.double(in: 0...1), Gen.double(in: 0...3), Gen.double(in: -5000...5000), Gen.double(in: -5000...5000),
                        Gen.double(in: 0...0.5).array(of: 1...30))
            .map { Pull(response: $0, damping: $1, start: $2, target: $3, dts: $4) }
        await propertyCheck(count: 300, input: pulls) { pull in
            let spring = Spring(response: pull.response, damping: pull.damping)
            let distance = abs(pull.start - pull.target)
            var value = pull.start, velocity = 0.0
            for (step, dt) in pull.dts.enumerated() {
                spring.step(&value, &velocity, to: pull.target, dt: dt)
                guard value.isFinite, velocity.isFinite, abs(value - pull.target) <= distance * 1.5 + 1e-6 else {
                    Issue.record("Step \(step + 1): value \(value), velocity \(velocity)")
                    return
                }
                if pull.damping >= 1, (value - pull.target) * (pull.start - pull.target) < 0 {
                    Issue.record("Step \(step + 1): overshot to \(value)")
                    return
                }
            }
        }
    }

    @Test func `Neighbours that share an edge keep it within a point of each other all the way`() async {
        let split = zip(Gen.int(in: -2000...2000), Gen.int(in: 1...3000), Gen.int(in: 1...3000)).map { [$0, $1, $2] }
        let neighbours = zip(Gen.double(in: 0.01...1), Gen.double(in: 1.0 / 240...1.0 / 30), split.array(of: 2...4), Gen.int(in: 1...20))
            .map { Neighbours(response: $0, dt: $1, splits: $2, stepsBetweenTargets: $3) }
        await propertyCheck(count: 500, input: neighbours) { neighbours in
            let spring = Spring(response: neighbours.response, damping: 0.9)
            let start = neighbours.frames(at: 0)
            var left = FrameAnimation(from: start.left, to: start.left), right = FrameAnimation(from: start.right, to: start.right)
            for index in neighbours.splits.indices.dropFirst() {
                let target = neighbours.frames(at: index)
                left.retarget(target.left)
                right.retarget(target.right)
                for step in 1...neighbours.stepsBetweenTargets {
                    _ = left.step(spring, dt: neighbours.dt, timeout: 60)
                    _ = right.step(spring, dt: neighbours.dt, timeout: 60)
                    guard abs(left.frame.maxX - right.frame.minX) <= 1 else {
                        Issue.record("Step \(step) towards \(target): the left window ends at \(left.frame.maxX), the right one starts at \(right.frame.minX)")
                        return
                    }
                }
            }
        }
    }

    @Test func `A new target gets the whole timeout again`() async {
        let input = zip(Gen.double(in: 0.5...1), Gen.double(in: 0.3...0.6), Gen.double(in: 1.0 / 240...1.0 / 30), Gen.int(in: 500...4000), Gen.bool)
        await propertyCheck(count: 300, input: input) { response, timeout, dt, distance, back in
            let spring = Spring(response: response, damping: 0.9)
            let start = CGRect(x: 0, y: 0, width: 500, height: 500)
            var animation = FrameAnimation(from: start, to: start.offsetBy(dx: CGFloat(distance), dy: 0))
            for _ in 0..<Int(0.8 * timeout / dt) { _ = animation.step(spring, dt: dt, timeout: timeout) }
            animation.retarget(animation.frame.offsetBy(dx: CGFloat(back ? -distance : distance), dy: 0))
            for step in 1...max(1, Int(0.5 * timeout / dt)) where animation.step(spring, dt: dt, timeout: timeout) {
                Issue.record("Landed \(Double(step) * dt) s after the new target")
                return
            }
        }
    }
}
