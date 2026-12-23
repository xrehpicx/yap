import Foundation

/// What macOS gets to know of a meeting: enough to find it and open it in Yap. Nothing that was
/// said, and nobody's name.
struct MeetingCard: Equatable, Sendable {
    let id: String
    let title: String
    let created: Date
    let duration: TimeInterval

    var detail: String {
        "\(created.formatted(date: .abbreviated, time: .shortened)) · \(MeetingFormatting.clock(duration))"
    }
}

/// The folder of one recording, opened once with no link followed to it or in it. Everything is
/// read through that descriptor, so what was judged is what is used.
final class SurfaceSession {
    private static let largestFile = 512 << 20
    private static let audio = [("audio.m4a", MeetingPackage.audioNames[0]), ("audio.wav", MeetingPackage.audioNames[1])]

    private let folder: Int32

    init?(_ id: String, in root: Int32) {
        guard SessionFolder.isSafeName(id) else { return nil }
        folder = openat(root, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder < 0 { return nil }
    }

    deinit { if folder >= 0 { close(folder) } }

    /// Also when it cannot be told.
    var isSealed: Bool { NoFollowFile.names(in: folder).map(MeetingPackage.isSealed) ?? true }

    /// Changes whenever anything a surface shows of this recording does. Nil without a transcript.
    var stamp: String? {
        guard let transcript = stamp(of: "transcript.json") else { return nil }
        let others = ["summary.json", "manifest.jsonl"] + Self.audio.map(\.0)
        return ([transcript] + others.map { stamp(of: $0) ?? "-" }).joined(separator: " ")
    }

    private func stamp(of name: String) -> String? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    private func decoded<Value: Decodable>(_ name: String) -> Value? {
        guard case .data(let data) = NoFollowFile.read(name, in: folder, maxBytes: Self.largestFile) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    func summary() -> MeetingSessionRecord? { decoded("summary.json") }
    func transcript() -> MeetingTranscriptDocument? { decoded("transcript.json") }

    /// All of it or nil: a line that cannot be read may be the one that takes something out.
    func manifest() -> [MeetingManifestEvent]? {
        switch NoFollowFile.read("manifest.jsonl", in: folder, maxBytes: Self.largestFile) {
        case .missing: return []
        case .refused, .failed: return nil
        case .data(let data):
            let decoder = JSONDecoder()
            return try? data.split(separator: UInt8(ascii: "\n")).map { try decoder.decode(MeetingManifestEvent.self, from: $0) }
        }
    }

    /// The kept sound, for the caller to close, and the name it has outside Yap.
    func openAudio() -> (file: Int32, name: String)? {
        for (name, outside) in Self.audio {
            guard let file = NoFollowFile.openRegular(name, in: folder) else { continue }
            var info = stat()
            // One with another name somewhere is not only this recording's.
            if fstat(file, &info) == 0, info.st_nlink == 1, info.st_uid == geteuid(), info.st_size > 0 { return (file, outside) }
            close(file)
        }
        return nil
    }
}

/// The one gate between the recordings and everything outside Yap: Spotlight, Shortcuts and the
/// Yap Meetings folder all ask here, every time, and get finished meetings only.
///
/// Left out are sessions the Ambient Vault sealed, Ambient moments whether sealed or not, meetings
/// in which somebody muted themselves, ones still being recorded, links, and whatever cannot be
/// read. Whether anything is locked right now is for the caller to ask (`MacPrivacyPass`).
final class MeetingSurfaceLibrary: @unchecked Sendable {
    struct Meeting {
        let session: SurfaceSession
        let card: MeetingCard
        let stamp: String
    }

    let root: URL
    private let lock = NSLock()
    /// What was made of a session, by the stamp it had: reading a transcript takes a while. No card
    /// means that it is not shown.
    private var judged: [String: (stamp: String, card: MeetingCard?)] = [:]

    init(root: URL = MeetingStore.rootDirectory) {
        self.root = root
    }

    private func openRoot() -> Int32? {
        NoFollowFile.canonicalPath(root).flatMap { NoFollowFile.openFolder($0) }
    }

    /// The meeting called `id`, or nil when it may not be shown.
    func meeting(_ id: String) -> Meeting? {
        guard let folder = openRoot() else { return nil }
        defer { close(folder) }
        return meeting(id, in: folder)
    }

    private func meeting(_ id: String, in folder: Int32) -> Meeting? {
        guard let session = SurfaceSession(id, in: folder), !session.isSealed, let stamp = session.stamp,
              !MeetingStore.isSessionLocked(MeetingStore.sessionDirectory(id: id, root: root)) else { return nil }
        let known = lock.withLock { judged[id] }
        let card: MeetingCard?
        if let known, known.stamp == stamp {
            card = known.card
        } else {
            card = Self.judge(id, session)
            lock.withLock { judged[id] = (stamp, card) }
        }
        // Sealing makes the envelope first and only then takes the readable files away, so a
        // transcript that was read before a seal is caught here.
        guard let card, !session.isSealed else { return nil }
        return Meeting(session: session, card: card, stamp: stamp)
    }

    private static func judge(_ id: String, _ session: SurfaceSession) -> MeetingCard? {
        guard let summary = session.summary(), summary.id == id, !summary.isEncrypted, !summary.isAmbient,
              let doc = session.transcript(), doc.id == id, !doc.isAmbient, doc.status == .completed,
              let manifest = session.manifest(), !isRedacted(doc, manifest), let created = summary.createdDate else { return nil }
        let title = MeetingStore.oneLine(doc.title)
        return MeetingCard(
            id: id, title: title.isEmpty ? "Meeting" : title, created: created, duration: max(0, doc.metrics.durationSeconds))
    }

    /// Whether somebody muted themselves in it. What a dictation took out is another matter: that
    /// was never in the meeting.
    static func isRedacted(_ doc: MeetingTranscriptDocument, _ manifest: [MeetingManifestEvent]) -> Bool {
        if doc.segments.contains(where: \.isPeerMuted) { return true }
        return manifest.contains { event in
            switch event {
            case .peerMuteSpan, .dictationMutedSpan: return true
            default: return false
            }
        }
    }

    /// Every session there is, shown or not.
    func ids() -> [String] {
        guard let folder = openRoot() else { return [] }
        defer { close(folder) }
        let names = (NoFollowFile.names(in: folder) ?? []).filter { !$0.hasPrefix(".") }
        let present = Set(names)
        lock.withLock { judged = judged.filter { present.contains($0.key) } }
        return names
    }

    /// Newest first.
    func cards() -> [MeetingCard] {
        ids().compactMap { meeting($0)?.card }.sorted { $0.created > $1.created }
    }

    /// The meetings `query` finds, newest first, by the rules of the search in Yap's library. An
    /// empty one finds the latest.
    func search(_ query: String, limit: Int = 50) -> [MeetingCard] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // The small file first. It only picks who is asked for at the gate.
        var candidates: [(id: String, created: String)] = []
        for id in ids() {
            guard let summary = summary(of: id), !summary.isEncrypted, !summary.isAmbient,
                  query.isEmpty || MeetingStore.searchMatch(query: query, in: summary) != nil else { continue }
            candidates.append((id, summary.createdAt))
        }
        candidates.sort { $0.created > $1.created }
        var found: [MeetingCard] = []
        for candidate in candidates {
            guard found.count < limit else { break }
            if let card = meeting(candidate.id)?.card { found.append(card) }
        }
        return found
    }

    private func summary(of id: String) -> MeetingSessionRecord? {
        guard let folder = openRoot() else { return nil }
        defer { close(folder) }
        guard let session = SurfaceSession(id, in: folder), !session.isSealed else { return nil }
        return session.summary()
    }
}
