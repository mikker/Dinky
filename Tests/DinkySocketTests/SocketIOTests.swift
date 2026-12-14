import Foundation
import Testing
@testable import DinkySocket

struct SocketIOTests {
    /// A connected pair of unix sockets, closed when the test ends.
    private final class Pair {
        let a: Int32
        let b: Int32

        init() throws {
            var fds: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            (a, b) = (fds[0], fds[1])
        }

        deinit {
            close(a)
            close(b)
        }
    }

    @Test func `A multi-line request larger than one read arrives whole`() throws {
        let pair = try Pair()
        let lines = (1...400).map { "echo line \($0) xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" }
        let request = "exec-and-forget " + lines.joined(separator: "\n") + "\n"
        #expect(request.utf8.count > 16 * 1024)

        // The request is bigger than the socket buffer, so the writer must run beside the reader.
        let writer = Thread { [a = pair.a] in
            try! writeAll(a, request)
            shutdown(a, SHUT_WR)
        }
        writer.start()

        #expect(try readAll(pair.b) == request)
    }

    @Test func `A receive timeout rejects the accumulated command`() throws {
        let pair = try Pair()
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(pair.b, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        try writeAll(pair.a, "workspace 2\n")

        #expect(throws: SocketError.self) { try readAll(pair.b) }
    }

    @Test(arguments: [false, true])
    func `Incoming bytes reset the idle deadline and no timeout keeps waiting`(timed: Bool) throws {
        let pair = try Pair()
        if timed {
            var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
            try #require(setsockopt(pair.b, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                   socklen_t(MemoryLayout<timeval>.size)) == 0)
        }

        // Drive time and peer writes at each readiness wait instead of sleeping on a background
        // thread, so host timer coalescing or CPU load cannot stretch a gap past the idle timeout.
        var clock = 0.0
        var chunksSent = 0
        var waitTimeouts = [Int32]()

        let message = try readAll(
            pair.b,
            now: { clock },
            waitReadable: { _, milliseconds in
                waitTimeouts.append(milliseconds)
                // Total stream exceeds 250 ms (8 * 125 ms + EOF gap = 1.125 s), while each
                // individual gap stays below 250 ms when timed.
                let gap = timed ? 0.125 : 10.0
                if milliseconds >= 0, Int32(gap * 1000) >= milliseconds {
                    clock += Double(milliseconds) / 1000
                    return 0
                }
                clock += gap
                if chunksSent < 8 {
                    chunksSent += 1
                    do {
                        try writeAll(pair.a, "x")
                    } catch {
                        Issue.record("Writer failed: \(error)")
                        errno = EIO
                        return -1
                    }
                } else {
                    shutdown(pair.a, SHUT_WR)
                }
                return 1
            }
        )

        #expect(message == "xxxxxxxx")
        #expect(waitTimeouts == Array(repeating: timed ? 250 : -1, count: 9))
    }

    @Test func `A silent gap after earlier bytes still expires the idle deadline`() throws {
        let pair = try Pair()
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        try #require(setsockopt(pair.b, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                               socklen_t(MemoryLayout<timeval>.size)) == 0)

        var clock = 0.0
        var waitTimeouts = [Int32]()
        var step = 0

        let error = #expect(throws: SocketError.self) {
            try readAll(
                pair.b,
                now: { clock },
                waitReadable: { _, milliseconds in
                    waitTimeouts.append(milliseconds)
                    step += 1
                    switch step {
                    case 1:
                        // Incoming byte arrives before the deadline and resets the idle budget.
                        clock += 0.125
                        do {
                            try writeAll(pair.a, "x")
                        } catch {
                            Issue.record("Writer failed: \(error)")
                            errno = EIO
                            return -1
                        }
                        return 1
                    case 2:
                        // Interrupted wait without incoming bytes must not reset the deadline.
                        clock += 0.125
                        errno = EINTR
                        return -1
                    default:
                        clock += Double(milliseconds) / 1000
                        return 0
                    }
                }
            )
        }

        if case .timedOut = error {} else {
            Issue.record("Expected timedOut, got \(String(describing: error))")
        }
        #expect(waitTimeouts == [250, 250, 125])
    }

    @Test func `Writing to a disconnected peer throws without SIGPIPE`() throws {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]) }
        close(fds[1])
        #expect(throws: SocketError.self) { try writeAll(fds[0], "reply") }
    }
}
