import CryptoKit
import XCTest

@testable import yap_helper

// MARK: - Deterministic synthetic audio

private struct SeededRNG {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }

    mutating func gaussian() -> Double {
        let u1 = max(1e-12, uniform())
        let u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

private enum Synth {
    static let sr = 16_000

    /// Syllabic harmonic "speech" inside `intervals` (seconds).
    static func speech(seed: UInt64, duration: Double, f0: Double, level: Float, intervals: [(Double, Double)]) -> [Float] {
        var rng = SeededRNG(state: seed)
        let n = Int(duration * Double(sr))
        var out = [Float](repeating: 0, count: n)
        for (start, end) in intervals {
            var t = start
            while t < end {
                let syl = 0.12 + 0.2 * rng.uniform()
                if t + syl > end { break }
                let f = f0 * (0.85 + 0.3 * rng.uniform())
                let amp = Double(level) * (0.6 + 0.8 * rng.uniform())
                let phase = 2 * Double.pi * rng.uniform()
                let s0 = Int(t * Double(sr))
                let s1 = min(n, Int((t + syl) * Double(sr)))
                let harmonics = max(1, Int(3_800 / f))
                for i in s0..<s1 {
                    let tt = Double(i - s0) / Double(sr)
                    let env = sin(Double.pi * Double(i - s0) / Double(max(1, s1 - s0)))
                    var v = 0.0
                    for k in 1...harmonics { v += sin(2 * .pi * Double(k) * f * tt + phase * Double(k)) / Double(k) }
                    out[i] += Float(amp * env * v * 0.5)
                }
                t += syl + 0.04 + 0.18 * rng.uniform()
            }
        }
        return out
    }

    static func noise(seed: UInt64, count: Int, rms: Float) -> [Float] {
        var rng = SeededRNG(state: seed)
        return (0..<count).map { _ in Float(rng.gaussian()) * rms }
    }

    static func add(_ a: [Float], _ b: [Float]) -> [Float] {
        (0..<min(a.count, b.count)).map { a[$0] + b[$0] }
    }

    static func delayed(_ x: [Float], by samples: Int) -> [Float] {
        var out = [Float](repeating: 0, count: x.count)
        for i in max(0, samples)..<x.count { out[i] = x[i - samples] }
        return out
    }
}

// MARK: - Test Harness

/// Shared virtual time: every Mac's monotonic clock and wall clock advance together.
private final class World: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: UInt64 = 0
    private var extraWall: TimeInterval = 0
    /// When non-zero, every clock read advances time (simulating real `CLOCK_UPTIME_RAW` ticks).
    var perReadTickNanos: UInt64 = 0
    let wallBase = Date(timeIntervalSince1970: 1_796_000_000)

    var elapsedNanos: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        if perReadTickNanos > 0 { elapsed &+= perReadTickNanos }
        return elapsed
    }

    func advance(seconds: Double) {
        lock.lock()
        elapsed &+= UInt64(seconds * 1e9)
        lock.unlock()
    }

    /// Jumps only the wall clock (days passing between meetings).
    func advanceWall(days: Double) {
        lock.lock()
        extraWall += days * 86_400
        lock.unlock()
    }

    var wall: Date {
        lock.lock()
        defer { lock.unlock() }
        return wallBase.addingTimeInterval(Double(elapsed) / 1e9 + extraWall)
    }
}

/// Records every PCM frame a Mac puts on the wire to one receiver.
private final class TapLink: CollabRoomLink, @unchecked Sendable {
    let inner: CollabRoomLink
    private let lock = NSLock()
    private var frames: [CollabPCMFrame] = []

    init(_ inner: CollabRoomLink) { self.inner = inner }

    var remote: CollabPeerInfo { inner.remote }
    var sentFrames: [CollabPCMFrame] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    func send(_ message: CollabRoomWire) {
        if case .pcm(let f) = message {
            lock.lock()
            frames.append(f)
            lock.unlock()
        }
        inner.send(message)
    }

    func close() { inner.close() }

    func start(onMessage: @escaping @Sendable (CollabRoomWire) -> Void, onClose: @escaping @Sendable () -> Void) {
        inner.start(onMessage: onMessage, onClose: onClose)
    }
}

/// One simulated Mac: identity, its own clock offset, temp storage, a session folder with a real
/// `mic/` WAV (as `MeetingRecorder` would write it) and the room engine.
private final class TestMac: @unchecked Sendable {
    let name: String
    let identity: CollabIdentity
    let root: URL
    let meetings: URL
    let storage: URL
    let world: World
    let clockBase: UInt64
    let manager: CollabSessionManager
    let callbacks = DispatchQueue(label: "yap.test.callbacks")
    private let lock = NSLock()
    private let fileLock = NSLock()
    private var _captions: [MeetingSegment] = []
    private var _needLinks: [String] = []
    private var _imported: [String] = []

    var sessionId = ""
    var sessionDir: URL!
    var originNanos: UInt64 = 0
    var nextSample: Int64 = 0
    var micFile: PCM16WAVFile?
    /// The recorder's source-zero gate (mute + dictation), applied before the disk write.
    var gate: CollabSourceZeroGate?
    /// Exactly what this Mac quantized and wrote locally, by sample index.
    var local: [Int16] = []
    var recording: Bool {
        fileLock.lock()
        defer { fileLock.unlock() }
        return micFile != nil
    }

