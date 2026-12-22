import Foundation

/// Reads one HTTP/1.1 answer as it arrives. Anyone on the network can be the one answering, so
/// nothing is kept past the limits, and nothing the answer claims about its size is trusted
/// before it is checked.
///
/// Every byte is looked at once: the header is read when its end is found, and what follows goes
/// straight to the body. After a failure, or a whole answer, the reader is done with.
struct YapHTTPResponseReader {
    /// The status line and headers, with the empty line that ends them.
    static let maxHeaderBytes = 64 * 1024
    /// The body once it is put together. No sealed answer is longer.
    static let maxBodyBytes = YapPhoneSyncE2EE.maxEnvelopeBytes
    /// The line a chunk starts with: its size, and extensions nobody reads.
    static let maxChunkLineBytes = 256
    private static let maxChunkSizeDigits = 8

    enum Failure: Error, Equatable {
        case malformed
        case tooLarge
    }

    private enum Phase {
        case header
        /// This many bytes of the body are still to come.
        case length(Int)
        case chunkLine
        case chunk(Int)
        /// The line break after a chunk: how much of it is still to come.
        case chunkEnd(Int)
        case untilClose
        case done
    }

    private var phase = Phase.header
    /// The header until its end has come, then the line of the chunk that is being read.
    private var pending: [UInt8] = []
    private var response = YapHTTPResponse(status: 0)
    /// Nothing at all has come yet.
    private(set) var isEmpty = true

    /// What is being held. Never more than the limits.
    var heldBytes: Int { pending.count + response.body.count }

    /// Takes the next bytes. Returns the answer once it is whole, `nil` while more is to come.
    mutating func append(_ data: Data) throws -> YapHTTPResponse? {
        if !data.isEmpty { isEmpty = false }
        return try data.withUnsafeBytes { try read($0) }
    }

    /// The Mac closed the connection. An answer that did not say how long it is ends here; any
    /// other was cut off, and is `nil`.
    mutating func finish() -> YapHTTPResponse? {
        guard case .untilClose = phase else { return nil }
        phase = .done
        return response
    }

    private mutating func read(_ bytes: UnsafeRawBufferPointer) throws -> YapHTTPResponse? {
        var cursor = 0
        while true {
            let left = bytes.count - cursor
            switch phase {
            case .done:
                return response
            case .header:
                guard left > 0 else { return nil }
                guard let taken = try readHeader(bytes[cursor...]) else { return nil }
                cursor += taken
            case .length(let remaining):
                let count = min(left, remaining)
                keep(bytes[cursor..<(cursor + count)])
                cursor += count
                phase = count == remaining ? .done : .length(remaining - count)
                if count < remaining { return nil }
            case .untilClose:
                guard left <= Self.maxBodyBytes - response.body.count else { throw Failure.tooLarge }
                keep(bytes[cursor...])
                return nil
            case .chunkLine:
                guard left > 0 else { return nil }
                let byte = bytes[cursor]
                cursor += 1
                try readChunkLine(byte)
            case .chunk(let remaining):
                guard left > 0 else { return nil }
                let count = min(left, remaining)
                keep(bytes[cursor..<(cursor + count)])
                cursor += count
                phase = count == remaining ? .chunkEnd(2) : .chunk(remaining - count)
            case .chunkEnd(let remaining):
                guard left > 0 else { return nil }
                guard bytes[cursor] == (remaining == 2 ? 0x0D : 0x0A) else { throw Failure.malformed }
                cursor += 1
                phase = remaining == 2 ? .chunkEnd(1) : .chunkLine
            }
        }
    }

    private mutating func keep(_ bytes: Slice<UnsafeRawBufferPointer>) {
        let part = UnsafeRawBufferPointer(rebasing: bytes).bindMemory(to: UInt8.self)
        guard let start = part.baseAddress else { return }
        response.body.append(start, count: part.count)
    }

    // MARK: The header

    /// Returns how many of `bytes` belonged to the header once its end is among them.
    private mutating func readHeader(_ bytes: Slice<UnsafeRawBufferPointer>) throws -> Int? {
        let known = pending.count
        pending.append(contentsOf: bytes.prefix(Self.maxHeaderBytes - known))
        // The end may have begun in what came before.
        var index = max(3, known)
        while index < pending.count {
            if pending[index] == 0x0A, pending[index - 1] == 0x0D, pending[index - 2] == 0x0A, pending[index - 3] == 0x0D {
                let header = pending[..<(index - 3)]
                try begin(header)
                pending = []
                return index + 1 - known
            }
            index += 1
        }
        guard pending.count < Self.maxHeaderBytes else { throw Failure.tooLarge }
        return nil
    }

    private mutating func begin(_ header: ArraySlice<UInt8>) throws {
        guard let text = String(bytes: header, encoding: .utf8) else { throw Failure.malformed }
        var lines = text.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), parts[1].utf8.count == 3,
              let status = Self.number(parts[1].utf8, radix: 10)
        else { throw Failure.malformed }

        response.status = status
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Two lengths that differ: there is no telling where the answer ends.
            if name == "content-length", let other = response.headers[name], other != value { throw Failure.malformed }
            response.headers[name] = value
        }

        // These never have a body, and the Mac sends a 304 without a length: done as soon as the
        // header is in, without waiting for the connection to close.
        if status == 304 || status == 204 {
            phase = .done
        } else if let encoding = response.headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked" else { throw Failure.malformed }
            phase = .chunkLine
        } else if let text = response.headers["content-length"] {
            guard !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { throw Failure.malformed }
            // Refused for what it announces, before any of it is waited for.
            guard let length = Self.number(text.utf8, radix: 10), length <= Self.maxBodyBytes else { throw Failure.tooLarge }
            phase = .length(length)
        } else {
            phase = .untilClose
        }
    }

    // MARK: Chunks

    private mutating func readChunkLine(_ byte: UInt8) throws {
        guard byte == 0x0A else {
            guard pending.last != 0x0D, pending.count < Self.maxChunkLineBytes else { throw Failure.malformed }
            pending.append(byte)
            return
        }
        guard pending.popLast() == 0x0D else { throw Failure.malformed }
        let digits = pending.prefix { $0 != 0x3B }
        guard digits.count <= Self.maxChunkSizeDigits, let size = Self.number(digits, radix: 16) else {
            throw Failure.malformed
        }
        guard size <= Self.maxBodyBytes - response.body.count else { throw Failure.tooLarge }
        pending.removeAll(keepingCapacity: true)
        // The last one is empty. Trailers may follow, and nobody reads those.
        phase = size == 0 ? .done : .chunk(size)
    }

    /// ASCII digits and nothing else: no sign, no space, no prefix. `nil` also when there are
    /// none, or when the number does not fit.
    private static func number<Digits: Sequence>(_ digits: Digits, radix: Int) -> Int? where Digits.Element == UInt8 {
        var result: Int?
        for byte in digits {
            let digit: Int
            switch byte {
            case 0x30...0x39: digit = Int(byte) - 0x30
            case 0x41...0x46: digit = Int(byte) - 0x41 + 10
            case 0x61...0x66: digit = Int(byte) - 0x61 + 10
            default: return nil
            }
            guard digit < radix else { return nil }
            let (shifted, tooBig) = (result ?? 0).multipliedReportingOverflow(by: radix)
            let (sum, over) = shifted.addingReportingOverflow(digit)
            guard !tooBig, !over else { return nil }
            result = sum
        }
        return result
    }
}
