import Foundation

// A meeting the paired Mac recorded, listened to on this iPhone.
//
//   Recording  `POST /v1/meetings/playback`: who spoke when, what they said, and into how many
//              pieces the sound is cut (`YapMacMeetingRecording`)
//   Pieces     `POST /v1/meetings/audio`: half a minute of AAC each, asked for as the playhead
//              gets near it and never before Play
//   Cache      `Caches/mac-meetings/<meeting>/`, at most `YapMacMeetingCache.byteBudget`: what was
//              listened to plays again away from the Mac. iOS may empty it, no backup has it
//
// Always sealed (`requiringEncryption`): a Mac that cannot do that is asked for nothing. Under
// Privacy Lock nothing is asked for, nothing that comes back is kept, and the cache is deleted.
// The Mac has a lock of its own; when it says so, everything of its meetings goes from here too.

// MARK: - What the Mac says

/// Times are seconds into the recording.
public struct YapMacMeetingRecording: Codable, Equatable, Sendable {
    public struct Turn: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var speaker: String
        public var start: Double
        public var end: Double
        public var text: String

        public init(id: UUID, speaker: String, start: Double, end: Double, text: String) {
            self.id = id
            self.speaker = speaker
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public struct Silence: Equatable, Sendable {
        public var start: Double
        public var end: Double
    }

    public static let longest: Double = 48 * 3_600
    static let maxTurns = 20_000

    public var id: String
    public var revision: String
    /// Which sound the pieces are of. `nil` when the Mac has none, or keeps it to itself.
    public var audioRevision: String?
    public var duration: Double
    public var pieceSeconds: Double
    public var pieceCount: Int
    public var turns: [Turn]
    /// Where somebody muted themselves, or it was not for the recording. Playback goes past them.
    public var silences: [Silence]

    public var hasSound: Bool { audioRevision != nil }

    public init(
        id: String, revision: String, audioRevision: String?, duration: Double, pieceSeconds: Double = 30, pieceCount: Int,
        turns: [Turn] = [], silences: [Silence] = []
    ) {
        self.id = id
        self.revision = revision
        self.audioRevision = audioRevision
        self.duration = duration
        self.pieceSeconds = pieceSeconds
        self.pieceCount = pieceCount
        self.turns = turns
        self.silences = silences
    }

    private enum CodingKeys: String, CodingKey {
        case id, revision, audioRevision, duration, pieceSeconds, pieceCount, turns, silences
    }

    private struct Lossy: Decodable {
        var turn: Turn?
        init(from decoder: Decoder) throws { turn = try? Turn(from: decoder) }
    }

    /// Both revisions name files here, and every number is counted with: anything not as it should
    /// be is refused, not repaired.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func refuse(_ key: CodingKeys) -> DecodingError {
            .dataCorruptedError(forKey: key, in: c, debugDescription: "not valid")
        }
        id = try c.decode(String.self, forKey: .id)
        guard Self.isMeetingID(id) else { throw refuse(.id) }
        revision = try c.decode(String.self, forKey: .revision)
        guard Self.isRevision(revision) else { throw refuse(.revision) }
        audioRevision = try c.decodeIfPresent(String.self, forKey: .audioRevision)
        guard audioRevision.map(Self.isRevision) ?? true else { throw refuse(.audioRevision) }
        let duration = try c.decode(Double.self, forKey: .duration)
        guard duration.isFinite, (0...Self.longest).contains(duration) else { throw refuse(.duration) }
        self.duration = duration
        pieceSeconds = try c.decode(Double.self, forKey: .pieceSeconds)
        guard pieceSeconds.isFinite, (5...120).contains(pieceSeconds) else { throw refuse(.pieceSeconds) }
        pieceCount = try c.decode(Int.self, forKey: .pieceCount)
        let most = Int((duration / pieceSeconds).rounded(.up)) + 1
        guard (0...most).contains(pieceCount), audioRevision == nil || pieceCount > 0 else { throw refuse(.pieceCount) }
        turns = try c.decode([Lossy].self, forKey: .turns).prefix(Self.maxTurns).compactMap(\.turn).filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start && $0.start <= duration
        }.sorted { $0.start < $1.start }
        silences = ((try? c.decodeIfPresent([[Double]].self, forKey: .silences)) ?? []).compactMap { pair in
            guard pair.count == 2, pair[0].isFinite, pair[1].isFinite, pair[0] >= 0, pair[1] > pair[0] else { return nil }
            return Silence(start: pair[0], end: min(pair[1], duration))
        }.sorted { $0.start < $1.start }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(revision, forKey: .revision)
        try c.encodeIfPresent(audioRevision, forKey: .audioRevision)
        try c.encode(duration, forKey: .duration)
        try c.encode(pieceSeconds, forKey: .pieceSeconds)
        try c.encode(pieceCount, forKey: .pieceCount)
        try c.encode(turns, forKey: .turns)
        try c.encode(silences.map { [$0.start, $0.end] }, forKey: .silences)
    }

    static func isMeetingID(_ id: String) -> Bool { id.utf8.count == 36 && UUID(uuidString: id) != nil }

    static func isRevision(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    // MARK: Places in it

    /// The piece `seconds` is in.
    public func piece(at seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0, pieceCount > 0 else { return 0 }
        return min(Int(seconds / pieceSeconds), pieceCount - 1)
    }

    public func start(ofPiece index: Int) -> Double { Double(index) * pieceSeconds }

    /// Where to go on from `seconds`, when that is in a silence. The end of the recording for one
    /// that goes on to it.
    public func endOfSilence(at seconds: Double) -> Double? {
        silences.first { seconds >= $0.start - 0.02 && seconds < $0.end - 0.05 }?.end
    }
}

