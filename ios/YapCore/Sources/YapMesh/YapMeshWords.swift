import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What Chats says, the same on the iPhone and on the Mac. Without somebody's pronoun: nobody has told Yap.
public enum YapMeshWords {
    // MARK: A message in a line

    /// For the list, a quote, a notification.
    public static func line(_ body: YapMeshMessage.Body, isMine: Bool, name: String) -> (symbol: String?, text: String) {
        switch body {
        case .text(let text): return (nil, text.split(whereSeparator: \.isNewline).joined(separator: " "))
        case .media(let media):
            let what = kind(media.attachment)
            return (symbol(media.attachment.kind), media.caption.isEmpty ? what : "\(what) · \(media.caption)")
        case .removed(let why, let kind): return (nil, stub(why, kind, isMine: isMine, name: name))
        case .event(let event): return (nil, line(event, isMine: isMine, name: name))
        case .unsupported: return (nil, "Update Yap to see this.")
        }
    }

    public static func symbol(_ kind: YapMeshAttachment.Kind) -> String {
        switch kind {
        case .photo: return "photo"
        case .voice: return "mic"
        case .moment: return "waveform"
        case .clip: return "person.2.wave.2"
        case .video: return "video"
        case .file: return "doc"
        case .meeting: return "person.2.wave.2"
        }
    }

    public static func name(_ kind: YapMeshAttachment.Kind?) -> String {
        switch kind {
        case .photo: return "photo"
        case .voice: return "voice note"
        case .moment: return "moment"
        case .clip: return "meeting clip"
        case .video: return "video"
        case .file: return "file"
        case .meeting: return "meeting"
        case nil: return "message"
        }
    }

    /// "Voice note · 0:12", "Moment · Tue 3:42 PM".
    public static func kind(_ attachment: YapMeshAttachment) -> String {
        switch attachment.kind {
        case .photo: return "Photo"
        case .voice: return "Voice note · \(clock(attachment.duration))"
        case .moment: return "Moment · \(moment(attachment.attribution.time))"
        case .clip: return "Meeting clip · \(clock(attachment.duration))"
        case .video: return "Video · \(clock(attachment.duration))"
        case .file: return attachment.name.isEmpty ? "File" : attachment.name
        case .meeting: return attachment.attribution.title.isEmpty ? "Meeting" : "Meeting · \(attachment.attribution.title)"
        }
    }

    /// What happened, in a line of the chat.
    public static func line(_ event: YapMeshEvent, isMine: Bool, name: String) -> String {
        let who = isMine ? "You" : name
        switch event {
        case .screenshotsAllowed: return "\(who) allowed screenshots."
        case .screenshotsOff: return "\(who) turned screenshots off."
        case .screenshotTaken: return "\(who) took a screenshot."
        case .left: return "\(who) left the group."
        case .groupMade(let title): return "\(who) made the group “\(title)”."
        case .groupJoined(let title): return isMine ? "You are in “\(title)”." : "\(name) added you to “\(title)”."
        case .groupRenamed(let title): return "\(who) named the group “\(title)”."
        case .groupAdded(let names, let sharesHistory):
            return "\(who) added \(list(names))\(sharesHistory ? ", who can read what was said before" : "")."
        case .groupRemoved(let names): return "\(who) removed \(list(names))."
        case .groupEnded: return "\(who) ended the group."
        }
    }

