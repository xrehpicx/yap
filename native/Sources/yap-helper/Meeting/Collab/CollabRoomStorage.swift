import Foundation

// MARK: - Peer Track Writer (Host + Standby)

/// Streams one room Mac's PCM (one channel) into `peers/<uuid>/NNNNNN.wav` (or `peers/<uuid>/sys/`)
/// and appends a `.peerChunk` record with `monotonicNanos`-stamped anchors whenever a chunk closes.
/// Overlapping (re-sent) samples are trimmed; supports concurrent live-edge streaming alongside
/// newest-first historical backfill blocks (M5) without thrashing chunk rotations.
final class CollabPeerTrackWriter {
    let deviceId: String
    let channel: MeetingChannel
    let directory: URL
    let sessionDirectory: URL
    /// Maps the sender's monotonic ns to this Mac's session seconds (clock-sync aware).
    var sessionSecondsForPeerNanos: (UInt64) -> Double

    private struct OpenChunk {
        var file: PCM16WAVFile
        var index: Int
        var start: Int64
        var epoch: UInt32
        var anchors: [MeetingTimeAnchor]
        var lastAnchorIndex: Int64
    }

    private var liveChunk: OpenChunk?
    private var backfillChunk: OpenChunk?
    private var nextChunkIndex: Int
    /// Sorted, merged disjoint ranges already written per `trackEpoch` (lets newest-first backfill
    /// from an older epoch interleave safely with live frames from a newer epoch).
    private var writtenRangesByEpoch: [UInt32: [Range<Int64>]] = [:]
    /// Highest sample index (exclusive) written for the latest epoch; `nil` before the first frame.
    private(set) var writtenThrough: Int64?
    private(set) var closedRecords: [MeetingChunkRecord] = []

    init?(sessionDirectory: URL, deviceId: String, channel: MeetingChannel, sessionSecondsForPeerNanos: @escaping (UInt64) -> Double) {
        guard let peerDir = MeetingStore.peerDirectory(sessionDirectory: sessionDirectory, peerId: deviceId) else { return nil }
        self.deviceId = deviceId.lowercased()
        self.channel = channel
        self.sessionDirectory = sessionDirectory
        self.directory = channel == .system ? peerDir.appendingPathComponent("sys", isDirectory: true) : peerDir
        self.sessionSecondsForPeerNanos = sessionSecondsForPeerNanos
        let existing = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .compactMap { MeetingCollabSessionLayout.safeChunkFilename($0) }
            .compactMap { Int($0.dropLast(4)) }
        nextChunkIndex = (existing.max() ?? -1) + 1
    }

    private func uncoveredSubranges(of range: Range<Int64>, epoch: UInt32) -> [Range<Int64>] {
        guard !range.isEmpty else { return [] }
        let existing = writtenRangesByEpoch[epoch] ?? []
        var cur = range.lowerBound
        var out: [Range<Int64>] = []
        for r in existing {
            if r.upperBound <= cur { continue }
            if r.lowerBound >= range.upperBound { break }
            if r.lowerBound > cur {
                out.append(cur..<r.lowerBound)
            }
            cur = max(cur, r.upperBound)
            if cur >= range.upperBound { break }
        }
        if cur < range.upperBound {
            out.append(cur..<range.upperBound)
        }
        return out
    }