// MARK: - Asking for it

public enum YapMacMeetingFailure: Error, Equatable, Sendable {
    /// Privacy Lock is on, on this iPhone.
    case privacyLocked
    /// The Ambient Vault or Privacy Mute is on, on the Mac.
    case macLocked
    /// Not a finished meeting on that Mac, or not any more.
    case gone
    /// The sound is another than the one this iPhone knows of.
    case changed
    case updateRequired(YapPeerUpdateRequirement.Side)
    case unreachable
    /// The Mac could not read it, or what it sent makes no sense.
    case unreadable
    case unauthorized
}

public final class YapMacMeetingAPI: Sendable {
    public static let playbackPath = "/v1/meetings/playback"
    public static let audioPath = "/v1/meetings/audio"
    /// The Mac may have to put a long recording together first.
    static let playbackTimeout: TimeInterval = 60
    static let pieceTimeout: TimeInterval = 20
    static let maxPieceBytes = 4 * 1024 * 1024

    private struct Question: Encodable {
        var meetingId: String
        var revision: String?
        var piece: Int?
    }

    private let transport: YapSyncTransport
    private let versions: YapMacVersionCheck
    private let isPrivacyLocked: @Sendable () -> Bool

    /// - Parameters:
    ///   - transport: one that never sends anything in the clear: `requiringEncryption`.
    ///   - isPrivacyLocked: Privacy Lock as it is saved at the moment of asking.
    public init(
        transport: YapSyncTransport, versions: YapMacVersionCheck, isPrivacyLocked: @escaping @Sendable () -> Bool
    ) {
        self.transport = transport
        self.versions = versions
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// The recording as the Mac has it now, or `nil` when it is still at `revision`.
    public func recording(_ meeting: String, revision: String?, on mac: YapPairedMac) async throws -> YapMacMeetingRecording? {
        let answer = try await ask(
            Self.playbackPath, Question(meetingId: meeting, revision: revision), of: mac, timeout: Self.playbackTimeout)
        if answer.status == 304, revision != nil { return nil }
        guard answer.status == 200, let recording = try? JSONDecoder().decode(YapMacMeetingRecording.self, from: answer.body),
              recording.id.caseInsensitiveCompare(meeting) == .orderedSame
        else { throw YapMacMeetingFailure.unreadable }
        return recording
    }

    public func piece(_ index: Int, of recording: YapMacMeetingRecording, on mac: YapPairedMac) async throws -> Data {
        guard let revision = recording.audioRevision else { throw YapMacMeetingFailure.gone }
        let answer = try await ask(
            Self.audioPath, Question(meetingId: recording.id, revision: revision, piece: index), of: mac, timeout: Self.pieceTimeout)
        guard answer.status == 200, (1...Self.maxPieceBytes).contains(answer.body.count) else { throw YapMacMeetingFailure.unreadable }
        return answer.body
    }

    private func requireUnlocked() throws {
        if isPrivacyLocked() { throw YapMacMeetingFailure.privacyLocked }
    }

    private func ask(
        _ path: String, _ question: Question, of mac: YapPairedMac, timeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        try requireUnlocked()
        guard !mac.token.isEmpty else { throw YapMacMeetingFailure.unauthorized }
        let request = YapHTTPRequest(
            method: "POST", path: path, headers: ["Authorization": "Bearer \(mac.token)"], body: try JSONEncoder().encode(question))
        let answer: YapHTTPResponse
        do {
            answer = try await YapProximity.walk(
                mac.endpointCandidates(), timeout: timeout, connectTimeout: YapComputeTiming.connectTimeout,
                isUnreachable: { !($0 is CancellationError) && YapMacParityExtraFailure($0) == .unreachable }
            ) { address, left, connect in
                try requireUnlocked()
                return try await versions.send(
                    request, to: address, token: mac.token, over: transport, timeout: left, connectTimeout: connect,
                    mayGo: requireUnlocked)
            }.answer
        } catch {
            throw Self.failure(for: error)
        }
        // The lock may have come on while the Mac was answering. What it said is not looked at then.
        try requireUnlocked()
        if let failure = Self.failure(status: answer.status, body: answer.body) { throw failure }
        return answer
    }

    private static func failure(for error: Error) -> Error {
        if error is CancellationError || error is YapMacMeetingFailure { return error }
        // It said that it cannot, or no longer, encrypt.
        if error as? YapPeerSyncError == YapPhoneSyncE2EETransport.noLongerSealed { return YapMacMeetingFailure.updateRequired(.mac) }
        if error is YapProximity.WalkFailure { return YapMacMeetingFailure.unreachable }
        switch YapMacParityExtraFailure(error) {
        case .updateRequired(let side): return YapMacMeetingFailure.updateRequired(side)
        case .unauthorized: return YapMacMeetingFailure.unauthorized
        case .badResponse: return YapMacMeetingFailure.unreadable
        default: return YapMacMeetingFailure.unreachable
        }
    }

    static func failure(status: Int, body: Data) -> YapMacMeetingFailure? {
        guard !(200..<300).contains(status), status != 304 else { return nil }
        let code = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["code"] as? String
        switch (status, code) {
        case (_, "vault_locked"), (_, "privacy_locked"): return .macLocked
        case (404, "gone"): return .gone
        case (409, _): return .changed
        // A Mac from before it could do this.
        case (404, _), (405, _), (426, _), (501, _): return .updateRequired(.mac)
        case (401, _): return .unauthorized
        // Refused for a reason this Yap does not know: taken for a lock.
        case (403, _): return .macLocked
        case (408, _), (429, _), (503, _), (504, _): return .unreachable
        default: return .unreadable
        }
    }
}

// MARK: - What was listened to

/// The pieces of Mac meetings that were listened to, and who said what in them.
///
/// It has nothing to give and takes nothing while Privacy Lock is on, as the settings say each time,
/// and `wipe` deletes all of it. What was asked for before that is not kept after it.
public final class YapMacMeetingCache: @unchecked Sendable {
    /// About eighteen hours of listening.
    public static let byteBudget = 256 * 1024 * 1024
    public static let directoryName = "mac-meetings"
    private static let recordingName = "recording.json"

