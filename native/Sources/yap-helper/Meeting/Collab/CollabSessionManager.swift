import Foundation

// MARK: - UI Snapshot

struct CollabRoomParticipant: Equatable, Identifiable, Sendable {
    var deviceId: String
    var displayName: String
    var role: CollabRole
    var isLocal: Bool
    var hasVoiceID: Bool

    var id: String { deviceId }
}

struct CollabMergeSuggestion: Equatable, Sendable {
    var roomId: String
    var otherDeviceId: String
    var otherName: String
    /// This Mac started first, so it hosts the merged room.
    var localWillHost: Bool
    var localConsented: Bool
}

/// Everything the participant bar and banners need, published only when it changes (never per
/// audio level: levels are pulled by the view's `TimelineView`).
struct CollabRoomSnapshot: Equatable, Sendable {
    enum Phase: String, Sendable {
        case idle
        case hosting
        case standbyHost
        case peer
        case finalizing
        case awaitingFinalPackage
    }

    var phase: Phase = .idle
    var roomId: String?
    var hostEpoch: UInt64 = 0
    var hostDeviceId: String?
    var localDeviceId: String = ""
    var participants: [CollabRoomParticipant] = []
    var activeMicDeviceId: String?
    var isMuted = false
    var isRoomPaused = false
    var pausedByName: String?
    var pausedAtSessionSeconds: Double?
    var pauseEvents: [MeetingPauseEvent] = []
    var isRecording = false
    var mergeSuggestion: CollabMergeSuggestion?

    static let idle = CollabRoomSnapshot()

    var isInLiveRoom: Bool { phase == .hosting || phase == .standbyHost || phase == .peer }
    var isHost: Bool { phase == .hosting }
    var hostName: String? { participants.first { $0.role == .host }?.displayName }
}

// MARK: - Session Manager

/// The live-room engine: Host / Standby Host / Peer roles, lossless PCM streaming with standby
/// mirroring, clock sync, 10 Hz telemetry and active-mic captions, failover, Smart Merge, and final
/// package delivery with 7-day catch-up.
///
/// Everything runs on one private `.utility` queue. The only entry point on the audio path is
/// `ingestLocal`, called from the recorder's writer queue: it copies into a bounded pending buffer
/// under a lock and returns, so a slow network can never stall local capture or disk writes.
final class CollabSessionManager: @unchecked Sendable {
    // MARK: Types

    enum Role: Equatable, Sendable {
        case idle
        case hosting(roomId: String, hostEpoch: UInt64)
        case standbyHost(roomId: String, hostEpoch: UInt64, hostDeviceId: String)
        case peer(roomId: String, hostEpoch: UInt64, hostDeviceId: String)
        case finalizing(roomId: String, hostEpoch: UInt64)
        case awaitingFinalPackage(roomId: String, hostDeviceId: String)

        var roomId: String? {
            switch self {
            case .idle: return nil
            case .hosting(let r, _), .standbyHost(let r, _, _), .peer(let r, _, _), .finalizing(let r, _),
                 .awaitingFinalPackage(let r, _):
                return r
            }
        }

        var isLive: Bool {
            switch self {
            case .hosting, .standbyHost, .peer: return true
            default: return false
            }
        }

        var isReceiver: Bool {
            switch self {
            case .hosting, .standbyHost: return true
            default: return false
            }
        }

        var isHosting: Bool {
            if case .hosting = self { return true }
            return false
        }
    }

    struct Configuration {
        var identity: CollabIdentity
        var displayName: String
        var storageDirectory: URL = CollabStorage.defaultDirectory
        var meetingsRoot: URL = MeetingStore.rootDirectory
        var clock: @Sendable () -> UInt64 = { CollabMonotonicClock.nowNanoseconds() }
        var wallClock: @Sendable () -> Date = { Date() }
        var outboundRingSeconds: Double = 120
        var shareSystemAudio = true
        var voiceCard: VoiceprintSyncCard?
        var serviceToken: String?
        /// Share and apply who-spoke names and voice samples for finished room meetings.
        var autoSyncRoomSpeakers = true
        /// Most samples (per channel, per receiver) sent in one tick beyond the live edge.
        var backfillBudgetSamples = 16_000 * 4
        var packageBytesPerTick = 1 << 20
    }

    struct LocalSession {
        var sessionId: String
        var directory: URL
        /// Local monotonic ns at session second 0.
        var originNanos: UInt64
        var startedAt: Date
    }

    private final class LinkState {
        let link: CollabRoomLink
        /// Only links admitted for joining (pairing + Allow, or a known room member) may `join`.
        let canJoin: Bool
        var status: CollabRoomStatus?

        init(link: CollabRoomLink, canJoin: Bool) {
            self.link = link
            self.canJoin = canJoin
        }

        var remote: CollabPeerInfo { link.remote }
    }

    /// Bounded ring of this Mac's own quantized capture, by capture sample index.
    final class OutboundTrack {
        let channel: CollabPCMFrame.Channel
        let capacity: Int
        private var storage: [Int16]
        private(set) var startIndex: Int64 = 0
        private(set) var endIndex: Int64 = 0
        private(set) var hasData = false
        /// One (sample index, monotonic ns) anchor per second of capture, kept for the whole session.
        private(set) var anchors: [(index: Int64, ns: UInt64)] = []
        private var epochs: [(from: Int64, epoch: UInt32)]

        init(channel: CollabPCMFrame.Channel, capacity: Int, initialEpoch: UInt32 = 0) {
            self.channel = channel
            self.capacity = max(CollabRoomConstants.frameSamples * 4, capacity)
            self.epochs = [(Int64.min, initialEpoch)]
            storage = [Int16](repeating: 0, count: self.capacity)
        }

        var currentEpoch: UInt32 { epochs[epochs.count - 1].epoch }

        func bumpEpoch(at index: Int64) {
            if epochs[epochs.count - 1].from == index { return }
            epochs.append((index, currentEpoch &+ 1))
        }

        func epoch(at index: Int64) -> UInt32 {
            epochs.last { $0.from <= index }?.epoch ?? 0
        }

        func nextEpochBoundary(after index: Int64) -> Int64? {
            epochs.first { $0.from > index }?.from
        }

        func append(_ samples: [Int16], start: Int64, ns: UInt64) {
            var slice = samples[...]
            var st = start
            var n0 = ns
            if hasData {
                if st < endIndex {
                    let skip = Int(min(Int64(slice.count), endIndex - st))
                    slice = slice.dropFirst(skip)
                    st += Int64(skip)
                    n0 &+= UInt64(skip) &* CollabRoomConstants.nanosPerSample
                } else if st > endIndex {
                    // Capture discontinuity: the ring cannot represent a hole, so start afresh.
                    startIndex = st
                    endIndex = st
                    bumpEpoch(at: st)
                }
            } else {
                startIndex = st
                endIndex = st
                hasData = true
            }
            guard !slice.isEmpty else { return }
            if anchors.isEmpty || st - anchors[anchors.count - 1].index >= Int64(CollabRoomConstants.sampleRate) {
                anchors.append((st, n0))
            }
            var idx = st
            for s in slice {
                storage[position(idx)] = s
                idx += 1
            }
            endIndex = idx
            if endIndex - startIndex > Int64(capacity) { startIndex = endIndex - Int64(capacity) }
        }

        private func position(_ index: Int64) -> Int {
            let c = Int64(capacity)
            return Int(((index % c) + c) % c)
        }

        func read(from: Int64, count: Int) -> [Int16]? {
            guard count > 0, from >= startIndex, from + Int64(count) <= endIndex else { return nil }
            var out = [Int16](repeating: 0, count: count)
            for i in 0..<count { out[i] = storage[position(from + Int64(i))] }
            return out
        }

        func nanos(at index: Int64) -> UInt64 {
            guard let a = anchors.last(where: { $0.index <= index }) ?? anchors.first else { return 0 }
            let delta = (index - a.index) * Int64(CollabRoomConstants.nanosPerSample)
            return UInt64(bitPattern: Int64(bitPattern: a.ns) &+ delta)
        }

        func index(atNanos ns: UInt64) -> Int64? {
            guard let a = anchors.last(where: { CollabMonotonicClock.signedDelta(ns, $0.ns) >= 0 }) ?? anchors.first else { return nil }
            return a.index + CollabMonotonicClock.signedDelta(ns, a.ns) / Int64(CollabRoomConstants.nanosPerSample)
        }
    }

    private struct MergeCandidate {
        enum Phase { case clocking, probing, proposed }
        var phase: Phase
        var localWillHost: Bool
        var startedAt: UInt64
        var proposal: CollabMergeProposal?
        var localConsent = false
        var remoteConsent = false
    }

    private struct PendingIngest {
        var channel: MeetingChannel
        var samples: [Float]
        var start: Int64
        var ns: UInt64
    }

    private struct IncomingPackage {
        var offer: FinalPackageOffer
        var from: String
    }

    // MARK: State

    let queue = DispatchQueue(label: "yap.collab.session", qos: .utility)
    /// Where callbacks run (main in the app; a private queue in tests).
    var callbackQueue = DispatchQueue.main

    var onSnapshot: ((CollabRoomSnapshot) -> Void)?
    /// A live caption broadcast by the host, already in this Mac's session seconds.
    var onLiveSegment: ((MeetingSegment) -> Void)?
    /// M1: Instant host live-transcript catch-up batch delivered right after joining an active room.
    var onLiveTranscriptCatchUp: (([MeetingSegment]) -> Void)?
    /// The host ended the room (or this Mac left it): stop local recording and await the package.
    var onRoomEnded: ((_ roomId: String) -> Void)?
    var onPackageImported: ((_ sessionId: String, MeetingTranscriptDocument) -> Void)?
    /// A peer's room speaker cards renamed speakers in a finished room meeting on this Mac.
    var onRoomSpeakersSynced: ((_ sessionId: String) -> Void)?
    /// Asks the network layer to dial a roster member (the standby, or a new host).
    var onNeedLink: ((CollabRosterEntry) -> Void)?
    /// Thread-safe: true while a local session is recording or finalizing (imports wait).
    var isSessionBusy: (@Sendable (String) -> Bool)?

    let ledger: CollabCatchUpLedger
    private var config: Configuration
    private var role: Role = .idle
    private var session: LocalSession?
    private var roster: CollabRoster?
    private var signedRoster: SignedCollabRoster?
    private var joinOrder: [String] = []
    private var everMembers: [String: CollabRosterEntry] = [:]
    private var links: [String: LinkState] = [:]
    private var lastNeedLink: [String: UInt64] = [:]
    private var pendingJoinHost: String?

    private var tracks: [CollabPCMFrame.Channel: OutboundTrack] = [:]
    private var localCaptureEpochSeed: UInt32 = 0
    private var roomStartIndex: [UInt8: Int64] = [:]
    private var cursors: [String: [UInt8: Int64]] = [:]
    /// M5: Remaining historical backfill range `(low..<high)` per receiver & channel, drained
    /// newest-first (`high` walking down to `low`) after live-edge frames.
    private var backfillWindows: [String: [UInt8: (low: Int64, high: Int64)]] = [:]
    private var acked: [String: [UInt8: Int64]] = [:]
    private var diskReaders: [UInt8: CollabLocalChunkReader] = [:]
    private var receivedHostLiveCatchUp = false
    private var seenLiveSegmentIds: Set<String> = []

    private var writers: [String: CollabPeerTrackWriter] = [:]
    private var receivedThrough: [String: [UInt8: Int64]] = [:]
    private var lastAckSent: [String: [UInt8: Int64]] = [:]
    private var lastAckTick: UInt64 = 0

    private var receiverClock: [String: CollabClockEstimator] = [:]
    private var senderClock: [String: CollabClockEstimator] = [:]
    private var fallbackOffset: [String: Int64] = [:]
    private var pendingPongs: [String: [UInt32: (UInt64, UInt64, UInt64)]] = [:]
    private var burstOutstanding: [String: Int] = [:]
    private var lastClockRefresh: [String: UInt64] = [:]
    private var pingSequence: UInt32 = 0

    private let meter = CollabLevelMeter()
    private var localTelemetry: AudioLevelTelemetry?
    private var remoteTelemetry: [String: (AudioLevelTelemetry, UInt64)] = [:]
    private var selector = CollabActiveMicSelector()
    private var activeMicDeviceId: String?
    private var lastTelemetrySent: UInt64 = 0

    private var lastHeartbeatSent: UInt64 = 0
    private var lastHostHeartbeat: UInt64 = 0
    private var hostLinkLostAt: UInt64?
    private var hostAnchor: (hostNs: UInt64, hostSeconds: Double)?
    private var visibilityQuery: (startedAt: UInt64, asked: Set<String>, answers: [String: Bool])?
    private var roomOffsetRecorded = false
    private var recordedMembers: Set<String> = []

    private var isMuted = false
    private var muteStartNanos: UInt64?
    private var dictationStartNanos: UInt64?
    private var isRoomPaused = false
    private var activePauseEvent: MeetingPauseEvent?
    private var pauseEvents: [MeetingPauseEvent] = []

    private var captionRings: [String: PreviewFloatRing] = [:]
    private var merges: [String: MergeCandidate] = [:]
    private var mergeCheckedAt: [String: UInt64] = [:]