    private func recordWritten(_ range: Range<Int64>, epoch: UInt32) {
        guard !range.isEmpty else { return }
        var ranges = writtenRangesByEpoch[epoch] ?? []
        ranges.append(range)
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        merged.reserveCapacity(ranges.count)
        for r in ranges {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        writtenRangesByEpoch[epoch] = merged
        if let maxEpoch = writtenRangesByEpoch.keys.max() {
            writtenThrough = writtenRangesByEpoch[maxEpoch]?.last?.upperBound
        }
    }

    private func closeChunk(_ chunk: inout OpenChunk?) throws {
        guard let c = chunk else { return }
        chunk = nil
        let frames = c.file.framesWritten
        let name = c.file.url.lastPathComponent
        c.file.close(sync: true)
        guard frames > 0 else {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            return
        }
        let record = MeetingChunkRecord(
            channel: channel, index: c.index, filename: name, startSampleIndex: c.start, frameCount: frames,
            sampleRate: Double(CollabRoomConstants.sampleRate), anchors: c.anchors, peerId: deviceId,
            trackEpoch: Int(c.epoch))
        try MeetingStore.appendManifestEvent(.peerChunk(record), in: sessionDirectory)
        closedRecords.append(record)
    }

    private func appendPiece(
        _ samples: ArraySlice<Int16>,
        start: Int64,
        ns: UInt64,
        epoch: UInt32,
        slot: inout OpenChunk?
    ) throws {
        guard !samples.isEmpty else { return }
        if let c = slot, start != c.start + c.file.framesWritten || epoch != c.epoch {
            try closeChunk(&slot)
        }
        if slot == nil {
            let peer = try SessionFolder.create(at: sessionDirectory).makeSubfolder("peers").makeSubfolder(deviceId)
            if channel == .system { try peer.makeSubfolder("sys") }
            let idx = nextChunkIndex
            nextChunkIndex += 1
            let file = try PCM16WAVFile(
                creating: directory.appendingPathComponent(String(format: "%06d.wav", idx)),
                sampleRate: CollabRoomConstants.sampleRate)
            slot = OpenChunk(file: file, index: idx, start: start, epoch: epoch, anchors: [], lastAnchorIndex: .min)
        }
        if var c = slot {
            if c.anchors.isEmpty || start - c.lastAnchorIndex >= Int64(CollabRoomConstants.sampleRate) {
                c.anchors.append(MeetingTimeAnchor(
                    sampleIndex: start, hostTime: 0, sessionSeconds: sessionSecondsForPeerNanos(ns), monotonicNanos: ns))
                c.lastAnchorIndex = start
            }
            try c.file.append(int16: Array(samples))
            slot = c
            if c.file.framesWritten >= CollabRoomConstants.peerChunkFrames {
                try closeChunk(&slot)
            }
        }
    }

    /// Writes the not-yet-written part of `frame`. Returns the number of samples written.
    @discardableResult
    func write(_ frame: CollabPCMFrame) throws -> Int {
        guard !frame.samples.isEmpty else { return 0 }
        let frameStart = frame.startSampleIndex
        let frameEnd = frameStart + Int64(frame.samples.count)
        let missing = uncoveredSubranges(of: frameStart..<frameEnd, epoch: frame.trackEpoch)
        guard !missing.isEmpty else { return 0 }

        let useBackfillSlot = frame.flags.contains(.backfill)
            && (liveChunk != nil && (frame.trackEpoch != liveChunk!.epoch || frameEnd <= liveChunk!.start))
        var totalWritten = 0
        for piece in missing {
            let offset = Int(piece.lowerBound - frameStart)
            let length = Int(piece.upperBound - piece.lowerBound)
            let slice = frame.samples[offset..<(offset + length)]
            let ns = frame.monotonicNanos &+ UInt64(offset) &* CollabRoomConstants.nanosPerSample
            if useBackfillSlot {
                try appendPiece(slice, start: piece.lowerBound, ns: ns, epoch: frame.trackEpoch, slot: &backfillChunk)
            } else {
                try appendPiece(slice, start: piece.lowerBound, ns: ns, epoch: frame.trackEpoch, slot: &liveChunk)
            }
            recordWritten(piece, epoch: frame.trackEpoch)
            totalWritten += length
        }
        return totalWritten
    }

    /// Closes open chunks (if any) and records them in `manifest.jsonl`.
    func rotate() throws {
        try closeChunk(&backfillChunk)
        try closeChunk(&liveChunk)
    }

    func close() {
        try? rotate()
    }
}

// MARK: - Local Chunk Reader (merge + deep backfill)

/// Reads this Mac's own `mic/` or `sys/` chunks by capture sample index (the chunks are contiguous,
/// so cumulative frame counts are sample indices). Used to backfill audio older than the outbound
/// ring: everything recorded before a Smart Merge, or a receiver that fell far behind.
final class CollabLocalChunkReader {
    let directory: URL
    private var files: [(url: URL, start: Int64, frames: Int64)] = []

    init(directory: URL) {
        self.directory = directory
    }

    private func rescan() {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? [])
            .compactMap { MeetingCollabSessionLayout.safeChunkFilename($0) }
            .sorted()
        var out: [(URL, Int64, Int64)] = []
        var cursor: Int64 = 0
        for name in names {
            let url = directory.appendingPathComponent(name)
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let frames = max(0, (size - Int64(PCM16WAVFile.headerSize)) / 2)
            out.append((url, cursor, frames))
            cursor += frames
        }
        files = out
    }

