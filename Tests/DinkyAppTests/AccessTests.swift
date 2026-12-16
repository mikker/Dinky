import Foundation
import Testing
@testable import dinky

struct AccessTests {
    private let macOS27_2 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
    private let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
    private let macOS28 = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)
    private let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 7, patchVersion: 0)

    @Test func `Per-app grants exist from macOS 27.3`() {
        #expect(!Access.grantsPerApp(macOS15))
        #expect(!Access.grantsPerApp(macOS27_2))
        #expect(Access.grantsPerApp(macOS27_3))
        #expect(Access.grantsPerApp(macOS28))
    }

    @Test func `Before 27.3 plain trust is enough`() {
        #expect(Access.level(AccessReadings(trusted: true), os: macOS27_2) == .allApps)
        #expect(Access.level(AccessReadings(trusted: false), os: macOS27_2) == .none)
        #expect(Access.level(AccessReadings(trusted: true), os: macOS15) == .allApps)
    }

    @Test func `From 27.3 only access to all apps is enough`() {
        #expect(Access.level(AccessReadings(trusted: true, trustedForAllApps: true), os: macOS27_3) == .allApps)
        #expect(Access.level(AccessReadings(trusted: false, trustedForAllApps: false), os: macOS27_3) == .none)
        #expect(Access.level(AccessReadings(trusted: true, trustedForAllApps: false), os: macOS27_3) == .perApp)
        #expect(Access.level(AccessReadings(trusted: true, trustedForAllApps: false), os: macOS28) == .perApp)
    }

    @Test func `From 27.3 a missing all-apps check never counts as full access`() {
        #expect(Access.level(AccessReadings(trusted: true, trustedForAllApps: nil), os: macOS27_3) == .perApp)
    }

    @Test func `Two short readings in a row pause and one full reading resumes`() {
        var watch = AccessWatch()
        #expect(watch.note(.allApps) == nil)
        #expect(watch.note(.perApp) == nil)
        #expect(watch.note(.allApps) == nil)
        #expect(watch.note(.perApp) == nil)
        #expect(watch.note(.perApp) == .pause(.perApp))
        #expect(watch.paused)
        #expect(watch.note(.none) == nil)
        #expect(watch.note(.allApps) == .resume)
        #expect(!watch.paused)
        #expect(watch.note(.allApps) == nil)
    }

    @Test func `Lost access pauses with the latest reading`() {
        var watch = AccessWatch()
        #expect(watch.note(.perApp) == nil)
        #expect(watch.note(.none) == .pause(.none))
    }

    @Test func `Before 27.3 the access step is unchanged`() {
        for level in [AccessLevel.none, .perApp] {
            let step = AccessStep.for(level, os: macOS27_2)
            #expect(step.title == "dinky needs Accessibility")
            #expect(step.text == "dinky moves and tiles windows through the Accessibility API. Turn dinky on under "
                + "Privacy & Security, Accessibility. This window moves on by itself once it is allowed.")
            #expect(step.button == "Open Accessibility Settings")
        }
    }

    @Test func `From 27.3 the access step walks through the override`() {
        let step = AccessStep.for(.none, os: macOS27_3)
        #expect(step.title == "dinky needs System & App Protection Override")
        #expect(step.text.contains("1. Click +, then pick dinky under Recently Requested, or click Choose App… and select dinky."))
        #expect(step.text.contains("2. Choose Override System Protections, not Choose Apps."))
        #expect(step.text.contains("3. Click OK on each warning, then Allow System & App Protection Override, and enter your password."))
        #expect(step.button == "Open System Settings")
    }

    @Test func `A per-app grant is called out with how to switch`() {
        let step = AccessStep.for(.perApp, os: macOS27_3)
        #expect(step.title == "dinky needs access to all apps")
        #expect(step.text.hasPrefix("Choose Apps isn't enough"))
        #expect(step.text.contains("select dinky and click −, then add it again"))
        #expect(step.text.contains("2. Choose Override System Protections, not Choose Apps."))
    }

    @Test func `An access change updates a visible step without stealing focus`() {
        #expect(!Onboarding.bringsFront(windowVisible: true, inPlace: true))
        #expect(Onboarding.bringsFront(windowVisible: false, inPlace: true))
        #expect(Onboarding.bringsFront(windowVisible: true, inPlace: false))
        #expect(Onboarding.bringsFront(windowVisible: false, inPlace: false))
    }

    @Test func `Doctor reports the app's own access`() {
        #expect(Access.doctorStatus("all-apps", os: macOS27_3)! == (false, "app has System & App Protection Override for all apps"))
        #expect(Access.doctorStatus("all-apps", os: macOS27_2)! == (false, "app has Accessibility"))
        let perApp = Access.doctorStatus("per-app", os: macOS27_3)!
        #expect(perApp.error && perApp.message.contains("chosen apps only") && perApp.message.contains("not Choose Apps"))
        let none = Access.doctorStatus("none", os: macOS27_3)!
        #expect(none.error && none.message.contains("no System & App Protection Override grant"))
        #expect(Access.doctorStatus("none", os: macOS27_2)!.message.contains("no Accessibility grant"))
        #expect(Access.doctorStatus(nil, os: macOS27_3) == nil)
        #expect(Access.doctorStatus("bogus", os: macOS27_3) == nil)
    }

    @Test func `Debug state before tiling carries only the access`() throws {
        let json = try #require(JSONSerialization.jsonObject(with: Data(debugStateBeforeTiling(access: .perApp).utf8)) as? [String: Any])
        #expect(json["accessibility"] as? String == "per-app")
        #expect(json["tiling"] as? Bool == false)
        #expect(json.count == 2)
    }
}
