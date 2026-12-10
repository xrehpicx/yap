import CryptoKit
import Foundation

// MARK: - Room Constants

/// Timing and sizing for live collaborative rooms (Phase 3). Every timestamp that crosses the wire
/// is in monotonic **nanoseconds** of the sending Mac (`CollabMonotonicClock`).
enum CollabRoomConstants {
    static let sampleRate = 16_000
    static let nanosPerSample: UInt64 = 62_500
    /// Samples per streamed PCM frame (100 ms).
    static let frameSamples = 1_600
    static let telemetryIntervalNanos: UInt64 = 100_000_000
    static let heartbeatIntervalNanos: UInt64 = 10_000_000_000
    /// A host is suspect after missing 2½ heartbeats (or its link dropping for `linkLossGraceNanos`).
    static let heartbeatTimeoutNanos: UInt64 = 25_000_000_000
    static let linkLossGraceNanos: UInt64 = 3_000_000_000
    /// How long a standby waits for peers to confirm the host is gone before promoting anyway.
    static let visibilityQueryTimeoutNanos: UInt64 = 3_000_000_000
    static let clockRefreshIntervalNanos: UInt64 = 30_000_000_000
    static let clockJoinBurst = 16
    static let clockRefreshBurst = 4
    static let ackIntervalNanos: UInt64 = 1_000_000_000
    static let activeMicHysteresisNanos: UInt64 = 1_500_000_000
    /// Peer chunks rotate faster than local ones so a crash loses at most this much peer audio.
    static let peerChunkFrames: Int64 = 30 * 16_000
    static let packageChunkBytes = 256 * 1024
    static let catchUpTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Seconds of voice-band envelope exchanged for the simultaneous-start room check.
    static let mergeProbeSeconds: Double = 16
}

// MARK: - Binary PCM Frame (lossless 16 kHz mono Int16, never AAC)

/// One streamed slice of a Mac's capture. Binary, so audio pays no JSON overhead:
///
///     version u8 | channel u8 | flags u8 | reserved u8 | deviceId 16B | trackEpoch u32 |
///     startSampleIndex i64 | monotonicNanos u64 | sampleCount u32 | Int16 LE samples
struct CollabPCMFrame: Equatable, Sendable {
    static let version: UInt8 = 1
    static let headerBytes = 44
    static let maxSamples = 16_000 * 2

    enum Channel: UInt8, Sendable {
        case mic = 0
        case sys = 1

        var meetingChannel: MeetingChannel { self == .mic ? .mic : .system }
        init(_ channel: MeetingChannel) { self = channel == .system ? .sys : .mic }
    }

    struct Flags: OptionSet, Equatable, Sendable {
        let rawValue: UInt8
        /// Every sample in the frame was zeroed at the source (mute or private dictation).
        static let sourceZeroed = Flags(rawValue: 1 << 0)
        /// Re-sent after a reconnect or merge (older than live).
        static let backfill = Flags(rawValue: 1 << 1)
    }

    var deviceId: String
    var channel: Channel
    var flags: Flags = []
    var trackEpoch: UInt32
    var startSampleIndex: Int64
    /// Sender's monotonic clock at `startSampleIndex`.
    var monotonicNanos: UInt64
    var samples: [Int16]

    var endSampleIndex: Int64 { startSampleIndex + Int64(samples.count) }

    func encoded() -> Data? {
        guard let uuid = UUID(uuidString: deviceId), samples.count <= Self.maxSamples else { return nil }
        var data = Data(capacity: Self.headerBytes + samples.count * 2)
        data.append(contentsOf: [Self.version, channel.rawValue, flags.rawValue, 0])
        withUnsafeBytes(of: uuid.uuid) { data.append(contentsOf: $0) }
        data.appendBE(trackEpoch)
        data.appendBE(UInt64(bitPattern: startSampleIndex))
        data.appendBE(monotonicNanos)
        data.appendBE(UInt32(samples.count))
        samples.withUnsafeBufferPointer { buf in
            for s in buf { data.appendLE(UInt16(bitPattern: s)) }
        }
        return data
    }