    /// Leave to put something in, given out before it is asked for.
    public struct Ticket: Equatable, Sendable { fileprivate let epoch: Int }

    private let root: URL
    private let budget: Int
    private let isPrivacyLocked: @Sendable () -> Bool
    private let lock = NSLock()
    private var epoch = 0

    public init(root: URL, budget: Int = YapMacMeetingCache.byteBudget, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.root = root
        self.budget = budget
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// The app's own, in Caches.
    public static func standard(isPrivacyLocked: @escaping @Sendable () -> Bool) -> YapMacMeetingCache {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return YapMacMeetingCache(root: caches.appendingPathComponent(directoryName, isDirectory: true), isPrivacyLocked: isPrivacyLocked)
    }

    public var ticket: Ticket { lock.withLock { Ticket(epoch: epoch) } }

    private func folder(_ meeting: String) -> URL? {
        guard YapMacMeetingRecording.isMeetingID(meeting) else { return nil }
        return root.appendingPathComponent(meeting.lowercased(), isDirectory: true)
    }

    private func pieceURL(_ index: Int, of recording: YapMacMeetingRecording) -> URL? {
        guard let revision = recording.audioRevision, YapMacMeetingRecording.isRevision(revision),
              (0..<recording.pieceCount).contains(index) else { return nil }
        return folder(recording.id)?.appendingPathComponent("\(revision)-\(index).m4a", isDirectory: false)
    }

    // MARK: Reading

    public func recording(_ meeting: String) -> YapMacMeetingRecording? {
        guard !isPrivacyLocked(), let url = folder(meeting)?.appendingPathComponent(Self.recordingName) else { return nil }
        return lock.withLock { try? JSONDecoder().decode(YapMacMeetingRecording.self, from: Data(contentsOf: url)) }
    }

    public func piece(_ index: Int, of recording: YapMacMeetingRecording) -> URL? {
        guard !isPrivacyLocked(), let url = pieceURL(index, of: recording) else { return nil }
        return lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        }
    }

