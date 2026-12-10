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
        try coordinator(rules: """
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
    }

    private func coordinator(rules: String) throws -> Coordinator {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("dinky-pr59-\(UUID())")

        return try Coordinator(displays: DisplayModel(), config: Config.parse(rules), applier: FrameApplier(supportURL: support))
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

    @Test(arguments: [true, false])
    func tileableWorkspaceRuleUsesDefaultBeforeLayoutOverrides(lacksFullscreen: Bool) throws {
        let owner = try coordinator(rules: """
        [[rules]]
        run = 'layout tiling'
        [[rules]]
        only-if-tileable = true
        run = ['layout floating', 'move-window-to-workspace 3 --follow']
        """)
        var queued: [Command] = []

        let result = owner.classify(window, kind: .normal, resizable: true, title: "", identifier: nil,
                                    lacksFullscreen: lacksFullscreen) { command, id in
            #expect(id == window.id)
            queued.append(command)
        }

        if lacksFullscreen {
            #expect(!result.floating) // The unfiltered tiling rule still applies.
            #expect(!result.runsRules)
            #expect(queued.isEmpty)
        } else {
            #expect(result.floating) // The matching rule can itself change the layout.
            #expect(result.runsRules)
            #expect(queued == [.moveWindowToWorkspace(.number(3), follow: true)])
        }
    }

    @Test(arguments: [WindowKind.normal, .dialog])
    func tileableRuleSharesTheDefaultFullscreenCheck(_ kind: WindowKind) throws {
        let owner = try coordinator(rules: """
        [[rules]]
        only-if-tileable = true
        run = 'move-window-to-workspace 3 --follow'
        """)
        var reads = 0
        func lacksFullscreen() -> Bool {
            reads += 1

            return false
        }

        let result = owner.classify(window, kind: kind, resizable: true, title: "", identifier: nil,
                                    lacksFullscreen: lacksFullscreen()) { _, _ in }

        #expect(result.runsRules == (kind == .normal))
        #expect(reads == (kind == .normal ? 1 : 0))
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
}