    init(
        _ name: String, identity: CollabIdentity, world: World, clockOffsetSeconds: Double, ringSeconds: Double = 120,
        packageBytesPerTick: Int = 1 << 20, tempRoot: URL
    ) {
        self.name = name
        self.identity = identity
        self.world = world
        clockBase = UInt64(1_000_000_000_000 + Int64(clockOffsetSeconds * 1e9))
        root = tempRoot.appendingPathComponent(name, isDirectory: true)
        meetings = root.appendingPathComponent("Meetings", isDirectory: true)
        storage = root.appendingPathComponent("collab", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let base = clockBase
        let w = world
        var cfg = CollabSessionManager.Configuration(identity: identity, displayName: name, storageDirectory: storage)
        cfg.meetingsRoot = meetings
        cfg.clock = { base &+ w.elapsedNanos }
        cfg.wallClock = { w.wall }
        cfg.outboundRingSeconds = ringSeconds
        cfg.packageBytesPerTick = packageBytesPerTick
        cfg.serviceToken = "yap-\(name.lowercased())"
        cfg.voiceCard = VoiceprintSyncCard(
            id: "self-\(name)", name: name, role: nil, colorHex: nil,
            centroid: (0..<8).map { Float($0 == name.count % 8 ? 1 : 0.05) }, modelVersion: "wespeaker-v1",
            updatedAt: "2026-12-01T00:00:00Z")
        manager = CollabSessionManager(configuration: cfg)
        manager.callbackQueue = callbacks
        manager.onLiveSegment = { [weak self] seg in self?.locked { $0._captions.append(seg) } }
        manager.onNeedLink = { [weak self] entry in self?.locked { $0._needLinks.append(entry.deviceId) } }
        manager.onPackageImported = { [weak self] id, _ in self?.locked { $0._imported.append(id) } }
        manager.onRoomEnded = { [weak self] _ in self?.stopRecording() }
    }

    var deviceId: String { identity.deviceId }
    var now: UInt64 { clockBase &+ world.elapsedNanos }
    var captions: [MeetingSegment] { locked { $0._captions } }
    var imported: [String] { locked { $0._imported } }

    func takeNeedLinks() -> [String] {
        locked { me in
            let out = me._needLinks
            me._needLinks = []
            return out
        }
    }

    private func locked<T>(_ body: (TestMac) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    func startSession(title: String = "Room test") throws {
        let created = try MeetingStore.createSession(title: title, captureMode: .singleMic, languageMode: .english, root: meetings)
        sessionId = created.id
        sessionDir = created.directory
        originNanos = now
        nextSample = 0
        local = []
        micFile = try PCM16WAVFile(creating: sessionDir.appendingPathComponent("mic/000000.wav"))
        manager.beginLocalSession(sessionId: sessionId, directory: sessionDir, originNanos: originNanos, startedAt: world.wall)
    }

    /// What `MeetingRecorder.drainOnce` does: source-zero, write to disk, then tap to the room.
    func feed(_ samples: [Float]) {
        fileLock.lock()
        defer { fileLock.unlock() }
        guard let micFile else { return }
        var s = samples
        gate?.apply(&s, now: uptime)
        try? micFile.append(floats: s)
        let ns = originNanos &+ UInt64(nextSample) &* CollabRoomConstants.nanosPerSample
        manager.ingestLocal(channel: .mic, samples: s, startSampleIndex: nextSample, monotonicNanos: ns)
        local.append(contentsOf: CollabPCMFrame.quantize(s))
        nextSample += Int64(s.count)
    }

    /// Virtual `systemUptime` for the source-zero gate.
    var uptime: TimeInterval { Double(world.elapsedNanos) / 1e9 }

    func stopRecording() {
        fileLock.lock()
        micFile?.close()
        micFile = nil
        fileLock.unlock()
        manager.endLocalSession()
    }

    func manifest() -> [MeetingManifestEvent] { MeetingStore.readManifest(in: sessionDir) }

    func peerChunks(of device: String) -> [MeetingChunkRecord] {
        manifest().compactMap {
            if case .peerChunk(let r) = $0, r.validatedPeerId == device { return r }
            return nil
        }
    }

    /// Reads `device`'s streamed PCM from `peers/<uuid>/` by capture sample index.
    func streamedSamples(of device: String) -> [Int64: Int16] {
        var out: [Int64: Int16] = [:]
        guard let dir = MeetingStore.peerDirectory(sessionDirectory: sessionDir, peerId: device) else { return out }
        for rec in peerChunks(of: device) where rec.channel == .mic {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(rec.filename)) else { continue }
            let body = data.dropFirst(PCM16WAVFile.headerSize)
            body.withUnsafeBytes { raw in
                for i in 0..<(body.count / 2) {
                    out[rec.startSampleIndex + Int64(i)] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                }
            }
        }
        return out
    }
}

final class CollabPhase3Tests: XCTestCase {
    private var tempRoot: URL!
    private var world: World!
    private var transports: [String: [InMemoryCollabTransport]] = [:]

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("yap-collab3-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        world = World()
        transports = [:]
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func makeMac(
        _ name: String, offset: Double, ring: Double = 120, packageBytesPerTick: Int = 1 << 20,
        identity: CollabIdentity = .generate()
    ) -> TestMac {
        TestMac(
            name, identity: identity, world: world, clockOffsetSeconds: offset, ringSeconds: ring,
            packageBytesPerTick: packageBytesPerTick, tempRoot: tempRoot)
    }

    /// Two identities ordered by device id (the lower id wins simultaneous-start ties).
    private func orderedIdentities() -> (low: CollabIdentity, high: CollabIdentity) {
        let a = CollabIdentity.generate()
        let b = CollabIdentity.generate()
        return a.deviceId < b.deviceId ? (a, b) : (b, a)
    }

    private func key(_ a: TestMac, _ b: TestMac) -> String { [a.deviceId, b.deviceId].sorted().joined(separator: "|") }

    /// A real Noise XX channel over `InMemoryCollabTransport`, hello-validated, attached to both engines.
    @discardableResult
    private func connect(_ a: TestMac, _ b: TestMac, tapA: Bool = false, bAcceptsJoins: Bool = true) async throws -> TapLink? {
        let (ta, tb) = InMemoryCollabTransport.makePair()
        async let ca = CollabSecureChannel.establish(role: .initiator, transport: ta, staticKey: a.identity.staticKey)
        async let cb = CollabSecureChannel.establish(role: .responder, transport: tb, staticKey: b.identity.staticKey)
        let (chA, chB) = try await (ca, cb)
        async let pa = chA.exchangeHello(identity: a.identity, displayName: a.name, intent: .joinRoom, appVersion: "test")
        async let pb = chB.exchangeHello(identity: b.identity, displayName: b.name, intent: .joinRoom, appVersion: "test")
        let (seenByA, seenByB) = try await (pa, pb)
        let linkA = CollabChannelRoomLink(channel: chA, remote: seenByA)
        let tap = tapA ? TapLink(linkA) : nil
        a.manager.attach(tap ?? linkA)
        b.manager.attach(CollabChannelRoomLink(channel: chB, remote: seenByB), canJoin: bAcceptsJoins)
        transports[key(a, b)] = [ta, tb]
        return tap
    }

    private func disconnect(_ a: TestMac, _ b: TestMac) {
        transports.removeValue(forKey: key(a, b))?.forEach { $0.close() }
    }

    /// Lets in-flight messages land without moving time.
    private func settle(_ macs: [TestMac], rounds: Int = 4) async {
        for _ in 0..<rounds {
            try? await Task.sleep(nanoseconds: 4_000_000)
            for m in macs { m.manager.tick() }
        }
    }

    /// Advances virtual time in 100 ms steps, feeding each recording Mac `audio(mac, start, count)`.
    private func run(
        _ macs: [TestMac], seconds: Double, step: Double = 0.1,
        audio: (TestMac, Int64, Int) -> [Float] = { _, _, n in Synth.noise(seed: 1, count: n, rms: 0.0005) },
        each: ((TestMac) -> Void)? = nil
    ) async {
        let steps = Int((seconds / step).rounded())
        let n = Int(step * Double(CollabRoomConstants.sampleRate))
        for _ in 0..<steps {
            for m in macs where m.recording {
                each?(m)
                m.feed(audio(m, m.nextSample, n))
            }
            world.advance(seconds: step)
            for m in macs { m.manager.tick() }
            try? await Task.sleep(nanoseconds: 1_500_000)
        }
        await settle(macs)
    }

    private func eventually(
        _ macs: [TestMac], timeout: Double = 6, _ what: String,
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
            for m in macs { m.manager.tick() }
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }

    private func linkRequested(_ macs: [TestMac]) async throws {
        for m in macs {
            for target in m.takeNeedLinks() {
                guard let other = macs.first(where: { $0.deviceId == target }), transports[key(m, other)] == nil else { continue }
                try await connect(m, other)
            }
        }
    }

    /// Host H, then S (standby, first joiner), then P; P also links to the standby.
    private func formRoom(_ h: TestMac, _ s: TestMac, _ p: TestMac) async throws {
        try await connect(s, h)
        await settle([h, s])
        s.manager.requestJoin(hostDeviceId: h.deviceId)
        await eventually([h, s], "S joins as standby") { s.manager.snapshot.phase == .standbyHost }
        try await connect(p, h)
        await settle([h, s, p])
        p.manager.requestJoin(hostDeviceId: h.deviceId)
        await eventually([h, s, p], "P joins") { p.manager.snapshot.phase == .peer }
        await settle([h, s, p])
        try await linkRequested([h, s, p])
        await eventually([h, s, p], "P links to the standby") { p.manager.isLinked(s.deviceId) }
        await settle([h, s, p], rounds: 8)
    }

    private func writeFakeFinal(host h: TestMac, members: [TestMac], audioBytes: Int = 300_000) throws -> Data {
        var speakers = [MeetingSpeaker]()
        for m in [h] + members {
            speakers.append(MeetingSpeaker(
                id: MeetingMultiMicFusion.speakerId(forDevice: m.deviceId), displayName: m.name, isYou: m === h,
                totalSpeakingSeconds: 3, turnCount: 1, wordCount: 4, deviceId: m.deviceId, participantId: m.deviceId))
        }
        speakers.append(MeetingSpeaker(id: "GUEST_1", displayName: "Dr. Secret", totalSpeakingSeconds: 2, turnCount: 1, wordCount: 3))
        let segments = speakers.enumerated().map { i, s in
            MeetingSegment(speakerId: s.id, speakerLabel: s.displayName, start: Double(i * 4), end: Double(i * 4 + 3), text: "Line from \(s.displayName)")
        }
        let doc = MeetingTranscriptDocument(
            id: h.sessionId, title: "Host's private title", createdAt: "2026-12-07T10:00:00Z", status: .completed,
            captureMode: .singleMic, speakers: speakers, segments: segments,
            metrics: MeetingQualityMetadata(durationSeconds: 20, wordCount: 20, speakerCount: speakers.count),
            speakerRenames: ["GUEST_1": "Dr. Secret"],
            collab: MeetingCollabInfo(
                roomId: CollabSessionState.load(in: h.sessionDir)?.roomId ?? "", hostDeviceId: h.deviceId, hostEpoch: 2,
                participants: ([h] + members).map { CollabParticipantInfo(deviceId: $0.deviceId, displayName: $0.name, role: .peer) },
                localDeviceId: h.deviceId, role: .host))
        try MeetingStore.saveTranscript(doc, in: h.sessionDir)
        MeetingStore.saveSpeakerEmbeddings(["GUEST_1": [0.1, 0.2, 0.3]], in: h.sessionDir)
        var rng = SeededRNG(state: 77)
        let audio = Data((0..<audioBytes).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
        try audio.write(to: h.sessionDir.appendingPathComponent("audio.m4a"))
        return audio
    }

    // MARK: 1. Three-Mac live room end to end

    func testThreeMacLiveRoomStreamsLosslessPCMSyncsClocksCaptionsAndDeliversFinalPackage() async throws {
        let h = makeMac("Host", offset: 0)
        let s = makeMac("Sam", offset: 3.7)
        let p = makeMac("Priya", offset: -12.3)
        for m in [h, s, p] { try m.startSession() }
        try await formRoom(h, s, p)

        // Signed roster, epoch per membership change, deterministic standby election.
        guard case .hosting(let roomId, let epoch) = h.manager.currentRole else { return XCTFail("host role") }
        XCTAssertEqual(epoch, 2, "two joins = two epoch bumps")
        XCTAssertEqual(s.manager.currentRole, .standbyHost(roomId: roomId, hostEpoch: 2, hostDeviceId: h.deviceId))
        XCTAssertEqual(p.manager.currentRole, .peer(roomId: roomId, hostEpoch: 2, hostDeviceId: h.deviceId))
        XCTAssertEqual(Set(p.manager.snapshot.participants.map(\.displayName)), ["Host", "Sam", "Priya"])

        // 7 s of audio: Host talks first, then Priya (louder) while Host goes quiet.
        let hostVoice = Synth.add(
            Synth.speech(seed: 11, duration: 7, f0: 120, level: 0.12, intervals: [(0.1, 3.0)]),
            Synth.noise(seed: 12, count: 7 * 16_000, rms: 0.0008))
        let priyaVoice = Synth.add(
            Synth.speech(seed: 21, duration: 7, f0: 210, level: 0.2, intervals: [(3.2, 6.9)]),
            Synth.noise(seed: 22, count: 7 * 16_000, rms: 0.0008))
        let samVoice = Synth.noise(seed: 31, count: 7 * 16_000, rms: 0.002)
        let starts = [h.deviceId: h.nextSample, s.deviceId: s.nextSample, p.deviceId: p.nextSample]
        await run([h, s, p], seconds: 7) { mac, start, n in
            let src = mac === h ? hostVoice : (mac === p ? priyaVoice : samVoice)
            let i = Int(start - starts[mac.deviceId]!)
            return Array(src[min(i, src.count)..<min(i + n, src.count)]) + [Float](repeating: 0, count: max(0, i + n - src.count))
        }

        // Cleanest active mic wins (after 1.5 s hysteresis) and is broadcast to every peer.
        await eventually([h, s, p], "Priya's mic becomes the active caption source") {
            h.manager.snapshot.activeMicDeviceId == p.deviceId && p.manager.snapshot.activeMicDeviceId == p.deviceId
        }
        let caption = h.manager.runCaptionPass { samples in
            XCTAssertGreaterThanOrEqual(samples.count, 16_000)
            return "Ship the room build on Friday"
        }
        XCTAssertEqual(caption?.speakerId, MeetingMultiMicFusion.speakerId(forDevice: p.deviceId))
        await eventually([h, s, p], "caption reaches both peers") {
            p.captions.contains { $0.text == "Ship the room build on Friday" } && s.captions.contains { $0.text == "Ship the room build on Friday" }
        }
        XCTAssertEqual(p.captions.last?.speakerLabel, "You (live)", "Priya sees her own caption as You")
        XCTAssertTrue(MeetingStore.readLiveSegments(in: p.sessionDir).contains { $0.text == "Ship the room build on Friday" })

        // End the room: writers flush, peers await the package.
        h.manager.endRoom()
        await eventually([h, s, p], "peers await the final package") {
            p.manager.snapshot.phase == .awaitingFinalPackage && s.manager.snapshot.phase == .awaitingFinalPackage
        }
        await settle([h, s, p])

        // Lossless PCM: the host's copy of Priya is bit-identical to Priya's own disk, from her join on.
        let streamed = h.streamedSamples(of: p.deviceId)
        let pChunks = h.peerChunks(of: p.deviceId)
        XCTAssertFalse(pChunks.isEmpty)
        let first = pChunks.map(\.startSampleIndex).min()!
        let last = pChunks.map { $0.startSampleIndex + $0.frameCount }.max()!
        XCTAssertGreaterThan(last - first, 6 * 16_000)
        var mismatches = 0
        for i in first..<last where streamed[i] != p.local[Int(i)] { mismatches += 1 }
        XCTAssertEqual(mismatches, 0, "PCM must be lossless (never AAC)")
        for rec in pChunks {
            XCTAssertTrue(rec.filename.hasSuffix(".wav"))
            XCTAssertNotNil(rec.trackEpoch)
            XCTAssertFalse(rec.anchors.isEmpty)
            XCTAssertTrue(rec.anchors.allSatisfy { $0.monotonicNanos != nil }, "peerChunk anchors carry monotonicNanos")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: MeetingStore.peerDirectory(sessionDirectory: h.sessionDir, peerId: p.deviceId)!.path))

        // Standby mirrors: it holds the host's own mic and Priya's.
        XCTAssertFalse(s.peerChunks(of: h.deviceId).isEmpty, "host mirrors its mic to the standby")
        XCTAssertFalse(s.peerChunks(of: p.deviceId).isEmpty, "peers stream to the standby too")
        let mirrored = s.streamedSamples(of: h.deviceId)
        XCTAssertTrue((0..<Int64(h.local.count)).allSatisfy { mirrored[$0] == h.local[Int($0)] }, "host mirror is complete and exact")

        // Clock anchors: t_host = t_peer + offset, in nanoseconds.
        let anchors = h.manifest().compactMap { ev -> MeetingClockSyncAnchor? in
            if case .clockSyncAnchor(let a) = ev, a.peerId == p.deviceId { return a }
            return nil
        }
        XCTAssertFalse(anchors.isEmpty)
        let expected = Int64(bitPattern: h.clockBase) - Int64(bitPattern: p.clockBase)
        for a in anchors {
            XCTAssertNotNil(a.peerMonotonicNanos)
            XCTAssertEqual(Double(a.offsetNanos ?? 0), Double(expected), accuracy: 1e6)
        }

        // Final package: SHA-256-verified transfer to both peers.
        let audio = try writeFakeFinal(host: h, members: [s, p])
        h.manager.publishFinalPackage(sessionId: h.sessionId)
        await eventually([h, s, p], timeout: 10, "both peers import the package") { p.imported.count == 1 && s.imported.count == 1 }
        for m in [s, p] {
            let got = try Data(contentsOf: m.sessionDir.appendingPathComponent("audio.m4a"))
            XCTAssertEqual(got.sha256Hex, audio.sha256Hex)
            let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: m.sessionDir))
            XCTAssertEqual(doc.id, m.sessionId)
            XCTAssertEqual(CollabSessionState.load(in: m.sessionDir)?.phase, .packageImported)
            XCTAssertTrue(CollabSessionState.blocksLocalFinalize(m.sessionDir))
        }
        await eventually([h, s, p], "host ledger clears once delivered") {
            h.manager.ledger.entry(roomId: roomId, kind: .hostPackage) == nil
        }
        XCTAssertNil(p.manager.ledger.entry(roomId: roomId, kind: .awaitingPackage))
        for m in [h, s, p] { m.manager.shutdown() }
    }