    /// "Maya, Arjun and Sana".
    public static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return "\(names.dropLast().joined(separator: ", ")) and \(last)"
    }

    /// No path, and nothing that is not seen: a file is called what somebody else called it.
    public static func fileName(_ name: String) -> String {
        let last = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        let shown = String(String.UnicodeScalarView(last.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format && $0 != ":"
        })).trimmingCharacters(in: .whitespaces)
        let clean = String(shown.drop { $0 == "." })
        guard clean.utf8.count > 200 else { return clean }
        // The end says what kind of file it is.
        let end = (clean as NSString).pathExtension.prefix(12)
        return String(clean.prefix(60)) + (end.isEmpty ? "" : ".\(end)")
    }

    // MARK: A file on its way

    public static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    /// Under a file: what is here of it, and what has to happen for the rest.
    public static func progress(_ media: YapMeshMedia, name: String, isNear: Bool) -> String? {
        let size = bytes(Int64(media.attachment.bytes))
        switch media.standing {
        case .here: return nil
        case .coming(let part): return isNear ? "\(percent(part)) of \(size)" : "\(percent(part)) of \(size) · goes on when \(name) is nearby"
        case .paused(let part): return "Paused · \(percent(part)) of \(size)"
        case .waiting: return isNear ? size : "\(size) · comes when \(name) is nearby"
        case .asks: return isNear ? size : "Available when \(name) is nearby"
        case .noRoom(let needed): return "Not enough room. It needs \(bytes(needed))."
        }
    }

    public static func percent(_ part: Double) -> String { "\(Int((min(max(part, 0), 1) * 100).rounded(.down)))%" }

    /// What stands in the place of a message that is gone.
    public static func stub(_ why: YapMeshRemoval, _ kind: YapMeshAttachment.Kind?, isMine: Bool, name: String) -> String {
        switch why {
        case .deleted: return "\(isMine ? "You" : name) deleted this message."
        case .takenBack: return "\(isMine ? "You" : name) took this back."
        case .expired: return "This \(Self.name(kind)) expired."
        case .missing, .hidden: return "Message not available."
        }
    }

    // MARK: Whose it is

    /// Under a photo, a moment or a clip: whose it is, where it is from, and how long it stays.
    public static func strip(_ attachment: YapMeshAttachment, isMine: Bool, name: String, now: Date = Date()) -> String {
        let from = attachment.attribution
        // Said to Makima: nobody else has it, and there is nothing to take back.
        guard !from.owner.isEmpty else { return "" }
        var parts: [String] = []
        switch attachment.kind {
        case _ where isMine: parts.append("Yours to take back")
        case .photo: parts.append("\(name)’s photo")
        case .voice: break
        case .moment: parts += ["From \(name)’s Ambient", moment(from.time, now: now), device(from.device)]
        case .clip:
            let title = from.title.isEmpty ? "meeting" : "meeting “\(from.title)”"
            parts += ["From \(name)’s \(title)", "\(clock(from.start)) to \(clock(from.end))"]
        case .video: parts.append("\(name)’s video")
        case .file: parts.append("\(name)’s file")
        case .meeting: parts.append("Shared by \(name)")
        }
        if let expires = attachment.expires { parts.append(remaining(until: expires, now: now)) }
        return parts.joined(separator: " · ")
    }

    public static func device(_ kind: YapperDeviceKind) -> String {
        switch kind {
        case .iPhone: return "iPhone"
        case .iPad: return "iPad"
        case .mac: return "Mac"
        }
    }

    public static func remaining(until date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 60 { return "expires in a minute" }
        let (value, unit) = seconds < 5_400 ? (seconds / 60, "minute") : seconds < 129_600 ? (seconds / 3_600, "hour") : (seconds / 86_400, "day")
        let count = Int(value.rounded())
        return "expires in \(count) \(unit)\(count == 1 ? "" : "s")"
    }

    /// "Includes 3 voices: you, Maya, and 1 other." Nil when nobody can be heard or read.
    public static func voices(_ count: Int, names: [String], includesMe: Bool) -> String? {
        guard count > 0 else { return nil }
        let named = (includesMe ? ["you"] : []) + names, others = count - named.count
        var parts = named
        if others > 0 { parts.append(named.isEmpty ? "nobody by name" : "\(others) other\(others == 1 ? "" : "s")") }
        let list: String
        switch parts.count {
        case 0, 1: list = parts.first ?? ""
        case 2: list = "\(parts[0]) and \(parts[1])"
        default: list = "\(parts.dropLast().joined(separator: ", ")), and \(parts[parts.count - 1])"
        }
        return "Includes \(count) voice\(count == 1 ? "" : "s"): \(list)."
    }

    // MARK: Times

    public static func clock(_ seconds: TimeInterval) -> String {
        let whole = seconds.isFinite ? Int(max(0, seconds).rounded()) : 0
        return whole >= 3_600
            ? String(format: "%d:%02d:%02d", whole / 3_600, whole / 60 % 60, whole % 60) : String(format: "%d:%02d", whole / 60, whole % 60)
    }

    public static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// "Tue 3:42 PM", and with the day for one longer ago than a week.
    public static func moment(_ date: Date, now: Date = Date()) -> String {
        abs(now.timeIntervalSince(date)) < 6 * 86_400
            ? "\(date.formatted(.dateTime.weekday(.abbreviated))) \(time(date))"
            : "\(date.formatted(.dateTime.day().month(.abbreviated))) \(time(date))"
    }

    /// "Today", "Yesterday", "Tue 21 Dec".
    public static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: before) { return "Yesterday" }
        let isThisYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return isThisYear ? date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
            : date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    /// In a row of the list: the time today, the weekday this week, the date before that.
    public static func row(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return time(date) }
        return abs(now.timeIntervalSince(date)) < 6 * 86_400
            ? date.formatted(.dateTime.weekday(.abbreviated)) : date.formatted(.dateTime.day().month(.abbreviated))
    }

    // MARK: How it stands

    public static func state(_ state: YapMeshDeliveryState) -> (symbol: String, word: String) {
        switch state {
        case .waiting: return ("clock", "Waiting")
        case .delivered: return ("checkmark", "Delivered")
        case .read: return ("checkmark", "Read")
        case .notSent: return ("exclamationmark.circle", "Not sent")
        }
    }

    /// For the page about one message.
    public static func detail(_ state: YapMeshDeliveryState, name: String) -> String {
        switch state {
        case .waiting(on: .here): return "Waiting for \(name) to be nearby."
        case .waiting(on: .ownDevice): return "On your other device, waiting for \(name)."
        case .delivered(let kind, let at): return "Delivered over \(kind.label) · \(time(at))"
        case .read(let at): return "Read · \(time(at))"
        case .notSent(.refused): return "\(name)’s device couldn’t open this. Send it again."
        }
    }

    /// Under the name in a thread. The first that is so.
    public static func standing(
        of id: String, name: String, status: YapMeshStatus, isNearbyOn: Bool, isGhost: Bool, waitsOnOwnDevice: Bool, lastLink: Date?,
        now: Date = Date()
    ) -> (text: String, isNear: Bool) {
        if status.wrongIdentity.contains(id) { return ("Not the \(name) you added", false) }
        if status.needsUpdate.contains(id) { return ("Another version of Yap", false) }
        switch status.live[id] {
        case .typing: return ("typing…", true)
        case .recording: return ("recording…", true)
        default: break
        }
        if status.linked.contains(id) { return ("nearby", true) }
        if isGhost { return ("Ghost is on", false) }
        if waitsOnOwnDevice { return ("On your other device", false) }
        if !isNearbyOn { return ("Nearby is off", false) }
        if let lastLink { return ("Last here \(day(lastLink, now: now))", false) }
        return ("Not here yet", false)
    }

    /// "Maya and Arjun are nearby".
    public static func nearby(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return "\(names[0]) is nearby"
        case 2: return "\(names[0]) and \(names[1]) are nearby"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more are nearby"
        }
    }

    // MARK: Read aloud

    /// All of a message in one go: who, when, what, what was said to it, and how it stands.
    public static func spoken(_ message: YapMeshMessage, name: String, now: Date = Date()) -> String {
        var parts = ["\(message.isMine ? "You" : name), \(time(message.date))"]
        if let quote = message.quote {
            let other = quote.authorName.isEmpty ? name : quote.authorName
            parts.append("Answers \(quote.isMine ? "you" : other): \(quote.body.map { line($0, isMine: quote.isMine, name: other).text } ?? "a message that is gone")")
        }
        parts.append(line(message.body, isMine: message.isMine, name: name).text)
        if case .media(let media) = message.body {
            let strip = strip(media.attachment, isMine: message.isMine, name: name, now: now)
            if !strip.isEmpty { parts.append(strip) }
            if let text = media.transcript?.text, !text.isEmpty { parts.append(text) }
        }
        if message.editedAt != nil { parts.append("Edited") }
        if !message.reactions.isEmpty {
            parts.append((message.reactions.count == 1 ? "One reaction: " : "\(message.reactions.count) reactions: ")
                + message.reactions.map { "\($0.emoji) from \($0.isMine ? "you" : name)" }.joined(separator: ", "))
        }
        if let state = message.state { parts.append(Self.state(state).word) }
        return parts.map { $0.hasSuffix(".") || $0.hasSuffix("?") || $0.hasSuffix("!") ? $0 : $0 + "." }.joined(separator: " ")
    }

    public static func problem(_ error: Error) -> String {
        switch error as? YapMesh.Failure {
        case .tooManyWaiting: return "Too many messages are waiting."
        case .tooLarge: return "That’s too large to send."
        case .tooManyPinned: return "You can pin five chats."
        case .gone: return "That isn’t there any more."
        case .notHere: return "It isn’t on this device yet. It comes when you’re near each other."
        case .notAContact: return "They aren’t in your contacts any more."
        case .notMet: return "Compare codes with them first. A group is for people you’ve met."
        case .empty: return "There is nothing to send."
        case .noRoom: return "There isn’t enough room on this device."
        case .notInGroup: return "You can’t change that in this group."
        case .tooManyMembers: return "A group can have 32 people."
        default: return "That couldn’t be saved. Try again."
        }
    }
}

