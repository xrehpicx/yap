import Foundation

// Drawing only what changed.
//
// SwiftUI draws a view again whenever something it observes says it changed, whether or not
// anything on screen is different. At 120 Hz a frame is 8.3 ms, so a page that is drawn
// again ten times a second for a level meter in one corner of it drops frames while it is
// scrolled. These are the rules that keep that from happening, away from SwiftUI so they
// can be tested:
//
// - a level is only published when the bar it draws would move (`YapLevelGate`);
// - what a page works out from its data is worked out once for that data (`YapMemo`);
// - an animation or a clock runs only while somebody can see it (`YapMotionPolicy`,
//   `YapClockTicks`);
// - a transcript's search and marks are looked up, not searched for, by each row
//   (`YapTranscriptPage`).
//
// Nothing here imports Combine: the Live Activity links YapCore and does not carry it.

// MARK: - Levels

/// Lets a microphone level through only when it would be drawn differently.
public struct YapLevelGate: Equatable, Sendable {
    /// Steps from silence to full. The tallest waveform in Yap is 64 pt, so a step is half
    /// a point of it.
    public static let steps = 128.0

    public private(set) var level: Double

    public init(level: Double = 0) {
        self.level = Self.quantized(level)
    }

    /// 0 to 1 in `steps` steps. Anything that is not a number is silence.
    public static func quantized(_ level: Double) -> Double {
        guard level.isFinite else { return 0 }
        return (min(1, max(0, level)) * steps).rounded() / steps
    }

    /// Takes a new reading. `true` when it is to be published.
    public mutating func take(_ reading: Double) -> Bool {
        let next = Self.quantized(reading)
        guard next != level else { return false }
        level = next
        return true
    }
}

// MARK: - Worked Out Once

/// Remembers the last thing worked out, and what it was worked out from.
///
/// A view keeps one in `@State` and asks it from `body`. Asked again with an equal key it
/// answers without working anything out. Comparing keys is cheap even when they are whole
/// timelines: two arrays that share their storage are equal without being looked through.
///
/// Used from one thread, the main one: it is a view's own.
public final class YapMemo<Key: Equatable, Value> {
    private var held: (key: Key, value: Value)?
    /// How often something was really worked out.
    public private(set) var computations = 0

    public init() {}

    public func value(for key: Key, _ compute: () -> Value) -> Value {
        if let held, held.key == key { return held.value }
        let value = compute()
        computations += 1
        held = (key, value)
        return value
    }

    /// Lets go of what is held: for a page that is to keep nothing of what it showed.
    public func clear() {
        held = nil
    }
}

// MARK: - Motion

public enum YapMotionPolicy {
    /// Whether something that moves by itself (a pulse, a caret, a waveform's ripple) may
    /// move now. Not when what it stands for is not going on, not when the user asked for
    /// less motion, and not when nobody can see it.
    public static func animates(isActive: Bool, reduceMotion: Bool, isSuspended: Bool) -> Bool {
        isActive && !reduceMotion && !isSuspended
    }

    /// Whether a clock on screen may tick. Reduce Motion does not stop a clock.
    public static func ticks(isRunning: Bool, isSuspended: Bool) -> Bool {
        isRunning && !isSuspended
    }
}

/// When a clock on screen is drawn: now, and then on every whole `interval` counted from
/// `anchor`. A clock that is stopped is drawn once and not again.
///
/// Counting from the start of what is being timed puts the ticks where its seconds turn
/// over, and keeps them there however often the page around the clock is drawn.
public struct YapClockTicks: Sequence, IteratorProtocol, Sendable {
    private let anchor: Date
    private let interval: TimeInterval
    private let isRunning: Bool
    private var upcoming: Date?

    public init(from start: Date, anchor: Date, interval: TimeInterval, isRunning: Bool) {
        self.anchor = anchor
        self.interval = Swift.max(0.01, interval)
        self.isRunning = isRunning
        self.upcoming = start
    }

    public mutating func next() -> Date? {
        guard let current = upcoming else { return nil }
        if isRunning {
            let step = (current.timeIntervalSince(anchor) / interval).rounded(.down) + 1
            var following = anchor.addingTimeInterval(step * interval)
            // Rounding must never leave the clock standing on one instant.
            if following <= current { following = anchor.addingTimeInterval((step + 1) * interval) }
            upcoming = following
        } else {
            upcoming = nil
        }
        return current
    }
}

// MARK: - Transcript Page

