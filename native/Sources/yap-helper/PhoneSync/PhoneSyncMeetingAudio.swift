import CryptoKit
import Foundation

// A saved meeting of this Mac, listened to on a paired iPhone.
//
//   POST /v1/meetings/playback   who spoke when, what they said, and how the sound is cut up
//   POST /v1/meetings/audio      half a minute of the sound, as AAC
//
// Which meeting, and which half minute, is said in the body: a sealed request shows its path to
// the network, and nobody there has to know what is being listened to.
//
// Nothing of a recording is sent ahead of being played, and never the file itself: each piece is
// decoded, has what was never for the recording silenced (`RecordingExclusions`), and is encoded
// again for that one answer. So a whole meeting costs an iPhone what it listens to, and somebody
// who muted themselves is not in it, whatever the file on this Mac still holds.
//
// Only over a sealed connection, only for finished meetings, and never for an Ambient moment. One that
// is being recorded again says it is finished until it ends: `recording.lock` says otherwise. While
// the Ambient Vault or Privacy Mute is on nothing is said about any of them. Both are asked before
// anything is read and again before the answer goes out.
//
// `yap.log` hears a status and a duration: never a title, a name, an identifier or a word.

/// What the app says may leave this Mac right now. Closed until the app says otherwise.
struct PhoneSyncMeetingAudioGate: Equatable, Sendable {
    var vaultLocked = true
    var privacyLocked = true

    static let open = PhoneSyncMeetingAudioGate(vaultLocked: false, privacyLocked: false)

    var refusal: PhoneSyncHTTPResponse? {
        if vaultLocked { return .computeError(403, "The Ambient Vault is locked on this Mac", code: "vault_locked") }
        if privacyLocked { return .computeError(403, "Privacy Lock is on", code: "privacy_locked") }
        return nil
    }
}

struct PhoneSyncMeetingAudioHost: Sendable {
    var meetingsRoot: URL = MeetingStore.rootDirectory
    var gate: @Sendable () async -> PhoneSyncMeetingAudioGate = { PhoneSyncMeetingAudioGate() }
    /// For tests, as `opened` in `SessionFolder.lock`: what was asked for has been read or made, and
    /// whether it may still be used has not been looked at.
    var made: @Sendable () -> Void = {}
}

/// What both requests say. `revision` is what the iPhone already has: of the playback, which is then
/// not sent again, or of the sound the piece is to be from.
struct PhoneSyncMeetingAudioRequest: Codable, Equatable, Sendable {
    var meetingId: String
    var revision: String?
    var piece: Int?
}

/// `POST /v1/meetings/playback`. Shared with the iPhone's `YapMacMeetingRecording`. Times are
/// seconds into the recording.
struct PhoneSyncMeetingPlayback: Codable, Equatable, Sendable {
    struct Turn: Codable, Equatable, Sendable {
        var id: String
        var speaker: String
        var isYou: Bool
        var start: Double
        var end: Double
        var text: String
    }

    var version = 1
    var id: String
    /// Changes with anything in here.
    var revision = ""
    /// Which sound the pieces are of. Nil when there is none to be had: none was kept, or nobody can
    /// say that all of what must not be in it was written down.
    var audioRevision: String?
    var duration: Double
    var pieceSeconds: Double
    var pieceCount: Int
    var turns: [Turn]
    /// Where the pieces are silent, as `[start, end]`: a player goes straight past them.
    var silences: [[Double]]
}

enum PhoneSyncMeetingAudio {
    static let playbackPath = "/v1/meetings/playback"
    static let audioPath = "/v1/meetings/audio"
    static let pieceSeconds = 30.0
    static let sampleRate = 16_000
    static let bitRate: UInt32 = 32_000
    static let maxTurns = 20_000
    static let maxTurnText = 8_000
    static let maxBodyBytes = 1024

    static func handles(_ path: String) -> Bool { path == playbackPath || path == audioPath }

    static let gone = PhoneSyncHTTPResponse.computeError(404, "No such meeting", code: "gone")
    /// The sound is another than the one asked for: the iPhone lets go of what it has and starts over.
    static let changed = PhoneSyncHTTPResponse.computeError(409, "This meeting has changed", code: "changed")
    static let unreadable = PhoneSyncHTTPResponse.computeError(500, "Could not read this recording", code: "unreadable")
}