    // MARK: 2. Host disappears → standby takes over → old host returns and demotes

    func testStandbyFailoverBumpsEpochBackfillsAndStaleHostDemotes() async throws {
        let h = makeMac("Host", offset: 0)
        let s = makeMac("Sam", offset: 1.5)
        let p = makeMac("Priya", offset: -4)
        for m in [h, s, p] { try m.startSession() }
        try await formRoom(h, s, p)
        guard case .hosting(let roomId, 2) = h.manager.currentRole else { return XCTFail("host role") }
        await run([h, s, p], seconds: 2) { mac, start, n in Synth.noise(seed: UInt64(start) &+ UInt64(mac.name.count), count: n, rms: 0.01) }

        // The host's lid closes: every link drops, but it keeps recording locally.
        disconnect(h, s)
        disconnect(h, p)
        await settle([h, s, p])
        await run([h, s, p], seconds: 4) { mac, start, n in Synth.noise(seed: UInt64(start) &+ 7, count: n, rms: 0.01) }
        await eventually([s, p], "standby promotes after peers confirm") {
            if case .hosting(_, 3) = s.manager.currentRole { return true }
            return false
        }
        await eventually([s, p], "peer accepts the new signed roster") {
            p.manager.currentRole == .standbyHost(roomId: roomId, hostEpoch: 3, hostDeviceId: s.deviceId)
        }
        XCTAssertEqual(h.manager.currentRole, .hosting(roomId: roomId, hostEpoch: 2), "isolated old host still thinks it hosts")
        XCTAssertEqual(CollabSessionState.load(in: s.sessionDir)?.role, .host, "the new host will package the room")
        XCTAssertTrue(s.manifest().contains {
            if case .hostHandoff(let from, let to, 3, _) = $0 { return from == h.deviceId && to == s.deviceId }
            return false
        })

        // Old host keeps recording while away, then wakes and meets the room again.
        await run([h, s, p], seconds: 2) { mac, start, n in Synth.noise(seed: UInt64(start) &+ 9, count: n, rms: 0.01) }
        try await connect(h, s)
        await eventually([h, s, p], "stale host demotes and rejoins") {
            if case .peer(let r, 4, let host) = h.manager.currentRole { return r == roomId && host == s.deviceId }
            return false
        }
        let hostingCount = [h, s, p].filter { $0.manager.currentRole.isHosting }.count
        XCTAssertEqual(hostingCount, 1, "never split-brained")
        await settle([h, s, p])
        try await linkRequested([h, s, p])
        await run([h, s, p], seconds: 2)
        await settle([h, s, p], rounds: 8)
        s.manager.endRoom()
        await settle([h, s, p])
        let mirrored = s.streamedSamples(of: h.deviceId)
        let covered = (0..<Int64(h.local.count - CollabRoomConstants.frameSamples * 2)).allSatisfy { mirrored[$0] == h.local[Int($0)] }
        XCTAssertTrue(covered, "backfill since lastAckedSampleIndex fills the disconnected span exactly")

        // The new roster is signed by the new host and chains from the old epoch.
        let signed = try SignedCollabRoster.sign(
            CollabRoster(roomId: roomId, hostDeviceId: p.deviceId, hostEpoch: 9, issuedAt: "x", participants: [
                CollabRosterEntry(deviceId: p.deviceId, displayName: "Mallory", staticPublicKey: p.identity.staticPublicKey,
                                  signingPublicKey: p.identity.signingPublicKey, role: .host),
            ]), with: CollabIdentity.generate().signingKey)
        XCTAssertNil(CollabRoomRoster.accept(signed, current: nil, expectedRoomId: roomId), "forged signature rejected")
        for m in [h, s, p] { m.manager.shutdown() }
    }