    static func decode(_ data: Data) -> CollabPCMFrame? {
        let bytes = [UInt8](data)
        guard bytes.count >= headerBytes, bytes[0] == version,
              let channel = Channel(rawValue: bytes[1])
        else { return nil }
        var r = ByteReader(bytes: bytes, offset: 4)
        let uuidBytes = r.take(16)
        let uuid = UUID(uuid: (
            uuidBytes[0], uuidBytes[1], uuidBytes[2], uuidBytes[3], uuidBytes[4], uuidBytes[5], uuidBytes[6], uuidBytes[7],
            uuidBytes[8], uuidBytes[9], uuidBytes[10], uuidBytes[11], uuidBytes[12], uuidBytes[13], uuidBytes[14], uuidBytes[15]))
        let epoch = r.u32()
        let start = Int64(bitPattern: r.u64())
        let ns = r.u64()
        let count = Int(r.u32())
        guard count <= maxSamples, bytes.count == headerBytes + count * 2 else { return nil }
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let lo = UInt16(bytes[headerBytes + 2 * i])
            let hi = UInt16(bytes[headerBytes + 2 * i + 1])
            samples[i] = Int16(bitPattern: lo | (hi << 8))
        }
        return CollabPCMFrame(
            deviceId: uuid.uuidString.lowercased(), channel: channel, flags: Flags(rawValue: bytes[2]),
            trackEpoch: epoch, startSampleIndex: start, monotonicNanos: ns, samples: samples)
    }

    /// The exact Float → Int16 conversion `PCM16WAVFile` uses, so the wire and the sender's own
    /// disk copy are bit-identical.
    static func quantize(_ floats: [Float]) -> [Int16] {
        floats.map { Int16((max(-1.0, min(1.0, $0)) * 32767.0).rounded()) }
    }
}

// MARK: - 10 Hz Audio Telemetry (~40 bytes)

/// `version u8 | flags u8 | reserved u16 | deviceId 16B | rmsDB f32 | snrDB f32 | floorDB f32 | ns u64`
struct AudioLevelTelemetry: Equatable, Sendable {
    static let version: UInt8 = 1
    static let byteCount = 40

    var deviceId: String
    var rmsDB: Float
    /// Voice-band SNR over this mic's rolling noise floor.
    var snrDB: Float
    var noiseFloorDB: Float
    var isMuted: Bool
    /// The mic's floor is elevated (fan, HVAC, café).
    var isNoisy: Bool
    var isVoiceActive: Bool
    var monotonicNanos: UInt64

    /// 0…1 meter value for the participant bar.
    var meterLevel: Float { isMuted ? 0 : max(0, min(1, (rmsDB + 60) / 50)) }

    func encoded() -> Data? {
        guard let uuid = UUID(uuidString: deviceId) else { return nil }
        var flags: UInt8 = 0
        if isMuted { flags |= 1 }
        if isNoisy { flags |= 2 }
        if isVoiceActive { flags |= 4 }
        var data = Data(capacity: Self.byteCount)
        data.append(contentsOf: [Self.version, flags, 0, 0])
        withUnsafeBytes(of: uuid.uuid) { data.append(contentsOf: $0) }
        data.appendBE(rmsDB.bitPattern)
        data.appendBE(snrDB.bitPattern)
        data.appendBE(noiseFloorDB.bitPattern)
        data.appendBE(monotonicNanos)
        return data
    }

    static func decode(_ data: Data) -> AudioLevelTelemetry? {
        let bytes = [UInt8](data)
        guard bytes.count == byteCount, bytes[0] == version else { return nil }
        var r = ByteReader(bytes: bytes, offset: 4)
        let u = r.take(16)
        let uuid = UUID(uuid: (u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]))
        let rms = Float(bitPattern: r.u32())
        let snr = Float(bitPattern: r.u32())
        let floor = Float(bitPattern: r.u32())
        let ns = r.u64()
        guard rms.isFinite, snr.isFinite, floor.isFinite else { return nil }
        return AudioLevelTelemetry(
            deviceId: uuid.uuidString.lowercased(), rmsDB: rms, snrDB: snr, noiseFloorDB: floor,
            isMuted: bytes[1] & 1 != 0, isNoisy: bytes[1] & 2 != 0, isVoiceActive: bytes[1] & 4 != 0, monotonicNanos: ns)
    }
}

