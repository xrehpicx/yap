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
    /// A whole meeting, and where its sound is. What goes is made of it once it is known whether the sound goes too.
    var meeting: YapMeshMeeting?
    var sound: URL?

    var notice: String? { YapMeshShare.notice(lines) }
    /// Somebody else is known by name: whether they are named to whoever gets it is for the sender to say.
    var namesOthers: Bool { lines.contains { !$0.isMe && !$0.isUnnamed } }

    /// What was put on the disk for it. The original stays where it is.
    func discard() { if let url = outgoing.url { YapChatMediaService.discard(url) } }
}

/// Makes a photo, a moment of Ambient or a part of a meeting ready for a chat, in memory. A photo is drawn again,
/// so where it was taken and with what does not go along.
@MainActor
final class YapChatMediaService {
    nonisolated private static let longestEdge = 2_560
    /// Larger than any picture somebody sends. Nothing of a larger one is read.
    nonisolated static let maxPicture = 256 * 1_024 * 1_024
    private unowned let app: YapAppModel
    private let isLocked: @Sendable () -> Bool
    private var turn = 0
    /// Of photos in chats, decoded. Emptied by the lock.
    private let pictures = NSCache<NSString, UIImage>()

    init(app: YapAppModel, isLocked: @escaping @Sendable () -> Bool) {
        self.app = app
        self.isLocked = isLocked
        pictures.totalCostLimit = 40 * 1_024 * 1_024
        // Left when Yap was ended with something on its way.
        Self.discardAll()
    }

    /// Privacy Lock: what is being made is dropped, and every picture.
    func letGo() {
        turn += 1
        pictures.removeAllObjects()
        // One that is being sent stops at the lock by itself, and has it open.
        Self.discardAll()
    }

    private var myName: String { app.yapper.snapshot.card?.name ?? "" }

    // MARK: What lies on the disk until it has gone

    nonisolated private static var waiting: URL { FileManager.default.temporaryDirectory.appendingPathComponent("yap-chat-out", isDirectory: true) }

