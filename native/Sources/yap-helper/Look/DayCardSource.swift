import CoreGraphics
import Foundation

/// What of a day may be on a card on this Mac (`YapDayCards`). A sealed moment is left out with all that is in
/// it, also while it is unlocked to be read: a card is made to leave. What was not to be recorded is not
/// there to begin with: Privacy Mute, Ghost Mode and Forget take it out of the day itself.
struct DayCardSource: Sendable {
    /// A photo from a paired iPhone, or a picture attached on this Mac.
    struct Picture: Equatable, Sendable {
        var id: String
        var capturedAt: Date
        var file: URL
        var look: YapLookRecipe?
        var isDocument: Bool
        var caption: String?

        init(_ photo: AmbientSyncedPhoto) {
            id = photo.id
            capturedAt = photo.capturedAt
            file = photo.imageURL
            look = photo.drawnLook()
            isDocument = photo.look?.isDocument ?? YapLookBypass.isDocument(kind: photo.kind.rawValue, hasText: !photo.ocrLines.isEmpty)
            caption = photo.caption
        }

        /// Nil for anything that is no picture.
        init?(_ attachment: AmbientLocalAttachment) {
            guard attachment.media == .image else { return nil }
            id = attachment.id
            capturedAt = attachment.capturedAt
            file = attachment.fileURL
            isDocument = attachment.source == .screenGrab || attachment.source == .slide
        }

        /// Locked by itself, as its folder has it now.
        var isLocked: Bool { MediaMomentFiles(id: id, media: file).isLocked }

        /// The picture in its look, off the main thread. Nil when it is locked by itself, before it is
        /// read or by the time it was: what its file has then is a placeholder, and no picture of the day.
        func read(maxPixels: Int) -> CGImage? {
            guard !isLocked, let photo = MediaImages.read(file).flatMap({ MediaImages.decode($0, maxPixels: maxPixels) }) else { return nil }
            let drawn = YapLookRenderer.image(photo, in: look)
            return isLocked ? nil : drawn
        }
    }

    private struct Talk: Sendable {
        var id: String
        var start: Date
        var end: Date
        var mood: String?
    }

    private struct Mark: Sendable {
        var at: Date
        var note: String?
        var quote: String?
        var speaker: String?
    }

    let day: Date
    private(set) var pictures: [Picture] = []
    private var talks: [Talk] = []
    private var meetings: [Talk] = []
    private var marks: [Mark] = []
    private var docs: [String: MeetingTranscriptDocument] = [:]

