import Foundation

// Yap's diagnostic log on the iPhone: what happened and when, never what was said.
//
// Yap, Yap Keyboard and the Live Activity extension all append to the same small file in
// the App Group container. When a Mac is paired, new lines ride along with each sync and
// land in `~/Library/Logs/yap/iphone.log` there, so a problem on a real iPhone can be read
// from the Mac.

/// Which part of Yap wrote a line.
public enum YapLogSubsystem: String, CaseIterable, Sendable {
    case app
    case keyboard
    /// The Live Activity and Dynamic Island.
    case island
    case sync
    case audio
}

/// How far the log has been sent to the Mac: a position in one of the log's two files.
public struct YapDiagnosticLogCursor: Codable, Equatable, Sendable {
    /// The file's inode number. It follows the file when it is rotated.
    public var fileID: UInt64
    public var offset: UInt64

    public init(fileID: UInt64, offset: UInt64) {
        self.fileID = fileID
        self.offset = offset
    }
}

/// Lines that have not been sent yet, oldest first, and where the log stands after them.
public struct YapDiagnosticLogBatch: Equatable, Sendable {
    public var lines: [String]
    /// The position after the last line in `lines`; `nil` when there is nothing to send.
    public var cursor: YapDiagnosticLogCursor?
    /// More lines were waiting than fit in one batch.
    public var hasMore: Bool

    public var isEmpty: Bool {
        lines.isEmpty
    }

    public static let empty = YapDiagnosticLogBatch(lines: [], cursor: nil, hasMore: false)
}

/// A privacy-safe ring-buffer log shared by Yap's three processes.
///
/// **No spoken or typed words are ever written.** A line is a timestamp, a subsystem, an
/// event name and `key=value` fields. Every value goes through `sanitize`, which only lets
/// short single tokens through: anything with a space in it (a sentence, an error message),
/// anything that looks like a token or key, and anything after `Bearer` is replaced with
/// `<redacted>`. Callers log counts, durations, states and error codes.
///
/// The log is two files, `yap-ios.log` and `yap-ios.1.log`, of at most half the size limit
/// each: when the first is full it replaces the second. Appends are single `write(2)` calls
/// on an `O_APPEND` descriptor, so lines from different processes never interleave and no
/// file lock is ever held (a lock held in a shared container gets a suspended app killed).
public final class YapDiagnosticLog: @unchecked Sendable {
    public static let fileName = "yap-ios.log"
    public static let rotatedFileName = "yap-ios.1.log"
    static let cursorFileName = "yap-ios.log.cursor"

    /// Both files together.
    public static let defaultMaxBytes = 512 * 1024
    /// The most one sync carries.
    public static let maxBatchLines = 400
    public static let maxBatchBytes = 100 * 1024
    /// No single line is longer than this.
    public static let maxLineBytes = 512

    /// The log in Yap's shared container.
    public static let shared = YapDiagnosticLog(directory: YapSharedStore.shared.containerURL)

    public let directory: URL
    public let maxBytes: Int

    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private let timestampFormatter: ISO8601DateFormatter

