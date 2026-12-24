import AVFoundation
import Foundation
import UIKit
import YapCore
import YapMesh

/// Files of chats that were opened to be looked at, each in a folder of its own. All of them go with Privacy Lock,
/// and when Yap is started again.
@MainActor
final class YapChatOpenedFiles {
    nonisolated private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("yap-chat-open", isDirectory: true) }

    init() { removeAll() }

    func place(for message: Data, name: String) throws -> URL {
        let folder = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUnlessOpen, .posixPermissions: 0o700])
        let clean = YapMeshWords.fileName(name)
        return folder.appendingPathComponent(clean.isEmpty ? "File" : clean)
    }

    func remove(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard folder.standardizedFileURL.path.hasPrefix(Self.folder.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    func removeAll() { try? FileManager.default.removeItem(at: Self.folder) }
}

/// Keeps a copy of what somebody sent: a photo or a clip in Ambient, a meeting in Meetings. The one place that does,
/// and only when they let it be kept. Asked of Privacy Lock before it begins and before anything is kept.
@MainActor
struct YapChatKeeper {
    let app: YapAppModel
    let chats: YapChatsModel

    enum Problem: Error { case notAllowed }

    private var isLocked: Bool { app.yapperLock.isLocked || app.settings.privacyLockEnabled }

    static func mayKeep(_ message: YapMeshMessage) -> YapMeshMedia? {
        guard !message.isMine, case .media(let media) = message.body, media.attachment.maySave else { return nil }
        return media
    }

    private func open(_ message: YapMeshMessage, _ name: String) async throws -> URL {
        let url = try chats.opened.place(for: message.id, name: name)
        do { try await chats.engine.open(message.id, into: url) } catch {
            chats.opened.remove(url)
            throw error
        }
        return url
    }

    /// A copy of it is in Ambient already: from somebody else, and taken at that very moment.
    static func isInAmbient(_ media: YapMeshMedia, _ moments: [YapVisualMoment]) -> Bool {
        let taken = media.attachment.attribution.time
        return moments.contains { $0.sharedBy != nil && $0.isVideo == (media.attachment.kind == .video) && abs($0.capturedAt.timeIntervalSince(taken)) < 0.002 }
    }

    /// - Parameter name: who sent it, as the contacts know them. It stays with the photo.
    func addToAmbient(_ message: YapMeshMessage, from name: String) async throws {
        guard let media = Self.mayKeep(message) else { throw Problem.notAllowed }
        guard !isLocked, let permit = YapVisualCaptureService.shared.lookPermit() else { throw YapMesh.Failure.locked }
        guard !Self.isInAmbient(media, YapVisualCaptureService.shared.moments) else { return }
        let taken = media.attachment.attribution.time
        let kept: YapVisualMoment?
        switch media.attachment.kind {
        case .photo:
            let data = try await chats.engine.file(of: message.id)
            guard !isLocked else { throw YapMesh.Failure.locked }
            kept = await YapVisualCaptureService.shared.capture(
                photoData: data, kind: .ambientPhoto, capturedAt: taken, look: .unattested, isFromLibrary: true, sharedBy: name)
        case .video:
            let url = try await open(message, "clip.mov")
            defer { chats.opened.remove(url) }
            let hasSound = (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty) == false
            // It takes the file with it.
            kept = await YapVisualCaptureService.shared.capture(
                clip: YapRecordedClip(url: url, startedAt: taken, hasAudio: hasSound), kind: .ambientPhoto, look: .unattested, sharedBy: name,
                permit: permit)
        default: throw Problem.notAllowed
        }
        guard kept != nil else { throw isLocked ? YapMesh.Failure.locked : YapMesh.Failure.gone }
    }

    /// The notes and the words, and the sound when all of it is here.
    func saveMeeting(_ message: YapMeshMessage, from name: String) async throws {
        guard let media = Self.mayKeep(message), media.attachment.kind == .meeting else { throw Problem.notAllowed }
        guard !isLocked else { throw YapMesh.Failure.locked }
        let meeting = try YapMeshMeeting(head: await chats.engine.head(of: message.id)), id = meeting.id
        let turns = meeting.lines.map {
            YapTranscriptTurn(speaker: $0.speaker, text: $0.text, timestamp: $0.time, source: .meeting, sessionId: id)
        }
        guard !isLocked else { throw YapMesh.Failure.locked }
        try YapEditorialLibraryModel.keptMeetings.save(turns, for: id)
        if meeting.hasAudio, media.standing == .here { try await keepSound(of: meeting, message) }
        guard !isLocked else {
            YapEditorialLibraryModel.keptMeetings.remove(id)
            YapMeetingAudioRecorder.shared.remove(meeting: id)
            throw YapMesh.Failure.locked
        }
        app.keep(shared: YapMeetingSession(
            id: id, title: meeting.title.isEmpty ? "Meeting" : meeting.title, startedAt: meeting.startedAt,
            endedAt: meeting.startedAt.addingTimeInterval(meeting.duration), isActive: false, participants: meeting.speakers, notes: meeting.notes,
            titleOrigin: .user, sharedBy: name))
    }

    private func keepSound(of meeting: YapMeshMeeting, _ message: YapMeshMessage) async throws {
        guard let store = YapMeetingAudioRecorder.store else { return }
        let whole = try await open(message, "meeting")
        defer { chats.opened.remove(whole) }
        let id = meeting.id, stretches = meeting.stretches
        try store.prepareDirectory()
        try await Task.detached(priority: .userInitiated) {
            let sound = store.audioURL(for: id)
            try? FileManager.default.removeItem(at: sound)
            try YapMeshMeeting.audio(from: whole, to: sound)
            try store.protectAudio(for: id)
            try store.saveTimeline(YapMeetingAudioTimeline(segments: stretches.map {
                .init(startedAt: $0.start, audioOffset: $0.offset, duration: $0.duration)
            }), for: id)
        }.value
    }

    /// The id a shared meeting has once it was saved. Nil when it was not, or its words are not here.
    func savedMeeting(_ message: YapMeshMessage) async -> (id: UUID, isSaved: Bool, hasSound: Bool)? {
        guard !isLocked, let data = try? await chats.engine.head(of: message.id), let meeting = try? YapMeshMeeting(head: data) else { return nil }
        return (meeting.id, app.meetings.contains { $0.id == meeting.id }, YapMeetingAudioRecorder.store?.stored(for: meeting.id) != nil)
    }
}

extension YapAppModel {
    /// A meeting somebody shared, put among one's own. Once: saved again, it is the same one with its sound.
    func keep(shared meeting: YapMeetingSession) {
        guard !settings.privacyLockEnabled, !yapperLock.isLocked else { return }
        var all = store.loadMeetings()
        let known = all.first { $0.id == meeting.id }
        // Nobody else's meeting takes the place of one of this person's own.
        guard known == nil || known?.sharedBy != nil else { return }
        // Published anew also when it is the same, so that its words and its sound are read again.
        all.removeAll { $0.id == meeting.id }
        meetings = all
        all.append(known ?? meeting)
        store.saveMeetings(all)
        meetings = all
    }
}