    /// - Parameters:
    ///   - sealing: moments that are being locked right now.
    init(
        day: Date, items: [AmbientTimelineItem], photos: [String: [AmbientSyncedPhoto]] = [:],
        attachments: [String: [AmbientLocalAttachment]] = [:], quotes: [String: [MeetingMoment]] = [:],
        docs: [String: MeetingTranscriptDocument] = [:], sealing: Set<String> = []
    ) {
        self.day = day
        for item in items {
            switch item {
            case .moment(let moment):
                guard !moment.record.isEncrypted, !sealing.contains(moment.id) else { continue }
                pictures += (photos[moment.id] ?? []).map(Picture.init) + (attachments[moment.id] ?? []).compactMap(Picture.init)
                let doc = docs[moment.id]
                self.docs[moment.id] = doc
                let mood = doc.map { AmbientTimelineStore.dominantExpressiveMood(in: $0.segments) ?? .neutral }
                talks.append(Talk(id: moment.id, start: moment.start, end: moment.end, mood: mood?.rawValue))
                marks += (quotes[moment.id] ?? []).map {
                    Mark(
                        at: moment.start.addingTimeInterval($0.timestampSeconds), note: $0.userNote, quote: $0.sourceQuote,
                        speaker: $0.speakerNames.count == 1 ? $0.speakerNames.first : nil)
                }
            case .meeting(let record):
                guard !record.isEncrypted else { continue }
                let span = AmbientTimelineStore.meetingSpan(of: record)
                meetings.append(Talk(id: record.id, start: span.lowerBound, end: span.upperBound))
            case .photo(let photo):
                pictures.append(Picture(photo))
            case .attachment(let attachment):
                if let picture = Picture(attachment) { pictures.append(picture) }
            case .cue, .quiet:
                break
            }
        }
        // One that is locked by itself is not counted either, and nothing says when it was taken.
        pictures.removeAll(where: \.isLocked)
        pictures.sort { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
        marks.sort { $0.at < $1.at }
    }

    var isEmpty: Bool { pictures.isEmpty && talks.isEmpty && meetings.isEmpty }
    /// The sessions it has something of.
    var sessionIDs: Set<String> { Set((talks + meetings).map(\.id)) }

    /// Two with the same key have the same chord.
    var key: String {
        let spans = (talks + meetings).map { "\($0.id):\(Int($0.end.timeIntervalSince1970)):\($0.mood ?? "")" }
        return "\(Int(day.timeIntervalSince1970))|\(picked.map { "\($0.id)\($0.look?.drawingKey ?? "")" })|\(spans)|\(pictures.count)"
    }

    /// The ones that go on the page, oldest first.
    var picked: [Picture] {
        let ids = Set(YapDaySheet.pick(pictures.map { YapCardPhoto(id: $0.id, at: $0.capturedAt, isDocument: $0.isDocument) }).map(\.id))
        return pictures.filter { ids.contains($0.id) }
    }

    var events: [YapDayChord.Event] {
        (talks + meetings).map { YapDayChord.Event(start: $0.start, end: $0.end, mood: $0.mood) }
            + pictures.map { YapDayChord.Event(start: $0.capturedAt, end: $0.capturedAt) }
    }

    /// What was said, as far as it is loaded. A line that was marked is there with or without the rest.
    private var lines: [YapCardLine] {
        var lines: [YapCardLine] = []
        for talk in talks {
            guard let doc = docs[talk.id] else { continue }
            let you = Set(doc.speakers.filter(\.isYou).map(\.id))
            lines += doc.segments.map { segment in
                YapCardLine(
                    id: "\(talk.id)-\(segment.id)", text: segment.text,
                    speaker: you.contains(segment.speakerId) || segment.speakerId == "YOU" ? nil : doc.resolvedLabel(for: segment.speakerId),
                    at: talk.start.addingTimeInterval(segment.start))
            }
        }
        for (place, mark) in marks.enumerated() where YapDaySheet.line(at: mark.at, in: lines) == nil {
            if let quote = mark.quote { lines.append(YapCardLine(id: "mark-\(place)", text: quote, speaker: mark.speaker, at: mark.at)) }
        }
        return lines
    }

    var hasWords: Bool { !marks.isEmpty }

    /// - Parameter hasQuote: the user has what was said on the page: the quote, and the words at the marks.
    func sheet(chord: YapDayChord?, hasQuote: Bool, calendar: Calendar = .current, locale: Locale = .current) -> YapDaySheet {
        let lines = hasQuote ? lines : []
        var seen = Set<String>()
        let said = hasQuote ? marks.compactMap { mark -> YapDaySheet.Mark? in
            let time = YapCardDate(mark.at, hasTime: true, calendar: calendar, locale: locale).time ?? ""
            return YapDaySheet.Mark(time: time, text: mark.note) ?? YapDaySheet.Mark(time: time, text: YapDaySheet.line(at: mark.at, in: lines)?.text)
        }.filter { seen.insert($0.text).inserted } : []
        return YapDaySheet(
            date: YapCardDate(day, hasTime: false, calendar: calendar, locale: locale),
            quote: YapDaySheet.keyQuote(from: lines, marks: marks.map(\.at)), marks: said, chord: chord, momentCount: talks.count,
            markCount: marks.count, meetingCount: meetings.count, photoCount: pictures.count)
    }

    /// The day's chord, from thumbnails. Nil when `isAllowed` says no before the end.
    func chord(previews: [String: YapCardImage] = [:], calendar: Calendar = .current, isAllowed: () -> Bool) -> YapDayChord? {
        var samples: [[UInt8]] = []
        for picture in picked {
            guard isAllowed() else { return nil }
            // Locked since the day was read: not from a preview either.
            guard !picture.isLocked else { continue }
            if let photo = previews[picture.id]?.image ?? picture.read(maxPixels: 160) { samples.append(YapCardRenderer.samples(photo)) }
        }
        return isAllowed() ? YapDayChord(samples: samples, events: events, on: day, calendar: calendar) : nil
    }
}

/// A picture on its way between threads. Nobody draws into it.
struct YapCardImage: @unchecked Sendable {
    let image: CGImage
}

/// Cards on their way to another app, which needs a file. In a folder only this user can open, and gone
/// with the window they were made in, or with the first lock.
enum DayCardStaging {
    private static let prefix = "yap-cards-"
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())", isDirectory: true)
    }

    static func stage(_ files: [Data], name: String, ext: String) -> [URL]? {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard !files.isEmpty, PrivateDirectory.secure(root, create: true), PrivateDirectory.secure(folder, create: true) else { return nil }
        var urls: [URL] = []
        for (place, data) in files.enumerated() {
            let url = folder.appendingPathComponent(files.count > 1 ? "\(name)-\(place + 1).\(ext)" : "\(name).\(ext)", isDirectory: false)
            guard PhoneSyncMediaFiles.write(data, to: url) else {
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
            urls.append(url)
        }
        return urls
    }

    static func removeAll() { try? FileManager.default.removeItem(at: root) }

    /// What a Yap that is not running any more left.
    static func removeLeftovers() {
        let folder = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = pid_t(name.dropFirst(prefix.count)), pid > 0, pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name, isDirectory: true))
        }
    }
}
