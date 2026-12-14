import Foundation
import PropertyBased
import Testing
@testable import DinkySocket

private let limit = 1 << 20

private struct Stream: Sendable, CustomStringConvertible {
    var bytes: [UInt8]
    var chunks: [Int]
    var yields: Bool

    var description: String {
        "\(bytes.count) bytes \(bytes.prefix(48))\(bytes.count > 48 ? "…" : "") written \(chunks.prefix(12)) at a time"
            + (yields ? ", yielding" : "")
    }
}

private func oneOf<Element: Sendable>(_ elements: [Element]) -> Generator<Element, some SendableSequenceType> {
    Gen.int(in: elements.indices).map { elements[$0] }
}

private let scalars = ["a", "z", " ", "\n", "\r\n", "\t", "\u{0}", "é", "e\u{301}", "ß", "日", "語", "🐈", "👩‍👩‍👧", "\u{FEFF}", "\u{FFFD}",
                       "\u{FFFF}", "\u{10FFFF}", "\u{85}", "\u{A0}", "\u{2028}", "ok", "error", "\"", "\\"]

private func texts(startingWith first: [String] = scalars.filter { $0 != "\u{FEFF}" }) -> Generator<String, some SendableSequenceType> {
    zip(oneOf(first).optional(valueRate: 0.9), oneOf(scalars).array(of: 0...40), Gen.frequency((9, Gen.always(1)), (1, Gen.int(in: 2...600))))
        .map { first, rest, repeats in (first ?? "") + String(repeating: rest.joined(), count: first == nil ? 0 : repeats) }
}

private func chunks() -> Generator<[Int], some SendableSequenceType> {
    Gen.frequency((3, Gen.int(in: 1...8)), (1, Gen.int(in: 9...5000))).array(of: 0...6)
}

private func textStreams() -> Generator<Stream, some SendableSequenceType> {
    zip(texts(), chunks(), Gen.bool).map { Stream(bytes: Array($0.utf8), chunks: $1, yields: $2) }
}

private let fragments: [[UInt8]] = [
    [0x61], [0x0A], [0x00], [0x7F], [0xC3, 0xA9], [0xE6, 0x97, 0xA5], [0xF0, 0x9F, 0x90, 0x88], [0xEF, 0xBB, 0xBF],
    [0xC3], [0xE6, 0x97], [0xF0, 0x9F, 0x90], [0xF0], [0x80], [0xBF], [0xC0, 0x80], [0xC1, 0xBF], [0xE0, 0x80, 0x80],
    [0xED, 0xA0, 0x80], [0xED, 0xBF, 0xBF], [0xF4, 0x90, 0x80, 0x80], [0xF5], [0xF8, 0x88, 0x80, 0x80, 0x80], [0xFE], [0xFF],
    [0xEF, 0xBF, 0xBE], [0xEF, 0xBF, 0xBF], [0xF4, 0x8F, 0xBF, 0xBF], [0xE2, 0x80, 0xA8],
]

private func byteStreams() -> Generator<Stream, some SendableSequenceType> {
    let piece = Gen.frequency((4, oneOf(fragments)), (1, Gen.uint8().array(of: 1...3)))
    return zip(piece.array(of: 0...30), chunks(), Gen.bool).map { pieces, chunks, yields in
        var bytes = Array(pieces.joined())
        while bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        return Stream(bytes: bytes, chunks: chunks, yields: yields)
    }
}

private func boundaryStreams() -> Generator<Stream, some SendableSequenceType> {
    let chunk = oneOf([[], [4096], [4095], [4097], [65536], [limit - 1, 1, 1], [limit, 1], [limit + 1], [1, limit]])
    return zip(Gen.int(in: -5...5), Gen.int(in: 0...3), oneOf(["x", "é", "日", "🐈"]), chunk).map { excess, padding, unit, chunks in
        let length = limit + excess
        let repeated = String(repeating: unit, count: (length - padding) / unit.utf8.count)
        let text = String(repeating: " ", count: length - repeated.utf8.count) + repeated
        return Stream(bytes: Array(text.utf8), chunks: chunks, yields: false)
    }
}

