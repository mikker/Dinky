import PropertyBased
import Testing
@testable import DinkyCommands

struct QuotingPropertyTests {
    @Test func `Line round-trips any words through words`() async {
        await propertyCheck(count: 1000, input: text(freePieces, of: 0...4).array(of: 0...5)) { words in
            guard words.first != "exec-and-forget" else { return }
            #expect(Command.words(Command.line(words)) == words)
        }
    }

    @Test func `A line parses the same after its words are quoted again`() async {
        await propertyCheck(count: 1000, input: soups()) { soup in
            let words = Command.words(soup.line)
            guard words.first != "exec-and-forget" else { return }
            let written = try? Command.parse(soup.line), quoted = try? Command.parse(Command.line(words))
            #expect(written == quoted)
        }
    }
}