// MARK: - Room Control Messages (JSON inside encrypted control frames)

/// What a Mac says about itself right after a room link comes up.
struct CollabRoomStatus: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case idle
        /// Recording a meeting on its own (merge-eligible).
        case solo
        case hosting
        case standbyHost
        case peer
        case finalizing
        case awaitingFinalPackage
    }

    var deviceId: String
    var displayName: String
    var state: State
    var roomId: String?
    var hostEpoch: UInt64
    /// Wall-clock start of the local recording (ISO 8601); orders simultaneous starts.
    var recordingStartedAt: String?
    var hasVoiceID: Bool
    /// The Bonjour name this Mac advertises (so a merged room's standby can be dialed).
    var serviceToken: String? = nil
}

struct CollabRoomJoin: Codable, Equatable, Sendable {
    var deviceId: String
    var displayName: String
    /// Local session origin (session second 0) on the joiner's monotonic clock.
    var sessionOriginNanos: UInt64
    var sharesSystemAudio: Bool
    /// The joiner's (frozen) Bonjour name, so other members can dial it if it becomes standby.
    var serviceToken: String? = nil
}

struct HostHeartbeat: Codable, Equatable, Sendable {
    var roomId: String
    var hostDeviceId: String
    var hostEpoch: UInt64
    /// Host monotonic clock now, paired with the host's session seconds now.
    var hostMonotonicNanos: UInt64
    var hostSessionSeconds: Double
    var activeMicDeviceId: String?
}

/// A provisional live caption from the host's preview worker, in host session seconds.
struct LiveSegmentBroadcast: Codable, Equatable, Sendable {
    var roomId: String
    var sourceDeviceId: String?
    var segment: MeetingSegment
}

/// M1: Host → newcomer catch-up snapshot of accumulated `live.jsonl` segments sent immediately
/// on join so a late joiner sees full meeting context in < 0.5 s instead of a blank spinner.
/// Additive: older Macs without this case ignore it cleanly (`CollabRoomWire.decode` drops it).
struct LiveTranscriptCatchUp: Codable, Equatable, Sendable {
    var roomId: String
    /// Host session seconds when this catch-up snapshot was emitted.
    var hostSessionSeconds: Double
    var segments: [MeetingSegment]
}

struct CollabChunkAck: Codable, Equatable, Sendable {
    /// Whose track this acknowledges (the sender of the PCM).
    var deviceId: String
    var channel: UInt8
    /// Everything before this sample index has been written to disk.
    var writtenThrough: Int64
}

struct CollabClockSampleReport: Codable, Equatable, Sendable {
    var sequence: UInt32
    var t1: UInt64
    var t2: UInt64
    var t3: UInt64
    var t4: UInt64
}

struct CollabSourceZeroSpan: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case mute
        case dictation
    }

    var deviceId: String
    var kind: Kind
    /// Sender's monotonic clock.
    var startNanos: UInt64
    var endNanos: UInt64
}

struct CollabHostVisibility: Codable, Equatable, Sendable {
    var hostDeviceId: String
    var hostEpoch: UInt64
    /// True when this Mac still hears the host (recent heartbeat over a live link).
    var hostVisible: Bool
}

struct CollabMergeProbe: Codable, Equatable, Sendable {
    var deviceId: String
    /// Sender monotonic ns of the first envelope frame.
    var startNanos: UInt64
    var hopSeconds: Double
    /// 20 ms voice-band log-energy envelope (dB). Never raw audio.
    var envelopeDB: [Float]
}

struct CollabMergeProposal: Codable, Equatable, Sendable {
    var roomId: String
    var hostDeviceId: String
    var hostName: String
    var peerDeviceId: String
    var peerName: String
    var lagSeconds: Double
}

struct CollabCatchUpDigest: Codable, Equatable, Sendable {
    /// Rooms whose final package this Mac holds and the other Mac has not confirmed.
    var offering: [String]
    /// Rooms this Mac is still waiting on a final package for.
    var awaiting: [String]
}

