import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import YapCore
import YapMesh

/// Something that is about to go into a chat, as the one preview sheet shows it.
struct YapChatDraft: Identifiable {
    let id = UUID()
    var outgoing: YapMeshOutgoing
    var image: UIImage?
    /// Whose words are in it.
    var lines: [YapMeshSpoken] = []

    var notice: String? { YapMeshShare.notice(lines) }
    /// Somebody else is known by name: whether they are named to whoever gets it is for the sender to say.
    var namesOthers: Bool { lines.contains { !$0.isMe && !$0.isUnnamed } }
}

/// Makes a photo, a moment of Ambient or a part of a meeting ready for a chat, in memory. A photo is drawn again,
/// so where it was taken and with what does not go along.
@MainActor
final class YapChatMediaService {
    nonisolated private static let longestEdge = 2_560
    private unowned let app: YapAppModel
    private let isLocked: @Sendable () -> Bool
    private var turn = 0
    /// Of photos in chats, decoded. Emptied by the lock.
    private let pictures = NSCache<NSString, UIImage>()

    init(app: YapAppModel, isLocked: @escaping @Sendable () -> Bool) {
        self.app = app
        self.isLocked = isLocked
        pictures.totalCostLimit = 40 * 1_024 * 1_024
    }

    /// Privacy Lock: what is being made is dropped, and every picture.
    func letGo() {
        turn += 1
        pictures.removeAllObjects()
    }

    private var myName: String { app.yapper.snapshot.card?.name ?? "" }

    // MARK: Pictures

    struct Photo: Sendable {
        let file, thumbnail: Data
        let width, height: Int
    }