/// Answers both requests. One at a time reads the disk, off the caller's thread.
final class PhoneSyncMeetingAudioHandler: @unchecked Sendable {
    /// What a session's files were when they were read. Any of them written again, it is read again.
    private struct Stamps: Equatable {
        var files: [PhoneSyncFileStamp?]

        static let names = ["transcript.json", "manifest.jsonl", "summary.json", "audio.m4a", "audio.wav"]

        init(_ directory: URL) {
            files = Self.names.map { PhoneSyncFileStamp.of(directory.appendingPathComponent($0)) }
        }

        /// All but the sound is as it was.
        func saysTheSame(as other: Stamps) -> Bool { files.prefix(3) == other.files.prefix(3) }
    }

    private struct Plan {
        var directory: URL
        var stamps: Stamps
        var excluded: [ClosedRange<Double>]
        var playback: PhoneSyncMeetingPlayback
    }

    private enum Failure: Error { case gone, changed, unreadable }

    private let host: PhoneSyncMeetingAudioHost
    private let queue = DispatchQueue(label: "yap.phone-sync.meeting-audio", qos: .userInitiated)
    /// The meeting listened to last, so that its transcript is not read again for every piece.
    /// Touched only on `queue`.
    private var plan: Plan?

    init(host: PhoneSyncMeetingAudioHost) { self.host = host }