struct FinalPackageFile: Codable, Equatable, Sendable {
    var name: String
    var size: Int
    /// Lowercase hex SHA-256.
    var sha256: String
}

struct FinalPackageOffer: Codable, Equatable, Sendable {
    var packageId: String
    var roomId: String
    var hostDeviceId: String
    var hostEpoch: UInt64
    var files: [FinalPackageFile]
}

struct FinalPackageRequest: Codable, Equatable, Sendable {
    var packageId: String
    /// Bytes already staged per file name (resume points).
    var offsets: [String: Int]
}

struct FinalPackageChunk: Codable, Equatable, Sendable {
    var packageId: String
    var name: String
    var offset: Int
    var data: Data
}

struct FinalPackageAck: Codable, Equatable, Sendable {
    var packageId: String
    var roomId: String
    var imported: Bool
    var reason: String?
}

struct CollabRoomPauseState: Codable, Equatable, Sendable {
    var roomId: String
    var isPaused: Bool
    var eventId: String
    var actorDeviceId: String
    var actorName: String
    /// Host session seconds when the transition took effect.
    var sessionSeconds: Double
    /// ISO 8601 wall-clock timestamp.
    var wallTime: String
}

enum CollabRoomMessage: Codable, Equatable, Sendable {
    case status(CollabRoomStatus)
    case join(CollabRoomJoin)
    /// A roster member attaching to the standby (or a new host) for audio, vouched for by the roster.
    case memberAttach(roomId: String, hostEpoch: UInt64)
    case roster(SignedCollabRoster)
    case heartbeat(HostHeartbeat)
    case peerLeave(reason: String, handoff: Bool)
    case clockBurstRequest(count: Int)
    case clockSample(CollabClockSampleReport)
    case chunkAck(CollabChunkAck)
    case sourceZeroSpan(CollabSourceZeroSpan)
    case relayTelemetry(Data)
    case activeMic(deviceId: String?)
    case liveSegment(LiveSegmentBroadcast)
    /// M1: Instant host live-transcript catch-up snapshot on join. Additive & backwards-compatible.
    case liveTranscriptCatchUp(LiveTranscriptCatchUp)
    case voiceCard(deviceId: String, card: VoiceprintSyncCard)
    case roomPause(CollabRoomPauseState)
    case hostVisibilityQuery(hostDeviceId: String, hostEpoch: UInt64)
    case hostVisibility(CollabHostVisibility)
    case mergeProbeRequest(seconds: Double)
    case mergeProbe(CollabMergeProbe)
    case mergeProposal(CollabMergeProposal)
    case mergeConsent(roomId: String, accepted: Bool)
    case roomEnded(roomId: String, hostEpoch: UInt64)
    case catchUpDigest(CollabCatchUpDigest)
    case finalPackageOffer(FinalPackageOffer)
    case finalPackageRequest(FinalPackageRequest)
    case finalPackageChunk(FinalPackageChunk)
    case finalPackageAck(FinalPackageAck)
    /// Room-scoped speaker auto-sync: who spoke in this room's final transcript, as one Mac knows
    /// them. Additive: Macs without it drop the frame (`CollabRoomWire.decode` fails, link skips it).
    case roomSpeakerSync(CollabRoomSpeakerSyncPayload)

    var kind: String {
        switch self {
        case .status: return "status"
        case .join: return "join"
        case .memberAttach: return "memberAttach"
        case .roster: return "roster"
        case .heartbeat: return "heartbeat"
        case .peerLeave: return "peerLeave"
        case .clockBurstRequest: return "clockBurstRequest"
        case .clockSample: return "clockSample"
        case .chunkAck: return "chunkAck"
        case .sourceZeroSpan: return "sourceZeroSpan"
        case .relayTelemetry: return "relayTelemetry"
        case .activeMic: return "activeMic"
        case .liveSegment: return "liveSegment"
        case .liveTranscriptCatchUp: return "liveTranscriptCatchUp"
        case .voiceCard: return "voiceCard"
        case .roomPause: return "roomPause"
        case .hostVisibilityQuery: return "hostVisibilityQuery"
        case .hostVisibility: return "hostVisibility"
        case .mergeProbeRequest: return "mergeProbeRequest"
        case .mergeProbe: return "mergeProbe"
        case .mergeProposal: return "mergeProposal"
        case .mergeConsent: return "mergeConsent"
        case .roomEnded: return "roomEnded"
        case .catchUpDigest: return "catchUpDigest"
        case .finalPackageOffer: return "finalPackageOffer"
        case .finalPackageRequest: return "finalPackageRequest"
        case .finalPackageChunk: return "finalPackageChunk"
        case .finalPackageAck: return "finalPackageAck"
        case .roomSpeakerSync: return "roomSpeakerSync"
        }
    }
}

