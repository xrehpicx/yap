import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Something that is about to go into a chat, as the one preview sheet shows it.
struct ChatDraft: Identifiable {
    let id = UUID()
    var outgoing: YapMeshOutgoing
    var image: NSImage?
    var lines: [YapMeshSpoken] = []
    /// A whole meeting, and where its sound is. Its file is made once it is known whether the sound goes too.
    var meeting: YapMeshMeeting?
    var sound: URL?

    var notice: String? { YapMeshShare.notice(lines) }
    var namesOthers: Bool { lines.contains { !$0.isMe && !$0.isUnnamed } }

    /// What was put on the disk for it. The original stays where it is.
    func discard() { if let url = outgoing.url { ChatMedia.discard(url) } }

    func finished(caption: String, expires: Date?, myName: String, givesNames: Bool, maySave: Bool = false) -> YapMeshOutgoing {
        var outgoing = outgoing
        outgoing.maySave = maySave
        if !lines.isEmpty { YapMeshShare.fill(&outgoing, with: lines, myName: myName, givesNames: givesNames) }
        outgoing.caption = String(caption.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000))
        outgoing.expires = expires
        return outgoing
    }
}

/// Makes a picture or a part of a recorded conversation ready for a chat, in memory. A picture is drawn again, so
/// where it was taken and with what does not go along.
enum ChatMedia {
    private static let longestEdge = 2_560

    /// Larger than any picture somebody sends. Nothing of a larger file is read.
    static let maxFile = 256 * 1_024 * 1_024
    private static let uncached = [kCGImageSourceShouldCache: false] as CFDictionary

    static func photo(_ data: Data, source: YapMeshAttachment.Attribution.Source = .library, takenAt: Date = Date()) -> ChatDraft? {
        guard data.count <= maxFile, let reader = CGImageSourceCreateWithData(data as CFData, uncached) else { return nil }
        return photo(reader, source, takenAt)
    }

    /// A file that was chosen or dropped. Read by ImageIO as far as it needs it, and never whole into memory first.
    static func photo(at url: URL) -> ChatDraft? {
        guard url.isFileURL else { return nil }
        let url = url.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              let size = values.fileSize, size <= maxFile, let reader = CGImageSourceCreateWithURL(url as CFURL, uncached) else { return nil }
        return photo(reader, .library, Date())
    }

