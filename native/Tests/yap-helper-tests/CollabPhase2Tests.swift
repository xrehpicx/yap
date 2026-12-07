import AVFoundation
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

    /// Syllabic harmonic "speech": random-length Hann-windowed voiced bursts inside `intervals`.
    static func speech(
        seed: UInt64, duration: Double, f0: Double, level: Float = 0.12,
        intervals: [(Double, Double)]? = nil, pauses: Bool = false
    ) -> [Float] {
        var rng = SeededRNG(state: seed)
        let n = Int(duration * Double(sr))
        var out = [Float](repeating: 0, count: n)
        for (start, end) in intervals ?? [(0.05, duration)] {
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
                    for k in 1...harmonics {
                        v += sin(2 * .pi * Double(k) * f * tt + phase * Double(k)) / Double(k)
                    }
                    out[i] += Float(amp * env * v * 0.5)
                }
                var gap = 0.04 + 0.18 * rng.uniform()
                if pauses && rng.uniform() < 0.15 { gap += 0.3 + 0.5 * rng.uniform() }
                t += syl + gap
            }
        }
        return out
    }

    static func noise(seed: UInt64, count: Int, rms: Float) -> [Float] {
        var rng = SeededRNG(state: seed)
        return (0..<count).map { _ in Float(rng.gaussian()) * rms }
    }

    static func fan(seed: UInt64, count: Int, rms: Float) -> [Float] {
        let hiss = noise(seed: seed, count: count, rms: rms)
        return (0..<count).map { i in hiss[i] + 0.05 * sinf(2 * .pi * 120 * Float(i) / Float(sr)) }
    }

    static func delayed(_ x: [Float], by samples: Int, gain: Float = 1) -> [Float] {
        var out = [Float](repeating: 0, count: x.count)
        for i in max(0, samples)..<x.count where i - samples < x.count { out[i] = x[i - samples] * gain }
        return out
    }

    static func add(_ parts: [Float]...) -> [Float] {
        let n = parts.map(\.count).max() ?? 0
        var out = [Float](repeating: 0, count: n)
        for p in parts { for i in 0..<p.count { out[i] += p[i] } }
        return out
    }

    /// True for 20 ms frames where `x` carries real energy (ground-truth voicing).
    static func voicedFrames(_ x: [Float], threshold: Float = 0.02) -> [Bool] {
        CollabVoiceBand.frameRMS(x, hop: 320, window: 320).map { $0 >= threshold }
    }
}

// MARK: - Mock providers

private struct ScriptedASR: MeetingASRProvider {
    /// trackId → absolute-time words.
    let script: [String: [MeetingWord]]

    func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
        let dur = Double(request.audio.count) / 16_000
        return (script[request.trackId] ?? []).compactMap { w in
            let mid = 0.5 * (w.start + w.end)
            guard mid >= request.startSeconds, mid < request.startSeconds + dur else { return nil }
            var c = w
            c.start -= request.startSeconds
            c.end -= request.startSeconds
            return c
        }
    }
}

private struct RuleEmbedder: MeetingEmbeddingProvider {
    struct Rule: Sendable {
        var trackId: String
        var start: Double
        var end: Double
        var vector: [Float]
    }

    let rules: [Rule]
    let fallback: [Float]

    func embedding(for request: MeetingEmbeddingRequest) async throws -> [Float]? {
        for r in rules where r.trackId == request.trackId && request.startSeconds < r.end && request.endSeconds > r.start {
            return r.vector
        }
        return fallback
    }
}

private func words(_ text: String, start: Double, step: Double = 0.3, speaker: String = "X") -> [MeetingWord] {
    text.split(separator: " ").enumerated().map { i, t in
        MeetingWord(text: String(t), start: start + Double(i) * step, end: start + Double(i) * step + step * 0.9, speakerId: speaker)
    }
}

