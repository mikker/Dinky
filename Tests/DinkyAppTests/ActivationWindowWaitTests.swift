import Testing
@testable import dinky

@Test func activationFollowsAWindowRestoredAfterTheInitialGracePeriod() {
	let wait = ActivationTestClock()
	retryActivationWindow(from: 0, clock: { wait.now }, schedule: wait.schedule, onTimeout: {
		Issue.record("a restored window should finish the search")
	}) {
		wait.checks.append(wait.now)
		return wait.now < 650_000_000
	}
	wait.run()
	#expect(wait.checks == [350_000_000, 450_000_000, 550_000_000, 650_000_000])
}

@Test func activationWaitStopsWhenItsNextCheckIsCancelled() {
	let wait = ActivationTestClock()
	retryActivationWindow(from: 0, clock: { wait.now }, schedule: wait.schedule, onTimeout: {
		Issue.record("a cancelled search should not time out")
	}) {
		wait.checks.append(wait.now)
		return false
	}
	wait.run()
	#expect(wait.checks == [350_000_000])
}

@Test func activationWaitNeverSchedulesPastItsDeadline() {
	let wait = ActivationTestClock()
	var timeout: UInt64?
	retryActivationWindow(from: 0, clock: { wait.now }, schedule: wait.schedule, onTimeout: {
		timeout = wait.now
	}) {
		wait.checks.append(wait.now)
		return true
	}
	wait.run()
	#expect(timeout == 1_000_000_000)
	#expect(wait.checks.last == timeout)
}

private final class ActivationTestClock {
	var now: UInt64 = 250_000_000
	var checks: [UInt64] = []
	private var pending: (delay: UInt64, work: () -> Void)?

	func schedule(_ delay: UInt64, _ work: @escaping () -> Void) {
		#expect(pending == nil)
		pending = (delay, work)
	}

	func run() {
		while let next = pending {
			pending = nil
			now += next.delay
			next.work()
		}
	}
}