// MARK: - Room Wire (control JSON + binary PCM + binary telemetry)

enum CollabRoomWire: Equatable, Sendable {
    case control(CollabMessage)
    case pcm(CollabPCMFrame)
    case telemetry(AudioLevelTelemetry)

    func frame() throws -> (type: CollabFrameType, payload: Data) {
        switch self {
        case .control(let message):
            return (.control, try message.encoded())
        case .pcm(let frame):
            guard let data = frame.encoded() else { throw CollabError.malformedFrame }
            return (.audio, data)
        case .telemetry(let t):
            guard let data = t.encoded() else { throw CollabError.malformedFrame }
            return (.telemetry, data)
        }
    }

    static func decode(type: UInt8, payload: Data) throws -> CollabRoomWire {
        switch CollabFrameType(rawValue: type) {
        case .control:
            return .control(try CollabMessage.decode(payload))
        case .audio:
            guard let frame = CollabPCMFrame.decode(payload) else { throw CollabError.malformedFrame }
            return .pcm(frame)
        case .telemetry:
            guard let t = AudioLevelTelemetry.decode(payload) else { throw CollabError.malformedFrame }
            return .telemetry(t)
        default:
            throw CollabError.unexpectedMessage("frame \(type)")
        }
    }

    static func room(_ message: CollabRoomMessage) -> CollabRoomWire { .control(.room(message)) }

    /// Dropped first when a link is congested (audio and control never are).
    var isDroppable: Bool {
        if case .telemetry = self { return true }
        if case .control(.room(.relayTelemetry)) = self { return true }
        return false
    }
}

// MARK: - Room Links

/// A proven, encrypted connection to one other room Mac. The session manager owns its callbacks.
protocol CollabRoomLink: AnyObject, Sendable {
    var remote: CollabPeerInfo { get }
    /// Non-blocking: queues the message in order. Never waits on the network.
    func send(_ message: CollabRoomWire)
    func close()
    /// Starts delivering messages. Both callbacks may run on any thread.
    func start(onMessage: @escaping @Sendable (CollabRoomWire) -> Void, onClose: @escaping @Sendable () -> Void)
}

/// `CollabRoomLink` over a Noise `CollabSecureChannel` (sockets in the app, `InMemoryCollabTransport`
/// in tests). Sends are queued and written by one task so the caller never blocks; when the backlog
/// passes `maxQueuedBytes`, telemetry is dropped first and the link closes rather than grow
/// without bound (receivers then backfill from `lastAckedSampleIndex`).
final class CollabChannelRoomLink: CollabRoomLink, @unchecked Sendable {
    static let maxQueuedBytes = 24 * 1024 * 1024

    let remote: CollabPeerInfo
    private let channel: CollabSecureChannel
    private let lock = NSLock()
    private var queue: [(CollabFrameType, Data, Bool)] = []
    private var queuedBytes = 0
    private var writerRunning = false
    private var closed = false
    private var onClose: (@Sendable () -> Void)?

    init(channel: CollabSecureChannel, remote: CollabPeerInfo) {
        self.channel = channel
        self.remote = remote
    }

    func start(onMessage: @escaping @Sendable (CollabRoomWire) -> Void, onClose: @escaping @Sendable () -> Void) {
        lock.lock()
        self.onClose = onClose
        lock.unlock()
        let channel = channel
        Task.detached(priority: .utility) { [weak self] in
            while true {
                do {
                    let frame = try await channel.receiveFrame()
                    guard let message = try? CollabRoomWire.decode(type: frame.type, payload: frame.payload) else { continue }
                    onMessage(message)
                } catch {
                    self?.finish()
                    return
                }
            }
        }
    }