    var availableThrough: Int64 {
        rescan()
        return files.last.map { $0.start + $0.frames } ?? 0
    }

    /// Exactly `count` samples from `start`, or nil when any of them is not on disk yet.
    func read(start: Int64, count: Int) -> [Int16]? {
        guard start >= 0, count > 0 else { return count == 0 ? [] : nil }
        if (files.last.map { $0.start + $0.frames } ?? 0) < start + Int64(count) { rescan() }
        var out: [Int16] = []
        out.reserveCapacity(count)
        var cursor = start
        let end = start + Int64(count)
        for f in files where f.start + f.frames > cursor && f.start < end {
            let offset = cursor - f.start
            let n = Int(min(f.start + f.frames, end) - cursor)
            guard let handle = try? FileHandle(forReadingFrom: f.url) else { return nil }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: UInt64(PCM16WAVFile.headerSize) + UInt64(offset) * 2)) != nil,
                  let data = try? handle.read(upToCount: n * 2), data.count == n * 2
            else { return nil }
            data.withUnsafeBytes { raw in
                for i in 0..<n {
                    out.append(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                }
            }
            cursor += Int64(n)
            if cursor >= end { break }
        }
        return out.count == count ? out : nil
    }
}

// MARK: - Per-Session Collab State (`collab_state.json`)

struct CollabSessionState: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case live
        /// This Mac (as host) finalized the room and holds the package.
        case hostFinal
        /// This Mac left (or the room ended) and is waiting for the host's final package.
        case awaitingFinalPackage
        /// The host's final package replaced this Mac's local partial transcript.
        case packageImported
    }

    static let fileName = "collab_state.json"

    var roomId: String
    var role: CollabRole
    var hostDeviceId: String
    var hostEpoch: UInt64
    var localDeviceId: String
    var phase: Phase
    /// Host session seconds at this Mac's local session second 0.
    var roomOffsetSeconds: Double?
    var updatedAt: String
    /// deviceId → hex static key of every Mac that was in the room (for catch-up delivery).
    var counterparts: [String: String]? = nil
    /// M1/M5: True once this peer received the host's live-transcript catch-up snapshot (`live.jsonl`).
    var hasHostLiveCatchUp: Bool? = nil

    static func load(in sessionDir: URL) -> CollabSessionState? {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(CollabSessionState.self, from: data)
    }

    func save(in sessionDir: URL) {
        var copy = self
        copy.updatedAt = ISO8601DateFormatter().string(from: Date())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(copy) else { return }
        try? data.write(to: sessionDir.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// Sessions that must not be locally re-finalized because this Mac still holds only partial
    /// local WAV chunks and already has a non-empty host transcript.
    ///
    /// Allows local re-transcription on `.packageImported` sessions when:
    /// - `transcript.json` is missing or has `segments.isEmpty` (broken/empty host package), OR
    /// - no local partial WAV chunks remain in `mic/`/`sys/` AND `audio.m4a` (the full imported
    ///   room mix) is present on disk.
    static func blocksLocalFinalize(_ sessionDir: URL) -> Bool {
        guard load(in: sessionDir)?.phase == .packageImported else { return false }
        guard let doc = MeetingStore.loadTranscript(in: sessionDir), !doc.segments.isEmpty else {
            return false
        }
        let hasLocalPartialWAVs = MeetingCollabSessionLayout.hasReadableWAV(
            in: sessionDir.appendingPathComponent("mic", isDirectory: true)
        ) || MeetingCollabSessionLayout.hasReadableWAV(
            in: sessionDir.appendingPathComponent("sys", isDirectory: true)
        )
        let hasImportedRoomAudio = MeetingStorageTier.hasUsablePlaybackAudio(in: sessionDir)
        if !hasLocalPartialWAVs && hasImportedRoomAudio {
            return false
        }
        return true
    }
}

// MARK: - Room Voice IDs (post-meeting save prompt)

/// Voice IDs that room participants shared during a session, kept beside the meeting until the
/// user saves or dismisses them. Only name/role/color/centroid — never notes.
struct CollabRoomVoiceIDs: Codable, Equatable, Sendable {
    static let fileName = "room_voiceids.json"

    var cards: [String: VoiceprintSyncCard] = [:]
    var dismissed = false

    static func load(in sessionDir: URL) -> CollabRoomVoiceIDs {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent(fileName)),
              let value = try? JSONDecoder().decode(CollabRoomVoiceIDs.self, from: data)
        else { return CollabRoomVoiceIDs() }
        return value
    }

    func save(in sessionDir: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: sessionDir.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// Cards that should prompt the post-meeting "Save Voice IDs" banner: brand-new speakers, or
    /// existing profiles that don't have any voiceprint samples yet. Speakers you already have a
    /// saved Voice ID for won't nag after every room meeting.
    static func unsaved(in sessionDir: URL, local: [SpeakerVoiceprintStore.Entry]) -> [VoiceprintSyncCard] {
        let stored = load(in: sessionDir)
        guard !stored.dismissed else { return [] }
        return stored.cards.values
            .compactMap { $0.sanitized() }
            .filter { card in
                switch VoiceprintSyncEngine.classify(card, against: local) {
                case .new:
                    return true
                case .addsSample(let localName):
                    let existing = local.first { $0.name.caseInsensitiveCompare(localName) == .orderedSame }
                    return existing?.hasVoiceprint != true
                default:
                    return false
                }
            }
            .sorted { $0.name < $1.name }
    }
}

// MARK: - 7-Day Catch-Up Ledger (`collab/catchup.json`, 0600)

struct CollabCatchUpEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Host: a finished room package other Macs may still need.
        case hostPackage
        /// Peer: a local partial session waiting for the host's package.
        case awaitingPackage
    }

    var roomId: String
    var kind: Kind
    var sessionId: String
    /// deviceId → hex static public key of the Macs this entry concerns (so they can be recognized
    /// and admitted later even if never trusted).
    var counterparts: [String: String]
    var createdAt: Date
    var deliveredTo: [String] = []
}