final class CollabPhase2Tests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yap-collab2-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func fraction(_ mask: [Bool], where truth: [Bool], in range: Range<Int>) -> Double {
        var hit = 0
        var total = 0
        for f in range where f < mask.count && f < truth.count && truth[f] {
            total += 1
            if mask[f] { hit += 1 }
        }
        return total > 0 ? Double(hit) / Double(total) : 0
    }

    private func frames(_ a: Double, _ b: Double) -> Range<Int> { Int(a / 0.02)..<Int(b / 0.02) }

    // MARK: 1. Clock sync direction & drift

    func testClockOffsetSignConventionHostEqualsPeerPlusOffset() {
        // Host clock = peer clock + 5 s, symmetric 1 ms legs, 0.2 ms host turnaround.
        let t1: UInt64 = 1_000_000_000
        let t2 = t1 + 1_000_000 + 5_000_000_000
        let t3 = t2 + 200_000
        let t4 = t3 - 5_000_000_000 + 1_000_000
        let sample = CollabClockSample(t1: t1, t2: t2, t3: t3, t4: t4)
        XCTAssertEqual(sample.offsetNanoseconds, 5_000_000_000, "t_host = t_peer + offset")
        XCTAssertEqual(sample.roundTripNanoseconds, 2_000_000)
        XCTAssertEqual(Int64(bitPattern: sample.hostMidpointNanoseconds &- sample.peerMidpointNanoseconds), 5_000_000_000)

        // Host clock *behind* the peer: offset must be negative, never wrapped.
        let p1: UInt64 = 9_000_000_000_000
        let h2 = p1 - 7_000_000_000_000 + 2_000_000
        let pong = CollabClockPong(sequence: 1, t0: p1, t1: h2, t2: h2 + 100_000)
        let back = CollabClockSample(pong: pong, receivedAtPeerNanos: p1 + 4_100_000)
        XCTAssertEqual(back.offsetNanoseconds, -7_000_000_000_000)
        XCTAssertEqual(back.roundTripNanoseconds, 4_000_000)

        // Wire anchors stay byte-compatible for solo meetings (nanos omitted when nil).
        let json = String(decoding: try! JSONEncoder().encode(MeetingTimeAnchor(sampleIndex: 1, hostTime: 2, sessionSeconds: 3)), as: UTF8.self)
        XCTAssertFalse(json.contains("monotonicNanos"))
    }

    func testMinRTTEstimatorRejectsAsymmetricOutliers() {
        var rng = SeededRNG(state: 7)
        var est = CollabClockEstimator()
        let offset: Int64 = 123_456_789
        for k in 0..<32 {
            let t1 = UInt64(10_000_000_000 + k * 50_000_000)
            var up = 600_000 + Int64(rng.uniform() * 400_000)
            let down = 600_000 + Int64(rng.uniform() * 400_000)
            if k % 3 == 0 { up += 30_000_000 } // bursty Wi-Fi uplink
            let t2 = UInt64(Int64(t1) + up + offset)
            let t3 = t2 + 100_000
            let t4 = UInt64(Int64(t3) - offset + down)
            est.add(CollabClockSample(t1: t1, t2: t2, t3: t3, t4: t4))
        }
        let e = est.estimate()
        XCTAssertNotNil(e)
        XCTAssertLessThan(abs(e!.offsetNanoseconds - offset), 300_000, "min-RTT filter keeps error under 0.3 ms")
        var tooFew = CollabClockEstimator()
        for _ in 0..<15 { tooFew.add(CollabClockSample(t1: 1, t2: 2, t3: 3, t4: 4)) }
        XCTAssertNil(tooFew.estimate(), "needs ≥ 16 samples")
    }

    func testEightyPPMSkewRecoveredByPerEpochOLS() {
        let skew = 80e-6
        let audioSkew = 25e-6
        let P0: UInt64 = 7_000_000_000_000
        let H0: UInt64 = 3_000_000_000_000
        func peerNs(_ s: Double) -> UInt64 { UInt64(Int64(P0) + Int64((s * 1e9 * (1 + skew)).rounded())) }
        func hostNs(_ s: Double) -> UInt64 { UInt64(Int64(H0) + Int64((s * 1e9).rounded())) }
        let peerId = UUID().uuidString.lowercased()
        var rng = SeededRNG(state: 99)

        // Ping-pong every 60 ms for 70 s → one anchor per 16 exchanges.
        var est = CollabClockEstimator()
        var anchors: [MeetingClockSyncAnchor] = []
        var s = -5.0
        while s < 66 {
            var up = 0.0005 + 0.003 * rng.uniform()
            var down = 0.0005 + 0.003 * rng.uniform()
            if rng.uniform() < 0.25 { up += 0.005 + 0.035 * rng.uniform() }
            if rng.uniform() < 0.25 { down += 0.005 + 0.035 * rng.uniform() }
            est.add(CollabClockSample(
                t1: peerNs(s), t2: hostNs(s + up), t3: hostNs(s + up + 0.0001), t4: peerNs(s + up + 0.0001 + down)))
            if est.samples.count >= CollabClockEstimator.minimumSamples {
                if let a = est.makeAnchor(peerId: peerId, hostSessionSeconds: { Double(Int64(bitPattern: $0 &- H0)) / 1e9 }) {
                    anchors.append(a)
                }
                est.reset()
            }
            s += 0.06
        }
        XCTAssertGreaterThan(anchors.count, 50)
        XCTAssertTrue(anchors.allSatisfy { $0.offsetSeconds < 0 }, "peer clock is ahead → host = peer + negative offset")

        // Peer starts capturing 3 s *before* the host's session origin; its audio crystal adds 25 ppm.
        let start = -3.0
        let pStart = peerNs(start)
        func captureNs(_ i: Int64) -> UInt64 { pStart + UInt64((Double(i) / 16_000 * 1e9 * (1 + audioSkew)).rounded()) }
        var chunks: [MeetingChunkRecord] = []
        for c in 0..<60 {
            let first = Int64(c * 16_000)
            let anchorsInChunk = (0..<4).map { k -> MeetingTimeAnchor in
                let idx = first + Int64(k * 4_000)
                let jitter = Int64((rng.uniform() - 0.5) * 600_000)
                return MeetingTimeAnchor(sampleIndex: idx, hostTime: 0, sessionSeconds: 0,
                                         monotonicNanos: UInt64(Int64(captureNs(idx)) + jitter))
            }
            chunks.append(MeetingChunkRecord(
                channel: .mic, index: c, filename: String(format: "%06d.wav", c), startSampleIndex: first,
                frameCount: 16_000, sampleRate: 16_000, anchors: anchorsInChunk, peerId: peerId))
        }
        let timeline = CollabEpochTimeline.build(deviceId: peerId, channel: .mic, chunks: chunks, clockAnchors: anchors)
        XCTAssertEqual(timeline.epochs.count, 1)
        let epoch = timeline.epochs[0]
        XCTAssertTrue(epoch.usedClockSync)
        var maxErr = 0.0
        var naiveErr = 0.0
        for i in stride(from: Int64(0), to: 960_000, by: 8_000) {
            let truth = Double(Int64(bitPattern: captureNs(i) &- P0)) / 1e9 / (1 + skew)
            maxErr = max(maxErr, abs(epoch.sessionSeconds(forSampleIndex: i) - truth))
            naiveErr = max(naiveErr, abs(epoch.sessionSeconds(forSampleIndex: 0) + Double(i) / 16_000 - truth))
        }
        XCTAssertLessThan(maxErr, 0.002, "per-epoch OLS alignment error \(maxErr * 1000) ms")
        XCTAssertGreaterThan(naiveErr, 0.002, "a constant offset would drift \(naiveErr * 1000) ms")
        XCTAssertLessThan(epoch.startSessionSeconds, -2.9, "pre-origin audio keeps its negative session time")
        let range = epoch.masterSampleRange(gridOriginSeconds: -3.0)
        XCTAssertLessThan(abs(range.lowerBound), 40)

        // A reconnect (sample counter resets) starts a new epoch with its own fit.
        var reconnect = chunks.prefix(10).map { $0 }
        for c in 0..<5 {
            let first = Int64(c * 16_000)
            let base = captureNs(Int64(30 * 16_000))
            reconnect.append(MeetingChunkRecord(
                channel: .mic, index: 100 + c, filename: String(format: "%06d.wav", 100 + c), startSampleIndex: first,
                frameCount: 16_000, sampleRate: 16_000,
                anchors: [MeetingTimeAnchor(sampleIndex: first, hostTime: 0, sessionSeconds: 0,
                                            monotonicNanos: base + UInt64(first) * 62_500)],
                peerId: peerId))
        }
        let split = CollabEpochTimeline.build(deviceId: peerId, channel: .mic, chunks: reconnect, clockAnchors: anchors)
        XCTAssertEqual(split.epochs.count, 2)
        XCTAssertEqual(split.epochs[1].startSessionSeconds, 27.0, accuracy: 0.01)
    }

    // MARK: 2. Acoustic room check

    func testAcousticRoomCheckRecoversLagAndRejectsUnrelatedAudio() {
        let n = 20 * 16_000
        let s = Synth.speech(seed: 1, duration: 20, f0: 140, pauses: true)
        let host = Synth.add(s, Synth.noise(seed: 2, count: n, rms: 0.003))
        let peer = Synth.add(Synth.delayed(s, by: 192, gain: 0.6), Synth.noise(seed: 3, count: n, rms: 0.003))
        let same = CollabAcousticRoomCheck.check(host: host, peer: peer)
        XCTAssertTrue(same.isSameRoom)
        XCTAssertEqual(same.lagSeconds ?? 0, 0.012, accuracy: 0.002, "12 ms lag recovered")

        let other = Synth.add(Synth.speech(seed: 77, duration: 20, f0: 210, pauses: true), Synth.noise(seed: 4, count: n, rms: 0.003))
        XCTAssertFalse(CollabAcousticRoomCheck.check(host: host, peer: other).isSameRoom, "unrelated speech is not the same room")

        let floorA = Synth.fan(seed: 5, count: n, rms: 0.01)
        let floorB = Synth.fan(seed: 6, count: n, rms: 0.01)
        let floors = CollabAcousticRoomCheck.check(host: floorA, peer: floorB)
        XCTAssertFalse(floors.isSameRoom, "two stationary noise floors never match")
        XCTAssertEqual(floors.speechWindows, 0)

        // Constant device latency (e.g. Bluetooth) in either direction.
        let late = Synth.add(Synth.delayed(s, by: 1_280, gain: 0.5), Synth.noise(seed: 8, count: n, rms: 0.003))
        let lag = CollabAcousticRoomCheck.estimateDeviceLag(reference: host, other: late)
        XCTAssertEqual(lag?.lagSeconds ?? 0, 0.080, accuracy: 0.003)
        let early = Synth.add(Synth.delayed(host, by: 480), Synth.noise(seed: 9, count: n, rms: 0.003))
        let lead = CollabAcousticRoomCheck.estimateDeviceLag(reference: early, other: host)
        XCTAssertEqual(lead?.lagSeconds ?? 0, -0.030, accuracy: 0.003)
    }

    // MARK: 3. Noisy vs clean mic

    func testSNRGateSelectsCleanMicOverFanNoise() {
        let n = 12 * 16_000
        let s = Synth.speech(seed: 10, duration: 12, f0: 130, intervals: [(1, 11)])
        let micA = Synth.add(s, Synth.fan(seed: 11, count: n, rms: 0.15))
        let micB = Synth.add(s, Synth.noise(seed: 12, count: n, rms: 0.002))
        let tracks = [
            MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "dev-a", samples: micA),
            MeetingFusionTrack.inMemory(id: "B", kind: .room, ownerDeviceId: "dev-b", samples: micB),
        ]
        let grid = MeetingMultiMicFusion.makeGrid(tracks: tracks)!
        let a = MeetingMultiMicFusion.analyze(room: tracks, system: [], grid: grid)
        let truth = Synth.voicedFrames(s)
        var winB = 0
        var winA = 0
        for f in 0..<a.frameCount where truth[f] {
            if a.winner[f] == 1 { winB += 1 } else if a.winner[f] == 0 { winA += 1 }
        }
        XCTAssertGreaterThan(winB, 200)
        XCTAssertGreaterThan(Double(winB) / Double(winA + winB), 0.95, "clean mic B wins")
        XCTAssertTrue(a.room[0].regions.isEmpty, "fan-noise mic owns no speech")
        XCTAssertGreaterThan(a.room[1].meanSNR, a.room[0].meanSNR)
    }

    // MARK: 4. Simultaneous double-talk

    func testDoubleTalkPreservesBothSpeakersAndFlagsOverlap() async throws {
        let n = 12 * 16_000
        let s1 = Synth.speech(seed: 21, duration: 12, f0: 120, intervals: [(0.3, 3.8), (8.0, 11.8)])
        let s2 = Synth.speech(seed: 22, duration: 12, f0: 215, intervals: [(4.2, 7.7), (8.0, 11.8)])
        let micA = Synth.add(s1, Synth.delayed(s2, by: 80, gain: 0.25), Synth.noise(seed: 23, count: n, rms: 0.002))
        let micB = Synth.add(s2, Synth.delayed(s1, by: 80, gain: 0.25), Synth.noise(seed: 24, count: n, rms: 0.002))
        let tracks = [
            MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "dev-a", samples: micA),
            MeetingFusionTrack.inMemory(id: "B", kind: .room, ownerDeviceId: "dev-b", samples: micB),
        ]
        let grid = MeetingMultiMicFusion.makeGrid(tracks: tracks)!
        let a = MeetingMultiMicFusion.analyze(room: tracks, system: [], grid: grid)
        let t1 = Synth.voicedFrames(s1)
        let t2 = Synth.voicedFrames(s2)
        XCTAssertGreaterThan(fraction(a.room[0].activeMask, where: t1, in: frames(8.4, 11.5)), 0.8, "speaker 1 kept in double-talk")
        XCTAssertGreaterThan(fraction(a.room[1].activeMask, where: t2, in: frames(8.4, 11.5)), 0.8, "speaker 2 kept in double-talk")
        XCTAssertLessThan(fraction(a.room[1].activeMask, where: t1, in: frames(0.8, 3.5)), 0.05, "−12 dB bleed is not speech")
        XCTAssertLessThan(fraction(a.room[0].activeMask, where: t2, in: frames(4.7, 7.4)), 0.05)
        XCTAssertEqual(a.couplingDB[0][1], -12, accuracy: 3, "NLMS learned the room coupling")
        XCTAssertGreaterThan(a.room[1].doubleTalkFrames + a.room[0].doubleTalkFrames, 50)

        let asr = ScriptedASR(script: [
            "A": words("so we ship it", start: 1.0) + words("we should ship friday", start: 9.0, step: 0.4),
            "B": words("the build looks fine", start: 5.0) + words("i think monday works", start: 9.1, step: 0.4),
        ])
        let participants = [
            MeetingMultiMicFusion.RoomParticipant(deviceId: "dev-a", displayName: "Ana", voiceprints: []),
            MeetingMultiMicFusion.RoomParticipant(deviceId: "dev-b", displayName: "Ben", voiceprints: []),
        ]
        let r = try await MeetingMultiMicFusion.transcribe(
            room: tracks, system: [], analysis: a, participants: participants, asr: asr, embedder: nil, diarizer: nil)
        let text = r.words.map(\.text).joined(separator: " ")
        for w in ["we", "should", "friday", "think", "monday", "works", "build", "so"] {
            XCTAssertTrue(r.words.contains { $0.text == w }, "missing \(w) in \(text)")
        }
        let doubleTalk = r.words.filter { $0.start >= 9.0 && $0.start < 10.8 }
        XCTAssertEqual(Set(doubleTalk.map(\.speakerId)), ["ROOM_dev-a", "ROOM_dev-b"])
        XCTAssertTrue(doubleTalk.allSatisfy(\.isOverlap), "simultaneous words flagged isOverlap")
        XCTAssertFalse(r.words.filter { $0.start < 7 }.contains(where: \.isOverlap))
    }

    // MARK: 5. Hybrid room: call audio + 3 room mics

    func testSystemBleedGateMasksEveryRoomMicWithoutDuplicateRemoteWords() async throws {
        let n = 13 * 16_000
        let remote = Synth.speech(seed: 31, duration: 13, f0: 170, intervals: [(1.0, 5.0), (9.0, 12.5)])
        let local = Synth.speech(seed: 32, duration: 13, f0: 125, intervals: [(5.6, 8.4)])
        let delays = [320, 560, 800]
        let localGains: [Float] = [1.0, 0.25, 0.2]
        var rooms: [MeetingFusionTrack] = []
        for k in 0..<3 {
            let mic = Synth.add(
                Synth.delayed(remote, by: delays[k], gain: 0.3),
                Synth.delayed(local, by: k * 60, gain: localGains[k]),
                Synth.noise(seed: 40 + UInt64(k), count: n, rms: 0.002))
            rooms.append(.inMemory(id: "mic\(k)", kind: .room, ownerDeviceId: "dev-\(k)", samples: mic))
        }
        let system = [MeetingFusionTrack.inMemory(id: "sys", kind: .system, ownerDeviceId: "dev-0", samples: remote)]
        let grid = MeetingMultiMicFusion.makeGrid(tracks: rooms + system)!
        let a = MeetingMultiMicFusion.analyze(room: rooms, system: system, grid: grid)
        XCTAssertEqual(a.selectedSystemIndex, 0)
        let remoteOnly = Array(frames(1.3, 4.7)) + Array(frames(9.3, 12.2))
        for k in 0..<3 {
            let leaked = remoteOnly.filter { a.room[k].activeMask[$0] }.count
            XCTAssertLessThan(Double(leaked) / Double(remoteOnly.count), 0.03, "mic\(k) leaked call audio")
            XCTAssertGreaterThan(remoteOnly.filter { a.room[k].bleedMask[$0] }.count, remoteOnly.count / 3, "mic\(k) bleed masked")
        }
        XCTAssertGreaterThan(fraction(a.room[0].activeMask, where: Synth.voicedFrames(local), in: frames(5.8, 8.2)), 0.8)

        let remoteWords = words("can everyone hear me now", start: 1.5, step: 0.5) + words("lets review the roadmap", start: 9.5, step: 0.5)
        var script: [String: [MeetingWord]] = ["sys": remoteWords]
        for k in 0..<3 { script["mic\(k)"] = remoteWords } // any room ASR region over call audio would echo it
        script["mic0"]! += words("yes loud and clear", start: 6.0, step: 0.5)
        let r = try await MeetingMultiMicFusion.transcribe(
            room: rooms, system: system, analysis: a,
            participants: (0..<3).map { .init(deviceId: "dev-\($0)", displayName: "P\($0)", voiceprints: []) },
            asr: ScriptedASR(script: script), embedder: nil, diarizer: nil)
        for w in remoteWords {
            let copies = r.words.filter { $0.text == w.text && abs($0.start - w.start) < 0.4 }
            XCTAssertEqual(copies.count, 1, "remote word \(w.text) duplicated")
            XCTAssertEqual(copies.first?.channel, .system)
        }
        XCTAssertEqual(r.words.filter { $0.speakerId == "ROOM_dev-0" }.map(\.text), ["yes", "loud", "and", "clear"])
    }

    // MARK: 6. N-way lexical dedup

    func testLexicalDedupDropsEchoRunsButKeepsSingleBackchannel() {
        let high = words("yeah so the plan is to ship", start: 1.0, speaker: "ROOM_a")
        var low = words("the plan is", start: 1.65, speaker: "ROOM_b") // bleed echo, +50 ms
        low.append(MeetingWord(text: "yeah", start: 1.08, end: 1.3, speakerId: "ROOM_b")) // real overlapping "yeah"
        low += words("nice", start: 4.0, speaker: "ROOM_b")
        let third = words("to ship", start: 2.55, speaker: "ROOM_c") // 2-token echo on a third mic
        let fused = MeetingSpeakerAttribution.fuseMultiChannel(tracks: [
            (trackId: "b", speakerId: "ROOM_b", words: low, meanSNR: 6),
            (trackId: "a", speakerId: "ROOM_a", words: high, meanSNR: 22),
            (trackId: "c", speakerId: "ROOM_c", words: third, meanSNR: 3),
        ])
        XCTAssertEqual(fused.filter { $0.speakerId == "ROOM_a" }.count, 7, "highest-SNR track untouched")
        XCTAssertEqual(fused.filter { $0.speakerId == "ROOM_b" }.map(\.text).sorted(), ["nice", "yeah"])
        XCTAssertTrue(fused.filter { $0.speakerId == "ROOM_c" }.isEmpty, "2-token echo run dropped")
        let yeahs = fused.filter { $0.text == "yeah" }
        XCTAssertEqual(yeahs.count, 2)
        XCTAssertTrue(yeahs.allSatisfy(\.isOverlap))
        XCTAssertEqual(fused.map(\.start), fused.map(\.start).sorted())
    }

    // MARK: 7. Guest next to Peer A

    func testGuestTurnRoutedAwayFromMicOwnerButShortTurnDefaultsToOwner() async throws {
        let n = 21 * 16_000
        let speech = Synth.speech(seed: 51, duration: 21, f0: 150, intervals: [(1.0, 5.5), (7.0, 8.6), (10.0, 14.0), (16.0, 20.0)])
        let micA = Synth.add(speech, Synth.noise(seed: 52, count: n, rms: 0.002))
        let micB = Synth.add(Synth.delayed(speech, by: 90, gain: 0.2), Synth.noise(seed: 53, count: n, rms: 0.002))
        let tracks = [
            MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "dev-a", displayName: "Peer A", samples: micA),
            MeetingFusionTrack.inMemory(id: "B", kind: .room, ownerDeviceId: "dev-b", displayName: "Peer B", samples: micB),
        ]
        let eA: [Float] = [1, 0, 0, 0]
        let eB: [Float] = [0, 1, 0, 0]
        let guest: [Float] = [0.3, 0, 0.95, 0] // cosine 0.30 to Peer A
        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-a", displayName: "Peer A", voiceprints: [eA]),
            .init(deviceId: "dev-b", displayName: "Peer B", voiceprints: [eB]),
        ]
        let embedder = RuleEmbedder(rules: [
            .init(trackId: "A", start: 0.5, end: 9.0, vector: guest),
            .init(trackId: "A", start: 15.5, end: 20.5, vector: eB),
        ], fallback: eA)
        let asr = ScriptedASR(script: [
            "A": words("hi i am visiting today", start: 1.5, step: 0.6)
                + words("sure thing", start: 7.3)
                + words("welcome to the team", start: 10.5, step: 0.6)
                + words("thanks for having me", start: 16.5, step: 0.6),
        ])
        let grid = MeetingMultiMicFusion.makeGrid(tracks: tracks)!
        let a = MeetingMultiMicFusion.analyze(room: tracks, system: [], grid: grid)
        XCTAssertEqual(a.room[0].regions.count, 4, "\(a.room[0].regions)")
        let r = try await MeetingMultiMicFusion.transcribe(
            room: tracks, system: [], analysis: a, participants: participants,
            asr: asr, embedder: embedder, diarizer: nil)
        func speaker(of text: String) -> String? { r.words.first { $0.text == text }?.speakerId }
        XCTAssertEqual(speaker(of: "visiting"), "GUEST_1", "≥ 3 s turn with an unknown voice is a guest")
        XCTAssertEqual(r.speakerLabels["GUEST_1"], "Guest 1")
        XCTAssertEqual(speaker(of: "thing"), "ROOM_dev-a", "< 3 s turn defaults to the mic owner")
        XCTAssertEqual(speaker(of: "welcome"), "ROOM_dev-a")
        XCTAssertEqual(speaker(of: "having"), "ROOM_dev-b", "voice matches another participant")
        XCTAssertEqual(r.guestCount, 1)

        XCTAssertEqual(MeetingMultiMicFusion.decideSpeaker(embedding: guest, ownerDeviceId: "dev-c", participants: participants), .owner,
                       "an owner without a Voice ID can't be contradicted")
    }

    // MARK: 8. Crossfaded mix, isYou, and the on-disk finalizer

    func testCrossfadedMixIsSmoothAndNeverClipsOrNaNs() {
        let fs = 320
        let frames = 40
        let a = [Float](repeating: 0.5, count: fs * frames)
        let b = [Float](repeating: -0.3, count: fs * frames)
        let low = powf(10, -24.0 / 20)
        let targetsA = (0..<frames).map { ($0 / 5) % 2 == 0 ? Float(1) : low }
        let targetsB = targetsA.map { $0 == 1 ? low : Float(1) }
        var gains: [Float] = [1, low]
        let out = MeetingMultiMicFusion.mixBlock(
            room: [a, b], system: nil, targets: [targetsA, targetsB], frameSamples: fs, crossfadeSamples: 320, currentGains: &gains)
        XCTAssertEqual(out.count, a.count)
        XCTAssertTrue(out.allSatisfy { $0.isFinite && abs($0) <= 1 })
        var maxStep: Float = 0
        for i in 1..<out.count { maxStep = max(maxStep, abs(out[i] - out[i - 1])) }
        XCTAssertLessThan(maxStep, 0.006, "raised-cosine crossfade, no clicks (hard switch would jump ~0.6)")
        XCTAssertEqual(out[2 * fs], 0.85 * (0.5 - 0.3 * low), accuracy: 1e-4)

        // Full render on hot, noisy input stays finite and inside [-1, 1].
        let n = 8 * 16_000
        let s = Synth.speech(seed: 61, duration: 8, f0: 140, level: 0.9)
        let tracks = [
            MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "a", samples: Synth.add(s, Synth.fan(seed: 62, count: n, rms: 0.3))),
            MeetingFusionTrack.inMemory(id: "B", kind: .room, ownerDeviceId: "b", samples: Synth.add(s, Synth.noise(seed: 63, count: n, rms: 0.01))),
        ]
        let sys = [MeetingFusionTrack.inMemory(id: "S", kind: .system, ownerDeviceId: "a", samples: Synth.speech(seed: 64, duration: 8, f0: 190, level: 0.9))]
        let grid = MeetingMultiMicFusion.makeGrid(tracks: tracks + sys)!
        let analysis = MeetingMultiMicFusion.analyze(room: tracks, system: sys, grid: grid)
        var rendered: [Float] = []
        MeetingMultiMicFusion.renderPlaybackMix(room: tracks, system: sys, analysis: analysis) { rendered += $0 }
        XCTAssertEqual(Int64(rendered.count), grid.totalSamples)
        XCTAssertTrue(rendered.allSatisfy { $0.isFinite && abs($0) <= 1 })
    }

    func testIsYouResolvesFromLocalDeviceId() {
        let host = UUID().uuidString.lowercased()
        let peer = UUID().uuidString.lowercased()
        let speaker = MeetingSpeaker(id: "ROOM_\(host)", displayName: "Raj", isYou: true, deviceId: host, participantId: host)
        XCTAssertTrue(speaker.resolvingIsYou(localDeviceId: host.uppercased()).isYou)
        XCTAssertFalse(speaker.resolvingIsYou(localDeviceId: peer).isYou, "same transcript on the peer's Mac")
        let guest = MeetingSpeaker(id: "GUEST_1", displayName: "Guest 1")
        XCTAssertFalse(guest.resolvingIsYou(localDeviceId: host).isYou)
    }

    func testProcessMultiMicSessionFromDiskWritesCollabTranscriptAndRoomMix() async throws {
        let root = makeTempDir()
        let dir = root.appendingPathComponent("session-1", isDirectory: true)
        let host = UUID().uuidString.lowercased()
        let peer = UUID().uuidString.lowercased()
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("mic"), withIntermediateDirectories: true)
        let peerDir = MeetingStore.peerDirectory(sessionDirectory: dir, peerId: peer)!
        try fm.createDirectory(at: peerDir, withIntermediateDirectories: true)

        // Host talks 1–4 s (host mic records 6 s); the peer talks 6.5–9.5 s (peer mic records 10 s).
        let hostVoice = Synth.speech(seed: 71, duration: 10, f0: 125, intervals: [(1.0, 4.0)])
        let peerVoice = Synth.speech(seed: 72, duration: 10, f0: 205, intervals: [(6.5, 9.5)])
        let hostMic = Array(Synth.add(hostVoice, Synth.delayed(peerVoice, by: 100, gain: 0.2), Synth.noise(seed: 73, count: 160_000, rms: 0.002)).prefix(96_000))
        let peerMic = Synth.add(peerVoice, Synth.delayed(hostVoice, by: 100, gain: 0.2), Synth.noise(seed: 74, count: 160_000, rms: 0.002))

        func writeChunks(_ samples: [Float], dir: URL) throws -> [(String, Int64, Int64)] {
            var out: [(String, Int64, Int64)] = []
            var off = 0
            var idx = 0
            while off < samples.count {
                let n = min(64_000, samples.count - off)
                let name = String(format: "%06d.wav", idx)
                let w = try PCM16WAVFile(creating: dir.appendingPathComponent(name))
                try w.append(floats: Array(samples[off..<(off + n)]))
                w.close()
                out.append((name, Int64(off), Int64(n)))
                off += n
                idx += 1
            }
            return out
        }
        let info = MeetingCollabInfo(
            roomId: "room", hostDeviceId: host, hostEpoch: 1,
            participants: [
                CollabParticipantInfo(deviceId: host, displayName: "Raj", role: .host, joinedAtSessionSeconds: 0),
            ],
            localDeviceId: host, role: .host)
        var events: [MeetingManifestEvent] = [
            .sessionStart(id: "session-1", title: "Room sync", createdAt: "2026-12-07T10:00:00Z",
                          captureMode: .singleMic, languageMode: .english, startHostTime: 0),
            .collabStarted(info),
            .peerJoined(participant: CollabParticipantInfo(deviceId: peer.uppercased(), displayName: "Mia", role: .peer), sessionSeconds: 0),
        ]
        for (name, start, frames) in try writeChunks(hostMic, dir: dir.appendingPathComponent("mic")) {
            events.append(.chunkClosed(MeetingChunkRecord(
                channel: .mic, index: Int(start / 64_000), filename: name, startSampleIndex: start, frameCount: frames,
                sampleRate: 16_000, anchors: [MeetingTimeAnchor(sampleIndex: start, hostTime: 0, sessionSeconds: Double(start) / 16_000)])))
        }
        let p0: UInt64 = 50_000_000_000
        for s in 0..<10 {
            events.append(.clockSyncAnchor(MeetingClockSyncAnchor(
                peerId: peer, offsetSeconds: -50, roundTripSeconds: 0.002, sessionSeconds: Double(s),
                peerMonotonicNanos: p0 + UInt64(s) * 1_000_000_000, offsetNanos: -50_000_000_000)))
        }
        for (name, start, frames) in try writeChunks(peerMic, dir: peerDir) {
            events.append(.peerChunk(MeetingChunkRecord(
                channel: .mic, index: Int(start / 64_000), filename: name, startSampleIndex: start, frameCount: frames,
                sampleRate: 16_000,
                anchors: [MeetingTimeAnchor(sampleIndex: start, hostTime: 0, sessionSeconds: 0,
                                            monotonicNanos: p0 + UInt64(start) * 62_500)],
                peerId: peer.uppercased())))
        }
        events.append(.sessionEnd(endedAt: "2026-12-07T10:00:10Z", durationSeconds: 10))
        for e in events { try MeetingStore.appendManifestEvent(e, in: dir) }
        XCTAssertTrue(MeetingCollabSessionLayout.isMultiMicSession(dir))

        let asr = ScriptedASR(script: [
            "mic:\(host)": words("morning everyone lets start", start: 1.5, step: 0.5),
            "mic:\(peer)": words("i have an update", start: 7.0, step: 0.5),
        ])
        let doc = try await MeetingFinalizer.processMultiMicSession(
            at: dir, asr: asr, useDefaultProviders: false, voiceprintRoot: root)

        XCTAssertEqual(doc.collab?.localDeviceId, host)
        XCTAssertEqual(doc.collab?.participants.count, 2)
        let you = doc.speakers.first { $0.deviceId == host }
        let mia = doc.speakers.first { $0.deviceId == peer }
        XCTAssertEqual(you?.isYou, true)
        XCTAssertEqual(you?.displayName, "Raj")
        XCTAssertEqual(mia?.isYou, false)
        XCTAssertEqual(mia?.displayName, "Mia")
        XCTAssertEqual(mia?.participantId, peer)
        XCTAssertEqual(doc.segments.map(\.text), ["morning everyone lets start", "i have an update"])
        XCTAssertEqual(doc.speakersResolved(localDeviceId: peer).first { $0.deviceId == peer }?.isYou, true)

        let saved = MeetingStore.loadTranscript(in: dir)
        XCTAssertEqual(saved?.speakers.first { $0.deviceId == peer }?.displayName, "Mia")
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("transcript.md").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("transcript.rttm").path))

        func playbackSeconds(_ url: URL?) throws -> Double {
            let f = try AVAudioFile(forReading: XCTUnwrap(url))
            return Double(f.length) / f.processingFormat.sampleRate
        }
        let m4a = dir.appendingPathComponent("audio.m4a")
        XCTAssertGreaterThan(try playbackSeconds(m4a), 9.5, "room mix covers the peer's audio past the host's 6 s")
        // Lazy regeneration must rebuild the room mix, never a host-only 6 s mix.
        let regenerated = MeetingStore.ensurePlaybackAudio(in: dir, forceRegenerate: true)
        XCTAssertEqual(regenerated?.lastPathComponent, "audio.m4a")
        XCTAssertGreaterThan(try playbackSeconds(regenerated), 9.5)

        // Solo sessions never take the multi-mic path.
        let solo = root.appendingPathComponent("solo", isDirectory: true)
        try fm.createDirectory(at: solo, withIntermediateDirectories: true)
        try MeetingStore.appendManifestEvent(.sessionStart(
            id: "solo", title: "t", createdAt: "x", captureMode: .dualChannel, languageMode: .auto, startHostTime: 0), in: solo)
        XCTAssertFalse(MeetingCollabSessionLayout.isMultiMicSession(solo))
    }
}
