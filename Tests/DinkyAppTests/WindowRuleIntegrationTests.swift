import Foundation
import Testing
import DinkyCommands
import DinkyConfig
@testable import dinky

/// No model subscriptions, AX reads, dispatcher execution or app singleton: only classification facts and
/// captured queued commands. IDs and PIDs are synthetic; the coordinator never starts.
struct WindowRuleIntegrationTests {
    private let window = Window(identity: .init(id: 900_059, pid: -1, firstSeen: .distantPast),
                                appName: "Editor", bundleID: "com.example.editor")

    private func coordinator(_ extra: String = "") throws -> Coordinator {
        let config = try Config.parse("""
        [[rules]]
        app-id = 'com.example.editor'
        exclude-window-identifier = '^Settings$'
        run = ['layout tiling', 'move-window-to-workspace 4 --follow', 'exec-and-forget echo document']
        [[rules]]
        app-id = 'com.example.editor'
        window-identifier = '^Settings$'
        run = 'layout floating'
        \(extra)
        """)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-pr59-\(UUID())")
        return Coordinator(displays: DisplayModel(), config: config, applier: FrameApplier(supportURL: support))
    }

    @Test func auxiliaryExclusionSkipsAllCommandsInTheRule() throws {
        let owner = try coordinator()
        var queued: [Command] = []
        let result = owner.classify(window, kind: .normal, resizable: true, title: "Untitled",
                                    identifier: "sEtTiNgS", lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(result.floating)
        #expect(!result.runsRules)
        #expect(queued.isEmpty) // Neither workspace move nor exec; not just the layout command.
        #expect(owner.windowFacts.facts(for: window)?.identifier == "sEtTiNgS")
    }

    @Test func documentQueuesCommandsInOrderForTheClassifiedWindow() throws {
        let owner = try coordinator()
        var queued: [Command] = []
        var targets: [UInt32] = []
        let result = owner.classify(window, kind: .normal, resizable: true, title: "Untitled",
                                    identifier: "Document", lacksFullscreen: true) { command, id in
            queued.append(command)
            targets.append(id)
        }
        #expect(!result.floating) // Explicit tiling wins over the fullscreen heuristic.
        #expect(result.runsRules)
        #expect(queued == [try Command.parse("move-window-to-workspace 4 --follow"),
                           try Command.parse("exec-and-forget echo document")])
        #expect(targets == [window.id, window.id])
        #expect(owner.windowFacts.facts(for: window)?.identifier == "Document")
    }

    @Test(arguments: [nil, "Unknown"] as [String?])
    func unknownIdentifierKeepsBroadRulesButNotPositiveSelectors(_ identifier: String?) throws {
        let owner = try coordinator("""
        [[rules]]
        window-identifier = '^Document$'
        run = 'move-window-to-workspace 8'
        """)
        var queued: [Command] = []
        let result = owner.classify(window, kind: .normal, resizable: true, title: "Untitled",
                                    identifier: identifier, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(!result.floating)
        #expect(result.runsRules)
        #expect(queued == [try Command.parse("move-window-to-workspace 4 --follow"),
                           try Command.parse("exec-and-forget echo document")])
        #expect(owner.windowFacts.facts(for: window)?.identifier == identifier)
    }

    @Test(arguments: [WindowKind.dialog, .sheet, .panel])
    func identifierTilingCannotOverrideWindowKind(_ kind: WindowKind) throws {
        let owner = try coordinator()
        let result = owner.classify(window, kind: kind, resizable: true, title: "Untitled",
                                    identifier: "Document", lacksFullscreen: false) { _, _ in }
        #expect(result.floating)
    }

    @Test func identifierTilingCannotOverrideFixedSize() throws {
        let owner = try coordinator()
        let result = owner.classify(window, kind: .normal, resizable: false, title: "Untitled",
                                    identifier: "Document", lacksFullscreen: false) { _, _ in }
        #expect(result.floating)
    }

    @Test func lastMatchingLayoutWinsWithoutQueuingLayoutCommands() throws {
        let owner = try coordinator("""
        [[rules]]
        window-identifier = '^Document$'
        run = ['layout floating', 'layout tiling', 'layout floating']
        """)
        var queued: [Command] = []
        let result = owner.classify(window, kind: .normal, resizable: true, title: "Untitled",
                                    identifier: "Document", lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(result.floating)
        #expect(result.runsRules)
        #expect(queued.count == 2)
    }

    @Test func forgettingRemovesIdentifierEvenWithoutPlacement() throws {
        let owner = try coordinator()
        _ = owner.classify(window, kind: .normal, resizable: true, title: "Untitled",
                           identifier: "Settings", lacksFullscreen: false) { _, _ in }
        #expect(owner.placements[window.id] == nil)
        #expect(owner.windowFacts.facts(for: window)?.identifier == "Settings")
        owner.forget(window.id)
        #expect(owner.windowFacts.facts(for: window)?.identifier == nil)
        owner.forget(window.id) // Forgetting an already-forgotten window is harmless.
        #expect(owner.windowFacts.facts(for: window) == nil)
    }

    @Test func missingIdentifierClearsPreviouslyCachedValue() throws {
        let owner = try coordinator()
        for identifier in ["Settings", nil] as [String?] {
            _ = owner.classify(window, kind: .normal, resizable: true, title: "Untitled",
                               identifier: identifier, lacksFullscreen: false) { _, _ in }
            #expect(owner.windowFacts.facts(for: window)?.identifier == identifier)
        }
    }

    @Test func finderFloatingRuleStillWinsAfterSettling() throws {
        let owner = try coordinator("""
        [[rules]]
        app-id = 'com.apple.finder'
        run = 'layout floating'
        """)
        let finder = Window(identity: .init(id: 900_067, pid: -1, firstSeen: .distantPast),
                            appName: "Finder", bundleID: "com.apple.finder")
        #expect(owner.awaitClassification(finder.id, unsettled: true, now: 100))
        #expect(!owner.awaitClassification(finder.id, unsettled: false, now: 100.2))
        let result = owner.classify(finder, kind: .normal, resizable: true, title: "Desktop folder",
                                    identifier: "FinderWindow", lacksFullscreen: false) { _, _ in
            Issue.record("A layout-only rule must not enqueue commands")
        }
        #expect(result.floating)
        #expect(!result.runsRules)
        #expect(owner.settlements.isEmpty)
    }

    @Test func establishedFloatingChoiceIsNotReclassified() throws {
        let owner = try coordinator()
        owner.placements[window.id] = Placement(floating: true, space: nil)
        owner.track(window)
        #expect(owner.placements[window.id]?.floating == true)
        #expect(owner.settlements.isEmpty)
        #expect(owner.windowFacts.facts(for: window) == nil)
    }

    // MARK: unless-on-focused-workspace

    private func makeDisplay(uuid: String, isMain: Bool, spaces: [UInt64], current: UInt64, x: CGFloat = 0) -> Display {
        let frame = CGRect(x: x, y: 0, width: 1200, height: 800)
        return Display(uuid: uuid, id: 0, frame: frame, visibleArea: frame,
                       isMain: isMain, spaces: spaces, userSpaces: spaces, currentSpaceID: current)
    }

    private func makeWindow(id: UInt32, pid: pid_t = -1, appName: String = "WebStorm",
                            bundleID: String? = "com.jetbrains.WebStorm", spaceID: UInt64,
                            isOrderedIn: Bool = true, isDocument: Bool = true,
                            isVisible: Bool = true, isMinimized: Bool = false, level: Int = 0) -> Window {
        Window(identity: .init(id: id, pid: pid, firstSeen: .distantPast),
               appName: appName, bundleID: bundleID, level: level, spaceID: spaceID,
               isOrderedIn: isOrderedIn, isDocument: isDocument, isVisible: isVisible, isMinimized: isMinimized)
    }

    /// Each display's current native Space stands for the workspace it shows; its other Spaces for its other
    /// workspaces, in order. Windows are members of the workspace their `spaceID` stands for.
    private func workspaceCoordinator(toml: String, displays list: [Display], windows: [Window]) throws -> Coordinator {
        let config = try Config.parse(toml)
        let displays = DisplayModel(readSnapshot: { list })
        displays.reconcile()
        var homes = Config()
        homes.workspaces = 6
        homes.workspaceDisplays = [2: [.secondary], 4: [.secondary], 6: [.secondary]]
        let virtual = VirtualWorkspaces()
        virtual.configure(displays: list, config: homes, name: { $0.uuid })
        for window in windows {
            guard let display = list.first(where: { $0.spaces.contains(window.spaceID) }) else { continue }
            let keys = virtual.workspaces(on: display)
            let others = display.spaces.filter { $0 != display.currentSpaceID }
            let key = others.firstIndex(of: window.spaceID).map { keys[$0 + 1] } ?? keys[0]
            virtual.admit(window.identity, on: display)
            _ = try virtual.move(window.identity, to: key, follow: false)
        }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-103-\(UUID())")
        return Coordinator(displays: displays, config: config, applier: FrameApplier(supportURL: support),
                           model: WindowModel(windows: windows), virtualWorkspaces: virtual)
    }

    @Test func defaultRuleStillRunsWhenAppIsOnFocusedWorkspace() throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [30, 60], current: 60)
        let existing = makeWindow(id: 900_101, spaceID: 60)
        let settings = makeWindow(id: 900_102, spaceID: 60)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            run = 'move-window-to-workspace 3 --follow'
            """, displays: [main], windows: [existing, settings])
        owner.placements[existing.id] = Placement(floating: false, space: 60)

        var queued: [Command] = []
        let result = owner.classify(settings, kind: .normal, resizable: true, title: "Settings",
                                    identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(result.runsRules)
        #expect(queued == [try Command.parse("move-window-to-workspace 3 --follow")])
    }

    @Test(arguments: [false, true])
    func unlessOnFocusedWorkspaceSkipsEntireRuleWhenSiblingIsOnFocusedWorkspace(siblingFloating: Bool) throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [30, 60], current: 60)
        let existing = makeWindow(id: 900_103, spaceID: 60)
        let settings = makeWindow(id: 900_104, spaceID: 60)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            unless-on-focused-workspace = true
            run = ['layout tiling', 'move-window-to-workspace 3 --follow']

            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            title = '^Settings$'
            run = 'layout floating'
            """, displays: [main], windows: [existing, settings])
        owner.placements[existing.id] = Placement(floating: siblingFloating, space: siblingFloating ? nil : 60)

        var queued: [Command] = []
        let result = owner.classify(settings, kind: .normal, resizable: true, title: "Settings",
                                    identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(result.floating)
        #expect(!result.runsRules)
        #expect(queued.isEmpty)
    }

    @Test func unlessOnFocusedWorkspaceRunsWhenNoEligibleSiblingOnFocusedWorkspace() throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [30, 60], current: 60)
        let onOtherSpace = makeWindow(id: 900_105, spaceID: 30)
        let otherApp = makeWindow(id: 900_106, appName: "Safari", bundleID: "com.apple.Safari", spaceID: 60)
        let minimized = makeWindow(id: 900_107, spaceID: 60, isVisible: false, isMinimized: true)
        let hidden = makeWindow(id: 900_108, spaceID: 60, isOrderedIn: false)
        let nonDocument = makeWindow(id: 900_109, spaceID: 60, isDocument: false)
        let unclassified = makeWindow(id: 900_110, spaceID: 60)
        let newcomer = makeWindow(id: 900_112, spaceID: 60)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            unless-on-focused-workspace = true
            run = 'move-window-to-workspace 3 --follow'
            """, displays: [main],
            windows: [onOtherSpace, otherApp, minimized, hidden, nonDocument, unclassified, newcomer])
        owner.placements[onOtherSpace.id] = Placement(floating: false, space: 30)
        owner.placements[otherApp.id] = Placement(floating: false, space: 60)
        owner.placements[minimized.id] = Placement(floating: false, space: nil)
        owner.placements[hidden.id] = Placement(floating: false, space: nil)
        owner.placements[nonDocument.id] = Placement(floating: true, space: nil)

        var queued: [Command] = []
        let result = owner.classify(newcomer, kind: .normal, resizable: true, title: "Project",
                                    identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(result.runsRules)
        #expect(queued == [try Command.parse("move-window-to-workspace 3 --follow")])
    }

    @Test func unlessOnFocusedWorkspaceChecksFocusedDisplayNotUnfocusedDisplay() throws {
        let left = makeDisplay(uuid: "left", isMain: true, spaces: [10, 20], current: 10, x: 0)
        let right = makeDisplay(uuid: "right", isMain: false, spaces: [30, 40], current: 30, x: 1200)
        let onRight = makeWindow(id: 900_113, spaceID: 30)
        let newcomer = makeWindow(id: 900_114, spaceID: 10)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            unless-on-focused-workspace = true
            run = 'move-window-to-workspace 3 --follow'
            """, displays: [left, right], windows: [onRight, newcomer])
        owner.placements[onRight.id] = Placement(floating: false, space: 30)
        owner.displays.focusOverride = "left"

        var queued: [Command] = []
        _ = owner.classify(newcomer, kind: .normal, resizable: true, title: "Project",
                           identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(queued == [try Command.parse("move-window-to-workspace 3 --follow")])

        // When the focused display at first showing is the right one (even if the window opened on the left),
        // the sibling on the right display's current Space suppresses the rule.
        owner.adoptTargets[newcomer.id] = "right"
        queued.removeAll()
        let skipped = owner.classify(newcomer, kind: .normal, resizable: true, title: "Settings",
                                     identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(!skipped.runsRules)
        #expect(queued.isEmpty)
    }

    @Test func unlessOnFocusedWorkspaceMatchesUnbundledAppByPID() throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [10], current: 10)
        let samePID = makeWindow(id: 900_115, pid: 4242, appName: "tool", bundleID: nil, spaceID: 10)
        let otherPID = makeWindow(id: 900_116, pid: 4243, appName: "tool", bundleID: nil, spaceID: 10)
        let newcomer = makeWindow(id: 900_117, pid: 4242, appName: "tool", bundleID: nil, spaceID: 10)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-name = '^tool$'
            unless-on-focused-workspace = true
            run = 'move-window-to-workspace 2'
            """, displays: [main], windows: [otherPID, newcomer])
        owner.placements[otherPID.id] = Placement(floating: false, space: 10)

        var queued: [Command] = []
        _ = owner.classify(newcomer, kind: .normal, resizable: true, title: "One",
                           identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(queued == [try Command.parse("move-window-to-workspace 2")])

        let ownerWithSibling = try workspaceCoordinator(toml: """
            [[rules]]
            app-name = '^tool$'
            unless-on-focused-workspace = true
            run = 'move-window-to-workspace 2'
            """, displays: [main], windows: [samePID, newcomer])
        ownerWithSibling.placements[samePID.id] = Placement(floating: false, space: 10)
        queued.removeAll()
        _ = ownerWithSibling.classify(newcomer, kind: .normal, resizable: true, title: "Two",
                                      identifier: nil, lacksFullscreen: false) { command, _ in
            queued.append(command)
        }
        #expect(queued.isEmpty)
    }

    @Test(arguments: ["move-window-to-workspace 3 --follow", "move-window-to-display next"])
    func batchedWindowsIgnorePendingOutgoingRuleMovesUntilExecuted(ruleCommand: String) throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [30, 60], current: 60)
        let first = makeWindow(id: 900_118, spaceID: 60)
        let second = makeWindow(id: 900_119, spaceID: 60)
        let third = makeWindow(id: 900_120, spaceID: 60)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            unless-on-focused-workspace = true
            run = '\(ruleCommand)'
            """, displays: [main], windows: [first, second, third])

        var pending: [(command: Command, id: UInt32, done: () -> Void)] = []
        owner.enqueueWindowRule = { command, id, done in pending.append((command, id, done)) }

        let firstResult = owner.classify(first, kind: .normal, resizable: true, title: "Project A",
                                         identifier: nil, lacksFullscreen: false)
        owner.placements[first.id] = Placement(floating: firstResult.floating, space: 60)
        #expect(owner.pendingRuleMoves[first.id]?.count == 1)

        // Classified in the same batch before `first`'s queued move runs: `first` must not block `second`.
        let secondResult = owner.classify(second, kind: .normal, resizable: true, title: "Project B",
                                          identifier: nil, lacksFullscreen: false)
        owner.placements[second.id] = Placement(floating: secondResult.floating, space: 60)

        let expected = try Command.parse(ruleCommand)
        #expect(firstResult.runsRules)
        #expect(secondResult.runsRules)
        #expect(pending.map(\.command) == [expected, expected])
        #expect(pending.map(\.id) == [first.id, second.id])

        // Once the queued moves finish, cleanup restores normal sibling detection if a window remains here.
        for item in pending { item.done() }
        pending.removeAll()
        #expect(owner.pendingRuleMoves.isEmpty)

        let thirdResult = owner.classify(third, kind: .normal, resizable: true, title: "Project C",
                                         identifier: nil, lacksFullscreen: false)
        #expect(!thirdResult.runsRules)
        #expect(pending.isEmpty)
    }

    @Test(arguments: [
        "exec-and-forget echo opened",
        "fullscreen",
        "layout accordion",
        "workspace 3",
        "move-window-to-workspace 3 --window-id 999999",
    ])
    func unrelatedPendingRuleCommandsDoNotExcludeSibling(ruleCommand: String) throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [30, 60], current: 60)
        let first = makeWindow(id: 900_121, spaceID: 60)
        let second = makeWindow(id: 900_122, spaceID: 60)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            unless-on-focused-workspace = true
            run = '\(ruleCommand)'
            """, displays: [main], windows: [first, second])

        var pending: [(command: Command, id: UInt32, done: () -> Void)] = []
        owner.enqueueWindowRule = { command, id, done in pending.append((command, id, done)) }

        let firstResult = owner.classify(first, kind: .normal, resizable: true, title: "Project A",
                                         identifier: nil, lacksFullscreen: false)
        owner.placements[first.id] = Placement(floating: firstResult.floating, space: 60)
        #expect(owner.pendingRuleMoves.isEmpty)

        let secondResult = owner.classify(second, kind: .normal, resizable: true, title: "Project B",
                                          identifier: nil, lacksFullscreen: false)
        #expect(firstResult.runsRules)
        #expect(!secondResult.runsRules)
        #expect(pending.count == 1)
        #expect(pending[0].id == first.id)
    }

    @Test func forgettingAndMultipleOutgoingMovesCleanUpPendingRuleMovesSafely() throws {
        let main = makeDisplay(uuid: "main", isMain: true, spaces: [30, 60], current: 60)
        let first = makeWindow(id: 900_123, spaceID: 60)
        let second = makeWindow(id: 900_124, spaceID: 60)
        let owner = try workspaceCoordinator(toml: """
            [[rules]]
            app-id = 'com.jetbrains.WebStorm'
            unless-on-focused-workspace = true
            run = ['move-window-to-display next', 'move-window-to-workspace 3 --follow']
            """, displays: [main], windows: [first, second])

        var pending: [(command: Command, id: UInt32, done: () -> Void)] = []
        owner.enqueueWindowRule = { command, id, done in pending.append((command, id, done)) }

        _ = owner.classify(first, kind: .normal, resizable: true, title: "Project A",
                           identifier: nil, lacksFullscreen: false)
        owner.placements[first.id] = Placement(floating: false, space: 60)
        #expect(owner.pendingRuleMoves[first.id]?.count == 2)

        // Completing only the first queued move keeps `first` excluded while the second is still pending.
        pending[0].done()
        #expect(owner.pendingRuleMoves[first.id]?.count == 1)
        #expect(!owner.hasSiblingOnFocusedWorkspace(of: second))

        // Forgetting clears pending moves immediately; running the stale completion afterwards is a no-op.
        let staleDone = pending[1].done
        owner.forget(first.id)
        #expect(owner.pendingRuleMoves.isEmpty)

        // Even if the same ID were reclassified before the stale completion runs, stale completion must not clear it.
        pending.removeAll()
        _ = owner.classify(first, kind: .normal, resizable: true, title: "Project A",
                           identifier: nil, lacksFullscreen: false)
        #expect(owner.pendingRuleMoves[first.id]?.count == 2)
        staleDone()
        #expect(owner.pendingRuleMoves[first.id]?.count == 2)
        for item in pending { item.done() }
        #expect(owner.pendingRuleMoves.isEmpty)
    }
}