final class CollabCatchUpLedger: @unchecked Sendable {
    static let fileName = "catchup.json"

    let url: URL
    private let now: () -> Date
    private let lock = NSLock()
    private var entries: [CollabCatchUpEntry]

    init(directory: URL = CollabStorage.defaultDirectory, now: @escaping () -> Date = Date.init) {
        url = directory.appendingPathComponent(Self.fileName)
        self.now = now
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url), let decoded = try? decoder.decode([CollabCatchUpEntry].self, from: data) {
            entries = decoded
        } else {
            entries = []
        }
        if pruneLocked() { persist(entries) }
    }

    var all: [CollabCatchUpEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var hasPending: Bool { !all.isEmpty }

    func entry(roomId: String, kind: CollabCatchUpEntry.Kind) -> CollabCatchUpEntry? {
        all.first { $0.roomId == roomId && $0.kind == kind }
    }

    /// All ledger entries for `roomId` and `kind` (a returning host/peer may have multiple local
    /// sessions awaiting the same room's final package).
    func entries(roomId: String, kind: CollabCatchUpEntry.Kind) -> [CollabCatchUpEntry] {
        all.filter { $0.roomId == roomId && $0.kind == kind }
    }

    func upsert(_ entry: CollabCatchUpEntry) {
        lock.lock()
        let matchIndex: Int?
        if entry.kind == .awaitingPackage {
            matchIndex = entries.firstIndex {
                $0.roomId == entry.roomId && $0.kind == entry.kind && $0.sessionId == entry.sessionId
            }
        } else {
            matchIndex = entries.firstIndex { $0.roomId == entry.roomId && $0.kind == entry.kind }
        }
        if let i = matchIndex {
            var merged = entry
            merged.counterparts.merge(entries[i].counterparts) { new, _ in new }
            merged.deliveredTo = Array(Set(entries[i].deliveredTo + entry.deliveredTo)).sorted()
            merged.createdAt = min(entries[i].createdAt, entry.createdAt)
            entries[i] = merged
        } else {
            entries.append(entry)
        }
        _ = pruneLocked()
        let snapshot = entries
        lock.unlock()
        persist(snapshot)
    }

    func remove(roomId: String, kind: CollabCatchUpEntry.Kind, sessionId: String? = nil) {
        mutate { list in
            list.removeAll { entry in
                guard entry.roomId == roomId && entry.kind == kind else { return false }
                if let sessionId { return entry.sessionId == sessionId }
                return true
            }
        }
    }

    /// Records a delivery; a host entry disappears once every counterpart has it.
    func markDelivered(roomId: String, to deviceId: String) {
        mutate { list in
            guard let i = list.firstIndex(where: { $0.roomId == roomId && $0.kind == .hostPackage }) else { return }
            if !list[i].deliveredTo.contains(deviceId) { list[i].deliveredTo.append(deviceId) }
            if Set(list[i].counterparts.keys).isSubset(of: Set(list[i].deliveredTo)) { list.remove(at: i) }
        }
    }

    func offering(to deviceId: String) -> [String] {
        all.filter { $0.kind == .hostPackage && $0.counterparts[deviceId] != nil && !$0.deliveredTo.contains(deviceId) }
            .map(\.roomId)
    }

    func awaiting(from deviceId: String) -> [String] {
        all.filter { $0.kind == .awaitingPackage && $0.counterparts[deviceId] != nil }.map(\.roomId)
    }

    /// Whether `deviceId` with this static key is a known counterpart of any pending entry.
    func isCounterpart(deviceId: String, staticPublicKey: Data) -> Bool {
        let hex = staticPublicKey.hexString
        return all.contains { $0.counterparts[deviceId] == hex }
    }

    /// Every counterpart's static key, for recognizing them on the LAN.
    var counterpartKeys: [String: Data] {
        var out: [String: Data] = [:]
        for e in all {
            for (id, hex) in e.counterparts { if let d = Data(hexString: hex) { out[id] = d } }
        }
        return out
    }

    /// Drops entries older than 7 days. Returns true when anything was removed.
    @discardableResult
    func prune() -> Bool {
        lock.lock()
        let changed = pruneLocked()
        let snapshot = entries
        lock.unlock()
        if changed { persist(snapshot) }
        return changed
    }

    private func pruneLocked() -> Bool {
        let cutoff = now().addingTimeInterval(-CollabRoomConstants.catchUpTTL)
        let before = entries.count
        entries.removeAll { $0.createdAt < cutoff }
        return entries.count != before
    }

    private func mutate(_ body: (inout [CollabCatchUpEntry]) -> Void) {
        lock.lock()
        body(&entries)
        _ = pruneLocked()
        let snapshot = entries
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [CollabCatchUpEntry]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        do {
            try CollabStorage.writeSecure(data, to: url)
        } catch {
            Log.info("collab: could not save catch-up ledger (\(error.localizedDescription))")
        }
    }
}