    public init(
        directory: URL,
        maxBytes: Int = YapDiagnosticLog.defaultMaxBytes,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.maxBytes = max(2 * Self.maxLineBytes, maxBytes)
        self.now = now
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        self.timestampFormatter = formatter
    }

    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName)
    }

    public var rotatedFileURL: URL {
        directory.appendingPathComponent(Self.rotatedFileName)
    }

    private var cursorURL: URL {
        directory.appendingPathComponent(Self.cursorFileName)
    }

    // MARK: - Writing

    /// Appends one line: `2026-12-19T03:11:04.123Z [keyboard] wake.requested trigger=tap`.
    ///
    /// - Parameters:
    ///   - event: a short dotted name, such as `bridge.started`.
    ///   - fields: numbers, booleans, UUIDs (shortened) and short tokens. `nil` values are
    ///     left out. Never pass anything a person said or typed: it would only be redacted.
    public func log(_ subsystem: YapLogSubsystem, _ event: String, _ fields: KeyValuePairs<String, Any?> = [:]) {
        lock.lock()
        defer { lock.unlock() }
        let line = Self.formatLine(
            timestamp: timestampFormatter.string(from: now()),
            subsystem: subsystem,
            event: event,
            fields: fields
        )
        append(line)
    }

    static func formatLine(
        timestamp: String,
        subsystem: YapLogSubsystem,
        event: String,
        fields: KeyValuePairs<String, Any?>
    ) -> String {
        var line = "\(timestamp) [\(subsystem.rawValue)] \(sanitizeName(event))"
        for (key, value) in fields {
            guard let value, let rendered = render(value) else { continue }
            line += " \(sanitizeName(key))=\(rendered)"
        }
        guard line.utf8.count > maxLineBytes else { return line }
        // Cut on a character boundary; the fields at the end are the ones lost.
        var cut = line
        while cut.utf8.count > maxLineBytes - 1 {
            cut.removeLast()
        }
        return cut + "…"
    }

    private func append(_ line: String) {
        let bytes = Array((line + "\n").utf8)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let written = bytes.withUnsafeBufferPointer { buffer in
            write(fd, buffer.baseAddress, buffer.count)
        }
        guard written == bytes.count else { return }

        var info = stat()
        guard fstat(fd, &info) == 0, Int(info.st_size) >= maxBytes / 2 else { return }
        rotate(fileID: UInt64(info.st_ino))
    }

    /// Moves the full file aside. Another process may have done so a moment ago: only the
    /// file that was just written to is ever renamed.
    private func rotate(fileID: UInt64) {
        var current = stat()
        guard stat(fileURL.path, &current) == 0, UInt64(current.st_ino) == fileID else { return }
        _ = rename(fileURL.path, rotatedFileURL.path)
    }

    // MARK: - Sanitizing

    private static let nameCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    private static let valueCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:/+%@")
    private static let secretCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/=_-")

    public static let redacted = "<redacted>"
    /// A value longer than this is not a state, a code or a count.
    public static let maxValueLength = 48
    /// An unbroken run of letters and digits this long is treated as a secret.
    static let secretLength = 24

    /// Event names and keys are written by Yap, never taken from what was said. One that
    /// does not look like a name (a space, punctuation, too long) is not written at all.
    static func sanitizeName(_ name: String) -> String {
        guard !name.isEmpty,
              name.count <= maxValueLength,
              name.unicodeScalars.allSatisfy({ nameCharacters.contains($0) }) else {
            return "invalid"
        }
        return name
    }

    /// What a value may look like in the log. Text with spaces or line breaks in it is what
    /// people say and type, and what error messages are made of: it is never written.
    /// Neither is anything that looks like a credential.
    public static func sanitize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "-" }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return redacted
        }
        if trimmed.count > maxValueLength {
            return redacted
        }
        if trimmed.lowercased().hasPrefix("bearer") {
            return redacted
        }
        if trimmed.count >= secretLength, trimmed.unicodeScalars.allSatisfy({ secretCharacters.contains($0) }) {
            return redacted
        }
        return String(trimmed.unicodeScalars.map { valueCharacters.contains($0) ? Character($0) : "_" })
    }

    static func render(_ value: Any) -> String? {
        switch value {
        case let value as Bool:
            return value ? "true" : "false"
        case let value as Int:
            return String(value)
        case let value as Int64:
            return String(value)
        case let value as UInt64:
            return String(value)
        case let value as Double:
            guard value.isFinite else { return "-" }
            return value == value.rounded() && abs(value) < 1e12
                ? String(Int64(value))
                : String(format: "%.3f", value)
        case let value as UUID:
            // Enough to follow one dictation through the log, not enough to identify anything.
            return String(value.uuidString.prefix(8)).lowercased()
        case let value as String:
            return sanitize(value)
        default:
            return sanitize(String(describing: value))
        }
    }

    /// An error as `domain:code`, never its message.
    public static func code(for error: Error) -> String {
        let nsError = error as NSError
        return sanitize("\(nsError.domain):\(nsError.code)")
    }

    // MARK: - Sending To The Mac

    /// Where the last successful upload stopped.
    public var syncedCursor: YapDiagnosticLogCursor? {
        lock.lock()
        defer { lock.unlock() }
        return loadCursor()
    }

    /// The lines after the synced cursor that fit in one upload. Does not move the cursor:
    /// call `markSynced` once the Mac has answered `200`.
    public func pendingBatch(
        maxLines: Int = YapDiagnosticLog.maxBatchLines,
        maxBytes: Int = YapDiagnosticLog.maxBatchBytes
    ) -> YapDiagnosticLogBatch {
        lock.lock()
        defer { lock.unlock() }

        // Oldest first: the rotated file, then the one being written to.
        let segments = [rotatedFileURL, fileURL].compactMap(Self.readSegment)
        guard !segments.isEmpty else { return .empty }

        var segmentIndex = 0
        var offset = 0
        if let cursor = loadCursor(),
           let index = segments.firstIndex(where: { $0.fileID == cursor.fileID }),
           cursor.offset <= UInt64(segments[index].data.count) {
            segmentIndex = index
            offset = Int(cursor.offset)
        }

        var lines: [String] = []
        var bytes = 0
        var cursor: YapDiagnosticLogCursor?
        var hasMore = false

        scan: while segmentIndex < segments.count {
            let segment = segments[segmentIndex]
            while offset < segment.data.count {
                // Only whole lines: one that is still being written waits for the next sync.
                guard let newline = segment.data[offset...].firstIndex(of: 0x0A) else { break }
                let lineData = segment.data[offset..<newline]
                let size = lineData.count + 1
                if !lines.isEmpty, lines.count >= maxLines || bytes + size > maxBytes {
                    hasMore = true
                    break scan
                }
                if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                    // Leaving this iPhone. `sanitize` keeps words out of the log; this is for a
                    // code or a key that got past it, or was written by an older Yap.
                    lines.append(YapPrivacyScrubber.scrubDiagnostic(line))
                    bytes += size
                }
                offset = newline + 1
                cursor = YapDiagnosticLogCursor(fileID: segment.fileID, offset: UInt64(offset))
            }
            segmentIndex += 1
            offset = 0
        }
        return YapDiagnosticLogBatch(lines: lines, cursor: cursor, hasMore: hasMore)
    }

    /// Records that `batch` reached the Mac, so its lines are not sent again.
    public func markSynced(_ batch: YapDiagnosticLogBatch) {
        guard let cursor = batch.cursor else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(cursor) else { return }
        try? data.write(to: cursorURL, options: .atomic)
    }

    /// Deletes the log and its cursor.
    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        for url in [fileURL, rotatedFileURL, cursorURL] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func loadCursor() -> YapDiagnosticLogCursor? {
        guard let data = try? Data(contentsOf: cursorURL) else { return nil }
        return try? JSONDecoder().decode(YapDiagnosticLogCursor.self, from: data)
    }

    private struct Segment {
        var fileID: UInt64
        var data: Data
    }

    private static func readSegment(_ url: URL) -> Segment? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        // The descriptor keeps pointing at this file if it is rotated while being read.
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        let data = (try? handle.readToEnd()) ?? Data()
        return Segment(fileID: UInt64(info.st_ino), data: data)
    }
}

/// Writes to Yap's shared diagnostic log.
public func yapLog(_ subsystem: YapLogSubsystem, _ event: String, _ fields: KeyValuePairs<String, Any?> = [:]) {
    YapDiagnosticLog.shared.log(subsystem, event, fields)
}