    private var voiceCards: [String: VoiceprintSyncCard] = [:]
    /// roomId -> session ids holding that room's final transcript (room speaker auto-sync).
    private var roomSpeakerSyncSessions: [String: Set<String>] = [:]
    /// roomId -> the room's other Macs, kept after the catch-up ledger entry is gone.
    private var roomSpeakerSyncPeers: [String: Set<String>] = [:]
    private var outgoing: [String: (offer: FinalPackageOffer, dir: URL)] = [:]
    private var transfers: [String: [String: [String: Int]]] = [:]
    private var incoming: [String: IncomingPackage] = [:]
    private var pendingImports: Set<String> = []
    private var lastImportAttempt: UInt64 = 0

    private var timer: DispatchSourceTimer?
    private var lastSnapshot = CollabRoomSnapshot.idle
    private let snapshotLock = NSLock()
    private var publishedSnapshot = CollabRoomSnapshot.idle

    private let ingestLock = NSLock()
    private var ingestPending: [PendingIngest] = []
    private var ingestPendingSamples = 0
    private var ingestScheduled = false
    private var ingestOverflowed = false
    /// ~8 s of backlog before the oldest pending audio is dropped (the network side only; the
    /// recorder has already written it to disk).
    private static let maxPendingSamples = 16_000 * 8

    private let levelsLock = NSLock()
    private var levelsSnapshot: [String: AudioLevelTelemetry] = [:]

    init(configuration: Configuration, ledger: CollabCatchUpLedger? = nil) {
        config = configuration
        self.ledger = ledger ?? CollabCatchUpLedger(directory: configuration.storageDirectory, now: configuration.wallClock)
        lastSnapshot.localDeviceId = configuration.identity.deviceId
        publishedSnapshot = lastSnapshot
    }

    private var me: String { config.identity.deviceId }
    private func now() -> UInt64 { config.clock() }

    // MARK: - Public API