/// What a meeting's transcript shows for one speaker filter and one search, worked out
/// together so that a row only has to look itself up.
public struct YapTranscriptPage: Equatable, Sendable {
    /// What a page is worked out from.
    public struct Key: Equatable, Sendable {
        public var turns: [YapTranscriptTurn]
        public var bookmarks: [YapMomentBookmark]
        public var sessionID: UUID?
        /// As `YapSpeakerPalette.normalized`; `nil` shows everybody.
        public var speaker: String?
        public var query: String

        public init(
            turns: [YapTranscriptTurn],
            bookmarks: [YapMomentBookmark],
            sessionID: UUID?,
            speaker: String?,
            query: String
        ) {
            self.turns = turns
            self.bookmarks = bookmarks
            self.sessionID = sessionID
            self.speaker = speaker
            self.query = query
        }
    }

    /// The turns on screen: everybody's, or one speaker's.
    public let turns: [YapTranscriptTurn]
    /// The ones the search found, in order, for its arrows to step through.
    public let found: [UUID]
    /// The ones somebody marked.
    public let marked: Set<UUID>
    private let foundIDs: Set<UUID>

    public func isMatch(_ id: UUID) -> Bool {
        foundIDs.contains(id)
    }

    public init(_ key: Key) {
        if let speaker = key.speaker {
            turns = key.turns.filter { YapSpeakerPalette.normalized($0.speaker) == speaker }
        } else {
            turns = key.turns
        }
        let needle = key.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty {
            found = []
        } else {
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            found = turns.filter {
                $0.text.range(of: needle, options: options) != nil || $0.speaker.range(of: needle, options: options) != nil
            }.map(\.id)
        }
        foundIDs = Set(found)
        marked = Set(key.bookmarks
            .filter { $0.sessionId != nil && $0.sessionId == key.sessionID }
            .compactMap { YapMeetingLibrary.turn(for: $0, in: key.turns)?.id })
    }
}

// MARK: - Day Steps

/// The days the Ambient tab can step between.
public struct YapAmbientDaySteps: Equatable, Sendable {
    /// The nearest day before the one shown that has something in it.
    public let earlier: String?
    /// The nearest day after it, today included.
    public let later: String?

    public init(shown: String, today: String, days: [YapAmbientDay]) {
        var earlier: String?
        var later: String?
        func consider(_ key: String) {
            if key < shown {
                if earlier.map({ key > $0 }) ?? true { earlier = key }
            } else if key > shown {
                if later.map({ key < $0 }) ?? true { later = key }
            }
        }
        consider(today)
        for day in days { consider(day.key) }
        self.earlier = earlier
        self.later = later
    }
}

// MARK: - Phrases

/// Finds any of a fixed list of phrases in a text, in one pass over its bytes.
///
/// `String.contains` walks a text character by character, once for each phrase. Reading what
/// was meant by every turn of a timeline that way, with some forty phrases, was nearly all
/// of the time the Meetings library and the Ambient days took to rebuild.
struct YapPhraseMatcher: Sendable {
    /// The phrases, by their first byte.
    private let buckets: [[[UInt8]]]

    /// - Parameter phrases: in lower case, as the text has to be.
    init(_ phrases: [String]) {
        var buckets = [[[UInt8]]](repeating: [], count: 256)
        for phrase in phrases {
            let bytes = Array(phrase.utf8)
            guard let first = bytes.first else { continue }
            buckets[Int(first)].append(bytes)
        }
        self.buckets = buckets
    }

    func matches(_ lowercased: String) -> Bool {
        var text = lowercased
        return text.withUTF8 { bytes in
            for start in bytes.indices {
                for phrase in buckets[Int(bytes[start])] where Self.matches(phrase, in: bytes, at: start) {
                    return true
                }
            }
            return false
        }
    }

    private static func matches(_ phrase: [UInt8], in bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        let end = start + phrase.count
        guard end <= bytes.count else { return false }
        for offset in 1..<max(1, phrase.count) where bytes[start + offset] != phrase[offset] {
            return false
        }
        // An accent on the phrase's last letter makes it another letter: not this phrase.
        guard end < bytes.count, bytes[end] >= 0x80 else { return true }
        let rest = String(decoding: bytes[end..<min(bytes.count, end + 4)], as: UTF8.self)
        return rest.unicodeScalars.first.map { !$0.properties.isGraphemeExtend } ?? true
    }
}

// MARK: - One Line

