import Testing
@testable import dinky

@MainActor
struct ExplicitDispatchTests {
    @Test func parseErrorsMatchSynchronousDispatchInline() {
        let line = "not-a-command"
        let expected = Dispatcher.run(line)
        var replies: [Reply] = []
        Dispatcher.runExplicit(line) { replies.append($0) }
        #expect(replies.count == 1)
        #expect(replies.first?.ok == false)
        #expect(replies.first?.text == expected.text)
    }

    @Test func deferredFailureResumesOnlyItsOwnBinding() throws {
        var events: [String] = []
        var pending: ((Reply) -> Void)?
        func run(_ lines: [String]) {
            Dispatcher.runBinding(lines, dispatch: { line, finish in
                events.append(line)
                if line == "slow" { pending = finish }
                else { finish(line == "bad" ? .error("invalid") : .ok("")) }
            }, onError: { events.append("\($0): \($1)") })
        }

        run(["first", "slow", "bad", "last"])
        #expect(events == ["first", "slow"])
        run(["other"])
        #expect(events == ["first", "slow", "other"])
        let finish = try #require(pending)
        pending = nil
        finish(.error("failed"))
        #expect(events == ["first", "slow", "other", "slow: failed", "bad", "bad: invalid", "last"])
    }
}