/// The marks beside the time of one's own message: a clock while it waits, one tick when it is delivered, two when it
/// is read. In a box of 16 by 10 that is as high as the letters of the time, and the same for each of them, so the
/// time never moves when a message is read. The iPhone and the Mac both draw them from these points.
public enum YapMeshTicks {
    public struct Point: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public init(_ x: Double, _ y: Double) { (self.x, self.y) = (x, y) }
    }

    public static let width = 16.0
    public static let height = 10.0
    /// Of the line, with round ends and corners.
    public static let stroke = 1.3
    /// The clock of one that waits: its face, and the two hands from the middle.
    public static let face = (center: Point(10.8, 5), radius: 4.2)
    static let hands = [Point(10.8, 2.6), Point(10.8, 5), Point(12.6, 5.9)]
    /// Delivered.
    static let tick = [Point(5.4, 5.6), Point(8.5, 8.7), Point(14.8, 1.3)]
    /// Read: another one before it, and the first begins where it comes out from under that one.
    static let before = [Point(0.8, 5.6), Point(3.9, 8.7), Point(10.2, 1.3)]
    static let behind = [Point(7.4, 7.6), Point(8.5, 8.7), Point(14.8, 1.3)]

    /// Each drawn in one go. None for a message that was not sent: that has a sign of its own.
    public static func lines(_ state: YapMeshDeliveryState) -> [[Point]] {
        switch state {
        case .waiting: return [hands]
        case .delivered: return [tick]
        case .read: return [before, behind]
        case .notSent: return []
        }
    }

    public static func circle(_ state: YapMeshDeliveryState) -> (center: Point, radius: Double)? {
        if case .waiting = state { return face } else { return nil }
    }
}

