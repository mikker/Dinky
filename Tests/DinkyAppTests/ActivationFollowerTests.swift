import Testing
@testable import dinky

@Test func hidingThePreviousAppAfterActivationDoesNotPreventFollowing() {
	let activate: UInt64 = 1_000_000_000
	let hide = activate + 50_000_000
	#expect(!isReplacementActivation(previous: 42, activatedAt: activate, previousHadWindow: true,
	                                 departure: (42, hide)))
}

@Test func aLateDepartureNotificationStillExplainsFallbackWhenTheWindowWasAlreadyGone() {
	let activate: UInt64 = 1_000_000_000
	let hide = activate + 50_000_000
	#expect(isReplacementActivation(previous: 42, activatedAt: activate, previousHadWindow: false,
	                                departure: (42, hide)))
}

@Test func onlyARecentDepartureFromThePreviousAppExplainsFallback() {
	let activate: UInt64 = 1_000_000_000
	#expect(isReplacementActivation(previous: 42, activatedAt: activate, previousHadWindow: false,
	                                departure: (42, activate - 50_000_000)))
	#expect(!isReplacementActivation(previous: 42, activatedAt: activate, previousHadWindow: false,
	                                 departure: (42, activate - 300_000_000)))
	#expect(!isReplacementActivation(previous: 42, activatedAt: activate, previousHadWindow: false,
	                                 departure: (43, activate - 50_000_000)))
}