private func received(halfClose: Bool = true, timeoutMilliseconds: Int32 = 0,
                      from write: @escaping @Sendable (Int32) -> Void) throws -> Result<String, any Error> {
    var descriptors: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
    let (writer, reader) = (descriptors[0], descriptors[1])
    var timeout = timeval(tv_sec: 0, tv_usec: timeoutMilliseconds * 1000)
    try #require(setsockopt(reader, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
    let written = DispatchSemaphore(value: 0)
    Thread {
        write(writer)
        if halfClose { shutdown(writer, SHUT_WR) }
        written.signal()
    }.start()
    let result = Result { try readAll(reader) }
    close(reader)
    written.wait()
    close(writer)
    return result
}

private func received(_ stream: Stream, halfClose: Bool = true, timeoutMilliseconds: Int32 = 0) throws -> Result<String, any Error> {
    try received(halfClose: halfClose, timeoutMilliseconds: timeoutMilliseconds) { writer in
        var offset = 0
        var turn = 0
        while offset < stream.bytes.count {
            let size = stream.chunks.isEmpty ? stream.bytes.count : stream.chunks[turn % stream.chunks.count]
            let sent = stream.bytes.withUnsafeBytes {
                send(writer, $0.baseAddress! + offset, min(size, stream.bytes.count - offset), MSG_NOSIGNAL)
            }
            guard sent > 0 else { break }
            offset += sent
            turn += 1
            if stream.yields { sched_yield() }
        }
    }
}

private func isUTF8(_ bytes: [UInt8]) -> Bool {
    String(validating: bytes, as: UTF8.self) != nil
}

private final class Exchange: @unchecked Sendable {
    private let lock = NSLock()
    private var reply = Reply.ok("")
    private var lines: [String] = []

    func expect(_ reply: Reply) {
        lock.withLock {
            self.reply = reply
            lines = []
        }
    }

    func handle(_ line: String) -> Reply {
        lock.withLock {
            lines.append(line)
            return reply
        }
    }

    var received: [String] { lock.withLock { lines } }
}

private struct Request: Sendable, CustomStringConvertible {
    var line: String
    var ok: Bool
    var text: String

    var description: String {
        "\(line.unicodeScalars.count) scalars \(String(line.prefix(40)).debugDescription) answered \(ok ? "ok" : "error") "
            + "\(text.unicodeScalars.count) scalars \(String(text.prefix(40)).debugDescription)"
    }
}

private func requests() -> Generator<Request, some SendableSequenceType> {
    zip(texts(), Gen.bool, texts(startingWith: scalars)).map { Request(line: $0, ok: $1, text: $2) }
}

struct SocketFramingPropertyTests {
    @Test func `Any message arrives whole however its bytes are split across writes`() async {
        await propertyCheck(count: 200, input: textStreams()) { stream in
            let result = try received(stream)
            #expect((try? result.get()).map { Array($0.utf8) } == stream.bytes)
        }
    }

    @Test func `The writer's message is read back identically`() async {
        await propertyCheck(count: 200, input: texts()) { text in
            let result = try received { try? writeAll($0, text) }
            #expect((try? result.get()).map { Array($0.utf8) } == Array(text.utf8))
        }
    }

    @Test func `Any byte stream is read as exactly its UTF-8 text, or rejected when it is not UTF-8`() async {
        await propertyCheck(count: 300, input: byteStreams()) { stream in
            switch try received(stream) {
            case .success(let text):
                #expect(Array(text.utf8) == stream.bytes)
                #expect(isUTF8(stream.bytes))
            case .failure(SocketError.invalidUTF8):
                #expect(!isUTF8(stream.bytes))
            case .failure(let error):
                Issue.record("\(error)")
            }
        }
    }