    // MARK: 3. Mute and hold-to-talk dictation are zeros at the source

    func testMuteAndDictationAreZeroOnDiskAndOnTheWire() async throws {
        let h = makeMac("Host", offset: 0)
        let p = makeMac("Priya", offset: 2)
        for m in [h, p] { try m.startSession() }
        let tap = try await connect(p, h, tapA: true)
        await settle([h, p])
        p.manager.requestJoin(hostDeviceId: h.deviceId)
        await eventually([h, p], "joined") { p.manager.snapshot.isInLiveRoom }
        let gate = CollabSourceZeroGate()
        gate.setArmed(true)
        p.gate = gate
        let speech = Synth.speech(seed: 5, duration: 8, f0: 180, level: 0.2, intervals: [(0, 8)])
        let base = p.nextSample
        func voice(_ m: TestMac, _ start: Int64, _ n: Int) -> [Float] {
            guard m === p else { return Synth.noise(seed: UInt64(start), count: n, rms: 0.001) }
            let i = Int(start - base)
            return Array(speech[i..<min(speech.count, i + n)])
        }
        await run([h, p], seconds: 1.5, audio: voice)
        let muteStart = p.nextSample
        gate.setMuted(true, now: p.uptime)
        p.manager.setMuted(true)
        await run([h, p], seconds: 1.5, audio: voice)
        gate.setMuted(false, now: p.uptime)
        p.manager.setMuted(false)
        let muteEnd = p.nextSample
        await run([h, p], seconds: 1.5, audio: voice)
        let dictStart = p.nextSample
        gate.setDictating(true, now: p.uptime)
        p.manager.setDictationActive(true)
        await run([h, p], seconds: 1.5, audio: voice)
        gate.setDictating(false, now: p.uptime)
        p.manager.setDictationActive(false)
        let dictEnd = p.nextSample
        await run([h, p], seconds: 1, audio: voice)
        h.manager.endRoom()
        await eventually([h, p], "room ended") { p.manager.snapshot.phase == .awaitingFinalPackage }
        await settle([h, p])

        let zeroRanges = [muteStart..<muteEnd, dictStart..<dictEnd]
        // 1. This Mac's own disk.
        for r in zeroRanges { XCTAssertTrue(r.allSatisfy { p.local[Int($0)] == 0 }, "local disk is zero in \(r)") }
        XCTAssertTrue((muteEnd + 4_000..<dictStart).contains { p.local[Int($0)] != 0 }, "speech resumes after the hold")
        // 2. The wire.
        let frames = try XCTUnwrap(tap).sentFrames.filter { $0.channel == .mic }
        var checked = 0
        for f in frames {
            for (k, v) in f.samples.enumerated() {
                let i = f.startSampleIndex + Int64(k)
                if zeroRanges.contains(where: { $0.contains(i) }) {
                    XCTAssertEqual(v, 0)
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checked, Int(muteEnd - muteStart + dictEnd - dictStart))
        XCTAssertTrue(frames.contains { $0.flags.contains(.sourceZeroed) })
        // 3. The host's copy.
        let streamed = h.streamedSamples(of: p.deviceId)
        for r in zeroRanges { XCTAssertTrue(r.allSatisfy { streamed[$0] == 0 }, "host copy is zero in \(r)") }
        // 4. Manifest spans on both Macs.
        for (mac, label) in [(h, "host"), (p, "peer")] {
            let events = mac.manifest()
            XCTAssertTrue(events.contains { if case .peerMuteSpan(let d, let a, let b) = $0 { return d == p.deviceId && b > a } else { return false } }, label)
            XCTAssertTrue(events.contains { if case .dictationMutedSpan(let d, let sp) = $0 { return d == p.deviceId && sp.endSessionSeconds > sp.startSessionSeconds } else { return false } }, label)
        }
        // The layout excludes those spans from Priya's track at finalize.
        let layout = try XCTUnwrap(MeetingCollabSessionLayout.load(sessionDir: h.sessionDir))
        XCTAssertTrue(layout.exclusions.contains { $0.trackIds?.contains("mic:\(p.deviceId)") == true })
        XCTAssertTrue(layout.exclusions.contains { $0.trackIds == nil })
        for m in [h, p] { m.manager.shutdown() }
    }

    // MARK: 4. Simultaneous starts in one room merge without renaming anything

    func testSimultaneousStartSmartMergeBackfillsPreOriginAudio() async throws {
        let ids = orderedIdentities()
        // Ben started ~1 s before Ana, but within the 2 s tie window Ana's lower device id hosts.
        let ana = makeMac("Ana", offset: 0, identity: ids.low)
        let ben = makeMac("Ben", offset: 6.25, ring: 8, identity: ids.high)
        let room = Synth.speech(seed: 42, duration: 30, f0: 150, level: 0.15, intervals: [(0.2, 29.5)])
        let anaNoise = Synth.noise(seed: 43, count: 30 * 16_000, rms: 0.002)
        let benNoise = Synth.noise(seed: 44, count: 30 * 16_000, rms: 0.004)
        let benHears = Synth.add(Synth.delayed(room, by: 128), benNoise)  // 8 ms further from the talker
        let anaHears = Synth.add(room, anaNoise)
        var roomTime: [String: Int64] = [:]

        func audio(_ m: TestMac, _ start: Int64, _ n: Int) -> [Float] {
            let src = m === ana ? anaHears : benHears
            let i = Int(start + (roomTime[m.deviceId] ?? 0))
            return Array(src[min(i, src.count)..<min(i + n, src.count)])
        }
        try ben.startSession(title: "Ben's standup")
        roomTime[ben.deviceId] = 0
        await run([ana, ben], seconds: 1, audio: audio)
        try ana.startSession(title: "Ana's standup")
        roomTime[ana.deviceId] = 16_000
        let benDir = ben.sessionDir!
        let anaDir = ana.sessionDir!
        await run([ana, ben], seconds: 18, audio: audio)

        // They find each other (Trusted Macs auto-probe in the app; here we just link them).
        try await connect(ben, ana)
        await eventually([ana, ben], timeout: 10, "same-room check proposes a merge on both Macs") {
            ana.manager.snapshot.mergeSuggestion != nil && ben.manager.snapshot.mergeSuggestion != nil
        }
        let suggestion = try XCTUnwrap(ana.manager.snapshot.mergeSuggestion)
        XCTAssertTrue(suggestion.localWillHost)
        XCTAssertEqual(ben.manager.snapshot.mergeSuggestion?.otherName, "Ana")
        XCTAssertFalse(ben.manager.snapshot.mergeSuggestion!.localWillHost)

        // Two-sided consent.
        ana.manager.respondToMerge(accept: true)
        await settle([ana, ben])
        XCTAssertEqual(ana.manager.snapshot.phase, .idle, "one side alone never merges")
        ben.manager.respondToMerge(accept: true)
        await eventually([ana, ben], "merged room forms") {
            ana.manager.snapshot.phase == .hosting && ben.manager.snapshot.isInLiveRoom
        }
        XCTAssertEqual(ana.manager.snapshot.roomId, suggestion.roomId)
        XCTAssertEqual(ben.manager.snapshot.roomId, suggestion.roomId)

        // Backfill of everything Ben recorded before the merge (older than his 5 s ring → from disk).
        await run([ana, ben], seconds: 3, audio: audio)
        await settle([ana, ben], rounds: 8)
        ana.manager.endRoom()
        await settle([ana, ben])
        XCTAssertGreaterThanOrEqual(
            ana.streamedSamples(of: ben.deviceId).count, ben.local.count - 2 * CollabRoomConstants.frameSamples,
            "Ben's earlier audio is backfilled from sample 0")
        let chunks = ana.peerChunks(of: ben.deviceId).sorted { $0.startSampleIndex < $1.startSampleIndex }
        XCTAssertEqual(chunks.first?.startSampleIndex, 0)
        let firstAnchor = try XCTUnwrap(chunks.first?.anchors.first)
        XCTAssertNotNil(firstAnchor.monotonicNanos)
        XCTAssertEqual(firstAnchor.sessionSeconds, -1.0, accuracy: 0.01, "pre-origin audio keeps its negative time")
        let streamed = ana.streamedSamples(of: ben.deviceId)
        XCTAssertTrue((0..<Int64(16_000 * 10)).allSatisfy { streamed[$0] == ben.local[Int($0)] }, "disk backfill is exact")

        // Never renamed: both folders keep their ids; the shared room lives in the manifest.
        XCTAssertTrue(FileManager.default.fileExists(atPath: anaDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: benDir.path))
        let benInfo = ben.manifest().compactMap { ev -> MeetingCollabInfo? in
            if case .collabStarted(let i) = ev { return i }
            return nil
        }
        XCTAssertTrue(benInfo.allSatisfy { $0.roomId == suggestion.roomId })
        let offset = try XCTUnwrap(benInfo.compactMap(\.roomOffsetSeconds).last)
        XCTAssertEqual(offset, -1.0, accuracy: 0.01, "Ben's second 0 is room second −1")
        XCTAssertEqual(CollabSessionState.load(in: benDir)?.roomId, suggestion.roomId)

        // Unrelated rooms never match.
        let other = Synth.add(
            Synth.speech(seed: 99, duration: 16, f0: 230, level: 0.15, intervals: [(0.2, 15.5)]),
            Synth.noise(seed: 98, count: 16 * 16_000, rms: 0.003))
        let unrelated = CollabRoomProbe.compare(
            reference: CollabRoomProbe.envelope(Array(anaHears.prefix(16 * 16_000))),
            other: CollabRoomProbe.envelope(other), otherStartOffsetSeconds: 0)
        XCTAssertFalse(unrelated.isSameRoom)
        for m in [ana, ben] { m.manager.shutdown() }
    }

    // MARK: 5. Package import keeps everything personal on the peer

    func testFinalPackageImportResolvesYouForPeerAndKeepsLocalNotesTitleMomentsAndRenames() async throws {
        let h = makeMac("Host", offset: 0)
        let p = makeMac("Priya", offset: -3)
        for m in [h, p] { try m.startSession() }
        try await connect(p, h)
        await settle([h, p])
        p.manager.requestJoin(hostDeviceId: h.deviceId)
        await eventually([h, p], "joined") { p.manager.snapshot.isInLiveRoom }
        await run([h, p], seconds: 1)

        // Priya's private, local-only things.
        let notes = "- [00:12] my private note\n"
        MeetingStore.saveNotes(notes, in: p.sessionDir)
        MeetingStore.saveTitleOverride("Priya's 1:1 notes", in: p.sessionDir)
        let momentsJSON = Data(#"[{"id":"m1","timestampSeconds":12}]"#.utf8)
        try momentsJSON.write(to: p.sessionDir.appendingPathComponent("moments.json"))
        let hostSpeaker = MeetingMultiMicFusion.speakerId(forDevice: h.deviceId)
        try MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: hostSpeaker, displayName: "Boss"), in: p.sessionDir)

        h.manager.endRoom()
        await eventually([h, p], "awaiting") { p.manager.snapshot.phase == .awaitingFinalPackage }
        _ = try writeFakeFinal(host: h, members: [p])
        h.manager.publishFinalPackage(sessionId: h.sessionId)
        await eventually([h, p], timeout: 10, "imported") { p.imported.count == 1 }

        let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: p.sessionDir))
        let you = doc.speakers.filter(\.isYou)
        XCTAssertEqual(you.map(\.deviceId), [p.deviceId], "isYou is Priya on Priya's Mac, never the host")
        XCTAssertEqual(doc.collab?.localDeviceId, p.deviceId)
        XCTAssertEqual(doc.title, "Priya's 1:1 notes", "local title wins; the host's title never arrives")
        XCTAssertEqual(doc.speakers.first { $0.id == hostSpeaker }?.displayName, "Boss", "local rename preserved")
        XCTAssertEqual(doc.speakerRenames[hostSpeaker], "Boss")
        XCTAssertNil(doc.speakerRenames["GUEST_1"], "host-local renames never leave the host")
        XCTAssertFalse(doc.speakers.contains { $0.displayName == "Dr. Secret" })
        XCTAssertFalse(doc.segments.contains { $0.speakerLabel == "Dr. Secret" })
        XCTAssertEqual(MeetingStore.loadNotes(in: p.sessionDir), notes)
        XCTAssertEqual(MeetingStore.loadTitleOverride(in: p.sessionDir), "Priya's 1:1 notes")
        XCTAssertEqual(try Data(contentsOf: p.sessionDir.appendingPathComponent("moments.json")), momentsJSON)
        XCTAssertFalse(MeetingStore.recoverInterruptedSessions(root: p.meetings).contains { $0.lastPathComponent == p.sessionId })