    /// The latest published snapshot (thread-safe).
    var snapshot: CollabRoomSnapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return publishedSnapshot
    }

    /// Latest audio telemetry per device (this Mac included). Pulled by the participant bar.
    func levels() -> [String: AudioLevelTelemetry] {
        levelsLock.lock()
        defer { levelsLock.unlock() }
        return levelsSnapshot
    }

    func update(
        displayName: String? = nil, voiceCard: VoiceprintSyncCard?? = nil, shareSystemAudio: Bool? = nil,
        serviceToken: String?? = nil, autoSyncRoomSpeakers: Bool? = nil
    ) {
        queue.async { [self] in
            if let autoSyncRoomSpeakers { config.autoSyncRoomSpeakers = autoSyncRoomSpeakers }
            if let displayName { config.displayName = displayName }
            if let voiceCard { config.voiceCard = voiceCard }
            if let shareSystemAudio { config.shareSystemAudio = shareSystemAudio }
            if let serviceToken { config.serviceToken = serviceToken }
        }
    }

    func beginLocalSession(sessionId: String, directory: URL, originNanos: UInt64, startedAt: Date) {
        queue.async { [self] in
            session = LocalSession(sessionId: sessionId, directory: directory, originNanos: originNanos, startedAt: startedAt)
            localCaptureEpochSeed &+= 1
            let cap = Int(config.outboundRingSeconds * Double(CollabRoomConstants.sampleRate))
            tracks = [
                .mic: OutboundTrack(channel: .mic, capacity: cap, initialEpoch: localCaptureEpochSeed),
                .sys: OutboundTrack(channel: .sys, capacity: cap, initialEpoch: localCaptureEpochSeed),
            ]
            diskReaders = [
                CollabPCMFrame.Channel.mic.rawValue: CollabLocalChunkReader(directory: directory.appendingPathComponent("mic", isDirectory: true)),
                CollabPCMFrame.Channel.sys.rawValue: CollabLocalChunkReader(directory: directory.appendingPathComponent("sys", isDirectory: true)),
            ]
            roomStartIndex = [:]
            cursors = [:]
            backfillWindows = [:]
            acked = [:]
            receivedHostLiveCatchUp = false
            seenLiveSegmentIds = []
            captionRings = [:]
            if !role.isLive {
                roster = nil
                signedRoster = nil
                joinOrder = []
                everMembers = [:]
                writers = [:]
                receivedThrough = [:]
                lastAckSent = [:]
                receiverClock = [:]
                senderClock = [:]
                fallbackOffset = [:]
                hostAnchor = nil
                activeMicDeviceId = nil
                selector = CollabActiveMicSelector()
                isRoomPaused = false
                activePauseEvent = nil
                pauseEvents = []
            }
            merges = [:]
            mergeCheckedAt = [:]
            voiceCards = [:]
            recordedMembers = []
            roomOffsetRecorded = false
            if case .awaitingFinalPackage = role { role = .idle }
            if case .finalizing = role { role = .idle }
            startTimerIfNeeded()
            broadcastStatus()
            emitSnapshot()
        }
    }

    /// The local recording stopped (after leaving / ending the room).
    func endLocalSession() {
        queue.async { [self] in
            closeAllWriters()
            if role.isLive { leaveRoomLocked(reason: "stopped", handoff: role.isHosting) }
            session = nil
            tracks = [:]
            diskReaders = [:]
            captionRings = [:]
            merges = [:]
            isRoomPaused = false
            activePauseEvent = nil
            pauseEvents = []
            ingestLock.lock()
            ingestPending.removeAll()
            ingestPendingSamples = 0
            ingestLock.unlock()
            broadcastStatus()
            emitSnapshot()
        }
    }

    /// Called on the recorder's writer queue for every drained batch (already source-zeroed).
    /// Never blocks: copies into a bounded buffer and schedules the network side.
    func ingestLocal(channel: MeetingChannel, samples: [Float], startSampleIndex: Int64, monotonicNanos: UInt64) {
        guard !samples.isEmpty, channel != .mixed else { return }
        ingestLock.lock()
        ingestPending.append(PendingIngest(channel: channel, samples: samples, start: startSampleIndex, ns: monotonicNanos))
        ingestPendingSamples += samples.count
        while ingestPendingSamples > Self.maxPendingSamples, !ingestPending.isEmpty {
            ingestPendingSamples -= ingestPending.removeFirst().samples.count
            ingestOverflowed = true
        }
        let schedule = !ingestScheduled
        ingestScheduled = true
        ingestLock.unlock()
        if schedule { queue.async { [self] in drainIngest() } }
    }

    /// `canJoin: false` for background links (catch-up delivery, Smart Merge probes): they can
    /// exchange packages and propose a merge, but never walk into a room without approval.
    func attach(_ link: CollabRoomLink, canJoin: Bool = true) {
        queue.async { [self] in attachLocked(link, canJoin: canJoin) }
    }

    /// Asks the host on an attached link to admit this Mac (a normal 1-click / PIN join).
    func requestJoin(hostDeviceId: String) {
        queue.async { [self] in
            guard let session, let ls = links[hostDeviceId] else { return }
            pendingJoinHost = hostDeviceId
            ls.link.send(.room(.join(CollabRoomJoin(
                deviceId: me, displayName: config.displayName, sessionOriginNanos: session.originNanos,
                sharesSystemAudio: config.shareSystemAudio, serviceToken: config.serviceToken))))
            if let card = config.voiceCard { ls.link.send(.room(.voiceCard(deviceId: me, card: card))) }
        }
    }

    func setMuted(_ on: Bool) {
        queue.async { [self] in
            guard isMuted != on else { return }
            isMuted = on
            let t = now()
            if on {
                muteStartNanos = t
            } else if let start = muteStartNanos {
                muteStartNanos = nil
                recordZeroSpan(kind: .mute, start: start, end: t)
            }
            emitSnapshot()
        }
    }

    func setDictationActive(_ on: Bool) {
        queue.async { [self] in
            let t = now()
            if on {
                if dictationStartNanos == nil, role.isLive { dictationStartNanos = t }
            } else if let start = dictationStartNanos {
                dictationStartNanos = nil
                recordZeroSpan(kind: .dictation, start: start, end: t)
            }
        }
    }

    /// Any room participant (host, standby, or peer) may pause or resume recording for everyone.
    /// The host is authoritative: peers ask the host, and the host records the audit event and
    /// broadcasts the state change to every Mac in the room.
    func setRoomPaused(_ paused: Bool) {
        queue.async { [self] in
            guard role.isLive, let roster else { return }
            if role.isHosting {
                applyRoomPauseLocked(
                    paused: paused,
                    actorDeviceId: me,
                    actorName: config.displayName,
                    eventId: nil,
                    sessionSeconds: sessionSecondsNow(),
                    wallTime: isoNow(),
                    broadcast: true)
            } else {
                let state = CollabRoomPauseState(
                    roomId: roster.roomId,
                    isPaused: paused,
                    eventId: activePauseEvent?.id ?? UUID().uuidString.lowercased(),
                    actorDeviceId: me,
                    actorName: config.displayName,
                    sessionSeconds: sessionSecondsNow(),
                    wallTime: isoNow())
                links[roster.hostDeviceId]?.link.send(.room(.roomPause(state)))
            }
        }
    }

    /// Peer: leave and keep the local partial recording (awaiting the host's package).
    /// Host: hand the room to the standby.
    func leaveRoom(reason: String = "left") {
        queue.async { [self] in leaveRoomLocked(reason: reason, handoff: role.isHosting) }
    }

    /// Host: ends the room for everyone. The controller then finalizes and calls `publishFinalPackage`.
    func endRoom() {
        queue.async { [self] in
            guard case .hosting(let roomId, let epoch) = role else { return }
            drainIngest()
            for id in receivers where links[id] != nil { pump(to: id) }
            for ls in links.values where isMember(ls.remote.deviceId) {
                ls.link.send(.room(.roomEnded(roomId: roomId, hostEpoch: epoch)))
            }
            closeAllWriters()
            isRoomPaused = false
            activePauseEvent = nil
            role = .finalizing(roomId: roomId, hostEpoch: epoch)
            saveState(phase: .live)
            emitSnapshot()
        }
    }

    /// Lid closing: leave gracefully (a host hands off to its standby) and flush every WAV.
    func prepareForSleep() {
        queue.sync { [self] in
            if role.isLive { leaveRoomLocked(reason: "sleep", handoff: role.isHosting) }
            closeAllWriters()
        }
    }

    func respondToMerge(accept: Bool) {
        queue.async { [self] in
            guard let (id, candidate) = merges.first(where: { $0.value.phase == .proposed }),
                  let proposal = candidate.proposal
            else { return }
            links[id]?.link.send(.room(.mergeConsent(roomId: proposal.roomId, accepted: accept)))
            if accept {
                merges[id]?.localConsent = true
                maybePerformMerge(id)
            } else {
                merges[id] = nil
                mergeCheckedAt[id] = .max
            }
            emitSnapshot()
        }
    }

    /// Host, after `MeetingFinalizer.processMultiMicSession` finished: package and deliver.
    func publishFinalPackage(sessionId: String) {
        queue.async { [self] in publishFinalPackageLocked(sessionId: sessionId) }
    }

    /// Host: snapshots the active mic's recent audio, transcribes it off this queue with
    /// `transcribe` (the off-ANE preview worker), and broadcasts the caption to every peer.
    func runCaptionPass(transcribe: ([Float]) -> String?) -> MeetingSegment? {
        let job: (device: String, name: String, samples: [Float], start: Double)? = queue.sync { [self] in
            guard role.isHosting, !isRoomPaused, let device = activeMicDeviceId ?? (captionRings[me] != nil ? me : nil) else { return nil }
            var out: (String, String, [Float], Double)?
            for (id, ring) in captionRings {
                let (samples, start) = ring.drain()
                if id == device, samples.count >= CollabRoomConstants.sampleRate {
                    out = (id, displayName(for: id), samples, start)
                }
            }
            return out
        }
        guard let job, MeetingASRRunner.hasSpeechEnergy(job.samples, thresholdRMS: 0.01),
              let text = transcribe(job.samples)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        let segment = MeetingSegment(
            speakerId: MeetingMultiMicFusion.speakerId(forDevice: job.device),
            speakerLabel: job.device == me ? "You (live)" : "\(job.name) (live)",
            start: job.start, end: job.start + Double(job.samples.count) / Double(CollabRoomConstants.sampleRate),
            text: text, channel: .mic, isProvisional: true)
        queue.sync { [self] in
            guard case .hosting(let roomId, _) = role else { return }
            var shared = segment
            shared.speakerLabel = "\(job.name) (live)"
            let message = CollabRoomWire.room(.liveSegment(LiveSegmentBroadcast(roomId: roomId, sourceDeviceId: job.device, segment: shared)))
            for ls in links.values where isMember(ls.remote.deviceId) { ls.link.send(message) }
            if let dir = session?.directory { try? MeetingStore.appendLiveSegment(segment, in: dir) }
        }
        return segment
    }

    /// Network admission for an inbound connection that skipped pairing: a current roster member,
    /// a former member (a demoted host), or a catch-up counterpart, proven by its static key.
    func isKnownRoomMember(deviceId: String, staticPublicKey: Data) -> Bool {
        let id = deviceId.lowercased()
        let known: Bool = queue.sync { [self] in
            (roster?.participants.contains { $0.deviceId == id && $0.staticPublicKey == staticPublicKey } ?? false)
                || everMembers[id]?.staticPublicKey == staticPublicKey
        }
        return known || ledger.isCounterpart(deviceId: id, staticPublicKey: staticPublicKey)
    }

    /// The same by the key alone, for when no device id has been given yet.
    func knowsRoomMember(staticPublicKey: Data) -> Bool {
        queue.sync { [self] in
            (roster?.participants.contains { $0.staticPublicKey == staticPublicKey } ?? false)
                || everMembers.values.contains { $0.staticPublicKey == staticPublicKey }
        } || ledger.counterpartKeys.values.contains(staticPublicKey)
    }

    var currentRole: Role { queue.sync { role } }
    /// M1/M5: True once this peer received the host's accumulated live-transcript catch-up snapshot.
    var hasReceivedHostLiveCatchUp: Bool { queue.sync { receivedHostLiveCatchUp } }

    func isLinked(_ deviceId: String) -> Bool { queue.sync { links[deviceId.lowercased()] != nil } }
    var hasLinks: Bool { queue.sync { !links.isEmpty } }

    /// Test / shutdown hook: runs one scheduler pass synchronously.
    func tick() {
        queue.sync { [self] in tickLocked() }
    }

    func shutdown() {
        queue.sync { [self] in
            closeAllWriters()
            for ls in links.values { ls.link.close() }
            links.removeAll()
            timer?.cancel()
            timer = nil
        }
    }

    // MARK: - Ingest (manager queue)

    private func drainIngest() {
        ingestLock.lock()
        let batch = ingestPending
        let overflowed = ingestOverflowed
        ingestPending.removeAll(keepingCapacity: true)
        ingestPendingSamples = 0
        ingestScheduled = false
        ingestOverflowed = false
        ingestLock.unlock()
        guard session != nil else { return }
        if overflowed { for t in tracks.values { t.bumpEpoch(at: t.endIndex) } }
        let zeroMic = isMuted || dictationStartNanos != nil
        for item in batch {
            let channel = CollabPCMFrame.Channel(item.channel)
            var floats = item.samples
            // Defense in depth: the recorder already zeroed at the source; never let a muted mic out.
            if channel == .mic, zeroMic { floats = [Float](repeating: 0, count: floats.count) }
            tracks[channel]?.append(CollabPCMFrame.quantize(floats), start: item.start, ns: item.ns)
            guard channel == .mic else { continue }
            if let reading = meter.process(floats, muted: zeroMic).last {
                localTelemetry = AudioLevelTelemetry(
                    deviceId: me, rmsDB: reading.rmsDB, snrDB: reading.snrDB, noiseFloorDB: reading.floorDB,
                    isMuted: zeroMic, isNoisy: reading.isNoisy, isVoiceActive: reading.isVoiceActive, monotonicNanos: item.ns)
                setLevel(localTelemetry!)
            }
            if role.isHosting {
                let end = localSessionSeconds(localNs: item.ns) + Double(floats.count) / Double(CollabRoomConstants.sampleRate)
                captionRing(me).append(floats, sessionSeconds: end)
            }
        }
    }

    // MARK: - Links

    private func attachLocked(_ link: CollabRoomLink, canJoin: Bool) {
        let id = link.remote.deviceId
        if let old = links[id], old.link !== link { old.link.close() }
        links[id] = LinkState(link: link, canJoin: canJoin)
        link.start(
            onMessage: { [weak self, weak link] message in
                guard let self, let link else { return }
                self.queue.async { self.handle(message, from: id, link: link) }
            },
            onClose: { [weak self, weak link] in
                guard let self, let link else { return }
                self.queue.async { self.linkClosed(id, link: link) }
            })
        if id == roster?.hostDeviceId { hostLinkLostAt = nil; lastHostHeartbeat = now() }
        link.send(.room(.status(localStatus())))
        link.send(.room(.catchUpDigest(CollabCatchUpDigest(offering: ledger.offering(to: id), awaiting: ledger.awaiting(from: id)))))
        if role.isLive, isMember(id) {
            if let signedRoster { link.send(.room(.roster(signedRoster))) }
            if role.isReceiver { requestClockBurst(from: id, count: CollabRoomConstants.clockJoinBurst) }
            // Rewind to what this receiver confirmed on disk: everything since is backfilled.
            if receivers.contains(id) { rewindCursor(for: id) }
            if role.isHosting { sendHeartbeat(to: link) }
        }
        startTimerIfNeeded()
        emitSnapshot()
    }

    private func linkClosed(_ id: String, link: CollabRoomLink) {
        guard links[id]?.link === link else { return }
        links[id] = nil
        transfers[id] = nil
        remoteTelemetry[id] = nil
        // Reset clock estimators on link drop so sleep/wake CLOCK_UPTIME_RAW shifts never leave
        // stale offsets pinned in a 64-sample window when the peer reconnects.
        receiverClock[id] = nil
        senderClock[id] = nil
        fallbackOffset[id] = nil
        burstOutstanding[id] = nil
        lastClockRefresh[id] = nil
        pendingPongs[id] = nil
        if id == roster?.hostDeviceId, !role.isHosting { hostLinkLostAt = now() }
        if role.isReceiver { writers.filter { $0.key.hasPrefix(id + "|") }.forEach { $0.value.close() } }
        emitSnapshot()
    }

    /// Evicts closed peer writers and stale clock/ack state when a member leaves or rejoins with a
    /// fresh recording session so restarted `sampleIndex = 0` frames are never trimmed as duplicates.
    private func evictPeerWriterAndClock(for id: String) {
        let keys = writers.keys.filter { $0.hasPrefix(id + "|") }
        for k in keys {
            writers.removeValue(forKey: k)?.close()
        }
        receivedThrough[id] = nil
        lastAckSent[id] = nil
        receiverClock[id] = nil
        senderClock[id] = nil
        fallbackOffset[id] = nil
        burstOutstanding[id] = nil
        lastClockRefresh[id] = nil
        pendingPongs[id] = nil
    }

    private func rewindCursor(for id: String) {
        let liveLead = Int64(CollabRoomConstants.sampleRate * 2)
        for ch in [CollabPCMFrame.Channel.mic, .sys] {
            let key = ch.rawValue
            if let a = acked[id]?[key] {
                let existingLow = backfillWindows[id]?[key]?.low
                let targetLow = existingLow.map { min($0, a) } ?? a
                if let track = tracks[ch], track.hasData, track.endIndex - targetLow > liveLead {
                    let liveStart = track.endIndex - liveLead
                    cursors[id, default: [:]][key] = liveStart
                    backfillWindows[id, default: [:]][key] = (low: targetLow, high: liveStart)
                } else {
                    cursors[id, default: [:]][key] = targetLow
                    backfillWindows[id]?[key] = nil
                }
            } else {
                cursors[id]?[key] = nil
                backfillWindows[id]?[key] = nil
            }
        }
        // A reconnect starts a new capture epoch for new audio (older audio keeps its epoch).
        for t in tracks.values where t.hasData { t.bumpEpoch(at: t.endIndex) }
    }

    private func ensureLinks() {
        guard role.isLive, let roster else { return }
        let t = now()
        for id in receivers where links[id] == nil {
            if let last = lastNeedLink[id], t &- last < 5_000_000_000 { continue }
            lastNeedLink[id] = t
            if let entry = roster.participants.first(where: { $0.deviceId == id }) {
                let callback = onNeedLink
                callbackQueue.async { callback?(entry) }
            }
        }
    }

    // MARK: - Message Dispatch

    private func handle(_ wire: CollabRoomWire, from id: String, link: CollabRoomLink) {
        guard links[id]?.link === link else { return }
        switch wire {
        case .pcm(let frame):
            handlePCM(frame, from: id)
        case .telemetry(let t):
            guard t.deviceId == id else { return }
            handleTelemetry(t, from: id)
        case .control(let message):
            switch message {
            case .clockPing(let ping):
                let t2 = now()
                let t3 = now()
                pendingPongs[id, default: [:]][ping.sequence] = (ping.t0, t2, t3)
                if (pendingPongs[id]?.count ?? 0) > 128 { pendingPongs[id] = [ping.sequence: (ping.t0, t2, t3)] }
                link.send(.control(.clockPong(CollabClockPong(sequence: ping.sequence, t0: ping.t0, t1: t2, t2: t3))))
            case .clockPong(let pong):
                let sample = CollabClockSample(pong: pong, receivedAtPeerNanos: now())
                senderClock[id, default: CollabClockEstimator()].add(sample)
                link.send(.room(.clockSample(CollabClockSampleReport(
                    sequence: pong.sequence, t1: sample.t1, t2: sample.t2, t3: sample.t3, t4: sample.t4))))
                maybeRecordRoomOffset()
            case .room(let room):
                handleRoom(room, from: id, link: link)
            case .bye:
                link.close()
            default:
                break
            }
        }
    }

    private func handleRoom(_ message: CollabRoomMessage, from id: String, link: CollabRoomLink) {
        switch message {
        case .status(let status):
            guard status.deviceId.lowercased() == id else { return }
            links[id]?.status = status
            handleStatus(status, from: id)
        case .join(let join):
            guard join.deviceId.lowercased() == id else { return }
            handleJoin(join, from: id)
        case .memberAttach:
            if role.isReceiver, isMember(id), receiverClock[id] == nil {
                requestClockBurst(from: id, count: CollabRoomConstants.clockJoinBurst)
            }
        case .roster(let signed):
            handleRoster(signed, from: id)
        case .heartbeat(let hb):
            handleHeartbeat(hb, from: id)
        case .peerLeave(let reason, let handoff):
            handlePeerLeave(from: id, reason: reason, handoff: handoff)
        case .clockBurstRequest(let count):
            for _ in 0..<max(1, min(count, 32)) {
                pingSequence &+= 1
                link.send(.control(.clockPing(CollabClockPing(sequence: pingSequence, t0: now()))))
            }
        case .clockSample(let report):
            handleClockSample(report, from: id)
        case .chunkAck(let ack):
            guard ack.deviceId.lowercased() == me else { return }
            let prev = acked[id]?[ack.channel] ?? .min
            acked[id, default: [:]][ack.channel] = max(prev, ack.writtenThrough)
        case .sourceZeroSpan(let span):
            guard span.deviceId.lowercased() == id, role.isReceiver, let dir = session?.directory else { return }
            let s = localSessionSeconds(forRemoteNanos: span.startNanos, from: id)
            let e = localSessionSeconds(forRemoteNanos: span.endNanos, from: id)
            appendEvent(span.kind == .mute
                ? .peerMuteSpan(deviceId: id, startSessionSeconds: s, endSessionSeconds: max(s, e))
                : .dictationMutedSpan(deviceId: id, span: MeetingDictationSpan(startSessionSeconds: s, endSessionSeconds: max(s, e))),
                dir: dir)
        case .relayTelemetry(let data):
            guard id == roster?.hostDeviceId, let t = AudioLevelTelemetry.decode(data), t.deviceId != me else { return }
            remoteTelemetry[t.deviceId] = (t, now())
            setLevel(t)
        case .activeMic(let device):
            guard id == roster?.hostDeviceId, activeMicDeviceId != device else { return }
            activeMicDeviceId = device
            emitSnapshot()
        case .liveSegment(let broadcast):
            handleLiveSegment(broadcast, from: id)
        case .liveTranscriptCatchUp(let catchUp):
            handleLiveTranscriptCatchUp(catchUp, from: id)
        case .voiceCard(let deviceId, let card):
            handleVoiceCard(deviceId: deviceId.lowercased(), card: card, from: id)
        case .roomPause(let state):
            handleRoomPause(state, from: id)
        case .hostVisibilityQuery(let hostId, let epoch):
            let visible = links[hostId] != nil && now() &- lastHostHeartbeat < CollabRoomConstants.heartbeatTimeoutNanos
            link.send(.room(.hostVisibility(CollabHostVisibility(hostDeviceId: hostId, hostEpoch: epoch, hostVisible: visible))))
        case .hostVisibility(let v):
            guard var q = visibilityQuery, q.asked.contains(id), v.hostDeviceId == roster?.hostDeviceId else { return }
            q.answers[id] = v.hostVisible
            visibilityQuery = q
        case .mergeProbeRequest(let seconds):
            sendMergeProbe(seconds: seconds, to: link)
        case .mergeProbe(let probe):
            guard probe.deviceId.lowercased() == id else { return }
            evaluateMergeProbe(probe, from: id)
        case .mergeProposal(let proposal):
            guard proposal.hostDeviceId == id, proposal.peerDeviceId == me, session != nil, role == .idle else { return }
            merges[id] = MergeCandidate(phase: .proposed, localWillHost: false, startedAt: now(), proposal: proposal)
            emitSnapshot()
        case .mergeConsent(let roomId, let accepted):
            guard var m = merges[id], m.proposal?.roomId == roomId else { return }
            if accepted {
                m.remoteConsent = true
                merges[id] = m
                maybePerformMerge(id)
            } else {
                merges[id] = nil
                mergeCheckedAt[id] = .max
            }
            emitSnapshot()
        case .roomEnded(let roomId, let epoch):
            guard id == roster?.hostDeviceId, roster?.roomId == roomId, epoch >= (roster?.hostEpoch ?? 0) else { return }
            enterAwaiting(roomId: roomId, hostDeviceId: id, notify: true)
        case .catchUpDigest(let digest):
            for roomId in digest.awaiting.prefix(32) { offerPackage(roomId: roomId, to: id) }
        case .finalPackageOffer(let offer):
            handleOffer(offer, from: id, link: link)
        case .finalPackageRequest(let request):
            guard outgoing.values.contains(where: { $0.offer.packageId == request.packageId }) else { return }
            transfers[id, default: [:]][request.packageId] = request.offsets
        case .finalPackageChunk(let chunk):
            handleChunk(chunk, from: id)
        case .finalPackageAck(let ack):
            if ack.imported { ledger.markDelivered(roomId: ack.roomId, to: id) }
            transfers[id]?[ack.packageId] = nil
        case .roomSpeakerSync(let payload):
            handleRoomSpeakerSync(payload, from: id)
        }
    }

    // MARK: - Status, Join, Roster

    private func localStatus() -> CollabRoomStatus {
        let state: CollabRoomStatus.State
        switch role {
        case .idle: state = session == nil ? .idle : .solo
        case .hosting: state = .hosting
        case .standbyHost: state = .standbyHost
        case .peer: state = .peer
        case .finalizing: state = .finalizing
        case .awaitingFinalPackage: state = .awaitingFinalPackage
        }
        return CollabRoomStatus(
            deviceId: me, displayName: config.displayName, state: state, roomId: role.roomId,
            hostEpoch: roster?.hostEpoch ?? 0,
            recordingStartedAt: session.map { ISO8601DateFormatter().string(from: $0.startedAt) },
            hasVoiceID: config.voiceCard != nil, serviceToken: config.serviceToken)
    }

    private func broadcastStatus() {
        let status = CollabRoomWire.room(.status(localStatus()))
        for ls in links.values { ls.link.send(status) }
    }

    private func handleStatus(_ status: CollabRoomStatus, from id: String) {
        // Split-brain guard: a host that slept through a failover meets the room's newer epoch.
        if case .hosting(let roomId, let epoch) = role, status.roomId == roomId {
            if status.state == .hosting, status.hostEpoch > epoch {
                demote(toHost: id, roomId: roomId, epoch: status.hostEpoch)
                return
            }
            if status.hostEpoch < epoch, let signedRoster { links[id]?.link.send(.room(.roster(signedRoster))) }
        }
        // Smart Merge: two solo recordings near each other.
        guard role == .idle, session != nil, status.state == .solo, merges[id] == nil else { return }
        if let checked = mergeCheckedAt[id], checked == .max || now() &- checked < 60_000_000_000 { return }
        let localStart = session?.startedAt ?? config.wallClock()
        let remoteStart = status.recordingStartedAt.flatMap { ISO8601DateFormatter().date(from: $0) } ?? localStart
        let delta = localStart.timeIntervalSince(remoteStart)
        let localHosts = abs(delta) > 2 ? delta < 0 : me < id
        guard localHosts else { return }
        merges[id] = MergeCandidate(phase: .clocking, localWillHost: true, startedAt: now())
        mergeCheckedAt[id] = now()
        requestClockBurst(from: id, count: CollabRoomConstants.clockJoinBurst)
    }

    private func handleJoin(_ join: CollabRoomJoin, from id: String) {
        guard links[id]?.canJoin == true || everMembers[id] != nil else { return }
        guard session != nil else {
            links[id]?.link.send(.control(.bye(reason: "This Mac is not recording a meeting.")))
            return
        }
        switch role {
        case .idle:
            createRoom(roomId: UUID().uuidString.lowercased())
        case .hosting:
            break
        default:
            return
        }
        addMember(id, displayName: join.displayName, serviceToken: join.serviceToken ?? links[id]?.status?.serviceToken)
    }

    private func createRoom(roomId: String) {
        guard let session else { return }
        role = .hosting(roomId: roomId, hostEpoch: 0)
        let entry = selfEntry(role: .host)
        joinOrder = [me]
        everMembers[me] = entry
        roster = CollabRoster(
            roomId: roomId, hostDeviceId: me, hostEpoch: 0, issuedAt: isoNow(), participants: [entry])
        // The host mirrors its whole recording to the standby (pre-room audio is part of the meeting).
        roomStartIndex = [CollabPCMFrame.Channel.mic.rawValue: 0, CollabPCMFrame.Channel.sys.rawValue: 0]
        let info = MeetingCollabInfo(
            roomId: roomId, hostDeviceId: me, hostEpoch: 0,
            participants: [CollabParticipantInfo(deviceId: me, displayName: config.displayName, role: .host, joinedAtSessionSeconds: 0)],
            localDeviceId: me, role: .host, roomOffsetSeconds: 0)
        appendEvent(.collabStarted(info), dir: session.directory)
        recordedMembers = [me]
        roomOffsetRecorded = true
        saveState(phase: .live)
        Log.info("collab room: hosting room \(roomId.prefix(8))")
    }

    private func selfEntry(role: CollabRole) -> CollabRosterEntry {
        CollabRosterEntry(
            deviceId: me, displayName: config.displayName, staticPublicKey: config.identity.staticPublicKey,
            signingPublicKey: config.identity.signingPublicKey, role: role, serviceToken: config.serviceToken)
    }

    private func addMember(_ id: String, displayName: String, serviceToken: String? = nil) {
        guard case .hosting(let roomId, let epoch) = role, var current = roster, let ls = links[id] else { return }
        if current.participants.contains(where: { $0.deviceId == id && $0.staticPublicKey == ls.remote.staticPublicKey }) {
            // A duplicate join (e.g. after a reconnect): resend the current roster, no epoch bump.
            if let signedRoster { ls.link.send(.room(.roster(signedRoster))) }
            sendHeartbeat(to: ls.link)
            sendCurrentPauseState(to: ls.link, roomId: roomId)
            sendLiveTranscriptCatchUp(to: ls.link, roomId: roomId)
            return
        }
        let entry = CollabRosterEntry(
            deviceId: id, displayName: CollabNames.sanitize(displayName).isEmpty ? ls.remote.displayName : CollabNames.sanitize(displayName),
            staticPublicKey: ls.remote.staticPublicKey, signingPublicKey: ls.remote.signingPublicKey,
            role: .peer, serviceToken: serviceToken.map { String($0.prefix(64)) })
        // If this member previously left and is now rejoining (including a returning original host),
        // evict any stale writer / writtenThrough / clock offset before their fresh audio arrives.
        evictPeerWriterAndClock(for: id)
        current.participants.removeAll { $0.deviceId == id }
        current.participants.append(entry)
        if !joinOrder.contains(id) { joinOrder.append(id) }
        everMembers[id] = entry
        issueRoster(current, roomId: roomId, epoch: epoch + 1)
        requestClockBurst(from: id, count: CollabRoomConstants.clockJoinBurst)
        sendHeartbeat(to: ls.link)
        sendCurrentPauseState(to: ls.link, roomId: roomId)
        // M1: Immediately push accumulated live transcript (`live.jsonl`) so the newcomer sees
        // full conversation context in < 0.5 s without waiting for audio backfill.
        sendLiveTranscriptCatchUp(to: ls.link, roomId: roomId)
        // Share everyone's Voice ID with the newcomer (and theirs arrives via `voiceCard`).
        if let card = config.voiceCard { ls.link.send(.room(.voiceCard(deviceId: me, card: card))) }
        for (device, card) in voiceCards where device != id { ls.link.send(.room(.voiceCard(deviceId: device, card: card))) }
    }

    private func removeMember(_ id: String, reason: String) {
        guard case .hosting(let roomId, let epoch) = role, var current = roster,
              current.participants.contains(where: { $0.deviceId == id })
        else { return }
        current.participants.removeAll { $0.deviceId == id }
        joinOrder.removeAll { $0 == id }
        recordedMembers.remove(id)
        if let dir = session?.directory {
            appendEvent(.peerLeft(deviceId: id, sessionSeconds: sessionSecondsNow(), reason: reason), dir: dir)
        }
        evictPeerWriterAndClock(for: id)
        issueRoster(current, roomId: roomId, epoch: epoch + 1)
    }

    /// Re-elects the standby, bumps the epoch, signs and broadcasts.
    private func issueRoster(_ draft: CollabRoster, roomId: String, epoch: UInt64) {
        var next = draft
        next.hostEpoch = epoch
        next.issuedAt = isoNow()
        next.hostDeviceId = me
        let standby = CollabRoomRoster.electStandby(hostDeviceId: me, participants: next.participants, joinOrder: joinOrder)
        for i in next.participants.indices {
            let id = next.participants[i].deviceId
            next.participants[i].role = id == me ? .host : (id == standby ? .standbyHost : .peer)
        }
        guard let signed = try? SignedCollabRoster.sign(next, with: config.identity.signingKey) else { return }
        roster = next
        signedRoster = signed
        role = .hosting(roomId: roomId, hostEpoch: epoch)
        recordMembership(next)
        saveState(phase: .live)
        for ls in links.values where isMember(ls.remote.deviceId) { ls.link.send(.room(.roster(signed))) }
        broadcastStatus()
        ensureLinks()
        emitSnapshot()
    }

    private func handleRoster(_ signed: SignedCollabRoster, from id: String) {
        let expected = roster?.roomId ?? merges[id]?.proposal?.roomId
        // When explicitly rejoining via `requestJoin(hostDeviceId: id)` after leaving, accept the
        // new host's verified roster even if multiple handoffs occurred while we were away.
        let chainAnchor: CollabRoster? = (!role.isLive && pendingJoinHost == id) ? nil : roster
        guard let next = CollabRoomRoster.accept(
            signed, current: chainAnchor, expectedRoomId: expected, knownMembers: everMembers)
        else { return }
        // The very first roster must come from the Mac we asked to join (or merged with).
        if chainAnchor == nil, next.hostDeviceId != id || (pendingJoinHost != id && merges[id]?.proposal == nil) { return }
        if case .hosting(_, let epoch) = role, next.hostEpoch <= epoch { return }
        let previous = roster
        let wasLive = role.isLive
        roster = next
        signedRoster = signed
        lastHostHeartbeat = now()
        hostLinkLostAt = links[next.hostDeviceId] == nil ? now() : nil
        visibilityQuery = nil
        for p in next.participants where p.deviceId != me { everMembers[p.deviceId] = p }
        for p in previous?.participants ?? [] where p.deviceId != me { everMembers[p.deviceId] = everMembers[p.deviceId] ?? p }

        guard let mine = next.participants.first(where: { $0.deviceId == me }) else {
            // Not (or no longer) in the room: a stale host rejoins the new host as a peer.
            if wasLive || role.isHosting {
                demote(toHost: next.hostDeviceId, roomId: next.roomId, epoch: next.hostEpoch)
            }
            return
        }
        if case .hosting = role {
            closeAllWriters()
        }
        role = mine.role == .standbyHost
            ? .standbyHost(roomId: next.roomId, hostEpoch: next.hostEpoch, hostDeviceId: next.hostDeviceId)
            : .peer(roomId: next.roomId, hostEpoch: next.hostEpoch, hostDeviceId: next.hostDeviceId)
        if !wasLive {
            pendingJoinHost = nil
            let merged = merges[id]?.proposal != nil
            merges[id] = nil
            if roomStartIndex.isEmpty {
                for (ch, track) in tracks {
                    roomStartIndex[ch.rawValue] = merged ? 0 : (track.hasData ? track.endIndex : 0)
                }
            }
            if let session {
                let info = MeetingCollabInfo(
                    roomId: next.roomId, hostDeviceId: next.hostDeviceId, hostEpoch: next.hostEpoch,
                    participants: next.participants.map {
                        CollabParticipantInfo(deviceId: $0.deviceId, displayName: $0.displayName, role: $0.role, joinedAtSessionSeconds: nil)
                    },
                    localDeviceId: me, role: mine.role)
                appendEvent(.collabStarted(info), dir: session.directory)
            }
            roomOffsetRecorded = false
            if let card = config.voiceCard { links[next.hostDeviceId]?.link.send(.room(.voiceCard(deviceId: me, card: card))) }
            Log.info("collab room: joined room \(next.roomId.prefix(8)) as \(mine.role.rawValue)")
        } else if let previous, previous.hostDeviceId != next.hostDeviceId, let dir = session?.directory {
            appendEvent(.hostHandoff(
                fromDeviceId: previous.hostDeviceId, toDeviceId: next.hostDeviceId, hostEpoch: next.hostEpoch,
                sessionSeconds: sessionSecondsNow()), dir: dir)
        }
        recordMembership(next)
        if let previous {
            for p in previous.participants where !next.participants.contains(where: { $0.deviceId == p.deviceId }) && p.deviceId != me {
                recordedMembers.remove(p.deviceId)
                if let dir = session?.directory, role.isReceiver {
                    appendEvent(.peerLeft(deviceId: p.deviceId, sessionSeconds: sessionSecondsNow(), reason: "left"), dir: dir)
                }
                evictPeerWriterAndClock(for: p.deviceId)
            }
            for p in next.participants where !previous.participants.contains(where: { $0.deviceId == p.deviceId }) && p.deviceId != me {
                // Rejoining member on standby: clear stale writers/clocks before fresh audio arrives.
                evictPeerWriterAndClock(for: p.deviceId)
            }
        }
        if role.isReceiver {
            for p in next.participants where p.deviceId != me && links[p.deviceId] != nil && receiverClock[p.deviceId] == nil {
                requestClockBurst(from: p.deviceId, count: CollabRoomConstants.clockJoinBurst)
            }
        }
        saveState(phase: .live)
        broadcastStatus()
        ensureLinks()
        emitSnapshot()
    }

    /// Records roster membership in this Mac's manifest (every room Mac keeps the roster, so the
    /// standby can finalize the room if it ever becomes host).
    private func recordMembership(_ r: CollabRoster) {
        guard let dir = session?.directory else { return }
        for p in r.participants where !recordedMembers.contains(p.deviceId) {
            recordedMembers.insert(p.deviceId)
            appendEvent(.peerJoined(
                participant: CollabParticipantInfo(
                    deviceId: p.deviceId, displayName: p.displayName, role: p.role,
                    joinedAtSessionSeconds: sessionSecondsNow()),
                sessionSeconds: sessionSecondsNow()), dir: dir)
        }
    }

    private func demote(toHost hostId: String, roomId: String, epoch: UInt64) {
        // Already rejoining this host (a roster and a status can both reveal the newer epoch).
        if case .peer(let r, _, let host) = role, r == roomId, host == hostId, pendingJoinHost == hostId { return }
        let wasHost = role.isHosting
        closeAllWriters()
        if wasHost, let dir = session?.directory {
            appendEvent(.hostHandoff(fromDeviceId: me, toDeviceId: hostId, hostEpoch: epoch, sessionSeconds: sessionSecondsNow()), dir: dir)
        }
        Log.info("collab room: stale host demoted to peer (room epoch \(epoch))")
        role = .peer(roomId: roomId, hostEpoch: epoch, hostDeviceId: hostId)
        pendingJoinHost = hostId
        // Keep the old roster only as the chain-of-trust anchor; the new host re-admits us.
        if let session, let ls = links[hostId] {
            ls.link.send(.room(.join(CollabRoomJoin(
                deviceId: me, displayName: config.displayName, sessionOriginNanos: session.originNanos,
                sharesSystemAudio: config.shareSystemAudio, serviceToken: config.serviceToken))))
            rewindCursor(for: hostId)
        }
        broadcastStatus()
        emitSnapshot()
    }

    private func handleHeartbeat(_ hb: HostHeartbeat, from id: String) {
        guard hb.hostDeviceId.lowercased() == id else { return }
        if case .hosting(let roomId, let epoch) = role, hb.roomId == roomId, hb.hostEpoch > epoch {
            demote(toHost: id, roomId: roomId, epoch: hb.hostEpoch)
            return
        }
        guard let roster, roster.hostDeviceId == id, hb.hostEpoch == roster.hostEpoch else { return }
        lastHostHeartbeat = now()
        hostLinkLostAt = nil
        hostAnchor = (hb.hostMonotonicNanos, hb.hostSessionSeconds)
        if activeMicDeviceId != hb.activeMicDeviceId {
            activeMicDeviceId = hb.activeMicDeviceId
            emitSnapshot()
        }
        maybeRecordRoomOffset()
    }

    private func sendHeartbeat(to link: CollabRoomLink) {
        guard case .hosting(let roomId, let epoch) = role else { return }
        let t = now()
        link.send(.room(.heartbeat(HostHeartbeat(
            roomId: roomId, hostDeviceId: me, hostEpoch: epoch, hostMonotonicNanos: t,
            hostSessionSeconds: localSessionSeconds(localNs: t), activeMicDeviceId: activeMicDeviceId))))
    }

    private func handlePeerLeave(from id: String, reason: String, handoff: Bool) {
        if role.isHosting {
            removeMember(id, reason: reason)
            return
        }
        if case .standbyHost = role, id == roster?.hostDeviceId, handoff {
            promote(reason: "handoff")
        } else if id == roster?.hostDeviceId {
            hostLinkLostAt = hostLinkLostAt ?? now()
        }
    }

    private func leaveRoomLocked(reason: String, handoff: Bool) {
        guard role.isLive, let roster else { return }
        // Flush the tail of this Mac's audio to the host and standby before saying goodbye.
        drainIngest()
        for id in receivers where links[id] != nil { pump(to: id) }
        for ls in links.values where isMember(ls.remote.deviceId) {
            ls.link.send(.room(.peerLeave(reason: reason, handoff: handoff)))
        }
        if let dir = session?.directory {
            appendEvent(.peerLeft(deviceId: me, sessionSeconds: sessionSecondsNow(), reason: reason), dir: dir)
        }
        closeAllWriters()
        let host = role.isHosting ? (roster.participants.first { $0.role == .standbyHost }?.deviceId ?? me) : roster.hostDeviceId
        enterAwaiting(roomId: roster.roomId, hostDeviceId: host, notify: false)
    }

    private func enterAwaiting(roomId: String, hostDeviceId: String, notify: Bool) {
        closeAllWriters()
        role = .awaitingFinalPackage(roomId: roomId, hostDeviceId: hostDeviceId)
        if let session {
            var counterparts: [String: String] = [:]
            for (id, e) in everMembers where id != me { counterparts[id] = e.staticPublicKey.hexString }
            for p in roster?.participants ?? [] where p.deviceId != me { counterparts[p.deviceId] = p.staticPublicKey.hexString }
            ledger.upsert(CollabCatchUpEntry(
                roomId: roomId, kind: .awaitingPackage, sessionId: session.sessionId,
                counterparts: counterparts, createdAt: config.wallClock()))
            saveState(phase: .awaitingFinalPackage)
        }
        activeMicDeviceId = nil
        isRoomPaused = false
        activePauseEvent = nil
        broadcastStatus()
        emitSnapshot()
        if notify {
            let callback = onRoomEnded
            callbackQueue.async { callback?(roomId) }
        }
    }

    // MARK: - Failover

    private func checkFailover(_ t: UInt64) {
        guard case .standbyHost = role, let roster else { return }
        let hostId = roster.hostDeviceId
        if links[hostId] == nil, hostLinkLostAt == nil { hostLinkLostAt = t }
        let missed = t &- lastHostHeartbeat > CollabRoomConstants.heartbeatTimeoutNanos
        let linkLost = hostLinkLostAt.map { t &- $0 >= CollabRoomConstants.linkLossGraceNanos } ?? false
        guard missed || linkLost else {
            visibilityQuery = nil
            return
        }
        let others = roster.participants.map(\.deviceId).filter { $0 != me && $0 != hostId && links[$0] != nil }
        if visibilityQuery == nil {
            if others.isEmpty {
                promote(reason: missed ? "heartbeat" : "link")
                return
            }
            visibilityQuery = (t, Set(others), [:])
            for id in others {
                links[id]?.link.send(.room(.hostVisibilityQuery(hostDeviceId: hostId, hostEpoch: roster.hostEpoch)))
            }
            return
        }
        guard let q = visibilityQuery else { return }
        let done = q.answers.count >= q.asked.count || t &- q.startedAt >= CollabRoomConstants.visibilityQueryTimeoutNanos
        guard done else { return }
        if q.answers.values.contains(true) {
            // Someone still hears the host: our own link is the problem. Ask again later.
            visibilityQuery = nil
            lastHostHeartbeat = t
            hostLinkLostAt = links[hostId] == nil ? t : nil
            return
        }
        promote(reason: "confirmed")
    }

    private func promote(reason: String) {
        guard case .standbyHost(let roomId, let epoch, let oldHost) = role, var next = roster else { return }
        Log.info("collab room: standby taking over room \(roomId.prefix(8)) (\(reason))")
        next.participants.removeAll { $0.deviceId == oldHost }
        joinOrder = [me] + next.participants.map(\.deviceId).filter { $0 != me }
        role = .hosting(roomId: roomId, hostEpoch: epoch)
        visibilityQuery = nil
        hostLinkLostAt = nil
        if let dir = session?.directory {
            appendEvent(.hostHandoff(fromDeviceId: oldHost, toDeviceId: me, hostEpoch: epoch + 1, sessionSeconds: sessionSecondsNow()), dir: dir)
            appendEvent(.peerLeft(deviceId: oldHost, sessionSeconds: sessionSecondsNow(), reason: "host lost (\(reason))"), dir: dir)
        }
        writers.filter { $0.key.hasPrefix(oldHost + "|") }.forEach { $0.value.close() }
        if roomStartIndex.isEmpty { roomStartIndex = [0: 0, 1: 0] }
        issueRoster(next, roomId: roomId, epoch: epoch + 1)
        for ls in links.values where isMember(ls.remote.deviceId) { sendHeartbeat(to: ls.link) }
        lastHeartbeatSent = now()
    }

    // MARK: - PCM, Telemetry, Clock

    private var receivers: [String] {
        guard role.isLive, let roster else { return [] }
        return roster.participants
            .filter { $0.deviceId != me && ($0.role == .host || $0.role == .standbyHost) }
            .map(\.deviceId)
    }

    private func isMember(_ id: String) -> Bool {
        roster?.participants.contains { $0.deviceId == id } ?? false
    }

    private func handlePCM(_ frame: CollabPCMFrame, from id: String) {
        guard frame.deviceId == id, role.isReceiver, isMember(id), session != nil else { return }
        if fallbackOffset[id] == nil { fallbackOffset[id] = CollabMonotonicClock.signedDelta(now(), frame.monotonicNanos) }
        let key = "\(id)|\(frame.channel.rawValue)"
        if writers[key] == nil, let dir = session?.directory {
            writers[key] = CollabPeerTrackWriter(
                sessionDirectory: dir, deviceId: id, channel: frame.channel.meetingChannel,
                sessionSecondsForPeerNanos: { [unowned self] ns in self.localSessionSeconds(forRemoteNanos: ns, from: id) })
        }
        guard let writer = writers[key] else { return }
        do {
            try writer.write(frame)
        } catch {
            Log.info("collab room: could not write peer audio (\(error.localizedDescription))")
            return
        }
        if let through = writer.writtenThrough { receivedThrough[id, default: [:]][frame.channel.rawValue] = through }
        if role.isHosting, frame.channel == .mic {
            let floats = frame.samples.map { Float($0) / 32768 }
            let end = localSessionSeconds(forRemoteNanos: frame.monotonicNanos, from: id)
                + Double(frame.samples.count) / Double(CollabRoomConstants.sampleRate)
            captionRing(id).append(floats, sessionSeconds: end)
        }
    }

    private func captionRing(_ id: String) -> PreviewFloatRing {
        if let r = captionRings[id] { return r }
        let r = PreviewFloatRing()
        captionRings[id] = r
        return r
    }

    private func handleTelemetry(_ t: AudioLevelTelemetry, from id: String) {
        guard isMember(id) else { return }
        if fallbackOffset[id] == nil { fallbackOffset[id] = CollabMonotonicClock.signedDelta(now(), t.monotonicNanos) }
        remoteTelemetry[id] = (t, now())
        setLevel(t)
        if role.isHosting, let data = t.encoded() {
            for ls in links.values where ls.remote.deviceId != id && isMember(ls.remote.deviceId) {
                ls.link.send(.room(.relayTelemetry(data)))
            }
        }
    }

    private func setLevel(_ t: AudioLevelTelemetry) {
        levelsLock.lock()
        levelsSnapshot[t.deviceId] = t
        levelsLock.unlock()
    }

    private func requestClockBurst(from id: String, count: Int) {
        guard let ls = links[id] else { return }
        burstOutstanding[id] = (burstOutstanding[id] ?? 0) + count
        lastClockRefresh[id] = now()
        ls.link.send(.room(.clockBurstRequest(count: count)))
    }

    private func handleClockSample(_ r: CollabClockSampleReport, from id: String) {
        guard let pending = pendingPongs[id]?.removeValue(forKey: r.sequence),
              pending.0 == r.t1, pending.1 == r.t2, pending.2 == r.t3
        else { return }
        receiverClock[id, default: CollabClockEstimator()].add(CollabClockSample(t1: r.t1, t2: r.t2, t3: r.t3, t4: r.t4))
        let left = max(0, (burstOutstanding[id] ?? 1) - 1)
        burstOutstanding[id] = left
        guard left == 0, role.isReceiver, isMember(id), let dir = session?.directory,
              let anchor = receiverClock[id]?.makeAnchor(peerId: id, hostSessionSeconds: { [unowned self] ns in self.localSessionSeconds(localNs: ns) })
        else { return }
        appendEvent(.clockSyncAnchor(anchor), dir: dir)
    }

    private func offsetNanos(remote id: String) -> Int64? {
        if let e = receiverClock[id]?.estimate() { return e.offsetNanoseconds }
        if let e = senderClock[id]?.estimate() { return -e.offsetNanoseconds }
        return fallbackOffset[id]
    }

    private func localSessionSeconds(localNs: UInt64) -> Double {
        guard let origin = session?.originNanos else { return 0 }
        return Double(CollabMonotonicClock.signedDelta(localNs, origin)) / 1e9
    }

    private func localSessionSeconds(forRemoteNanos ns: UInt64, from id: String) -> Double {
        let local = UInt64(bitPattern: Int64(bitPattern: ns) &+ (offsetNanos(remote: id) ?? 0))
        return localSessionSeconds(localNs: local)
    }

    private func sessionSecondsNow() -> Double { localSessionSeconds(localNs: now()) }

    /// Host session seconds at this Mac's session second 0 (peers only; stored in the manifest).
    private func roomOffsetSeconds() -> Double? {
        guard let roster, roster.hostDeviceId != me, let anchor = hostAnchor, let session,
              let est = senderClock[roster.hostDeviceId]?.estimate()
        else { return nil }
        let originOnHost = Int64(bitPattern: session.originNanos) &+ est.offsetNanoseconds
        return anchor.hostSeconds + Double(originOnHost &- Int64(bitPattern: anchor.hostNs)) / 1e9
    }

    private func maybeRecordRoomOffset() {
        guard !roomOffsetRecorded, role.isLive, !role.isHosting, let offset = roomOffsetSeconds(),
              let roster, let session
        else { return }
        roomOffsetRecorded = true
        let mine = roster.participants.first { $0.deviceId == me }?.role ?? .peer
        appendEvent(.collabStarted(MeetingCollabInfo(
            roomId: roster.roomId, hostDeviceId: roster.hostDeviceId, hostEpoch: roster.hostEpoch,
            participants: roster.participants.map {
                CollabParticipantInfo(deviceId: $0.deviceId, displayName: $0.displayName, role: $0.role, joinedAtSessionSeconds: nil)
            },
            localDeviceId: me, role: mine, roomOffsetSeconds: offset)), dir: session.directory)
        saveState(phase: .live)
    }

    private func recordZeroSpan(kind: CollabSourceZeroSpan.Kind, start: UInt64, end: UInt64) {
        guard role.isLive, let dir = session?.directory else { return }
        let s = localSessionSeconds(localNs: start)
        let e = max(s, localSessionSeconds(localNs: end))
        appendEvent(kind == .mute
            ? .peerMuteSpan(deviceId: me, startSessionSeconds: s, endSessionSeconds: e)
            : .dictationMutedSpan(deviceId: me, span: MeetingDictationSpan(startSessionSeconds: s, endSessionSeconds: e)),
            dir: dir)
        let span = CollabRoomWire.room(.sourceZeroSpan(CollabSourceZeroSpan(deviceId: me, kind: kind, startNanos: start, endNanos: end)))
        for id in receivers { links[id]?.link.send(span) }
    }

    // MARK: - Shared Room Pause / Resume

    private func sendCurrentPauseState(to link: CollabRoomLink, roomId: String) {
        if isRoomPaused, let active = activePauseEvent {
            link.send(.room(.roomPause(CollabRoomPauseState(
                roomId: roomId, isPaused: true, eventId: active.id,
                actorDeviceId: active.pausedByDeviceId ?? me, actorName: active.pausedBy,
                sessionSeconds: active.pausedAtSessionSeconds, wallTime: active.pausedAt))))
        } else if let last = pauseEvents.last, let resumedAt = last.resumedAt, let resumedSec = last.resumedAtSessionSeconds {
            link.send(.room(.roomPause(CollabRoomPauseState(
                roomId: roomId, isPaused: false, eventId: last.id,
                actorDeviceId: last.resumedByDeviceId ?? me, actorName: last.resumedBy ?? config.displayName,
                sessionSeconds: resumedSec, wallTime: resumedAt))))
        }
    }

    private func handleRoomPause(_ msg: CollabRoomPauseState, from id: String) {
        guard role.isLive, let roster, msg.roomId == roster.roomId else { return }
        if role.isHosting {
            guard isMember(id) else { return }
            applyRoomPauseLocked(
                paused: msg.isPaused,
                actorDeviceId: id,
                actorName: displayName(for: id),
                eventId: nil,
                sessionSeconds: sessionSecondsNow(),
                wallTime: isoNow(),
                broadcast: true)
        } else {
            guard id == roster.hostDeviceId else { return }
            let localSec: Double
            if let offset = roomOffsetSeconds() {
                localSec = max(0, msg.sessionSeconds - offset)
            } else {
                localSec = sessionSecondsNow()
            }
            let actorId = msg.actorDeviceId.lowercased()
            let sanitized = CollabNames.sanitize(msg.actorName)
            let actorName = actorId == me
                ? config.displayName
                : (sanitized.isEmpty ? displayName(for: actorId) : sanitized)
            applyRoomPauseLocked(
                paused: msg.isPaused,
                actorDeviceId: actorId,
                actorName: actorName,
                eventId: msg.eventId,
                sessionSeconds: localSec,
                wallTime: msg.wallTime,
                broadcast: false)
        }
    }

    private func applyRoomPauseLocked(
        paused: Bool,
        actorDeviceId: String,
        actorName: String,
        eventId: String?,
        sessionSeconds: Double,
        wallTime: String,
        broadcast: Bool
    ) {
        guard role.isLive, let roster else { return }
        let sec = max(0, sessionSeconds)
        if paused {
            guard !isRoomPaused else { return }
            let ev = MeetingPauseEvent(
                id: eventId ?? UUID().uuidString.lowercased(),
                pausedBy: actorName,
                pausedByDeviceId: actorDeviceId,
                pausedAtSessionSeconds: sec,
                pausedAt: wallTime)
            isRoomPaused = true
            activePauseEvent = ev
            pauseEvents = MeetingPauseEvent.merge(pauseEvents + [ev])
            if let dir = session?.directory {
                appendEvent(.pauseEvent(ev), dir: dir)
            }
            Log.info("collab room: paused for everyone at \(MeetingFormatting.clock(sec))")
            if broadcast {
                let msg = CollabRoomPauseState(
                    roomId: roster.roomId, isPaused: true, eventId: ev.id,
                    actorDeviceId: actorDeviceId, actorName: actorName,
                    sessionSeconds: sec, wallTime: wallTime)
                for ls in links.values where isMember(ls.remote.deviceId) {
                    ls.link.send(.room(.roomPause(msg)))
                }
            }
        } else {
            guard isRoomPaused else { return }
            var ev = activePauseEvent ?? MeetingPauseEvent(
                id: eventId ?? UUID().uuidString.lowercased(),
                pausedBy: actorName,
                pausedByDeviceId: actorDeviceId,
                pausedAtSessionSeconds: sec,
                pausedAt: wallTime)
            ev.resumedBy = actorName
            ev.resumedByDeviceId = actorDeviceId
            ev.resumedAtSessionSeconds = max(ev.pausedAtSessionSeconds, sec)
            ev.resumedAt = wallTime
            isRoomPaused = false
            activePauseEvent = nil
            pauseEvents = MeetingPauseEvent.merge(pauseEvents + [ev])
            if let dir = session?.directory {
                appendEvent(.pauseEvent(ev), dir: dir)
            }
            Log.info("collab room: resumed for everyone at \(MeetingFormatting.clock(sec))")
            if broadcast {
                let msg = CollabRoomPauseState(
                    roomId: roster.roomId, isPaused: false, eventId: ev.id,
                    actorDeviceId: actorDeviceId, actorName: actorName,
                    sessionSeconds: sec, wallTime: wallTime)
                for ls in links.values where isMember(ls.remote.deviceId) {
                    ls.link.send(.room(.roomPause(msg)))
                }
            }
        }
        emitSnapshot()
    }

    // MARK: - Captions

    private func handleLiveSegment(_ b: LiveSegmentBroadcast, from id: String) {
        guard id == roster?.hostDeviceId, b.roomId == roster?.roomId, !role.isHosting else { return }
        var seg = b.segment
        if let offset = roomOffsetSeconds() {
            seg.start = max(0, seg.start - offset)
            seg.end = max(seg.start, seg.end - offset)
        }
        if b.sourceDeviceId == me { seg.speakerLabel = "You (live)" }
        seg.text = String(seg.text.prefix(4_000))
        seenLiveSegmentIds.insert(seg.id)
        if let dir = session?.directory { try? MeetingStore.appendLiveSegment(seg, in: dir) }
        let callback = onLiveSegment
        callbackQueue.async { callback?(seg) }
    }

    /// M1: Sends the host's accumulated `live.jsonl` segments to a newly joined (or reconnected) peer
    /// in compact batches so full conversation context appears in < 0.5 s.
    private func sendLiveTranscriptCatchUp(to link: CollabRoomLink, roomId: String) {
        guard role.isHosting, let dir = session?.directory else { return }
        let hostSegments = MeetingStore.readLiveSegments(in: dir)
        guard !hostSegments.isEmpty else { return }
        let hostName = config.displayName
        let hostSpeakerId = MeetingMultiMicFusion.speakerId(forDevice: me)
        let sanitized: [MeetingSegment] = hostSegments.map { raw in
            var copy = raw
            copy.text = String(copy.text.prefix(4_000))
            if copy.speakerId == hostSpeakerId || copy.speakerLabel == "You (live)" || copy.speakerLabel == "You" {
                copy.speakerLabel = "\(hostName) (live)"
            }
            return copy
        }
        let hostNow = sessionSecondsNow()
        let batchSize = 150
        var offset = 0
        while offset < sanitized.count {
            let end = min(sanitized.count, offset + batchSize)
            let chunk = Array(sanitized[offset..<end])
            link.send(.room(.liveTranscriptCatchUp(LiveTranscriptCatchUp(
                roomId: roomId, hostSessionSeconds: hostNow, segments: chunk))))
            offset = end
        }
        Log.info("collab room: sent \(sanitized.count) live catch-up segment(s) to peer for room \(roomId.prefix(8))")
    }

    private func handleLiveTranscriptCatchUp(_ catchUp: LiveTranscriptCatchUp, from id: String) {
        guard id == roster?.hostDeviceId, catchUp.roomId == roster?.roomId, !role.isHosting else { return }
        guard !catchUp.segments.isEmpty else { return }
        let localSpeakerId = MeetingMultiMicFusion.speakerId(forDevice: me)
        var accepted: [MeetingSegment] = []
        accepted.reserveCapacity(catchUp.segments.count)
        let dir = session?.directory
        for raw in catchUp.segments {
            guard !seenLiveSegmentIds.contains(raw.id) else { continue }
            var seg = raw
            seg.text = String(seg.text.prefix(4_000))
            seg.start = max(0, seg.start)
            seg.end = max(seg.start, seg.end)
            if seg.speakerId == localSpeakerId {
                seg.speakerLabel = "You (live)"
            }
            seenLiveSegmentIds.insert(seg.id)
            if let dir { try? MeetingStore.appendLiveSegment(seg, in: dir) }
            accepted.append(seg)
        }
        receivedHostLiveCatchUp = true
        if dir != nil { saveState(phase: .live) }
        guard !accepted.isEmpty else { return }
        if let batchCallback = onLiveTranscriptCatchUp {
            callbackQueue.async { batchCallback(accepted) }
        } else if let segCallback = onLiveSegment {
            callbackQueue.async {
                for seg in accepted { segCallback(seg) }
            }
        }
    }

    private func displayName(for id: String) -> String {
        if id == me { return config.displayName }
        return roster?.participants.first { $0.deviceId == id }?.displayName
            ?? everMembers[id]?.displayName ?? links[id]?.remote.displayName ?? "Yapper"
    }

    // MARK: - Voice IDs

    private func handleVoiceCard(deviceId: String, card: VoiceprintSyncCard, from id: String) {
        // Members announce their own card; only the host relays other members' cards.
        guard deviceId == id || id == roster?.hostDeviceId, deviceId != me, isMember(id) || deviceId == id,
              let clean = card.sanitized()
        else { return }
        voiceCards[deviceId] = clean
        if let dir = session?.directory {
            var stored = CollabRoomVoiceIDs.load(in: dir)
            stored.cards[deviceId] = clean
            stored.save(in: dir)
        }
        if role.isHosting {
            for ls in links.values where ls.remote.deviceId != deviceId && isMember(ls.remote.deviceId) {
                ls.link.send(.room(.voiceCard(deviceId: deviceId, card: clean)))
            }
        }
        emitSnapshot()
    }

    // MARK: - Smart Merge

    private func sendMergeProbe(seconds: Double, to link: CollabRoomLink) {
        guard role == .idle, let track = tracks[.mic], track.hasData else { return }
        let want = Int64(min(seconds, CollabRoomConstants.mergeProbeSeconds) * Double(CollabRoomConstants.sampleRate))
        let from = max(track.startIndex, track.endIndex - want)
        guard let samples = track.read(from: from, count: Int(track.endIndex - from)) else { return }
        let env = CollabRoomProbe.envelope(samples.map { Float($0) / 32768 })
        link.send(.room(.mergeProbe(CollabMergeProbe(
            deviceId: me, startNanos: track.nanos(at: from), hopSeconds: CollabRoomProbe.hopSeconds, envelopeDB: env))))
    }

    private func evaluateMergeProbe(_ probe: CollabMergeProbe, from id: String) {
        guard var m = merges[id], m.localWillHost, m.phase == .probing, let track = tracks[.mic],
              let offset = offsetNanos(remote: id), probe.envelopeDB.count <= 6_000
        else { return }
        let theirStartLocal = UInt64(bitPattern: Int64(bitPattern: probe.startNanos) &+ offset)
        let probeSamples = Int64(Double(probe.envelopeDB.count) * probe.hopSeconds * Double(CollabRoomConstants.sampleRate))
        guard let idx = track.index(atNanos: theirStartLocal) else { return }
        let from = max(track.startIndex, idx - 8_000)
        let to = min(track.endIndex, idx + probeSamples + 8_000)
        guard to > from, let mine = track.read(from: from, count: Int(to - from)) else { return }
        let reference = CollabRoomProbe.envelope(mine.map { Float($0) / 32768 })
        let otherOffset = Double(CollabMonotonicClock.signedDelta(theirStartLocal, track.nanos(at: from))) / 1e9
        let result = CollabRoomProbe.compare(reference: reference, other: probe.envelopeDB, otherStartOffsetSeconds: otherOffset)
        guard result.isSameRoom else {
            merges[id] = nil
            Log.info("collab room: nearby recording is not in this room (\(result.confidentWindows)/\(result.speechWindows) windows)")
            return
        }
        let proposal = CollabMergeProposal(
            roomId: UUID().uuidString.lowercased(), hostDeviceId: me, hostName: config.displayName,
            peerDeviceId: id, peerName: displayName(for: id), lagSeconds: result.lagSeconds ?? 0)
        m.phase = .proposed
        m.proposal = proposal
        merges[id] = m
        links[id]?.link.send(.room(.mergeProposal(proposal)))
        emitSnapshot()
    }

    private func maybePerformMerge(_ id: String) {
        guard let m = merges[id], m.localWillHost, m.localConsent, m.remoteConsent, let proposal = m.proposal,
              role == .idle, session != nil, links[id] != nil
        else { return }
        Log.info("collab room: merging with a nearby recording into room \(proposal.roomId.prefix(8))")
        createRoom(roomId: proposal.roomId)
        merges[id] = nil
        addMember(id, displayName: proposal.peerName, serviceToken: links[id]?.status?.serviceToken)
    }

    // MARK: - Final Package & Catch-Up

    private func publishFinalPackageLocked(sessionId: String) {
        let dir = config.meetingsRoot.appendingPathComponent(sessionId, isDirectory: true)
        guard let state = CollabSessionState.load(in: dir) else { return }
        let roomId = state.roomId
        let outDir = config.storageDirectory.appendingPathComponent("outgoing", isDirectory: true)
            .appendingPathComponent(roomId, isDirectory: true)
        prepareRoomSpeakerSyncLocked(sessionId: sessionId, roomId: roomId)
        do {
            let offer = try CollabFinalPackage.prepare(
                sessionDir: dir, outgoingDir: outDir, roomId: roomId, hostDeviceId: me, hostEpoch: state.hostEpoch)
            outgoing[roomId] = (offer, outDir)
            var counterparts: [String: String] = [:]
            for (id, e) in everMembers where id != me { counterparts[id] = e.staticPublicKey.hexString }
            counterparts.merge(state.counterparts ?? [:]) { a, _ in a }
            counterparts[me] = nil
            if let existing = ledger.entry(roomId: roomId, kind: .hostPackage) {
                counterparts.merge(existing.counterparts) { a, _ in a }
            }
            if !counterparts.isEmpty {
                ledger.upsert(CollabCatchUpEntry(
                    roomId: roomId, kind: .hostPackage, sessionId: sessionId, counterparts: counterparts,
                    createdAt: config.wallClock()))
            }
            var s = state
            s.phase = .hostFinal
            s.save(in: dir)
            if case .finalizing(let r, _) = role, r == roomId { role = .idle }
            for id in links.keys where counterparts[id] != nil { offerPackage(roomId: roomId, to: id) }
            emitSnapshot()
        } catch {
            Log.info("collab room: could not package room \(roomId.prefix(8)) (\(error.localizedDescription))")
        }
    }

    private func offerPackage(roomId: String, to id: String) {
        guard let entry = ledger.entry(roomId: roomId, kind: .hostPackage), entry.counterparts[id] != nil,
              !entry.deliveredTo.contains(id)
        else { return }
        if outgoing[roomId] == nil {
            // After a restart: rebuild the frozen package from the finished session.
            let dir = config.meetingsRoot.appendingPathComponent(entry.sessionId, isDirectory: true)
            let outDir = config.storageDirectory.appendingPathComponent("outgoing", isDirectory: true)
                .appendingPathComponent(roomId, isDirectory: true)
            guard let state = CollabSessionState.load(in: dir),
                  let offer = try? CollabFinalPackage.prepare(
                    sessionDir: dir, outgoingDir: outDir, roomId: roomId, hostDeviceId: me, hostEpoch: state.hostEpoch)
            else { return }
            outgoing[roomId] = (offer, outDir)
        }
        guard let pkg = outgoing[roomId] else { return }
        links[id]?.link.send(.room(.finalPackageOffer(pkg.offer)))
        sendRoomSpeakerSync(roomId: roomId, to: id)
    }

    private func handleOffer(_ offer: FinalPackageOffer, from id: String, link: CollabRoomLink) {
        guard CollabFinalPackage.isValid(offer), offer.hostDeviceId.lowercased() == id,
              let entry = ledger.entry(roomId: offer.roomId, kind: .awaitingPackage), entry.counterparts[id] != nil,
              let staging = CollabFinalPackage.stagingDirectory(root: config.storageDirectory, packageId: offer.packageId)
        else { return }
        incoming[offer.packageId] = IncomingPackage(offer: offer, from: id)
        if CollabFinalPackage.isComplete(stagingDir: staging, offer: offer) {
            tryImport(offer.packageId)
            return
        }
        link.send(.room(.finalPackageRequest(FinalPackageRequest(
            packageId: offer.packageId, offsets: CollabFinalPackage.stagedOffsets(stagingDir: staging, offer: offer)))))
    }

    private func handleChunk(_ chunk: FinalPackageChunk, from id: String) {
        guard let pkg = incoming[chunk.packageId], pkg.from == id,
              let staging = CollabFinalPackage.stagingDirectory(root: config.storageDirectory, packageId: chunk.packageId)
        else { return }
        do {
            try CollabFinalPackage.stage(chunk, stagingDir: staging, offer: pkg.offer)
        } catch {
            return
        }
        if CollabFinalPackage.isComplete(stagingDir: staging, offer: pkg.offer) { tryImport(chunk.packageId) }
    }

    private func tryImport(_ packageId: String) {
        guard let pkg = incoming[packageId],
              let staging = CollabFinalPackage.stagingDirectory(root: config.storageDirectory, packageId: packageId)
        else { return }
        let awaitingEntries = ledger.entries(roomId: pkg.offer.roomId, kind: .awaitingPackage)
        guard !awaitingEntries.isEmpty else { return }

        let busyEntries = awaitingEntries.filter { isSessionBusy?($0.sessionId) == true || session?.sessionId == $0.sessionId }
        let readyEntries = awaitingEntries.filter { isSessionBusy?($0.sessionId) != true && session?.sessionId != $0.sessionId }
        guard !readyEntries.isEmpty else {
            pendingImports.insert(packageId)
            return
        }

        let fm = FileManager.default
        var importedAny = false
        var lastError: Error?
        let keepStagingForMore = !busyEntries.isEmpty

        for (idx, entry) in readyEntries.enumerated() {
            let isLastCopy = !keepStagingForMore && idx == readyEntries.count - 1
            let importSource: URL
            var tempCopy: URL?
            if isLastCopy {
                importSource = staging
            } else {
                let copyDir = staging.deletingLastPathComponent()
                    .appendingPathComponent("copy-\(entry.sessionId.prefix(8))-\(UUID().uuidString.prefix(6))", isDirectory: true)
                do {
                    try fm.copyItem(at: staging, to: copyDir)
                    importSource = copyDir
                    tempCopy = copyDir
                } catch {
                    lastError = error
                    continue
                }
            }
            let dir = config.meetingsRoot.appendingPathComponent(entry.sessionId, isDirectory: true)
            do {
                var doc = try CollabFinalPackage.importPackage(offer: pkg.offer, stagingDir: importSource, into: dir, localDeviceId: me)
                roomSpeakerSyncPeers[pkg.offer.roomId, default: []].formUnion(entry.counterparts.keys)
                ledger.remove(roomId: pkg.offer.roomId, kind: .awaitingPackage, sessionId: entry.sessionId)
                importedAny = true
                Log.info("collab room: upgraded session \(entry.sessionId.prefix(8)) to the room's final package")
                if prepareRoomSpeakerSyncLocked(sessionId: entry.sessionId, roomId: pkg.offer.roomId) {
                    doc = MeetingStore.loadTranscript(in: dir) ?? doc
                }
                let callback = onPackageImported
                callbackQueue.async { callback?(entry.sessionId, doc) }
            } catch {
                lastError = error
                if let tempCopy { try? fm.removeItem(at: tempCopy) }
            }
        }

        if keepStagingForMore {
            pendingImports.insert(packageId)
            if importedAny { emitSnapshot() }
            return
        }
        pendingImports.remove(packageId)
        if case .awaitingFinalPackage(let r, _) = role, r == pkg.offer.roomId { role = .idle }
        let ack: FinalPackageAck
        if importedAny {
            ack = FinalPackageAck(packageId: packageId, roomId: pkg.offer.roomId, imported: true, reason: nil)
            emitSnapshot()
        } else {
            try? fm.removeItem(at: staging)
            ack = FinalPackageAck(
                packageId: packageId, roomId: pkg.offer.roomId, imported: false,
                reason: lastError?.localizedDescription ?? "import failed")
        }
        incoming[packageId] = nil
        links[pkg.from]?.link.send(.room(.finalPackageAck(ack)))
        if importedAny { shareRoomSpeakerSync(roomId: pkg.offer.roomId) }
    }

    // MARK: - Room Speaker Auto-Sync

    /// Session folders on this Mac that recorded `roomId`.
    private func roomSpeakerSyncSessionIds(roomId: String) -> [String] {
        var ids = roomSpeakerSyncSessions[roomId] ?? []
        if let host = ledger.entry(roomId: roomId, kind: .hostPackage) { ids.insert(host.sessionId) }
        for entry in ledger.entries(roomId: roomId, kind: .awaitingPackage) { ids.insert(entry.sessionId) }
        return ids.sorted()
    }

    /// Another Mac from that room (current roster, or the room's catch-up counterparts).
    private func isRoomCounterpart(_ id: String, roomId: String) -> Bool {
        if roster?.roomId == roomId, isMember(id) { return true }
        if roomSpeakerSyncPeers[roomId]?.contains(id) == true { return true }
        if ledger.entry(roomId: roomId, kind: .hostPackage)?.counterparts[id] != nil { return true }
        return ledger.entries(roomId: roomId, kind: .awaitingPackage).contains { $0.counterparts[id] != nil }
    }

    /// The room's final transcript is now on disk here: bind room Macs to profiles, work out this
    /// Mac's cards, and apply what peers already sent. Returns true when the transcript changed.
    @discardableResult
    private func prepareRoomSpeakerSyncLocked(sessionId: String, roomId: String) -> Bool {
        guard config.autoSyncRoomSpeakers else { return false }
        roomSpeakerSyncSessions[roomId, default: []].insert(sessionId)
        let dir = config.meetingsRoot.appendingPathComponent(sessionId, isDirectory: true)
        let result = CollabRoomSpeakerSync.prepareLocal(
            sessionDir: dir, roomId: roomId, localDeviceId: me, localDisplayName: config.displayName,
            voiceprintRoot: config.meetingsRoot, autoSync: true)
        if let payload = result.payload {
            Log.info("collab room: sharing \(payload.cards.count) recognized speaker(s) for room \(roomId.prefix(8))")
        }
        return result.transcriptChanged
    }

    /// This Mac's cards (and, on the host, relays of everyone else's) to one room Mac.
    private func sendRoomSpeakerSync(roomId: String, to id: String) {
        guard config.autoSyncRoomSpeakers, let link = links[id]?.link else { return }
        for sessionId in roomSpeakerSyncSessionIds(roomId: roomId) {
            let dir = config.meetingsRoot.appendingPathComponent(sessionId, isDirectory: true)
            guard let state = CollabRoomSpeakerSyncState.load(in: dir), state.ready else { continue }
            for payload in state.payloads(for: id) { link.send(.room(.roomSpeakerSync(payload))) }
            return
        }
    }

    /// After importing the room package: send this Mac's cards to every connected room Mac.
    private func shareRoomSpeakerSync(roomId: String) {
        for id in links.keys.sorted() where isRoomCounterpart(id, roomId: roomId) {
            sendRoomSpeakerSync(roomId: roomId, to: id)
        }
    }

    private func handleRoomSpeakerSync(_ payload: CollabRoomSpeakerSyncPayload, from id: String) {
        guard config.autoSyncRoomSpeakers, let clean = payload.sanitized(), clean.sourceDeviceId != me,
              isRoomCounterpart(id, roomId: clean.roomId), isRoomCounterpart(clean.sourceDeviceId, roomId: clean.roomId)
        else { return }
        var changedSessions: [String] = []
        // Folders still waiting for the room package only store it; it applies after the import.
        for sessionId in roomSpeakerSyncSessionIds(roomId: clean.roomId) {
            let dir = config.meetingsRoot.appendingPathComponent(sessionId, isDirectory: true)
            let outcome = CollabRoomSpeakerSync.receive(
                clean, sessionDir: dir, localDeviceId: me, voiceprintRoot: config.meetingsRoot, autoSync: true)
            if case .applied(let r) = outcome, !r.renamed.isEmpty { changedSessions.append(sessionId) }
        }
        // The host relays each Mac's cards to the rest of the room.
        if clean.sourceDeviceId == id, ledger.entry(roomId: clean.roomId, kind: .hostPackage) != nil {
            for (other, ls) in links where other != id && isRoomCounterpart(other, roomId: clean.roomId) {
                ls.link.send(.room(.roomSpeakerSync(clean)))
            }
        }
        guard !changedSessions.isEmpty else { return }
        let callback = onRoomSpeakersSynced
        callbackQueue.async { for sessionId in changedSessions { callback?(sessionId) } }
    }

    private func pumpTransfers() {
        for (id, perPackage) in transfers {
            guard let ls = links[id] else { continue }
            var budget = config.packageBytesPerTick
            for (packageId, offsets) in perPackage {
                guard let pkg = outgoing.values.first(where: { $0.offer.packageId == packageId }) else { continue }
                var cursor = offsets
                for file in pkg.offer.files {
                    while budget > 0, (cursor[file.name] ?? 0) < file.size {
                        let offset = cursor[file.name] ?? 0
                        guard let data = CollabFinalPackage.readChunk(
                            outgoingDir: pkg.dir, name: file.name, offset: offset,
                            maxBytes: min(CollabRoomConstants.packageChunkBytes, budget)), !data.isEmpty
                        else { break }
                        ls.link.send(.room(.finalPackageChunk(FinalPackageChunk(packageId: packageId, name: file.name, offset: offset, data: data))))
                        cursor[file.name] = offset + data.count
                        budget -= data.count
                    }
                }
                transfers[id]?[packageId] = cursor
            }
        }
    }

    // MARK: - Scheduler

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.tickLocked() }
        timer = t
        t.resume()
    }

    private func tickLocked() {
        drainIngest()
        let t = now()
        if session == nil, links.isEmpty, transfers.isEmpty, pendingImports.isEmpty {
            timer?.cancel()
            timer = nil
            return
        }

        // 10 Hz telemetry: peers → host; the host shares its own with everyone.
        if role.isLive, t &- lastTelemetrySent >= CollabRoomConstants.telemetryIntervalNanos, var local = localTelemetry {
            lastTelemetrySent = t
            local.isMuted = isMuted || dictationStartNanos != nil || isRoomPaused
            local.monotonicNanos = t
            setLevel(local)
            if role.isHosting {
                if let data = local.encoded() {
                    for ls in links.values where isMember(ls.remote.deviceId) { ls.link.send(.room(.relayTelemetry(data))) }
                }
            } else if let host = roster?.hostDeviceId {
                links[host]?.link.send(.telemetry(local))
            }
            if role.isHosting {
                var levels = remoteTelemetry.filter { isMember($0.key) }
                levels[me] = (local, t)
                let pick = selector.update(levels, now: t)
                if pick != activeMicDeviceId {
                    activeMicDeviceId = pick
                    for ls in links.values where isMember(ls.remote.deviceId) { ls.link.send(.room(.activeMic(deviceId: pick))) }
                    emitSnapshot()
                }
            }
        }

        if role.isHosting, t &- lastHeartbeatSent >= CollabRoomConstants.heartbeatIntervalNanos {
            lastHeartbeatSent = t
            for ls in links.values where isMember(ls.remote.deviceId) { sendHeartbeat(to: ls.link) }
        }

        if role.isReceiver, let roster {
            for p in roster.participants where p.deviceId != me && links[p.deviceId] != nil {
                if let last = lastClockRefresh[p.deviceId], t &- last < CollabRoomConstants.clockRefreshIntervalNanos { continue }
                requestClockBurst(from: p.deviceId, count: receiverClock[p.deviceId]?.isReady == true
                    ? CollabRoomConstants.clockRefreshBurst : CollabRoomConstants.clockJoinBurst)
            }
            if t &- lastAckTick >= CollabRoomConstants.ackIntervalNanos {
                lastAckTick = t
                for (sender, channels) in receivedThrough {
                    for (ch, through) in channels where lastAckSent[sender]?[ch] != through {
                        links[sender]?.link.send(.room(.chunkAck(CollabChunkAck(deviceId: sender, channel: ch, writtenThrough: through))))
                        lastAckSent[sender, default: [:]][ch] = through
                    }
                }
            }
        }

        if role.isLive {
            for id in receivers where links[id] != nil { pump(to: id) }
            ensureLinks()
        }
        checkFailover(t)

        for (id, m) in merges where m.localWillHost && m.phase == .clocking {
            if receiverClock[id]?.isReady == true {
                merges[id]?.phase = .probing
                links[id]?.link.send(.room(.mergeProbeRequest(seconds: CollabRoomConstants.mergeProbeSeconds)))
            } else if t &- m.startedAt > 20_000_000_000 {
                merges[id] = nil
            }
        }

        pumpTransfers()
        if !pendingImports.isEmpty, t &- lastImportAttempt >= 2_000_000_000 {
            lastImportAttempt = t
            for id in pendingImports { tryImport(id) }
        }
    }

    /// M5: Returns the newest unsent historical window `[winStart, high)` walking backwards toward
    /// `low` by at most `budget` samples, so late joiners receive recent context before 4-hour-old audio.
    static func nextNewestFirstBackfillWindow(low: Int64, high: Int64, budget: Int) -> Range<Int64>? {
        guard high > low, budget > 0 else { return nil }
        let span = min(high - low, Int64(budget))
        return (high - span)..<high
    }

    private func sendPCMRange(
        _ range: Range<Int64>,
        channel ch: CollabPCMFrame.Channel,
        track: OutboundTrack,
        liveEdge: Int64,
        forceBackfill: Bool,
        link: CollabRoomLink
    ) -> Int64 {
        let key = ch.rawValue
        var cur = range.lowerBound
        while cur < range.upperBound {
            var n = min(CollabRoomConstants.frameSamples, Int(range.upperBound - cur))
            if let b = track.nextEpochBoundary(after: cur), b < cur + Int64(n) { n = Int(b - cur) }
            var samples: [Int16]?
            if cur >= track.startIndex {
                samples = track.read(from: cur, count: n)
            } else {
                n = min(n, Int(track.startIndex - cur))
                samples = diskReaders[key]?.read(start: cur, count: n)
            }
            guard let samples, !samples.isEmpty else {
                // Older than the ring and not on disk: advance past the missing hole.
                let nextPos = max(cur + Int64(n), min(range.upperBound, track.startIndex))
                cur = nextPos
                continue
            }
            var flags: CollabPCMFrame.Flags = []
            if forceBackfill || cur + Int64(samples.count) < liveEdge - Int64(CollabRoomConstants.frameSamples * 2) {
                flags.insert(.backfill)
            }
            if samples.allSatisfy({ $0 == 0 }) { flags.insert(.sourceZeroed) }
            link.send(.pcm(CollabPCMFrame(
                deviceId: me, channel: ch, flags: flags, trackEpoch: track.epoch(at: cur),
                startSampleIndex: cur, monotonicNanos: track.nanos(at: cur), samples: samples)))
            cur += Int64(samples.count)
        }
        return cur
    }

    private func pump(to id: String) {
        guard let ls = links[id] else { return }
        let channels: [CollabPCMFrame.Channel] = config.shareSystemAudio ? [.mic, .sys] : [.mic]
        let liveLead = Int64(CollabRoomConstants.sampleRate * 2)
        for ch in channels {
            guard let track = tracks[ch], track.hasData else { continue }
            let key = ch.rawValue
            let liveEdge = track.endIndex

            // M5: First pump on this link starts at the live edge (last 2 s) and queues any older
            // history into `backfillWindows` to be streamed newest-first!
            if cursors[id]?[key] == nil {
                let origin = roomStartIndex[key] ?? liveEdge
                if liveEdge - origin > liveLead {
                    let liveStart = liveEdge - liveLead
                    cursors[id, default: [:]][key] = liveStart
                    backfillWindows[id, default: [:]][key] = (low: origin, high: liveStart)
                } else {
                    cursors[id, default: [:]][key] = origin
                    backfillWindows[id]?[key] = nil
                }
            }

            // Priority 1: Drain live edge first so real-time audio has < 100 ms latency.
            let liveFrom = cursors[id]?[key] ?? liveEdge
            if liveFrom < liveEdge {
                let liveCap = Int64(max(config.backfillBudgetSamples, CollabRoomConstants.frameSamples * 24))
                let liveEnd = min(liveEdge, liveFrom + liveCap)
                let advanced = sendPCMRange(
                    liveFrom..<liveEnd, channel: ch, track: track, liveEdge: liveEdge,
                    forceBackfill: false, link: ls.link)
                cursors[id, default: [:]][key] = advanced
            }

            // Priority 2: Drain historical backfill newest-first (most recent block first).
            if let win = backfillWindows[id]?[key],
               let block = Self.nextNewestFirstBackfillWindow(low: win.low, high: win.high, budget: config.backfillBudgetSamples)
            {
                _ = sendPCMRange(
                    block, channel: ch, track: track, liveEdge: liveEdge,
                    forceBackfill: true, link: ls.link)
                if block.lowerBound <= win.low {
                    backfillWindows[id]?[key] = nil
                } else {
                    backfillWindows[id, default: [:]][key] = (low: win.low, high: block.lowerBound)
                }
            }
        }
    }

    // MARK: - Helpers

    private func closeAllWriters() {
        for w in writers.values { w.close() }
        writers.removeAll()
    }

    private func appendEvent(_ event: MeetingManifestEvent, dir: URL) {
        do {
            try MeetingStore.appendManifestEvent(event, in: dir)
        } catch {
            Log.info("collab room: manifest write failed (\(error.localizedDescription))")
        }
    }

    private func saveState(phase: CollabSessionState.Phase) {
        guard let session, let roster else { return }
        let mine = roster.participants.first { $0.deviceId == me }?.role ?? (role.isHosting ? .host : .peer)
        var state = CollabSessionState.load(in: session.directory) ?? CollabSessionState(
            roomId: roster.roomId, role: mine, hostDeviceId: roster.hostDeviceId, hostEpoch: roster.hostEpoch,
            localDeviceId: me, phase: phase, roomOffsetSeconds: nil, updatedAt: "")
        state.roomId = roster.roomId
        state.role = mine
        state.hostDeviceId = roster.hostDeviceId
        state.hostEpoch = roster.hostEpoch
        state.phase = phase
        if mine == .host { state.roomOffsetSeconds = 0 } else if let o = roomOffsetSeconds() { state.roomOffsetSeconds = o }
        var counterparts = state.counterparts ?? [:]
        for (id, e) in everMembers where id != me { counterparts[id] = e.staticPublicKey.hexString }
        state.counterparts = counterparts
        if receivedHostLiveCatchUp { state.hasHostLiveCatchUp = true }
        state.save(in: session.directory)
    }

    private func isoNow() -> String { ISO8601DateFormatter().string(from: config.wallClock()) }

    private func emitSnapshot() {
        var s = CollabRoomSnapshot()
        s.localDeviceId = me
        s.isRecording = session != nil
        s.isMuted = isMuted
        s.isRoomPaused = isRoomPaused
        s.pausedByName = isRoomPaused ? activePauseEvent?.pausedBy : nil
        s.pausedAtSessionSeconds = isRoomPaused ? activePauseEvent?.pausedAtSessionSeconds : nil
        s.pauseEvents = pauseEvents
        switch role {
        case .idle: s.phase = .idle
        case .hosting: s.phase = .hosting
        case .standbyHost: s.phase = .standbyHost
        case .peer: s.phase = .peer
        case .finalizing: s.phase = .finalizing
        case .awaitingFinalPackage: s.phase = .awaitingFinalPackage
        }
        if role.isLive, let roster {
            s.roomId = roster.roomId
            s.hostEpoch = roster.hostEpoch
            s.hostDeviceId = roster.hostDeviceId
            s.activeMicDeviceId = activeMicDeviceId
            s.participants = roster.participants.map {
                CollabRoomParticipant(
                    deviceId: $0.deviceId, displayName: $0.deviceId == me ? config.displayName : $0.displayName,
                    role: $0.role, isLocal: $0.deviceId == me,
                    hasVoiceID: $0.deviceId == me ? config.voiceCard != nil : voiceCards[$0.deviceId] != nil)
            }
        } else {
            s.roomId = role.roomId
        }
        if let (id, m) = merges.first(where: { $0.value.phase == .proposed }), let p = m.proposal {
            s.mergeSuggestion = CollabMergeSuggestion(
                roomId: p.roomId, otherDeviceId: id, otherName: m.localWillHost ? p.peerName : p.hostName,
                localWillHost: m.localWillHost, localConsented: m.localConsent)
        }
        guard s != lastSnapshot else { return }
        lastSnapshot = s
        snapshotLock.lock()
        publishedSnapshot = s
        snapshotLock.unlock()
        let callback = onSnapshot
        callbackQueue.async { callback?(s) }
    }
}
