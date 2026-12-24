import AppKit
import Foundation
import UniformTypeIdentifiers

/// Keeps a copy of what somebody sent in a chat: a photo in Ambient, a meeting in Meetings, a file wherever the person
/// says. The one place on the Mac that does, and only when the sender lets it be kept. The lock is asked before it
/// begins and before anything is kept.
@MainActor
struct MeshKeeper {
    enum Problem: Error { case notAllowed }

    let desk: MeshDesk
    var meetings: URL = MeetingStore.rootDirectory
    /// Takes a photo the way one from a paired iPhone is taken, with the Ambient Vault asked. Whether it was kept.
    var takePhoto: ((Data) async -> Bool)?

    static func mayKeep(_ message: YapMeshMessage) -> YapMeshMedia? {
        guard !message.isMine, case .media(let media) = message.body, media.attachment.maySave else { return nil }
        return media
    }

    // MARK: What was opened to be looked at

    nonisolated static var opened: URL { FileManager.default.temporaryDirectory.appendingPathComponent("yap-chat-open", isDirectory: true) }

    nonisolated static func place(_ name: String) throws -> URL {
        let folder = opened.appendingPathComponent(UUID().uuidString, isDirectory: true), clean = YapMeshWords.fileName(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder.appendingPathComponent(clean.isEmpty ? "File" : clean)
    }

    nonisolated static func remove(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard folder.standardizedFileURL.path.hasPrefix(opened.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    nonisolated static func removeAll() { try? FileManager.default.removeItem(at: opened) }

    // MARK: Keeping it

    func addToAmbient(_ message: YapMeshMessage, from name: String) async throws {
        guard let media = Self.mayKeep(message), media.attachment.kind == .photo, let takePhoto else { throw Problem.notAllowed }
        guard !desk.isLockedNow else { throw YapMesh.Failure.locked }
        let photo = try await desk.engine.file(of: message.id)
        guard !desk.isLockedNow else { throw YapMesh.Failure.locked }
        // Whose it is stays with it. The same photo twice is one.
        let words = ["From \(name)", media.caption].filter { !$0.isEmpty }.joined(separator: " · ")
        let body: [String: Any] = [
            "id": UUID(uuid: Self.uuid(message.id)).uuidString, "capturedAt": min(media.attachment.attribution.time, Date()).timeIntervalSince1970,
            "kind": "ambientPhoto", "caption": words, "mimeType": "image/jpeg", "imageBase64": photo.base64EncodedString()
        ]
        guard await takePhoto(try JSONSerialization.data(withJSONObject: body)) else { throw YapMesh.Failure.tooLarge }
    }

    private static func uuid(_ id: Data) -> uuid_t {
        var bytes = Array(id.prefix(16)) + Array(repeating: UInt8(0), count: max(0, 16 - id.count))
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        return (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])
    }

    private func folder(of meeting: YapMeshMeeting) -> URL { MeetingStore.sessionDirectory(id: meeting.id.uuidString.lowercased(), root: meetings) }

    /// Whether it is there, and whether its sound is. Nil while its words are not here.
    func saved(_ message: YapMeshMessage) async -> (id: String, isSaved: Bool, hasSound: Bool)? {
        guard !desk.isLockedNow, let data = try? await desk.engine.head(of: message.id), let meeting = try? YapMeshMeeting(head: data) else { return nil }
        let folder = folder(of: meeting)
        return (
            meeting.id.uuidString.lowercased(), FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.json").path),
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.m4a").path))
    }

    /// The notes and the words, and the sound when all of it is here. The id it has in Meetings.
    @discardableResult
    func saveMeeting(_ message: YapMeshMessage, from name: String) async throws -> String {
        guard let media = Self.mayKeep(message), media.attachment.kind == .meeting else { throw Problem.notAllowed }
        guard !desk.isLockedNow else { throw YapMesh.Failure.locked }
        let meeting = try YapMeshMeeting(head: await desk.engine.head(of: message.id)), folder = folder(of: meeting)
        var sound: URL?
        defer { if let sound { Self.remove(sound) } }
        if meeting.hasAudio, media.standing == .here {
            let whole = try Self.place("meeting"), heard = try Self.place("audio.m4a")
            sound = heard
            defer { Self.remove(whole) }
            try await desk.engine.open(message.id, into: whole)
            try await Task.detached(priority: .userInitiated) { try YapMeshMeeting.audio(from: whole, to: heard) }.value
        }
        guard !desk.isLockedNow else { throw YapMesh.Failure.locked }
        let known = MeetingStore.loadTranscript(in: folder)
        // Nobody else's meeting takes the place of one of this person's own.
        guard known == nil || known?.sharedBy != nil else { throw Problem.notAllowed }
        if known == nil {
            _ = try SessionFolder.create(at: folder)
            do {
                try MeetingStore.saveTranscript(Self.document(meeting, sharedBy: name), in: folder)
                MeetingStore.saveNotes(meeting.notes, in: folder)
            } catch {
                MeetingStore.discardSessionDirectory(folder)
                throw error
            }
        }
        let audio = folder.appendingPathComponent("audio.m4a")
        if let sound, !FileManager.default.fileExists(atPath: audio.path) {
            try FileManager.default.moveItem(at: sound, to: audio)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: audio.path)
        }
        return meeting.id.uuidString.lowercased()
    }

    nonisolated static func document(_ meeting: YapMeshMeeting, sharedBy: String) -> MeetingTranscriptDocument {
        let iso = ISO8601DateFormatter(), end = meeting.startedAt.addingTimeInterval(meeting.duration)
        var speakers: [String: MeetingSpeaker] = [:], order: [String] = []
        let segments = meeting.lines.enumerated().map { index, line -> MeetingSegment in
            let id = speakers[line.speaker]?.id ?? "speaker-\(order.count + 1)", words = line.text.split(whereSeparator: \.isWhitespace).count
            let start = max(0, line.time.timeIntervalSince(meeting.startedAt))
            let next = index + 1 < meeting.lines.count ? meeting.lines[index + 1].time.timeIntervalSince(meeting.startedAt) : meeting.duration
            // No longer than it takes to say it.
            let stop = max(start + 0.5, min(max(next, start), start + Double(words) * 0.6 + 1))
            if speakers[line.speaker] == nil { order.append(line.speaker) }
            // Nobody in it is this Mac's person: they were not there.
            var speaker = speakers[line.speaker] ?? MeetingSpeaker(id: id, displayName: line.speaker)
            speaker.totalSpeakingSeconds += stop - start
            speaker.turnCount += 1
            speaker.wordCount += words
            speakers[line.speaker] = speaker
            return MeetingSegment(speakerId: id, speakerLabel: line.speaker, start: start, end: stop, text: line.text)
        }
        var doc = MeetingTranscriptDocument(
            id: meeting.id.uuidString.lowercased(), title: meeting.title.isEmpty ? "Meeting" : meeting.title, createdAt: iso.string(from: meeting.startedAt),
            endedAt: iso.string(from: end), captureMode: .singleMic, languageMode: .auto, speakers: order.compactMap { speakers[$0] }, segments: segments)
        doc.metrics.durationSeconds = meeting.duration
        doc.metrics.wordCount = speakers.values.reduce(0) { $0 + $1.wordCount }
        doc.titleSource = .user
        doc.sharedBy = sharedBy
        return doc
    }

    /// A copy wherever the person says. The panel is closed by the lock like any other.
    func download(_ message: YapMeshMessage, in window: NSWindow?) async throws {
        guard let media = Self.mayKeep(message) else { throw Problem.notAllowed }
        guard !desk.isLockedNow else { throw YapMesh.Failure.locked }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = media.attachment.name.isEmpty
            ? media.attachment.kind == .photo ? "Photo.jpg" : media.attachment.kind == .video ? "Video.mov" : "File" : media.attachment.name
        let watch = desk.$isLocked.dropFirst().sink { if $0 { panel.cancel(nil) } }
        defer { watch.cancel() }
        let answer: NSApplication.ModalResponse
        if let window { answer = await panel.beginSheetModal(for: window) } else { answer = await panel.begin() }
        guard answer == .OK, let url = panel.url, !desk.isLockedNow else { return }
        // They were asked about replacing it by the panel.
        let ready = try Self.place(url.lastPathComponent)
        defer { Self.remove(ready) }
        try await desk.engine.open(message.id, into: ready)
        guard !desk.isLockedNow else { throw YapMesh.Failure.locked }
        if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: ready) } else {
            try FileManager.default.moveItem(at: ready, to: url)
        }
    }
}