/// One line of a thread: a day, where the new ones begin, or a message.
public struct YapMeshRow: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case day(String)
        case new
        /// Whether it is the first and the last of those that one person sent one after the other.
        case message(YapMeshMessage, isFirst: Bool, isLast: Bool)
        /// Something that happened, in the middle.
        case event(YapMeshMessage, YapMeshEvent)
    }

    public let id: String
    public let content: Content

    /// Messages of one person within two minutes stand together.
    static let gap: TimeInterval = 120

    public static func rows(
        _ messages: [YapMeshMessage], firstNew: Data?, now: Date = Date(), calendar: Calendar = .current
    ) -> [YapMeshRow] {
        var rows: [YapMeshRow] = []
        func isTogether(_ a: YapMeshMessage?, _ b: YapMeshMessage?) -> Bool {
            guard let a, let b, a.isMine == b.isMine, a.author == b.author, b.id != firstNew else { return false }
            for one in [a, b] { if case .event = one.body { return false } }
            return abs(b.date.timeIntervalSince(a.date)) <= gap && calendar.isDate(a.date, inSameDayAs: b.date)
        }
        for (index, message) in messages.enumerated() {
            let before = index > 0 ? messages[index - 1] : nil, after = index + 1 < messages.count ? messages[index + 1] : nil
            if before.map({ !calendar.isDate($0.date, inSameDayAs: message.date) }) ?? true {
                rows.append(YapMeshRow(
                    id: "day-\(Int(calendar.startOfDay(for: message.date).timeIntervalSince1970))-\(message.id.hex)",
                    content: .day(YapMeshWords.day(message.date, now: now, calendar: calendar))))
            }
            if message.id == firstNew { rows.append(YapMeshRow(id: "new", content: .new)) }
            if case .event(let event) = message.body {
                rows.append(YapMeshRow(id: message.id.hex, content: .event(message, event)))
                continue
            }
            rows.append(YapMeshRow(
                id: message.id.hex, content: .message(message, isFirst: !isTogether(before, message), isLast: !isTogether(message, after))))
        }
        return rows
    }

    public static func id(of message: Data) -> String { message.hex }
}