    @Test func `A stream is rejected as too large exactly when it is longer than 1 MiB`() async {
        await propertyCheck(count: 20, input: boundaryStreams()) { stream in
            switch try received(stream) {
            case .success(let text):
                #expect(stream.bytes.count <= limit)
                #expect(Array(text.utf8) == stream.bytes)
            case .failure(SocketError.tooLarge):
                #expect(stream.bytes.count > limit)
            case .failure(let error):
                Issue.record("\(error)")
            }
        }
    }

    @Test func `A stream that is never half-closed times out instead of giving a partial message`() async {
        await propertyCheck(count: 10, input: textStreams()) { stream in
            guard case .failure(SocketError.timedOut) = try received(stream, halfClose: false, timeoutMilliseconds: 10) else {
                Issue.record("Read without waiting for the half-close")
                return
            }
        }
    }

    @Test func `Any command reaches the app trimmed, once, and any reply comes back whole`() async throws {
        let directory = "/tmp/dinky-socket-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/s"
        let exchange = Exchange()
        let server = try #require(SocketServer(path: path) { exchange.handle($0) })
        defer { server.stop() }
        await propertyCheck(count: 200, input: requests()) { request in
            exchange.expect(Reply(ok: request.ok, text: request.text))
            let reply = await Task.detached { sendToApp(request.line, path: path).map { (ok: $0.ok, text: $0.text) } }.value
            let command = request.line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else {
                #expect(exchange.received.isEmpty)
                #expect(reply?.ok == false)
                #expect(reply?.text == "no reply from the app")
                return
            }
            #expect(exchange.received.map { Array($0.utf8) } == [Array(command.utf8)])
            #expect(reply?.ok == request.ok)
            #expect((reply?.text).map { Array($0.utf8) } == Array(request.text.utf8))
        }
    }

    @Test func `A command or reply goes through exactly when it fits in 1 MiB on the wire, and is an error reply beyond`() async throws {
        let directory = "/tmp/dinky-socket-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/s"
        let server = try #require(SocketServer(path: path) { line in
            line.hasPrefix("reply ") ? .ok(String(repeating: "r", count: Int(line.dropFirst(6)) ?? 0)) : .ok("\(line.utf8.count)")
        })
        defer { server.stop() }
        let excess = Gen.frequency((4, Gen.int(in: -6...6)), (1, Gen.int(in: 7...(3 * limit))))
        await propertyCheck(count: 20, input: excess, Gen.bool) { excess, isReply in
            let size = limit + excess - (isReply ? 3 : 1)
            let line = isReply ? "reply \(size)" : String(repeating: "x", count: size)
            let reply = await Task.detached { sendToApp(line, path: path).map { (ok: $0.ok, text: $0.text) } }.value
            #expect(reply?.ok == (excess <= 0))
            if excess <= 0 { #expect(reply?.text.utf8.count == (isReply ? size : "\(size)".count)) }
        }
    }

    @Test func `A socket path listens and connects up to the system's length, and is refused beyond it`() async throws {
        let directory = "/tmp/dinky-socket-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        var served = 0
        await propertyCheck(count: 30, input: Gen.int(in: (capacity - 8)...(capacity + 8)), Gen.bool) { length, embedsNUL in
            served += 1
            let name = "\(served)" + String(repeating: "s", count: length - directory.utf8.count - 1 - "\(served)".count)
            let path = directory + "/" + (embedsNUL ? "\u{0}" + name.dropFirst() : name)
            guard length < capacity, !embedsNUL else {
                #expect(!appIsRunning(path: path))
                #expect(sendToApp("retile", path: path) == nil)
                return
            }
            let server = try #require(SocketServer(path: path) { .ok($0) })
            defer { server.stop() }
            #expect(appIsRunning(path: path))
            let reply = await Task.detached { sendToApp("retile", path: path).map { (ok: $0.ok, text: $0.text) } }.value
            #expect(reply?.ok == true)
            #expect(reply?.text == "retile")
        }
    }
}
