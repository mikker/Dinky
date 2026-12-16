import CoreGraphics
import Foundation
import Testing
@testable import dinky

struct MissionControlTests {
    @Test func missionControlTracksOverviewStateAndGeneration() {
        let screen = CGSize(width: 1728, height: 1117)
        let mc = MissionControl(screenSizes: { [screen] })

        let overview = Window(
            identity: Window.Identity(id: 99, pid: 619, firstSeen: Date()),
            appName: "WindowManager",
            bundleID: "com.apple.WindowManager",
            frame: CGRect(origin: .zero, size: screen),
            level: 19,
            spaceID: 1,
            isOrderedIn: true,
            isDocument: false,
            isVisible: true,
            isMinimized: false,
            cornerRadius: 0
        )
        let idleModel = WindowModel(windows: [])
        let activeModel = WindowModel(windows: [overview])
        let initialGeneration = mc.generation

        #expect(mc.update(from: activeModel))
        #expect(!mc.update(from: activeModel))
        #expect(mc.active)
        #expect(mc.generation == initialGeneration + 1)

        #expect(mc.update(from: idleModel))
        #expect(!mc.active)
        #expect(mc.generation == initialGeneration + 2)
    }
}