// MARK: - Final Package (transcript.json + embeddings.json + audio.m4a, SHA-256 verified)

enum CollabFinalPackage {
    static let fileNames = ["transcript.json", "embeddings.json", "audio.m4a"]

    /// Minimum `audio.m4a` duration (seconds) above which a 0-segment transcript is considered
    /// degenerate and must never be published over peers' copies of a room meeting.
    static let emptyTranscriptGuardMinAudioSeconds: Double = 10.0

    /// Returns `true` when `sessionDir` has a transcript + `audio.m4a` safe to publish to peers.
    /// Refuses to publish a 0-segment empty transcript when `audio.m4a` has substantial duration
    /// (`> 10 s`), preventing a failed re-transcription from wiping peers.
    static func isSafeToPublish(sessionDir: URL) -> Bool {
        guard let doc = MeetingStore.loadTranscript(in: sessionDir) else { return false }
        let audio = sessionDir.appendingPathComponent("audio.m4a")
        guard FileManager.default.fileExists(atPath: audio.path) else { return false }
        if doc.segments.isEmpty,
           let duration = MeetingStorageTier.audioDurationSeconds(of: audio),
           duration > emptyTranscriptGuardMinAudioSeconds
        {
            return false
        }
        return true
    }

    /// Freezes the host's finished room into `outgoingDir`: a privacy-scrubbed transcript (no host
    /// title, no host-local speaker renames), the speaker embeddings and the crossfaded room mix.
    static func prepare(
        sessionDir: URL, outgoingDir: URL, roomId: String, hostDeviceId: String, hostEpoch: UInt64
    ) throws -> FinalPackageOffer {
        guard var doc = MeetingStore.loadTranscript(in: sessionDir) else {
            throw CollabError.storage("The room has no transcript yet.")
        }
        let audio = sessionDir.appendingPathComponent("audio.m4a")
        guard FileManager.default.fileExists(atPath: audio.path) else {
            throw CollabError.storage("The room has no audio mix yet.")
        }
        if doc.segments.isEmpty,
           let duration = MeetingStorageTier.audioDurationSeconds(of: audio),
           duration > emptyTranscriptGuardMinAudioSeconds
        {
            throw CollabError.storage("Refusing to publish an empty transcript for a room recording with \(Int(duration)) s of audio.")
        }
        // Host-local renames (e.g. a guest named from the host's contacts) never leave the host.
        let participantNames = Dictionary(
            (doc.collab?.participants ?? []).map { ($0.deviceId.lowercased(), $0.displayName) }, uniquingKeysWith: { a, _ in a })
        var neutral = 0
        for i in doc.speakers.indices where doc.speakerRenames[doc.speakers[i].id] != nil {
            if let device = doc.speakers[i].deviceId?.lowercased(), let name = participantNames[device] {
                doc.speakers[i].displayName = name
            } else {
                neutral += 1
                doc.speakers[i].displayName = "Speaker \(neutral)"
            }
        }
        let labels = Dictionary(doc.speakers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        for i in doc.segments.indices {
            if let label = labels[doc.segments[i].speakerId] { doc.segments[i].speakerLabel = label }
        }
        doc.speakerRenames = [:]
        doc.title = "Room meeting"

        let fm = FileManager.default
        try? fm.removeItem(at: outgoingDir)
        try CollabStorage.ensureDirectory(outgoingDir)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(doc).write(to: outgoingDir.appendingPathComponent("transcript.json"), options: .atomic)
        let embeddings = sessionDir.appendingPathComponent("embeddings.json")
        let embeddingsData = (try? Data(contentsOf: embeddings)) ?? Data("{}".utf8)
        try embeddingsData.write(to: outgoingDir.appendingPathComponent("embeddings.json"), options: .atomic)
        try fm.copyItem(at: audio, to: outgoingDir.appendingPathComponent("audio.m4a"))

        var files: [FinalPackageFile] = []
        for name in fileNames {
            let data = try Data(contentsOf: outgoingDir.appendingPathComponent(name))
            files.append(FinalPackageFile(name: name, size: data.count, sha256: data.sha256Hex))
        }
        let packageId = Data((roomId + files.map(\.sha256).joined()).utf8).sha256Hex
        return FinalPackageOffer(packageId: packageId, roomId: roomId, hostDeviceId: hostDeviceId, hostEpoch: hostEpoch, files: files)
    }

    static func readChunk(outgoingDir: URL, name: String, offset: Int, maxBytes: Int = CollabRoomConstants.packageChunkBytes) -> Data? {
        guard fileNames.contains(name), let handle = try? FileHandle(forReadingFrom: outgoingDir.appendingPathComponent(name)) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(max(0, offset)))) != nil else { return nil }
        return (try? handle.read(upToCount: maxBytes)) ?? Data()
    }

    static func isValid(_ offer: FinalPackageOffer) -> Bool {
        Set(offer.files.map(\.name)) == Set(fileNames)
            && offer.files.allSatisfy { $0.size >= 0 && $0.size <= 2_000_000_000 && $0.sha256.count == 64 }
            && offer.packageId.count == 64 && offer.packageId.allSatisfy(\.isHexDigit)
    }

    // MARK: Receiver staging (resumable)

    static func stagingDirectory(root: URL, packageId: String) -> URL? {
        guard packageId.count == 64, packageId.allSatisfy(\.isHexDigit) else { return nil }
        return root.appendingPathComponent("incoming", isDirectory: true).appendingPathComponent(packageId, isDirectory: true)
    }

    static func stagedOffsets(stagingDir: URL, offer: FinalPackageOffer) -> [String: Int] {
        var out: [String: Int] = [:]
        for f in offer.files {
            let url = stagingDir.appendingPathComponent(f.name + ".part")
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
            out[f.name] = min(size, f.size)
        }
        return out
    }

    /// Appends one chunk at exactly its offset (out-of-order or duplicate chunks are ignored).
    static func stage(_ chunk: FinalPackageChunk, stagingDir: URL, offer: FinalPackageOffer) throws {
        guard let file = offer.files.first(where: { $0.name == chunk.name }) else { throw CollabError.malformedFrame }
        try CollabStorage.ensureDirectory(stagingDir)
        let url = stagingDir.appendingPathComponent(chunk.name + ".part")
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let current = Int(try handle.seekToEnd())
        guard chunk.offset == current, current + chunk.data.count <= file.size else { return }
        try handle.write(contentsOf: chunk.data)
    }

    static func isComplete(stagingDir: URL, offer: FinalPackageOffer) -> Bool {
        let offsets = stagedOffsets(stagingDir: stagingDir, offer: offer)
        return offer.files.allSatisfy { offsets[$0.name] == $0.size }
    }

    /// SHA-256 of every staged file against the offer.
    static func verify(stagingDir: URL, offer: FinalPackageOffer) -> Bool {
        offer.files.allSatisfy { f in
            guard let data = try? Data(contentsOf: stagingDir.appendingPathComponent(f.name + ".part")) else { return false }
            return data.count == f.size && data.sha256Hex == f.sha256
        }
    }

    // MARK: Import

    /// Atomically upgrades a local (partial) session to the room's final package. Re-derives `isYou`
    /// for this Mac and keeps everything personal: `notes.md`, `title.txt`, `moments.json` are never
    /// touched, the local title wins, and local speaker renames are merged over the host's labels.
    @discardableResult
    static func importPackage(
        offer: FinalPackageOffer, stagingDir: URL, into sessionDir: URL, localDeviceId: String
    ) throws -> MeetingTranscriptDocument {
        guard verify(stagingDir: stagingDir, offer: offer) else {
            throw CollabError.storage("The room package failed its checksum.")
        }
        let decoder = JSONDecoder()
        var doc = try decoder.decode(
            MeetingTranscriptDocument.self, from: Data(contentsOf: stagingDir.appendingPathComponent("transcript.json.part")))
        let embeddings = (try? decoder.decode(
            [String: [Float]].self, from: Data(contentsOf: stagingDir.appendingPathComponent("embeddings.json.part")))) ?? [:]

        let local = MeetingStore.loadTranscript(in: sessionDir)
        let events = MeetingStore.readManifest(in: sessionDir)
        var localRenames = local?.speakerRenames ?? [:]
        var startTitle: String?
        for ev in events {
            switch ev {
            case .speakerRenamed(let spk, let name): localRenames[spk] = name
            case .sessionStart(_, let t, _, _, _, _): startTitle = startTitle ?? t
            default: break
            }
        }
        doc.id = sessionDir.lastPathComponent
        doc.title = MeetingStore.loadTitleOverride(in: sessionDir) ?? local?.title ?? startTitle ?? doc.title
        doc.speakers = doc.speakers.map { s in
            var r = s.resolvingIsYou(localDeviceId: localDeviceId)
            if r.deviceId == nil { r.isYou = false }
            if let rename = localRenames[r.id] { r.displayName = rename }
            return r
        }
        for i in doc.segments.indices {
            if let rename = localRenames[doc.segments[i].speakerId] { doc.segments[i].speakerLabel = rename }
        }
        doc.speakerRenames = localRenames
        if var collab = doc.collab {
            collab.localDeviceId = localDeviceId.lowercased()
            collab.role = collab.participants.first { $0.deviceId.lowercased() == localDeviceId.lowercased() }?.role ?? .peer
            doc.collab = collab
        }

        // Audio first (atomic replace), then embeddings, then the transcript that points at them.
        let fm = FileManager.default
        let audioTemp = sessionDir.appendingPathComponent(".audio.m4a.\(UUID().uuidString).tmp")
        try fm.copyItem(at: stagingDir.appendingPathComponent("audio.m4a.part"), to: audioTemp)
        let audioURL = sessionDir.appendingPathComponent("audio.m4a")
        if fm.fileExists(atPath: audioURL.path) {
            _ = try fm.replaceItemAt(audioURL, withItemAt: audioTemp)
        } else {
            try fm.moveItem(at: audioTemp, to: audioURL)
        }
        try? fm.removeItem(at: sessionDir.appendingPathComponent("audio.wav"))
        if let data = try? JSONEncoder().encode(embeddings) {
            try data.write(to: sessionDir.appendingPathComponent("embeddings.json"), options: .atomic)
        }
        try MeetingStore.saveTranscript(doc, in: sessionDir)

        if var state = CollabSessionState.load(in: sessionDir) {
            state.phase = .packageImported
            state.save(in: sessionDir)
        } else {
            CollabSessionState(
                roomId: offer.roomId, role: doc.collab?.role ?? .peer, hostDeviceId: offer.hostDeviceId,
                hostEpoch: offer.hostEpoch, localDeviceId: localDeviceId, phase: .packageImported,
                roomOffsetSeconds: nil, updatedAt: "").save(in: sessionDir)
        }
        try? fm.removeItem(at: stagingDir)
        return doc
    }
}

// MARK: - Hex Helpers

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let b = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(b)
            index = next
        }
        self.init(bytes)
    }
}