    /// `device` is the paired iPhone whose key opened the request.
    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice?) async -> PhoneSyncHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
        guard device != nil else { return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"]) }
        // What was said in a room never crosses a network in the clear, not even for an old pairing.
        guard request.openedFor != nil else { return PhoneSyncEngine.needsEncryption }
        guard request.body.count <= PhoneSyncMeetingAudio.maxBodyBytes,
              let asked = try? JSONDecoder().decode(PhoneSyncMeetingAudioRequest.self, from: request.body),
              // Meetings are named by UUID, so this can name nothing outside the meetings folder.
              let meeting = PhoneSyncMedia.canonicalID(asked.meetingId)
        else { return .error(400, "Invalid JSON body") }
        let wantsSound = request.path == PhoneSyncMeetingAudio.audioPath

        let started = Date()
        var response: PhoneSyncHTTPResponse
        if let refusal = await host.gate().refusal {
            await forget()
            response = refusal
        } else {
            response = await answer(asked, of: meeting, wantsSound: wantsSound)
            // Asked again: whatever was locked while this was being read stays on this Mac.
            if let refusal = await host.gate().refusal {
                await forget()
                response = refusal
            }
        }
        Log.info("phone sync: meeting playback \(response.status) in \(PhoneSyncComputePipeline.milliseconds(since: started))ms")
        return response
    }

    private func forget() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                plan = nil
                continuation.resume()
            }
        }
    }

    private func answer(
        _ asked: PhoneSyncMeetingAudioRequest, of meeting: String, wantsSound: Bool
    ) async -> PhoneSyncHTTPResponse {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                do {
                    if wantsSound {
                        continuation.resume(returning: try piece(asked.piece ?? 0, of: meeting, revision: asked.revision))
                    } else {
                        let playback = try current(meeting).playback
                        continuation.resume(returning: asked.revision == playback.revision
                            ? .notModified(etag: "\"\(playback.revision)\"", cacheControl: "no-store") : .json(200, playback))
                    }
                } catch Failure.gone {
                    plan = nil
                    continuation.resume(returning: PhoneSyncMeetingAudio.gone)
                } catch Failure.changed {
                    plan = nil
                    continuation.resume(returning: PhoneSyncMeetingAudio.changed)
                } catch {
                    plan = nil
                    continuation.resume(returning: PhoneSyncMeetingAudio.unreadable)
                }
            }
        }
    }

    // MARK: On the queue

    /// The meeting as it is on disk now.
    private func current(_ meeting: String) throws -> Plan {
        let directory = [meeting.lowercased(), meeting].lazy
            .map { MeetingStore.sessionDirectory(id: $0, root: self.host.meetingsRoot) }
            .first(where: PhoneSyncFileStamp.isDirectory)
        guard let directory else { throw Failure.gone }
        // Opened every time: the vault may have sealed it since.
        guard let folder = try? RecordingFolder(directory) else { throw Failure.gone }
        // Being recorded again. Its files say it is finished until that ends, and what is muted in the
        // new part is written down only then.
        guard !MeetingStore.isSessionLocked(directory) else { throw Failure.gone }
        let before = Stamps(directory)
        if let plan, plan.directory == directory, plan.stamps == before { return plan }

        guard let record = try? folder.summary(), record.status == .completed,
              !record.isAmbient, !record.isEncrypted,
              let doc = try? folder.transcript(), doc.status == .completed, !doc.isAmbient, doc.id == record.id
        else { throw Failure.gone }
        guard let events = try? folder.manifest() else { throw Failure.unreadable }

        // Not certain: the words are shown without what is known to be excluded, and no sound is.
        let certain = RecordingExclusions.ofSound(in: doc, manifest: events)
        var sound = certain == nil ? nil : folder.audio()
        if certain != nil, sound == nil, MeetingStore.ensurePlaybackAudio(in: directory) != nil { sound = folder.audio() }
        host.made()
        guard !MeetingStore.isSessionLocked(directory) else { throw Failure.gone }
        // The sound may have been made just now, which takes a while for a long recording. What must not
        // be heard in it has to be what it was when that was read.
        let stamps = Stamps(directory)
        guard stamps.saysTheSame(as: before) else { throw Failure.changed }

        let said = Self.turns(of: doc, without: RecordingExclusions.known(in: doc, manifest: events))
        let soundSeconds = sound.map { Double($0.file.length) / $0.file.processingFormat.sampleRate } ?? 0
        let hasSound = soundSeconds.isFinite && soundSeconds > 0.2
        let duration = hasSound ? soundSeconds : max(doc.metrics.durationSeconds, said.map(\.end).max() ?? 0)
        let excluded = hasSound ? certain ?? [] : []
        var playback = PhoneSyncMeetingPlayback(
            id: doc.id, duration: PhoneSyncVibes.rounded(max(0, duration), places: 3),
            pieceSeconds: PhoneSyncMeetingAudio.pieceSeconds,
            // A last piece too short to hear is not one.
            pieceCount: hasSound ? max(1, Int(((soundSeconds - 0.1) / PhoneSyncMeetingAudio.pieceSeconds).rounded(.up))) : 0,
            turns: said, silences: Self.silences(excluded, duration: duration))
        if hasSound {
            let file = stamps.files[3] ?? stamps.files[4]
            playback.audioRevision = Self.hash([
                "yap.meeting-audio.v1", String(file?.size ?? 0), String(file?.inode ?? 0),
                String(Int64(((file?.modified ?? 0) * 1_000_000).rounded())), String(PhoneSyncMeetingAudio.bitRate),
            ] + excluded.flatMap { [String($0.lowerBound), String($0.upperBound)] })
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        playback.revision = Self.hash([String(decoding: try encoder.encode(playback), as: UTF8.self)])
        let made = Plan(directory: directory, stamps: stamps, excluded: excluded, playback: playback)
        plan = made
        return made
    }

    private func piece(_ index: Int, of meeting: String, revision: String?) throws -> PhoneSyncHTTPResponse {
        let plan = try current(meeting)
        guard let known = plan.playback.audioRevision, revision == known else { return PhoneSyncMeetingAudio.changed }
        guard (0..<plan.playback.pieceCount).contains(index) else { return .error(404, "Not found") }
        guard let sound = try? RecordingFolder(plan.directory).audio() else { throw Failure.gone }

        let start = Double(index) * plan.playback.pieceSeconds
        let end = min(start + plan.playback.pieceSeconds, plan.playback.duration)
        var samples = try TranscriptClip.samples(of: sound.file, from: start, to: end)
        // To the sample, so that a piece ends where the next begins.
        let wanted = Int(((end - start) * Double(PhoneSyncMeetingAudio.sampleRate)).rounded())
        if samples.count > wanted { samples.removeLast(samples.count - wanted) }
        if samples.count < wanted { samples += [Float](repeating: 0, count: wanted - samples.count) }
        Self.silence(plan.excluded, in: &samples, from: start)
        guard let data = Self.encoded(samples) else { throw Failure.unreadable }
        host.made()
        guard !MeetingStore.isSessionLocked(plan.directory) else { throw Failure.gone }
        // Muted, sealed, forgotten or recorded over while this was made: then it is of something else.
        guard (try? RecordingFolder(plan.directory)) != nil, plan.stamps == Stamps(plan.directory) else {
            self.plan = nil
            return PhoneSyncMeetingAudio.changed
        }
        return .binary(data, contentType: "audio/mp4", etag: "\"\(known)-\(index)\"", cacheControl: "no-store")
    }

    // MARK: Pieces

    /// The turns that may be shown, by the rule for what is shared from this Mac (`MeetingsFolder`).
    private static func turns(
        of doc: MeetingTranscriptDocument, without excluded: [ClosedRange<Double>]
    ) -> [PhoneSyncMeetingPlayback.Turn] {
        let yours = Set(doc.speakers.filter(\.isYou).map(\.id)).union(["YOU"])
        return doc.segments.lazy.filter {
            !$0.isPeerMuted && !$0.isProvisional && $0.start.isFinite && $0.end.isFinite
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !MeetingsFolder.reaches($0, into: excluded)
        }
        .prefix(PhoneSyncMeetingAudio.maxTurns)
        .map { turn in
            let isYou = yours.contains(turn.speakerId)
            let name = PhoneSyncText.clean(doc.resolvedLabel(for: turn.speakerId), limit: 64)
            return PhoneSyncMeetingPlayback.Turn(
                id: PhoneSyncText.stableID("yap.meeting-turn.v1", "\(doc.id)|\(turn.id)"),
                speaker: isYou ? "You" : (name.isEmpty ? "Speaker" : name), isYou: isYou,
                start: PhoneSyncVibes.rounded(max(0, turn.start), places: 2), end: PhoneSyncVibes.rounded(max(0, turn.end), places: 2),
                text: String(turn.text.prefix(PhoneSyncMeetingAudio.maxTurnText)))
        }
        .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    /// Joined where they touch, and within the recording.
    static func silences(_ excluded: [ClosedRange<Double>], duration: Double) -> [[Double]] {
        var merged: [[Double]] = []
        for span in excluded.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let lower = max(0, span.lowerBound), upper = min(duration, span.upperBound)
            guard upper - lower >= 0.05 else { continue }
            if let last = merged.last, lower <= last[1] + 0.15 {
                merged[merged.count - 1][1] = max(last[1], upper)
            } else {
                merged.append([lower, upper])
            }
        }
        return merged
    }

    /// Nothing is left of what is excluded, a sample that is only partly inside included.
    static func silence(_ excluded: [ClosedRange<Double>], in samples: inout [Float], from start: Double) {
        let rate = Double(PhoneSyncMeetingAudio.sampleRate)
        for span in excluded {
            let first = max(0, Int(min(max((span.lowerBound - start) * rate, 0), Double(samples.count)).rounded(.down)))
            let last = min(samples.count, Int(min(max((span.upperBound - start) * rate, 0), Double(samples.count)).rounded(.up)))
            guard last > first else { continue }
            for index in first..<last { samples[index] = 0 }
        }
    }

    /// As an `.m4a`, through a file nothing else can find: it has no name by the time there is sound in it.
    static func encoded(_ samples: [Float]) -> Data? {
        var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("yap-piece-XXXXXX").path.utf8CString)
        let file = mkstemp(&template)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        guard unlink(template) == 0,
              FileDescriptorAACEncoder.encode(samples16k: samples, to: file, bitRate: PhoneSyncMeetingAudio.bitRate),
              (try? handle.seek(toOffset: 0)) != nil
        else { return nil }
        return try? handle.readToEnd()
    }

    private static func hash(_ parts: [String]) -> String {
        var hasher = SHA256()
        for part in parts {
            hasher.update(data: Data(part.utf8))
            hasher.update(data: Data([0x1F]))
        }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