    nonisolated static func photo(_ data: Data) -> Photo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = scaled(source, longestEdge), let file = jpeg(image, 0.85) else { return nil }
        return Photo(file: file, thumbnail: thumbnail(source) ?? Data(), width: image.width, height: image.height)
    }

    /// The largest that fits into the message.
    nonisolated private static func thumbnail(_ source: CGImageSource) -> Data? {
        for (edge, quality) in [(320, 0.6), (256, 0.5), (200, 0.45), (140, 0.4), (90, 0.3)] {
            if let image = scaled(source, edge), let data = jpeg(image, quality), data.count <= YapMeshAttachment.maxThumbnail { return data }
        }
        return nil
    }

    nonisolated private static func scaled(_ source: CGImageSource, _ edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary)
    }

    /// From the pixels alone.
    nonisolated private static func jpeg(_ image: CGImage, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    func draft(photo data: Data, source: YapMeshAttachment.Attribution.Source, takenAt: Date) async -> YapChatDraft? {
        let turn = turn
        guard !isLocked(), let photo = await Task.detached(priority: .userInitiated, operation: { Self.photo(data) }).value,
              self.turn == turn, !isLocked() else { return nil }
        var outgoing = YapMeshOutgoing(kind: .photo, file: photo.file, mime: "image/jpeg", source: source, time: takenAt)
        (outgoing.width, outgoing.height, outgoing.thumbnail) = (photo.width, photo.height, photo.thumbnail)
        return YapChatDraft(outgoing: outgoing, image: UIImage(data: photo.file))
    }

    /// The photo behind a message, opened in memory. Nil when it is not here.
    func picture(_ message: YapMeshMessage, engine: YapMeshEngine) async -> UIImage? {
        let key = message.id.base64EncodedString() as NSString, turn = turn
        guard !isLocked() else { return nil }
        if let ready = pictures.object(forKey: key) { return ready }
        guard let data = try? await engine.file(of: message.id) else { return nil }
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = Self.scaled(source, Self.longestEdge) else { return nil }
            return UIImage(cgImage: image)
        }.value
        guard let image, self.turn == turn, !isLocked() else { return nil }
        pictures.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale) * 4)
        return image
    }

    // MARK: Moments and meetings

    private func spoken(_ turns: [YapTranscriptTurn]) -> [YapMeshSpoken] {
        turns.map {
            YapMeshSpoken(
                speaker: $0.speaker, text: $0.text, time: $0.timestamp, isMe: YapSpeakerPalette.isYou($0.speaker),
                isUnnamed: YapSpeakerLabel.isGenerated($0.speaker))
        }
    }

    /// A moment as it is in the timeline. Without sound: Ambient keeps none on an iPhone.
    func draft(moment episode: YapAmbientEpisode) async -> YapChatDraft? {
        let lines = spoken(episode.turns)
        guard !isLocked(), let outgoing = YapMeshShare.moment(lines, end: episode.end) else { return nil }
        return finished(YapChatDraft(outgoing: outgoing, lines: lines), givesNames: false)
    }

    /// A photo Yap has taken. One that is locked stays where it is.
    func draft(visual moment: YapVisualMoment) async -> YapChatDraft? {
        guard !isLocked(), !moment.isLocked, !moment.isVideo,
              let image = await YapVisualImageLoader.shared.image(filename: moment.imageFilename, maxPixel: Self.longestEdge, look: moment.look),
              let data = image.jpegData(compressionQuality: 0.95) else { return nil }
        return await draft(photo: data, source: .camera, takenAt: moment.capturedAt)
    }

    /// From one line of a meeting to another, with its sound when that was kept.
    func draft(meeting entry: YapMeetingLibraryEntry, from first: UUID, to last: UUID) async -> YapChatDraft? {
        let turn = turn, lines = spoken(entry.turns)
        guard !isLocked(), !entry.isRecording, let from = entry.turns.firstIndex(where: { $0.id == first }),
              let to = entry.turns.firstIndex(where: { $0.id == last }) else { return nil }
        let stored = entry.session.flatMap { YapMeetingAudioRecorder.stored(for: $0.id) }
        guard let clip = YapMeshShare.clip(
            lines, from: min(from, to), to: max(from, to), startedAt: entry.startedAt,
            stretches: stored?.timeline.segments.map { .init(start: $0.startedAt, offset: $0.audioOffset, duration: $0.duration) } ?? [])
        else { return nil }
        var audio: (file: Data, waveform: [UInt8])?
        if let url = stored?.url, clip.duration > 0.5 {
            audio = await Task.detached(priority: .userInitiated) { Self.audio(url, from: clip.from, to: clip.to) }.value
        }
        guard self.turn == turn, !isLocked() else { return nil }
        var outgoing = YapMeshOutgoing(
            kind: .clip, file: audio?.file ?? Data(), mime: audio == nil ? "" : YapMeshVoiceCodec.mime, source: .meeting,
            time: clip.lines.first?.time ?? entry.startedAt)
        outgoing.duration = audio == nil ? clip.end - clip.start : clip.duration
        outgoing.waveform = audio?.waveform ?? []
        (outgoing.title, outgoing.start, outgoing.end) = (entry.title, clip.start, clip.end)
        return finished(YapChatDraft(outgoing: outgoing, lines: clip.lines), givesNames: false)
    }

    /// With the names of others, or without.
    func finished(_ draft: YapChatDraft, givesNames: Bool) -> YapChatDraft {
        var draft = draft
        YapMeshShare.fill(&draft.outgoing, with: draft.lines, myName: myName, givesNames: givesNames)
        return draft
    }

    nonisolated private static func audio(_ url: URL, from: TimeInterval, to: TimeInterval) -> (file: Data, waveform: [UInt8])? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate == YapMeshVoiceCodec.sampleRate else { return nil }
        let rate = file.processingFormat.sampleRate, start = AVAudioFramePosition(from * rate)
        let count = min(AVAudioFramePosition(to * rate), file.length) - start
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        file.framePosition = start
        guard (try? file.read(into: buffer, frameCount: AVAudioFrameCount(count))) != nil, let channel = buffer.floatChannelData?[0] else { return nil }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return YapMeshVoiceCodec.encode(samples).map { ($0, YapMeshWaveform.make(samples)) }
    }
}
