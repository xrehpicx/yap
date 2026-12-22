import Network
import XCTest

@testable import YapCore

/// What the iPhone makes of an answer while it is still arriving, from anyone who might answer.
final class YapHTTPResponseReaderTests: XCTestCase {
    private typealias Reader = YapHTTPResponseReader

    /// Feeds `text` in pieces of `size` bytes, then closes the connection.
    private func read(_ text: String, by size: Int = .max, closing: Bool = false) throws -> YapHTTPResponse? {
        var reader = Reader()
        let data = Data(text.utf8)
        var start = 0
        while start < data.count {
            let end = min(data.count, start + min(size, data.count))
            if let response = try reader.append(data[start..<end]) { return response }
            start = end
        }
        return closing ? reader.finish() : nil
    }

    private func assertFails(_ text: String, _ failure: Reader.Failure, line: UInt = #line) {
        for size in [1, 7, Int.max] {
            XCTAssertThrowsError(try read(text, by: size, closing: true), "by \(size)", line: line) {
                XCTAssertEqual($0 as? Reader.Failure, failure, "by \(size)", line: line)
            }
        }
        XCTAssertNil(YapHTTPResponseParser.parse(Data(text.utf8), isComplete: true), line: line)
    }

    private let ok = "HTTP/1.1 200 OK\r\n"
    private var chunked: String { ok + "Transfer-Encoding: chunked\r\n\r\n" }

    func testEveryKindOfAnswerInPiecesOfEverySize() throws {
        let answers: [(String, String, Bool)] = [
            (ok + "Content-Length: 11\r\nETag: \"a\"\r\n\r\nhello world", "hello world", false),
            (ok + "Content-Length: 0\r\n\r\n", "", false),
            (ok + "Content-Length: 2\r\nContent-Length: 2\r\n\r\nhi and more", "hi", false),
            (chunked + "5\r\nhello\r\n6;name=\"v\"\r\n world\r\n0\r\n\r\n", "hello world", false),
            (chunked + "00A\r\n0123456789\r\nb\r\n0123456789a\r\n0\r\n", "01234567890123456789a", false),
            (ok + "\r\nhello world", "hello world", true),
            ("HTTP/1.1 304 Not Modified\r\nETag: \"a\"\r\n\r\n", "", false),
        ]
        for (text, body, closing) in answers {
            for size in 1...text.utf8.count {
                let response = try XCTUnwrap(try read(text, by: size, closing: closing), "\(text) by \(size)")
                XCTAssertEqual(String(decoding: response.body, as: UTF8.self), body)
                XCTAssertEqual(response.status, text.contains("304") ? 304 : 200)
            }
        }
    }

    func testAnAnswerCutOffIsNoAnswer() throws {
        for text in ["HTTP/1.1 200", ok + "Content-Length: 5\r\n\r\nhell", chunked + "5\r\nhello\r\n", chunked + "5\r\nhe", chunked] {
            XCTAssertNil(try read(text, closing: true), text)
        }
    }

    func testChunkSizesThatAreNotSizesAreRefused() {
        for size in ["-1", "-5", "+5", "0x5", " 5", "5 ", "", ";a", "g", "5\u{0}", "５", "123456789", "FFFFFFFFFFFFFFFF",
                     "7FFFFFFFFFFFFFFF", "8000000000000000", "-8000000000000000", String(repeating: "0", count: 200)] {
            assertFails(chunked + size + "\r\nhello\r\n0\r\n\r\n", .malformed)
        }
        assertFails(chunked + "5\nhello\r\n", .malformed)
        assertFails(chunked + "5\r5\r\nhello\r\n", .malformed)
        assertFails(chunked + "5\r\nhelloXX0\r\n", .malformed)
        assertFails(chunked + "5;" + String(repeating: "x", count: 300), .malformed)
        // A size, and more than there may be.
        assertFails(chunked + "FFFFFFFF\r\n", .tooLarge)
        assertFails(chunked + String(Reader.maxBodyBytes + 1, radix: 16) + "\r\n", .tooLarge)
        // One byte too many with the five before it.
        assertFails(chunked + "5\r\nhello\r\n" + String(Reader.maxBodyBytes - 4, radix: 16) + "\r\n", .tooLarge)
    }

    func testLengthsAndHeadersThatAreNotAreRefused() {
        for length in ["-1", "+1", "1 1", "0x10", "", "1,1"] {
            assertFails(ok + "Content-Length: \(length)\r\n\r\nx", .malformed)
        }
        assertFails(ok + "Content-Length: 1\r\nContent-Length: 2\r\n\r\nxx", .malformed)
        assertFails(ok + "Content-Length: \(Reader.maxBodyBytes + 1)\r\n\r\n", .tooLarge)
        assertFails(ok + "Content-Length: 99999999999999999999999\r\n\r\n", .tooLarge)
        assertFails(ok + "Transfer-Encoding: gzip\r\n\r\n", .malformed)
        for line in ["garbage", "HTTP/1.1", "HTTP/1.1 -20", "HTTP/1.1 2000 OK", "HTTP/1.1 abc", "ICY 200 OK"] {
            assertFails(line + "\r\n\r\n", .malformed)
        }
    }