enum YapOneLine {
    /// `text` with every run of white space as one space and none at the ends. A long text
    /// is only gone through until there are `atLeast` characters: what comes after them is
    /// cut off by whoever asks, and may be missing.
    static func of(_ text: String, atLeast needed: Int) -> String {
        ascii(text, needed) ?? text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `nil` for a text that is not all ASCII as far as it was read.
    private static func ascii(_ text: String, _ needed: Int) -> String? {
        var text = text
        return text.withUTF8 { bytes -> String? in
            var line: [UInt8] = []
            line.reserveCapacity(Swift.min(bytes.count, needed + 1))
            var isInWord = false
            for (index, byte) in bytes.enumerated() {
                guard byte < 0x80 else { return nil }
                let isSpace = byte == 0x20 || (0x09...0x0D).contains(byte)
                if !isSpace {
                    if !isInWord, !line.isEmpty { line.append(0x20) }
                    line.append(byte)
                }
                isInWord = !isSpace
                // An accent right behind the last letter would belong to it.
                if line.count >= needed, index + 1 == bytes.count || bytes[index + 1] < 0x80 { break }
            }
            return String(decoding: line, as: UTF8.self)
        }
    }
}

// MARK: - ISO 8601

/// Reads the two shapes of time Yap writes, `2026-12-21T09:30:00Z` and the same with
/// milliseconds, with `Z` or an offset at the end. `nil` for anything else, which is then
/// the formatter's to read or to turn down.
enum YapISODate {
    static func date(from text: String) -> Date? {
        var text = text
        return text.withUTF8 { bytes -> Date? in
            func number(_ start: Int, _ length: Int) -> Int? {
                guard start + length <= bytes.count else { return nil }
                var value = 0
                for index in start..<(start + length) {
                    guard (0x30...0x39).contains(bytes[index]) else { return nil }
                    value = value * 10 + Int(bytes[index] - 0x30)
                }
                return value
            }
            func has(_ character: Unicode.Scalar, at index: Int) -> Bool {
                index < bytes.count && bytes[index] == UInt8(ascii: character)
            }
            guard has("-", at: 4), has("-", at: 7), has("T", at: 10), has(":", at: 13), has(":", at: 16),
                  let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
                  let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
                  year >= 1900, (1...12).contains(month), day >= 1, day <= days(in: month, of: year),
                  hour < 24, minute < 60, second < 60 else { return nil }
            var index = 19
            var milliseconds = 0
            if has(".", at: index) {
                guard let fraction = number(index + 1, 3) else { return nil }
                milliseconds = fraction
                index += 4
            }
            var offset = 0
            if has("Z", at: index) {
                index += 1
            } else {
                let isAhead = has("+", at: index)
                guard isAhead || has("-", at: index), has(":", at: index + 3),
                      let hours = number(index + 1, 2), let minutes = number(index + 4, 2),
                      hours < 15, minutes < 60 else { return nil }
                offset = (hours * 3600 + minutes * 60) * (isAhead ? 1 : -1)
                index += 6
            }
            guard index == bytes.count else { return nil }
            let seconds = daysSince1970(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset
            return Date(timeIntervalSince1970: Double(seconds) + Double(milliseconds) / 1000)
        }
    }

    private static func days(in month: Int, of year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Whole days from 1 January 1970, in the Gregorian calendar. The year is counted from
    /// March, so a leap day is the last day of one.
    private static func daysSince1970(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let year = month <= 2 ? year - 1 : year
        let era = year / 400
        let yearOfEra = year - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

// MARK: - Day Names

/// The formatters days are named with, one for each calendar and pattern. Making a
/// `DateFormatter` costs far more than using one, and one that is not changed any more may
/// be used from any thread.
enum YapDayFormatters {
    private struct Key: Hashable {
        var pattern: String
        var calendar: Calendar
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var formatters: [Key: DateFormatter] = [:]

    static func string(from date: Date, pattern: String, calendar: Calendar) -> String {
        formatter(pattern, calendar).string(from: date)
    }

    private static func formatter(_ pattern: String, _ calendar: Calendar) -> DateFormatter {
        let key = Key(pattern: pattern, calendar: calendar)
        lock.lock()
        defer { lock.unlock() }
        if let ready = formatters[key] { return ready }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = pattern
        // A handful of calendars at most: this iPhone's and a paired Mac's.
        if formatters.count >= 16 { formatters.removeAll() }
        formatters[key] = formatter
        return formatter
    }
}