        // A tampered package is refused (checksum), leaving the session untouched.
        let staging = try XCTUnwrap(CollabFinalPackage.stagingDirectory(root: p.storage, packageId: String(repeating: "a", count: 64)))
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: staging.appendingPathComponent("transcript.json.part"))
        try Data("{}".utf8).write(to: staging.appendingPathComponent("embeddings.json.part"))
        try Data([1, 2, 3]).write(to: staging.appendingPathComponent("audio.m4a.part"))
        let forged = FinalPackageOffer(
            packageId: String(repeating: "a", count: 64), roomId: "r", hostDeviceId: h.deviceId, hostEpoch: 1,
            files: CollabFinalPackage.fileNames.map { FinalPackageFile(name: $0, size: 3, sha256: String(repeating: "0", count: 64)) })
        XCTAssertThrowsError(try CollabFinalPackage.importPackage(offer: forged, stagingDir: staging, into: p.sessionDir, localDeviceId: p.deviceId))
        XCTAssertEqual(MeetingStore.loadTranscript(in: p.sessionDir)?.title, "Priya's 1:1 notes")
        for m in [h, p] { m.manager.shutdown() }
    }

    // MARK: 6. Seven-day auto catch-up

    func testCatchUpDeliversWithinSevenDaysResumesTransfersAndPrunesExpiredEntries() async throws {
        let h = makeMac("Host", offset: 0, packageBytesPerTick: 100_000)
        let p = makeMac("Priya", offset: 8)
        for m in [h, p] { try m.startSession() }
        try await connect(p, h)
        await settle([h, p])
        p.manager.requestJoin(hostDeviceId: h.deviceId)
        await eventually([h, p], "joined") { p.manager.snapshot.isInLiveRoom }
        await run([h, p], seconds: 1.5)
        guard case .hosting(let roomId, _) = h.manager.currentRole else { return XCTFail("host") }

        // Priya leaves early and walks away.
        p.manager.leaveRoom(reason: "left")
        p.stopRecording()
        await eventually([h, p], "Priya awaits the package") { p.manager.ledger.entry(roomId: roomId, kind: .awaitingPackage) != nil }
        disconnect(p, h)
        await run([h], seconds: 1)

        // The host finishes the room later; Priya isn't around.
        h.manager.endRoom()
        let audio = try writeFakeFinal(host: h, members: [p], audioBytes: 900_000)
        h.manager.publishFinalPackage(sessionId: h.sessionId)
        await eventually([h], "host keeps a catch-up entry") { h.manager.ledger.entry(roomId: roomId, kind: .hostPackage) != nil }
        XCTAssertNil(MeetingStore.loadTranscript(in: p.sessionDir).flatMap { $0.collab })

        // Three days later they meet again; the transfer is interrupted once and resumes.
        world.advanceWall(days: 3)
        try await connect(p, h)
        await eventually([h, p], "transfer starts") {
            let staged = try? FileManager.default.contentsOfDirectory(atPath: p.storage.appendingPathComponent("incoming").path)
            return !(staged ?? []).isEmpty || p.imported.count == 1
        }
        XCTAssertTrue(p.imported.isEmpty, "100 KB per tick: the 900 KB package is still in flight")
        let partial = try FileManager.default.contentsOfDirectory(
            at: p.storage.appendingPathComponent("incoming"), includingPropertiesForKeys: nil)
        disconnect(p, h)
        await settle([h, p])
        let stagedBefore = partial.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? [] }
            .reduce(0) { $0 + (((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0) }
        XCTAssertGreaterThan(stagedBefore, 0)
        try await connect(p, h)
        await eventually([h, p], timeout: 10, "Priya's partial session upgrades silently") { p.imported.count == 1 }
        XCTAssertEqual(try Data(contentsOf: p.sessionDir.appendingPathComponent("audio.m4a")).sha256Hex, audio.sha256Hex)
        XCTAssertEqual(MeetingStore.loadTranscript(in: p.sessionDir)?.collab?.localDeviceId, p.deviceId)
        await eventually([h, p], "both ledgers clear") {
            h.manager.ledger.entry(roomId: roomId, kind: .hostPackage) == nil
                && p.manager.ledger.entry(roomId: roomId, kind: .awaitingPackage) == nil
        }

        // Entries older than 7 days are pruned (on load and on every write).
        let dir = tempRoot.appendingPathComponent("ledger", isDirectory: true)
        let now = world.wall
        let ledger = CollabCatchUpLedger(directory: dir, now: { now })
        ledger.upsert(CollabCatchUpEntry(
            roomId: "old", kind: .awaitingPackage, sessionId: "s1", counterparts: [h.deviceId: "00"],
            createdAt: now.addingTimeInterval(-8 * 86_400)))
        ledger.upsert(CollabCatchUpEntry(
            roomId: "fresh", kind: .awaitingPackage, sessionId: "s2", counterparts: [h.deviceId: "00"],
            createdAt: now.addingTimeInterval(-6 * 86_400)))
        XCTAssertEqual(ledger.all.map(\.roomId), ["fresh"])
        let later = now.addingTimeInterval(2 * 86_400)
        XCTAssertEqual(CollabCatchUpLedger(directory: dir, now: { later }).all.count, 0, "expires after 7 days")
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("catchup.json").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        for m in [h, p] { m.manager.shutdown() }
    }

    // MARK: Background links never join a room by themselves

    func testBackgroundLinkCannotJoinWithoutApproval() async throws {
        let h = makeMac("Host", offset: 0)
        let p = makeMac("Priya", offset: 1)
        for m in [h, p] { try m.startSession() }
        try await connect(p, h, bAcceptsJoins: false)
        await settle([h, p])
        p.manager.requestJoin(hostDeviceId: h.deviceId)
        await settle([h, p], rounds: 8)
        XCTAssertEqual(h.manager.currentRole, .idle, "a catch-up / probe link is not an invitation")
        XCTAssertFalse(p.manager.snapshot.isInLiveRoom)
        for m in [h, p] { m.manager.shutdown() }
    }

    // MARK: Wire + DSP units

    func testPCMAndTelemetryFramesRoundTripExactly() throws {
        let id = UUID().uuidString.lowercased()
        let frame = CollabPCMFrame(
            deviceId: id, channel: .sys, flags: [.backfill], trackEpoch: 7, startSampleIndex: -16_000,
            monotonicNanos: 123_456_789_012, samples: [0, 1, -1, .max, .min, 1234])
        XCTAssertEqual(CollabPCMFrame.decode(try XCTUnwrap(frame.encoded())), frame)
        XCTAssertNil(CollabPCMFrame.decode(Data(try XCTUnwrap(frame.encoded()).dropLast())))
        let t = AudioLevelTelemetry(
            deviceId: id, rmsDB: -23.5, snrDB: 18, noiseFloorDB: -52, isMuted: false, isNoisy: true,
            isVoiceActive: true, monotonicNanos: 42)
        XCTAssertEqual(t.encoded()?.count, AudioLevelTelemetry.byteCount)
        XCTAssertEqual(AudioLevelTelemetry.decode(try XCTUnwrap(t.encoded())), t)
        XCTAssertEqual(CollabPCMFrame.quantize([0.5, -2, 2]), [16_384, -32_767, 32_767])
    }

    func testActiveMicSelectorWaitsOutHysteresisAndDropsMutedMics() {
        func t(_ id: String, snr: Float, muted: Bool = false) -> AudioLevelTelemetry {
            AudioLevelTelemetry(deviceId: id, rmsDB: -20, snrDB: snr, noiseFloorDB: -50, isMuted: muted, isNoisy: false, isVoiceActive: snr >= 8, monotonicNanos: 0)
        }
        var sel = CollabActiveMicSelector()
        let s: UInt64 = 1_000_000_000
        XCTAssertEqual(sel.update(["a": (t("a", snr: 20), 0)], now: 0), "a")
        XCTAssertEqual(sel.update(["a": (t("a", snr: 12, muted: false), s), "b": (t("b", snr: 30), s)], now: s), "a")
        XCTAssertEqual(sel.update(["a": (t("a", snr: 12), 2 * s), "b": (t("b", snr: 30), 2 * s)], now: 2 * s), "a", "1.0 s in")
        XCTAssertEqual(sel.update(["a": (t("a", snr: 12), 5 * s / 2), "b": (t("b", snr: 30), 5 * s / 2)], now: 5 * s / 2), "b", "1.5 s in")
        XCTAssertEqual(sel.update(["a": (t("a", snr: 30), 3 * s), "b": (t("b", snr: 30, muted: true), 3 * s)], now: 3 * s), "a", "muted loses at once")
    }

    /// Regression test: real `CLOCK_UPTIME_RAW` advances on every call; a host that called `now()`
    /// twice while replying to a ping dropped 100% of clock-sync samples on real Macs.
    func testClockSyncWorksWithAdvancingHardwareClock() async throws {
        world.perReadTickNanos = 1_500
        let h = makeMac("Host", offset: 0)
        let p = makeMac("Peer", offset: 4.2)
        try h.startSession()
        try p.startSession()
        try await connect(p, h)
        p.manager.requestJoin(hostDeviceId: h.deviceId)
        await eventually([h, p], "clockSyncAnchor written even when every clock read advances") {
            MeetingStore.readManifest(in: h.sessionDir).contains {
                if case .clockSyncAnchor(let a) = $0 { return a.peerId == p.deviceId }
                return false
            }
        }
    }
}