    nonisolated static func folder() throws -> URL {
        try FileManager.default.createDirectory(
            at: waiting, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUnlessOpen, .posixPermissions: 0o700])
        return waiting
    }

    nonisolated private static func discardAll() {
        for url in (try? FileManager.default.contentsOfDirectory(at: waiting, includingPropertiesForKeys: nil)) ?? [] { discard(url) }
    }

    /// A copy to send from, closed whenever this iPhone is locked: one from elsewhere brings its own protection along, or
    /// none. On the same disk it is a clone, and takes no room.
    nonisolated private static func stage(_ original: URL) -> URL? {
        guard let copy = try? folder().appendingPathComponent("\(UUID().uuidString).\(original.pathExtension)") else { return nil }
        do {
            try FileManager.default.copyItem(at: original, to: copy)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: copy.path)
            return copy
        } catch {
            discard(copy)
            return nil
        }
    }

    /// Only what is in that folder, whatever it was given.
    nonisolated static func discard(_ url: URL) {
        guard url.standardizedFileURL.path.hasPrefix(waiting.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// A clip Yap has taken. It goes as it is, however long.
    func draft(clip moment: YapVisualMoment) async -> YapChatDraft? {
        let turn = turn
        guard !isLocked(), !moment.isLocked, let video = moment.video, let staged = YapSharedStore.shared.stageVisualMoment(moment) else { return nil }
        let poster = await YapVisualImageLoader.shared.image(filename: moment.imageFilename, maxPixel: 640, look: moment.look)
        let url: URL? = await Task.detached(priority: .userInitiated) { Self.stage(staged.url) }.value
        guard let url else { return nil }
        guard self.turn == turn, !isLocked() else {
            Self.discard(url)
            return nil
        }
        var outgoing = YapMeshOutgoing(kind: .video, file: Data(), mime: "video/quicktime", source: .camera, time: moment.capturedAt)
        outgoing.url = url
        (outgoing.width, outgoing.height, outgoing.duration) = (video.pixelWidth, video.pixelHeight, video.durationSeconds)
        outgoing.thumbnail = poster?.jpegData(compressionQuality: 0.8).flatMap { Self.photo($0)?.thumbnail } ?? Data()
        return YapChatDraft(outgoing: outgoing, image: poster)
    }

    /// Anything from Files, of any size. A picture goes as a photo, and so without where it was taken.
    func draft(file picked: URL) async -> YapChatDraft? {
        let turn = turn
        guard !isLocked() else { return nil }
        let isOpen = picked.startAccessingSecurityScopedResource()
        defer { if isOpen { picked.stopAccessingSecurityScopedResource() } }
        let type = UTType(filenameExtension: picked.pathExtension) ?? .data
        if type.conforms(to: .image) { return await draft(source: .library, takenAt: Date()) { Self.photo(at: picked) } }
        let made = await Task.detached(priority: .userInitiated) { () -> (URL, TimeInterval, CGSize, Data)? in
            guard let copy = Self.stage(picked) else { return nil }
            guard type.conforms(to: .movie) else { return (copy, 0, .zero, Data()) }
            let asset = AVURLAsset(url: copy), maker = AVAssetImageGenerator(asset: asset)
            maker.appliesPreferredTrackTransform = true
            maker.maximumSize = CGSize(width: 640, height: 640)
            let seconds = (try? await asset.load(.duration).seconds) ?? 0
            let image = try? await maker.image(at: .zero).image
            let data = image.flatMap { Self.jpeg($0, 0.8) }.flatMap { Self.photo($0)?.thumbnail } ?? Data()
            return (copy, seconds.isFinite ? seconds : 0, CGSize(width: image?.width ?? 0, height: image?.height ?? 0), data)
        }.value
        guard let (url, seconds, size, thumbnail) = made else { return nil }
        guard self.turn == turn, !isLocked() else {
            Self.discard(url)
            return nil
        }
        var outgoing = YapMeshOutgoing(
            kind: type.conforms(to: .movie) ? .video : .file, file: Data(), mime: type.preferredMIMEType ?? "application/octet-stream",
            source: .library, time: Date())
        (outgoing.url, outgoing.name, outgoing.duration, outgoing.thumbnail) = (url, YapMeshWords.fileName(picked.lastPathComponent), seconds, thumbnail)
        (outgoing.width, outgoing.height) = (Int(size.width), Int(size.height))
        return YapChatDraft(outgoing: outgoing, image: UIImage(data: thumbnail))
    }

    /// All of a meeting. Its notes are what the person wrote, and what Yap made out of it where they wrote nothing.
    func draft(meeting entry: YapMeetingLibraryEntry) async -> YapChatDraft? {
        let lines = spoken(entry.turns)
        guard !isLocked(), !entry.isLocked, !entry.isRecording, !lines.isEmpty || !entry.notes.isEmpty else { return nil }
        let stored = entry.session.flatMap { YapMeetingAudioRecorder.stored(for: $0.id) }
        let notes = entry.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let meeting = YapMeshMeeting(
            title: entry.title, startedAt: entry.startedAt, duration: entry.durationSeconds, notes: notes.isEmpty ? entry.shareableBrief : notes,
            lines: lines.map { .init(speaker: $0.speaker, text: $0.text, time: $0.time, isMe: $0.isMe) },
            stretches: stored?.timeline.segments.map { .init(start: $0.startedAt, offset: $0.audioOffset, duration: $0.duration) } ?? [])
        var outgoing = YapMeshOutgoing(kind: .meeting, file: Data(), mime: YapMeshMeeting.mime, source: .meeting, time: entry.startedAt)
        (outgoing.title, outgoing.duration) = (entry.title, entry.durationSeconds)
        return YapChatDraft(outgoing: outgoing, lines: lines, meeting: meeting, sound: stored?.url)
    }

    /// What goes of a meeting, once it is known whether its sound goes too and whether others are named.
    func finished(meeting draft: YapChatDraft, withSound: Bool, givesNames: Bool) async -> YapChatDraft? {
        let turn = turn, myName = myName
        guard var meeting = draft.meeting, !isLocked() else { return nil }
        if !givesNames {
            var others: [String: String] = [:]
            meeting.lines = meeting.lines.map { line in
                guard !line.isMe else { return line }
                let name = others[line.speaker.lowercased()] ?? "Speaker \(others.count + 2)"
                others[line.speaker.lowercased()] = name
                return .init(speaker: name, text: line.text, time: line.time, isMe: false)
            }
        }
        let ready = meeting.named(myName), sound = withSound ? draft.sound : nil
        let outgoing = await Task.detached(priority: .userInitiated) { try? ready.outgoing(audio: sound, in: Self.folder()) }.value
        guard let outgoing else { return nil }
        var finished = draft
        finished.outgoing = outgoing
        guard self.turn == turn, !isLocked() else {
            finished.discard()
            return nil
        }
        return finished
    }

    // MARK: Pictures

    struct Photo: Sendable {
        let file, thumbnail: Data
        let width, height: Int
    }

    nonisolated static func photo(_ data: Data) -> Photo? {
        guard data.count <= maxPicture else { return nil }
        return CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap(photo)
    }

    /// Read by ImageIO as far as it needs it, and never whole into memory first.
    nonisolated static func photo(at url: URL) -> Photo? {
        let url = url.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              let size = values.fileSize, size <= maxPicture else { return nil }
        return CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap(photo)
    }

    nonisolated private static func photo(_ source: CGImageSource) -> Photo? {
        guard let image = scaled(source, longestEdge), let file = jpeg(image, 0.85) else { return nil }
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
        await draft(source: source, takenAt: takenAt) { Self.photo(data) }
    }

    private func draft(
        source: YapMeshAttachment.Attribution.Source, takenAt: Date, _ read: @escaping @Sendable () -> Photo?
    ) async -> YapChatDraft? {
        let turn = turn
        guard !isLocked(), let photo = await Task.detached(priority: .userInitiated, operation: read).value,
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