    func send(_ message: CollabRoomWire) {
        guard let (type, payload) = try? message.frame() else { return }
        lock.lock()
        guard !closed else { lock.unlock(); return }
        if queuedBytes + payload.count > Self.maxQueuedBytes {
            if message.isDroppable { lock.unlock(); return }
            queue.removeAll { $0.2 }
            queuedBytes = queue.reduce(0) { $0 + $1.1.count }
            if queuedBytes + payload.count > Self.maxQueuedBytes {
                lock.unlock()
                Log.info("collab room: link to \(remote.displayName) congested; closing for backfill")
                close()
                return
            }
        }
        queue.append((type, payload, message.isDroppable))
        queuedBytes += payload.count
        let startWriter = !writerRunning
        writerRunning = true
        lock.unlock()
        if startWriter { runWriter() }
    }

    private func runWriter() {
        let channel = channel
        Task.detached(priority: .utility) { [weak self] in
            while let self {
                guard let next = self.dequeue() else { return }
                do {
                    try await channel.sendFrame(type: next.0, payload: next.1)
                } catch {
                    self.finish()
                    return
                }
            }
        }
    }

    private func dequeue() -> (CollabFrameType, Data)? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !queue.isEmpty else {
            writerRunning = false
            return nil
        }
        let item = queue.removeFirst()
        queuedBytes -= item.1.count
        return (item.0, item.1)
    }

    func close() {
        let channel = channel
        Task { await channel.close() }
        finish()
    }

    private func finish() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        queue.removeAll()
        queuedBytes = 0
        let callback = onClose
        onClose = nil
        lock.unlock()
        let channel = channel
        Task { await channel.close() }
        callback?()
    }
}

// MARK: - Room Roster Helpers

enum CollabRoomRoster {
    /// Standby = the earliest-joined non-host participant (ties broken by lowest device id).
    static func electStandby(
        hostDeviceId: String, participants: [CollabRosterEntry], joinOrder: [String]
    ) -> String? {
        let candidates = participants.map(\.deviceId).filter { $0 != hostDeviceId }
        return candidates.min { a, b in
            let ia = joinOrder.firstIndex(of: a) ?? Int.max
            let ib = joinOrder.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : a < b
        }
    }

    /// Accepts `incoming` only when it moves the room forward: same room, higher epoch (or the
    /// first roster we see), and signed by a host that was a member of the roster we already trust
    /// (or any known prior member across consecutive handoffs).
    static func accept(
        _ incoming: SignedCollabRoster,
        current: CollabRoster?,
        expectedRoomId: String?,
        knownMembers: [String: CollabRosterEntry] = [:]
    ) -> CollabRoster? {
        guard let roster = try? incoming.verify() else { return nil }
        if let expectedRoomId, roster.roomId != expectedRoomId { return nil }
        guard let current else { return roster }
        guard roster.roomId == current.roomId, roster.hostEpoch > current.hostEpoch else { return nil }
        // Chain of trust: the new host must have been a member under the previous epoch or a
        // previously verified room member (covers multi-handoff when a peer was briefly offline).
        guard let signer = roster.host else { return nil }
        let trustedInCurrent = current.participants.contains {
            $0.deviceId == signer.deviceId && $0.signingPublicKey == signer.signingPublicKey
        }
        let trustedInHistory = knownMembers[signer.deviceId]?.signingPublicKey == signer.signingPublicKey
        guard trustedInCurrent || trustedInHistory else { return nil }
        return roster
    }
}

// MARK: - Byte Helpers

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

private struct ByteReader {
    let bytes: [UInt8]
    var offset: Int

    mutating func take(_ n: Int) -> [UInt8] {
        defer { offset += n }
        return Array(bytes[offset..<(offset + n)])
    }

    mutating func u32() -> UInt32 {
        take(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    mutating func u64() -> UInt64 {
        take(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}

extension Data {
    var sha256Hex: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}