    func testAHeaderWithoutAnEndIsGivenUpOn() throws {
        for size in [1, 1000, 256 * 1024] {
            var reader = Reader()
            let piece = Data(repeating: 0x61, count: size)
            var fed = 0
            XCTAssertThrowsError(
                try {
                    while fed < 10 * Reader.maxHeaderBytes {
                        fed += size
                        let response = try reader.append(piece)
                        XCTAssertNil(response)
                        XCTAssertLessThanOrEqual(reader.heldBytes, Reader.maxHeaderBytes)
                    }
                }()
            ) { XCTAssertEqual($0 as? Reader.Failure, .tooLarge) }
            XCTAssertLessThanOrEqual(fed, Reader.maxHeaderBytes + size)
            XCTAssertLessThanOrEqual(reader.heldBytes, Reader.maxHeaderBytes)
        }
        // The longest there may be, and one byte more.
        let frame = ok + "X: \r\n\r\n"
        let longest = String(repeating: "a", count: Reader.maxHeaderBytes - frame.utf8.count)
        XCTAssertEqual(try read(ok + "X: \(longest)\r\n\r\n", closing: true)?.headers["x"], longest)
        XCTAssertThrowsError(try read(ok + "X: \(longest)a\r\n\r\n", closing: true))
    }

    func testABodyIsNeverKeptPastTheLimit() throws {
        let piece = Data(repeating: 0x61, count: 256 * 1024)
        let chunk = Data("40000\r\n".utf8) + piece + Data("\r\n".utf8)
        for (head, part) in [(ok + "\r\n", piece), (chunked, chunk)] {
            var reader = Reader()
            XCTAssertNil(try reader.append(Data(head.utf8)))
            for _ in 0..<(Reader.maxBodyBytes / piece.count) { XCTAssertNil(try reader.append(part)) }
            XCTAssertEqual(reader.heldBytes, Reader.maxBodyBytes)
            XCTAssertThrowsError(try reader.append(part)) { XCTAssertEqual($0 as? Reader.Failure, .tooLarge) }
            // The line that announced one chunk too many may still be there.
            XCTAssertLessThanOrEqual(reader.heldBytes, Reader.maxBodyBytes + Reader.maxChunkLineBytes)
        }
    }

    /// Reading it all again for each piece would go over terabytes here, and never finish.
    func testAMillionSmallPiecesAreEachReadOnce() throws {
        let pieces = 1_000_000
        var reader = Reader()
        XCTAssertNil(try reader.append(Data((ok + "Content-Length: \(pieces * 4)\r\n\r\n").utf8)))
        let piece = Data("abcd".utf8)
        for _ in 1..<pieces where try reader.append(piece) != nil { return XCTFail("done too early") }
        XCTAssertEqual(try reader.append(piece)?.body.count, pieces * 4)

        reader = Reader()
        XCTAssertNil(try reader.append(Data(chunked.utf8)))
        let chunk = Data("1\r\na\r\n".utf8)
        for _ in 0..<pieces where try reader.append(chunk) != nil { return XCTFail("done too early") }
        XCTAssertEqual(try reader.append(Data("0\r\n".utf8))?.body.count, pieces)
    }

    // MARK: - Over a socket

    /// Answers whatever it is asked with `head`, and then with zeros for as long as it is let.
    private final class Endless: @unchecked Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "yap.tests.endless")
        private let head: Data
        private var connections: [NWConnection] = []
        private var _sent = 0

        init(head: String) throws {
            self.head = Data(head.utf8)
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            listener = try NWListener(using: parameters, on: .any)
        }

        var sent: Int { queue.sync { _sent } }

        func start() async throws -> Int {
            let (stream, ready) = AsyncStream<Int?>.makeStream()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: ready.yield(listener.port.map { Int($0.rawValue) })
                case .failed, .cancelled: ready.yield(nil)
                default: break
                }
            }
            listener.newConnectionHandler = { [self] connection in
                connections.append(connection)
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] _, _, _, _ in
                    connection.send(content: head, completion: .contentProcessed { [self] _ in pour(connection) })
                }
            }
            listener.start(queue: queue)
            var iterator = stream.makeAsyncIterator()
            let port = await iterator.next() ?? nil
            return try XCTUnwrap(port)
        }

        private func pour(_ connection: NWConnection) {
            let zeros = Data(count: 1024 * 1024)
            connection.send(content: zeros, completion: .contentProcessed { [self] error in
                guard error == nil, _sent < 512 * 1024 * 1024 else { return connection.cancel() }
                _sent += zeros.count
                pour(connection)
            })
        }
    }

    func testAnAnswerWithoutAnEndIsHungUpOn() async throws {
        for (head, limit) in [
            (ok + "\r\n", Reader.maxBodyBytes), (ok + "Content-Length: 4000000000\r\n\r\n", 0), (chunked + "-1\r\n", 0), ("", 0),
        ] {
            let server = try Endless(head: head)
            defer { server.listener.cancel() }
            let port = try await server.start()
            do {
                let response = try await YapNetworkTransport().send(
                    YapHTTPRequest(method: "GET", path: "/v1/ping"), to: YapSyncEndpoint(host: "127.0.0.1", port: port),
                    timeout: 60)
                XCTFail("believed \(response.body.count) bytes")
            } catch {
                XCTAssertEqual(error as? YapPeerSyncError, .badResponse, head)
            }
            // What the sockets hold comes on top of what was read.
            XCTAssertLessThan(server.sent, limit + 64 * 1024 * 1024, head)
        }
    }
}
