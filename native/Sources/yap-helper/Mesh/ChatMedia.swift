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

    var notice: String? { YapMeshShare.notice(lines) }
    var namesOthers: Bool { lines.contains { !$0.isMe && !$0.isUnnamed } }

    func finished(caption: String, expires: Date?, myName: String, givesNames: Bool) -> YapMeshOutgoing {
        var outgoing = outgoing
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

    static func photo(_ data: Data, source: YapMeshAttachment.Attribution.Source = .library, takenAt: Date = Date()) -> ChatDraft? {
        guard let reader = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = scaled(reader, longestEdge), let file = jpeg(image, 0.85) else { return nil }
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

    // MARK: Meetings and moments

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