    /// What was dropped on a chat: a file, as from the Finder, or the picture itself, as from a browser. `done` is
    /// told on the main thread, with nil when it is no picture, and never under the lock.
    static func take(
        _ items: [NSItemProvider], isLocked: @escaping @Sendable () -> Bool, done: @escaping @Sendable (ChatDraft?) -> Void
    ) -> Bool {
        guard !isLocked() else { return false }
        @Sendable func finish(_ make: () -> ChatDraft?) {
            guard !isLocked() else { return }
            let draft = make()
            // The lock may have come on while it was read: what was copied for it does not stay.
            DispatchQueue.main.async { isLocked() ? draft?.discard() : done(draft) }
        }
        if let item = items.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) {
            _ = item.loadObject(ofClass: URL.self) { url, _ in finish { url.flatMap { file(at: $0) } } }
            return true
        }
        guard let item = items.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) else { return false }
        item.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in finish { data.flatMap { photo($0) } } }
        return true
    }

    private static func photo(_ reader: CGImageSource, _ source: YapMeshAttachment.Attribution.Source, _ takenAt: Date) -> ChatDraft? {
        guard let image = scaled(reader, longestEdge), let file = jpeg(image, 0.85) else { return nil }
        var outgoing = YapMeshOutgoing(kind: .photo, file: file, mime: "image/jpeg", source: source, time: takenAt)
        (outgoing.width, outgoing.height) = (image.width, image.height)
        for (edge, quality) in [(320, 0.6), (256, 0.5), (200, 0.45), (140, 0.4), (90, 0.3)] {
            guard let small = scaled(reader, edge), let data = jpeg(small, quality), data.count <= YapMeshAttachment.maxThumbnail else { continue }
            outgoing.thumbnail = data
            break
        }
        return ChatDraft(outgoing: outgoing, image: NSImage(data: file))
    }

    static func picture(_ data: Data) -> NSImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { scaled($0, longestEdge) }.map { NSImage(cgImage: $0, size: .zero) }
    }

    private static func scaled(_ source: CGImageSource, _ edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary)
    }

    /// From the pixels alone.
    private static func jpeg(_ image: CGImage, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    // MARK: Files of any size

    /// What lies on the disk until it has gone. A clone, which takes no room of its own.
    private static var waiting: URL { FileManager.default.temporaryDirectory.appendingPathComponent("yap-chat-out", isDirectory: true) }

    static func waitingFolder() throws -> URL {
        try FileManager.default.createDirectory(at: waiting, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return waiting
    }

    static func discard(_ url: URL) {
        guard url.standardizedFileURL.path.hasPrefix(waiting.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func removeWaiting() { try? FileManager.default.removeItem(at: waiting) }

    static func file(at picked: URL) -> ChatDraft? {
        guard picked.isFileURL else { return nil }
        let url = picked.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]), values.isRegularFile == true,
              values.fileSize ?? 0 > 0 else { return nil }
        let type = values.contentType ?? .data
        if type.conforms(to: .image), let photo = photo(at: url) { return photo }
        guard let copy = try? waitingFolder().appendingPathComponent(UUID().uuidString + "." + url.pathExtension),
              (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return nil }
        let isFilm = type.conforms(to: .movie)
        var outgoing = YapMeshOutgoing(
            kind: isFilm ? .video : .file, file: Data(), mime: type.preferredMIMEType ?? "application/octet-stream", source: .library, time: Date())
        (outgoing.url, outgoing.name) = (copy, YapMeshWords.fileName(picked.lastPathComponent))
        var image: NSImage?
        if isFilm {
            let asset = AVURLAsset(url: copy), maker = AVAssetImageGenerator(asset: asset)
            maker.appliesPreferredTrackTransform = true
            maker.maximumSize = CGSize(width: 640, height: 640)
            let seconds = CMTimeGetSeconds(asset.duration)
            outgoing.duration = seconds.isFinite ? max(0, seconds) : 0
            if let frame = try? maker.copyCGImage(at: .zero, actualTime: nil), let data = jpeg(frame, 0.8), let small = photo(data) {
                (outgoing.width, outgoing.height, outgoing.thumbnail, image) = (frame.width, frame.height, small.outgoing.thumbnail, small.image)
            }
        }
        return ChatDraft(outgoing: outgoing, image: image)
    }

    // MARK: Meetings and moments

    /// All of a meeting, with the notes the person wrote.
    static func meeting(_ doc: MeetingTranscriptDocument, in folder: URL) -> ChatDraft? {
        guard !doc.isAmbient, let (lines, _, start) = spoken(doc) else { return nil }
        let notes = MeetingStore.loadNotes(in: folder), sound = folder.appendingPathComponent("audio.m4a")
        guard !lines.isEmpty || !notes.isEmpty else { return nil }
        let length = MeetingStorageTier.audioDurationSeconds(of: sound) ?? 0
        let meeting = YapMeshMeeting(
            title: doc.title, startedAt: start, duration: max(doc.metrics.durationSeconds, length), notes: notes,
            lines: lines.map { .init(speaker: $0.speaker, text: $0.text, time: $0.time, isMe: $0.isMe) },
            stretches: length > 0 ? [.init(start: start, offset: 0, duration: length)] : [])
        var outgoing = YapMeshOutgoing(kind: .meeting, file: Data(), mime: YapMeshMeeting.mime, source: .meeting, time: start)
        (outgoing.title, outgoing.duration) = (doc.title, meeting.duration)
        return ChatDraft(outgoing: outgoing, lines: lines, meeting: meeting, sound: length > 0 ? sound : nil)
    }

    /// Its file. Off the main thread: the sound may be long.
    static func finished(_ draft: ChatDraft, withSound: Bool, myName: String, givesNames: Bool) -> YapMeshOutgoing? {
        guard var meeting = draft.meeting else { return nil }
        if !givesNames {
            var others: [String: String] = [:]
            meeting.lines = meeting.lines.map { line in
                guard !line.isMe else { return line }
                let name = others[line.speaker.lowercased()] ?? "Speaker \(others.count + 2)"
                others[line.speaker.lowercased()] = name
                return .init(speaker: name, text: line.text, time: line.time, isMe: false)
            }
        }
        return try? meeting.named(myName).outgoing(audio: withSound ? draft.sound : nil, in: waitingFolder())
    }

    /// What was said, as it was kept. A turn that only says that somebody muted themselves is none.
    static func spoken(_ doc: MeetingTranscriptDocument) -> (lines: [YapMeshSpoken], segments: [MeetingSegment], start: Date)? {
        guard let start = ISO8601DateFormatter.yapParse(doc.createdAt) else { return nil }
        let segments = doc.segments.filter { $0.isPeerMutedRedaction != true && !$0.text.isEmpty }.sorted { $0.start < $1.start }
        let speakers = Dictionary(doc.speakers.map { ($0.id, $0) }) { a, _ in a }
        // Older moments count from when Yap was started, and not from their own beginning.
        let zero = doc.isAmbient && doc.ambientClockVersion == nil ? segments.first?.start ?? 0 : 0
        let lines = segments.map { segment -> YapMeshSpoken in
            let speaker = speakers[segment.speakerId], name = speaker?.displayName ?? segment.speakerLabel
            return YapMeshSpoken(
                speaker: name, text: segment.text, time: start.addingTimeInterval(segment.start - zero),
                isMe: speaker?.isYou ?? (name.lowercased() == "you"), isUnnamed: name.lowercased().hasPrefix("speaker"))
        }
        return (lines, segments, start)
    }

    /// From one line to another, with its sound when it is there. Off the main thread: the audio is decoded.
    static func clip(_ doc: MeetingTranscriptDocument, in folder: URL, from first: Int, to last: Int) -> ChatDraft? {
        guard let (lines, _, start) = spoken(doc) else { return nil }
        let samples = folder.appendingPathComponent("audio.m4a"), offset = doc.audioStartOffsetSeconds ?? 0
        let length = offset == 0 && !doc.isAmbient ? MeetingStorageTier.audioDurationSeconds(of: samples) ?? 0 : 0
        guard let clip = YapMeshShare.clip(
            lines, from: first, to: last, startedAt: start, stretches: length > 0 ? [.init(start: start, offset: 0, duration: length)] : [])
        else { return nil }
        let kind: YapMeshAttachment.Kind = doc.isAmbient ? .moment : .clip
        var outgoing = YapMeshOutgoing(kind: kind, file: Data(), mime: "", source: doc.isAmbient ? .ambient : .meeting, time: clip.lines[0].time)
        outgoing.duration = clip.end - clip.start
        (outgoing.title, outgoing.start, outgoing.end) = (doc.isAmbient ? "" : doc.title, clip.start, clip.end)
        if clip.duration > 0.5, let audio = try? audio(samples, from: clip.from, to: clip.to), let file = YapMeshVoiceCodec.encode(audio) {
            (outgoing.file, outgoing.mime, outgoing.waveform) = (file, YapMeshVoiceCodec.mime, YapMeshWaveform.make(audio))
            outgoing.duration = Double(audio.count) / YapMeshVoiceCodec.sampleRate
        }
        return ChatDraft(outgoing: outgoing, lines: clip.lines)
    }

    private static func audio(_ url: URL, from: TimeInterval, to: TimeInterval) throws -> [Float] {
        let all = try MeetingStorageTier.decodeAudioFileTo16kMono(at: url), rate = YapMeshVoiceCodec.sampleRate
        let start = min(all.count, Int(from * rate)), end = min(all.count, Int(to * rate))
        return start < end ? Array(all[start..<end]) : []
    }
}

private extension ISO8601DateFormatter {
    /// With parts of a second, and without.
    static func yapParse(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text)
    }
}
