import CoreGraphics
import Testing
@testable import DinkyLayout

struct AnimationTests {
    let spring = Spring(response: 0.2, damping: 0.85)

    /// Steps at 60 Hz until settled; the frames on the way.
    func run(_ animation: inout FrameAnimation, dt: Double = 1.0 / 60, timeout: Double = 5) -> [CGRect] {
        var frames: [CGRect] = []
        while !animation.step(spring, dt: dt, timeout: timeout) { frames.append(animation.frame) }
        return frames
    }

    @Test func `Settles exactly on the target`() {
        var a = FrameAnimation(from: rect(0, 0, 500, 500), to: rect(500, 0, 500, 1000))
        let frames = run(&a)
        #expect(a.frame == rect(500, 0, 500, 1000))
        #expect(frames.count > 5)
        #expect(frames.count < 60)
    }

    @Test func `A move keeps its size`() {
        var a = FrameAnimation(from: rect(0, 0, 500, 500), to: rect(300, 100, 500, 500))
        #expect(run(&a).allSatisfy { $0.size == CGSize(width: 500, height: 500) })
    }

    @Test func `Stays stable with long frames`() {
        let stiff = Spring(response: 0.03, damping: 0.85)
        var a = FrameAnimation(from: rect(0, 0, 100, 100), to: rect(1000, 0, 100, 100))
        for _ in 0..<30 { _ = a.step(stiff, dt: 1.0 / 30, timeout: 5) }
        #expect(a.frame == rect(1000, 0, 100, 100))
    }

    @Test func `Retargeting keeps going from where it is`() {
        var a = FrameAnimation(from: rect(0, 0, 100, 100), to: rect(1000, 0, 100, 100))
        for _ in 0..<5 { _ = a.step(spring, dt: 1.0 / 60, timeout: 5) }
        var fresh = FrameAnimation(from: a.frame, to: rect(0, 0, 100, 100))
        a.retarget(rect(0, 0, 100, 100))
        _ = a.step(spring, dt: 1.0 / 60, timeout: 5)
        _ = fresh.step(spring, dt: 1.0 / 60, timeout: 5)
        // The rightward speed carries over, so it turns around later than a window starting at rest.
        #expect(a.frame.minX > fresh.frame.minX)
        _ = run(&a)
        #expect(a.frame == rect(0, 0, 100, 100))
    }

    @Test func `Gives up after the timeout`() {
        var a = FrameAnimation(from: rect(0, 0, 100, 100), to: rect(1000, 0, 100, 100))
        #expect(a.step(spring, dt: 0.1, timeout: 0.1) == true)
        #expect(a.frame == rect(1000, 0, 100, 100))
    }
}

struct AnimationClockTests {
    let frame = 1.0 / 60

    @Test func `The first step advances by a frame`() {
        var clock = AnimationClock()
        #expect(clock.advance(to: 1000, firstStep: frame) == frame)
    }

    @Test func `A step taken at once is followed by the time since, not another frame`() {
        var clock = AnimationClock()
        _ = clock.advance(to: 1000, firstStep: frame)
        #expect(clock.advance(to: 1000.0078125, firstStep: frame) == 0.0078125)
        #expect(clock.advance(to: 1000.0234375, firstStep: frame) == 0.015625)
    }

    @Test func `A tick stamped before the latest step advances nothing and steps no instant twice`() {
        var clock = AnimationClock()
        _ = clock.advance(to: 1000, firstStep: frame)
        #expect(clock.advance(to: 999.9921875, firstStep: frame) == 0)
        #expect(clock.advance(to: 1000.015625, firstStep: frame) == 0.015625)
    }

    @Test func `A stalled clock resumes where it was`() {
        var clock = AnimationClock()
        _ = clock.advance(to: 1000, firstStep: frame)
        #expect(clock.advance(to: 1005, firstStep: frame) == 1.0 / 30)
        #expect(clock.advance(to: 1005.015625, firstStep: frame) == 0.015625)
        var fresh = AnimationClock()
        #expect(fresh.advance(to: 1000, firstStep: 1) == 1.0 / 30)
    }
}