    /// Whether every piece is here: the whole meeting plays without the Mac.
    public func isWhole(_ recording: YapMacMeetingRecording) -> Bool {
        guard let revision = recording.audioRevision, let folder = folder(recording.id), !isPrivacyLocked() else { return false }
        let names = lock.withLock { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }
        return names.filter { $0.hasPrefix(revision + "-") && $0.hasSuffix(".m4a") }.count >= recording.pieceCount
    }

    // MARK: Keeping

    /// Keeps who said what, and lets go of the pieces of any other sound of that meeting.
    @discardableResult
    public func keep(_ recording: YapMacMeetingRecording, _ ticket: Ticket) -> Bool {
        guard let folder = folder(recording.id), let data = try? JSONEncoder().encode(recording) else { return false }
        return write(data, to: folder.appendingPathComponent(Self.recordingName), ticket) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".m4a") {
                if recording.audioRevision.map({ !name.hasPrefix($0 + "-") }) ?? true {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }
            }
        }
    }

    /// Returns where it is, or `nil` when it was not kept.
    public func keep(_ data: Data, piece index: Int, of recording: YapMacMeetingRecording, _ ticket: Ticket) -> URL? {
        guard let url = pieceURL(index, of: recording),
              write(data, to: url, ticket, then: { self.makeRoom(keeping: url) }) else { return nil }
        return url
    }

    private func write(_ data: Data, to url: URL, _ ticket: Ticket, then body: () -> Void) -> Bool {
        lock.withLock {
            guard ticket.epoch == epoch, !isPrivacyLocked() else { return false }
            do {
                #if os(iOS)
                // Listening goes on with the iPhone locked.
                let protection = FileProtectionType.completeUntilFirstUserAuthentication
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.protectionKey: protection])
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                #endif
            } catch {
                return false
            }
            // The lock came on in between: whoever wipes the cache may have been through already.
            guard !isPrivacyLocked() else {
                try? FileManager.default.removeItem(at: url)
                return false
            }
            body()
            return true
        }
    }

    /// With the lock held. The pieces listened to longest ago go first, those of the meeting that is
    /// being listened to last, and `newest` never.
    private func makeRoom(keeping newest: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let newest = Self.plain(newest)
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        var pieces: [(url: URL, bytes: Int, at: Date, isCurrent: Bool)] = []
        var total = 0
        for case let url as URL in files {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let bytes = values.fileSize ?? 0
            total += bytes
            // By the whole path: two meetings may have pieces of the same name.
            let place = Self.plain(url)
            guard place.pathExtension == "m4a", place != newest else { continue }
            pieces.append((
                url, bytes, values.contentModificationDate ?? .distantPast,
                place.deletingLastPathComponent() == newest.deletingLastPathComponent()))
        }
        guard total > budget else { return }
        for piece in pieces.sorted(by: { $0.isCurrent == $1.isCurrent ? $0.at < $1.at : !$0.isCurrent }) where total > budget {
            if (try? FileManager.default.removeItem(at: piece.url)) != nil { total -= piece.bytes }
        }
    }

    /// One spelling for one place: what is found in a folder may be under `/private`.
    static func plain(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    /// Listened to again: the last to make room.
    public func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    // MARK: Letting go

    public func remove(_ meeting: String) {
        guard let folder = folder(meeting) else { return }
        lock.withLock { try? FileManager.default.removeItem(at: folder) }
    }

    public func removePiece(_ index: Int, of recording: YapMacMeetingRecording) {
        guard let url = pieceURL(index, of: recording) else { return }
        lock.withLock { try? FileManager.default.removeItem(at: url) }
    }

    /// Meetings the Mac no longer lists go: deleted there, or sealed.
    public func retain(_ meetings: Set<String>) {
        let kept = Set(meetings.map { $0.lowercased() })
        lock.withLock {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !kept.contains(name.lowercased()) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
            }
        }
    }

    /// All of it, and whatever is on its way here. `false` when something could not be deleted: nothing
    /// is read from it under the lock all the same.
    @discardableResult
    public func wipe() -> Bool {
        lock.withLock {
            epoch += 1
            try? FileManager.default.removeItem(at: root)
            return !FileManager.default.fileExists(atPath: root.path)
        }
    }
}
