import XCTest
@testable import YapCore

/// The sounds Yap makes as it starts and stops listening: what is in each pack, that all of
/// them are as loud as Classic, which is played when, and that the choice is remembered.
/// `SoundPackTests` has the same for the Mac.
final class YapSoundPackTests: XCTestCase {
    // MARK: The samples

    func testEveryCueIsCleanAndTheSameEveryTime() {
        for (pack, cue) in Self.everyCue {
            let samples = pack.samples(for: cue)
            let name = "\(pack.rawValue) \(cue.rawValue)"
            XCTAssertTrue(samples.allSatisfy(\.isFinite), name)
            let peak = samples.map(abs).max() ?? 0
            XCTAssertGreaterThan(peak, 0.20, name)
            XCTAssertLessThanOrEqual(peak, 0.95, name)
            // Zero DC offset across every mastered cue.
            let mean = samples.map(Double.init).reduce(0, +) / Double(samples.count)
            XCTAssertEqual(mean, 0, accuracy: 0.0001, name)
            // The end fades cleanly to silence, so there is no pop.
            XCTAssertEqual(samples.last ?? 1, 0, accuracy: 0.00001, name)
            XCTAssertLessThan(samples.suffix(20).map(abs).max() ?? 1, 0.002, name)
            // Deterministic across repeated calls.
            XCTAssertEqual(samples, pack.samples(for: cue), name)
        }
    }

    func testAllOriginalSevenIDsArePreservedAlongsideNewPacks() {
        let legacyIDs = ["classic", "shutter", "walnut", "detent", "transport", "frost-tap", "felt-halo"]
        let allIDs = Set(YapSoundPack.allCases.map(\.rawValue))
        for id in legacyIDs {
            XCTAssertTrue(allIDs.contains(id), "Missing preserved pack ID: \(id)")
            XCTAssertNotNil(YapSoundPack(rawValue: id))
        }
        let addedIDs = ["ceramic", "brass", "ribbon", "typewriter", "marimba"]
        for id in addedIDs {
            XCTAssertTrue(allIDs.contains(id), "Missing new pack ID: \(id)")
        }
        XCTAssertEqual(YapSoundPack.allCases.count, 12)
        for pack in YapSoundPack.allCases {
            XCTAssertFalse(pack.displayName.isEmpty, pack.rawValue)
            XCTAssertFalse(pack.subtitle.isEmpty, pack.rawValue)
            XCTAssertFalse(pack.character.isEmpty, pack.rawValue)
            XCTAssertFalse(pack.symbolName.isEmpty, pack.rawValue)
            XCTAssertGreaterThan(pack.accentHex, 0, pack.rawValue)
        }
    }

    func testWaveformBarsAreNormalizedAndLegible() {
        for (pack, cue) in Self.everyCue {
            let bars = pack.waveformBars(for: cue, count: 28)
            XCTAssertEqual(bars.count, 28, "\(pack) \(cue)")
            XCTAssertTrue(bars.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, "\(pack) \(cue)")
            XCTAssertEqual(bars.max() ?? 0, 1.0, accuracy: 0.001, "\(pack) \(cue)")
        }
    }

    /// How long each cue is and how high it peaks. The other platform's tests expect the same.
    func testEveryPackHasTheShapeItHasOnTheOtherPlatform() {
        let expected: [(YapSoundPack, counts: [Int], peaks: [Float])] = [
            (.classic, [2_557, 2_381, 4_939], [0.8200, 0.5800, 0.8000]),
            (.shutter, [2_999, 2_734, 5_380], [0.7142, 0.4607, 0.6888]),
            (.walnut, [3_440, 3_616, 5_998], [0.6365, 0.4554, 0.5335]),
            (.detent, [2_734, 2_469, 4_939], [0.7653, 0.5867, 0.8377]),
            (.transport, [3_880, 3_528, 5_909], [0.7930, 0.6344, 0.6820]),
            (.frostTap, [3_175, 3_352, 5_380], [0.4389, 0.2377, 0.3693]),
            (.feltHalo, [4_322, 4_586, 6_527], [0.4141, 0.3260, 0.3105]),
            (.ceramic, [3_616, 3_440, 5_821], [0.3514, 0.2530, 0.4035]),
            (.brass, [3_175, 2_998, 5_644], [0.4646, 0.3453, 0.4921]),
            (.ribbon, [3_793, 3_704, 6_262], [0.3205, 0.2362, 0.2728]),
            (.typewriter, [3_351, 2_822, 6_439], [0.8400, 0.6433, 0.5409]),
            (.marimba, [4_234, 4_322, 6_615], [0.4346, 0.3455, 0.3214]),
        ]
        XCTAssertEqual(expected.map(\.0), YapSoundPack.allCases)
        for (pack, counts, peaks) in expected {
            for (index, cue) in YapSoundCue.allCases.enumerated() {
                let samples = pack.samples(for: cue)
                XCTAssertEqual(samples.count, counts[index], "\(pack) \(cue)")
                XCTAssertEqual(samples.map(abs).max() ?? 0, peaks[index], accuracy: 0.0005, "\(pack) \(cue)")
            }
        }
    }

    /// Changing packs never changes the perceived volume.
    func testEveryCueIsAsLoudAsItIsInClassic() {
        for cue in YapSoundCue.allCases {
            let classic = Self.loudness(YapSoundPack.classic.samples(for: cue))
            for pack in YapSoundPack.allCases {
                XCTAssertEqual(Self.loudness(pack.samples(for: cue)), classic, accuracy: 0.25, "\(pack) \(cue)")
            }
        }
    }

    /// Every pack's Press, Release, and Latch cues are genuinely distinct waveforms.
    func testPressReleaseAndLatchAreDistinctInEveryPack() {
        for pack in YapSoundPack.allCases {
            let press = pack.samples(for: .press)
            let release = pack.samples(for: .release)
            let latch = pack.samples(for: .latch)
            XCTAssertNotEqual(press, release, pack.rawValue)
            XCTAssertNotEqual(press, latch, pack.rawValue)
            XCTAssertNotEqual(release, latch, pack.rawValue)
            // Latch is always a longer multi-event cue than Press.
            XCTAssertGreaterThan(latch.count, press.count + 1_200, pack.rawValue)
        }
    }

    func testWavFilesAreWellFormedAndSupportColdStartLeadIn() {
        for (pack, cue) in Self.everyCue {
            let samples = pack.samples(for: cue)
            let wav = [UInt8](pack.wav(for: cue))
            func text(_ at: Int) -> String { String(decoding: wav[at..<at + 4], as: UTF8.self) }
            func number(_ at: Int, _ bytes: Int) -> Int { (0..<bytes).reduce(0) { $0 | Int(wav[at + $1]) << (8 * $1) } }
            XCTAssertEqual(wav.count, 44 + samples.count * 2)
            XCTAssertEqual([text(0), text(8), text(12), text(36)], ["RIFF", "WAVE", "fmt ", "data"])
            XCTAssertEqual(number(4, 4), wav.count - 8)
            XCTAssertEqual(number(16, 4), 16)
            XCTAssertEqual(number(20, 2), 1, "PCM")
            XCTAssertEqual(number(22, 2), 1, "mono")
            XCTAssertEqual(number(24, 4), 44_100)
            XCTAssertEqual(number(28, 4), 88_200)
            XCTAssertEqual(number(32, 2), 2)
            XCTAssertEqual(number(34, 2), 16)
            XCTAssertEqual(number(40, 4), samples.count * 2)
            XCTAssertEqual(number(wav.count - 2, 2), 0, "ends on silence")
        }

        // Cold-start preview WAV prepends silent samples cleanly before the attack transient.
        let leadMs = 30.0
        let expectedLeadSamples = Int((44_100.0 * leadMs / 1_000.0).rounded())
        let baseWav = YapSoundPack.classic.wav(for: .press)
        let leadWav = YapSoundPack.classic.wav(for: .press, leadInMilliseconds: leadMs)
        XCTAssertEqual(leadWav.count, baseWav.count + expectedLeadSamples * 2)
        let leadingPayload = [UInt8](leadWav[44..<(44 + expectedLeadSamples * 2)])
        XCTAssertTrue(leadingPayload.allSatisfy { $0 == 0 }, "cold-start lead-in must be pure silence")
    }

    /// The synthesis is in two files, one for each platform, and is the same text in both.
    func testBothPlatformsHaveTheSameSynthesis() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "native/Sources/yap-helper/Sounds.swift", "ios/YapCore/Sources/YapCore/YapSoundPack.swift",
        ].map { root.appendingPathComponent($0) }
        let shared = try files.map { file -> String in
            let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "// MARK: - Shared synthesis\n")
            XCTAssertEqual(parts.count, 2, file.lastPathComponent)
            return parts.last ?? ""
        }
        XCTAssertGreaterThan(shared[0].count, 10_000)
        XCTAssertTrue(shared[0] == shared[1], "Sounds.swift and YapSoundPack.swift no longer sound the same")
    }

    // MARK: Settings

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapSoundPackTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.sounds.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    func testTheChoiceIsKeptAndLeavesTheOtherSettingsAlone() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertEqual(store.soundPack, .classic)
        XCTAssertTrue(store.soundEffectsEnabled)

        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        for pack in YapSoundPack.allCases.reversed() {
            store.saveSoundPack(pack)
            // Read from the same container, as the next launch does.
            let reopened = YapSharedStore(customContainerURL: store.containerURL, enableDarwinNotifications: false)
            XCTAssertEqual(reopened.soundPack, pack)
        }
        store.saveSoundPack(.walnut)
        store.saveSoundEffectsEnabled(false)
        XCTAssertFalse(store.soundEffectsEnabled)
        XCTAssertEqual(store.soundPack, .walnut)
        XCTAssertTrue(store.loadSettings().privacyLockEnabled)
    }

    func testOlderAndNewerSettingsReadAsClassic() throws {
        let encoded = try JSONEncoder().encode(YapSettings(privacyLockEnabled: true, soundPack: .frostTap))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["soundPack"] as? String, "frost-tap")
        func decoded() throws -> YapSettings {
            try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: object))
        }
        for unknown in ["obsidian-future-pack", 7] as [Any] {
            object["soundPack"] = unknown
            XCTAssertEqual(try decoded().soundPack, .classic)
            XCTAssertTrue(try decoded().privacyLockEnabled)
        }
        object.removeValue(forKey: "soundPack")
        object.removeValue(forKey: "soundEffectsEnabled")
        XCTAssertEqual(try decoded().soundPack, .classic)
        XCTAssertTrue(try decoded().soundEffectsEnabled)
    }

    func testPacksAndCuesHaveTheMacsIdsAndNames() {
        XCTAssertEqual(YapSoundPack.allCases.map(\.rawValue), SoundSynth.Pack.allCases.map(\.rawValue))
        XCTAssertEqual(YapSoundPack.allCases.map(\.displayName), SoundSynth.Pack.allCases.map(\.name))
        XCTAssertEqual(YapSoundCue.allCases.map(\.rawValue), SoundSynth.Cue.allCases.map(\.rawValue))
        XCTAssertEqual(YapSoundCue.allCases.map(\.displayName), ["Press", "Release", "Latch"])
    }

    // MARK: When, and through what

    func testHoldingIsAPressAndTappingLocksHandsFreeOn() {
        for source in [YapDictationSource.app, .keyboard] {
            XCTAssertEqual(YapSoundCue.start(source: source, trigger: .hold), .press)
            XCTAssertEqual(YapSoundCue.start(source: source, trigger: .tap), .latch)
            XCTAssertEqual(YapSoundCue.start(source: source, trigger: .autoListen), .press)
        }
        XCTAssertEqual(YapSoundCue.start(source: .actionButton, trigger: .tap), .press)
    }

    func testRoutingProtectsRecordingsWhileAlwaysAllowingExplicitSettingsPreviews() {
        func route(_ enabled: Bool, _ running: Bool, _ wanted: Bool, _ preview: Bool) -> YapSoundRoute {
            .resolve(isEnabled: enabled, isSessionRunning: running, isMicrophoneWanted: wanted, isPreview: preview)
        }
        for flags in 0..<8 {
            let (running, wanted, preview) = (flags & 1 != 0, flags & 2 != 0, flags & 4 != 0)
            // When recording sounds are switched off: live cues stay silent, while explicit Settings
            // previews still play cleanly (through activeSession if running, or previewSession when idle).
            let expectedWhenOff: YapSoundRoute = preview
                ? (running ? .activeSession : (wanted ? .none : .previewSession))
                : .none
            XCTAssertEqual(route(false, running, wanted, preview), expectedWhenOff, "off: \(running) \(wanted) \(preview)")

            // When recording sounds are switched on: running session always uses .activeSession;
            // idle preview uses .previewSession unless the mic is coming up.
            let expectedWhenOn: YapSoundRoute = running ? .activeSession : (preview && !wanted ? .previewSession : .none)
            XCTAssertEqual(route(true, running, wanted, preview), expectedWhenOn, "on: \(running) \(wanted) \(preview)")
        }
    }

    /// Playing is the app's alone: explicit Settings previews use `.playback` + `.mixWithOthers`
    /// coordinated through `YapAudioSessionClaims`, and never call `setActive(false)` directly.
    func testOnlyTheAppPlaysAndPreviewsCoordinateThroughSessionClaims() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
        }
        let player = try source("Yap/Services/YapSoundEffects.swift")
        XCTAssertTrue(player.contains("setCategory(.playback, mode: .default, options: [.mixWithOthers])"))
        XCTAssertTrue(player.contains("setActive(true"))
        XCTAssertFalse(player.contains("setActive(false"), "Deactivation must go through YapAudioSessionClaims on the audio queue")
        XCTAssertTrue(player.contains("YapAudioSessionClaims.shared.claimPreview()"))
        XCTAssertTrue(player.contains("activateAudioSession(claim,"))
        XCTAssertTrue(player.contains("deactivateAudioSession(claim)"))

        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(bridge.contains("YapSoundEffects.shared.activateAudioSession = { [speech = speechService] claim, switchOn, completion in"))
        XCTAssertTrue(bridge.contains("speech.activatePreviewAudioSession(claim, switchOn: switchOn, completion: completion)"))
        XCTAssertTrue(bridge.contains("YapSoundEffects.shared.deactivateAudioSession = { [speech = speechService] claim in"))
        XCTAssertTrue(bridge.contains("speech.releaseAudioSession(claim)"))
        XCTAssertTrue(bridge.contains("YapAudioSessionClaims.shared.hasActiveExclusiveOwner"))
        XCTAssertTrue(bridge.contains("YapVisualCaptureService.shared.isCameraPresented"))

        let imports = try source("YapCore/Sources/YapCore/YapSoundPack.swift")
            .components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
        XCTAssertEqual(imports, ["import Foundation"])
        // In one target's sources, the app's.
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* YapSoundEffects.swift in Sources */,").count - 1, 1)
    }

    /// Rapid Settings preview taps claim and supersede earlier releases without ever turning off
    /// the session while a newer tap or recording owns it.
    func testRapidPreviewClaimsSupersedeEarlierReleasesCleanly() async throws {
        let lane = YapEngineLane(label: "sound-preview-claims-test")
        let claims = YapAudioSessionClaims()
        var deactivations: [Int] = []
        let lock = NSLock()

        let first = try XCTUnwrap(claims.claimPreview())
        let second = try XCTUnwrap(claims.claimPreview())
        claims.release(first, on: lane, isEngineRunning: { false }) {
            lock.lock(); deactivations.append(1); lock.unlock()
        }
        await lane.value {}
        XCTAssertEqual(deactivations, [], "Superseded preview claim must not deactivate session")

        // When the microphone engine is running, even the latest preview claim must leave the session on.
        claims.release(second, on: lane, isEngineRunning: { true }) {
            lock.lock(); deactivations.append(2); lock.unlock()
        }
        await lane.value {}
        XCTAssertEqual(deactivations, [], "Active recording engine must keep the audio session")

        // Once idle, releasing the latest preview claim switches the session off cleanly.
        claims.release(second, on: lane, isEngineRunning: { false }) {
            lock.lock(); deactivations.append(3); lock.unlock()
        }
        await lane.value {}
        XCTAssertEqual(deactivations, [3])
    }

    /// Settings preview must never reconfigure or supersede the audio session while camera video
    /// clip capture (or any other exclusive owner) holds the claim, and must succeed cleanly once
    /// that owner releases.
    func testPreviewRefusesReconfigurationWhileCameraClipOwnsSessionAndSucceedsAfterRelease() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            private var switchOnCount = 0

            func record(_ event: String) {
                lock.lock()
                items.append(event)
                lock.unlock()
            }

            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }

            func noteSwitchOn() {
                lock.lock()
                switchOnCount += 1
                lock.unlock()
            }

            var switchOnCalls: Int {
                lock.lock()
                defer { lock.unlock() }
                return switchOnCount
            }
        }

        let lane = YapEngineLane(label: "sound-preview-camera-guard-test")
        let claims = YapAudioSessionClaims()
        let recorder = Recorder()

        // 1. Camera video clip claims and activates `.playAndRecord`.
        let cameraClaim = claims.claim()
        XCTAssertTrue(claims.hasActiveExclusiveOwner)
        let cameraActivated = expectation(description: "camera activated")
        DispatchQueue.global().async {
            do {
                try claims.activate(cameraClaim, on: lane, isEngineRunning: { false }) {
                    recorder.record("camera:on")
                }
            } catch {
                XCTFail("Camera activation unexpectedly failed: \(error)")
            }
            cameraActivated.fulfill()
        }
        await fulfillment(of: [cameraActivated], timeout: 5)
        XCTAssertEqual(recorder.snapshot(), ["camera:on"])

        // 2. While camera owns the session, preview claim is refused without superseding camera.
        XCTAssertNil(claims.claimPreview())
        XCTAssertTrue(claims.isCurrent(cameraClaim))
        XCTAssertTrue(claims.hasActiveExclusiveOwner)

        // 3. Even if a preview claimed just before camera claimed, its queued activation on `lane`
        //    refuses atomically without invoking `switchOn`.
        let racingLane = YapEngineLane(label: "sound-preview-race-test")
        let racingClaims = YapAudioSessionClaims()
        let blocker = DispatchSemaphore(value: 0)
        racingLane.enqueue { blocker.wait() }
        let racingPreview = try XCTUnwrap(racingClaims.claimPreview())
        let previewRefused = expectation(description: "racing preview refused")
        racingClaims.activatePreview(
            racingPreview,
            on: racingLane,
            isEngineRunning: { false },
            switchOn: {
                recorder.noteSwitchOn()
            },
            completion: { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? YapAudioSessionClaims.Refusal, .ownedByAnother)
                } else {
                    XCTFail("Preview activation should have been refused while camera holds claim")
                }
                previewRefused.fulfill()
            }
        )
        // Camera claims before the lane runs the preview activation.
        let racingCamera = racingClaims.claim()
        XCTAssertTrue(racingClaims.hasActiveExclusiveOwner)
        blocker.signal()
        await fulfillment(of: [previewRefused], timeout: 5)
        XCTAssertEqual(recorder.switchOnCalls, 0, "Preview must never reconfigure AVAudioSession under camera claim")
        XCTAssertTrue(racingClaims.isCurrent(racingCamera))

        // 4. Once the camera clip releases, preview claim and activation succeed cleanly.
        claims.release(cameraClaim, on: lane, isEngineRunning: { false }) {
            recorder.record("camera:off")
        }
        XCTAssertFalse(claims.hasActiveExclusiveOwner)
        await lane.value {}
        XCTAssertEqual(recorder.snapshot(), ["camera:on", "camera:off"])

        let previewClaim = try XCTUnwrap(claims.claimPreview())
        XCTAssertFalse(claims.hasActiveExclusiveOwner)
        let previewActivated = expectation(description: "preview activated after camera release")
        claims.activatePreview(
            previewClaim,
            on: lane,
            isEngineRunning: { false },
            switchOn: { recorder.record("preview:on") },
            completion: { result in
                if case .failure(let error) = result {
                    XCTFail("Preview activation should succeed after camera release: \(error)")
                }
                previewActivated.fulfill()
            }
        )
        await fulfillment(of: [previewActivated], timeout: 5)
        XCTAssertEqual(recorder.snapshot(), ["camera:on", "camera:off", "preview:on"])

        // 5. If another camera clip starts while the preview is warm, the preview's deferred
        //    release becomes a no-op and never tears down the camera's session.
        let nextCamera = claims.claim()
        XCTAssertTrue(claims.hasActiveExclusiveOwner)
        claims.release(previewClaim, on: lane, isEngineRunning: { false }) {
            recorder.record("preview:off")
        }
        await lane.value {}
        XCTAssertEqual(recorder.snapshot(), ["camera:on", "camera:off", "preview:on"])
        XCTAssertTrue(claims.isCurrent(nextCamera))

        // Relinquishing on hand-off to a recording clears exclusive ownership cleanly.
        claims.relinquish(nextCamera)
        XCTAssertFalse(claims.hasActiveExclusiveOwner)
    }

    // MARK: Measuring

    private static let everyCue = YapSoundPack.allCases.flatMap { pack in YapSoundCue.allCases.map { (pack, $0) } }

    /// A-weighted energy over the whole cue, in decibels. The ear adds up sounds this short, so it
    /// is the energy that counts and not the level.
    private static func loudness(_ samples: [Float]) -> Double {
        let size = 16_384
        var real = samples.map(Double.init) + [Double](repeating: 0, count: size - samples.count)
        var imaginary = [Double](repeating: 0, count: size)
        transform(&real, &imaginary)
        var energy = 0.0
        for bin in 1..<size / 2 {
            let f2 = pow(Double(bin) * 44_100 / Double(size), 2)
            let weight = 1.2589 * 12_194 * 12_194 * f2 * f2
                / ((f2 + 20.6 * 20.6) * ((f2 + 107.7 * 107.7) * (f2 + 737.9 * 737.9)).squareRoot() * (f2 + 12_194 * 12_194))
            energy += 2 * (real[bin] * real[bin] + imaginary[bin] * imaginary[bin]) * weight * weight
        }
        return 10 * log10(energy / Double(size))
    }

    /// A radix-2 Fourier transform, in place.
    private static func transform(_ real: inout [Double], _ imaginary: inout [Double]) {
        let count = real.count
        var j = 0
        for i in 1..<count {
            var bit = count >> 1
            while j & bit != 0 {
                j ^= bit
                bit >>= 1
            }
            j |= bit
            if i < j {
                real.swapAt(i, j)
                imaginary.swapAt(i, j)
            }
        }
        var length = 2
        while length <= count {
            for k in 0..<length / 2 {
                let angle = -2 * Double.pi * Double(k) / Double(length)
                let (c, s) = (cos(angle), sin(angle))
                for start in stride(from: k, to: count, by: length) {
                    let other = start + length / 2
                    let re = real[other] * c - imaginary[other] * s
                    let im = real[other] * s + imaginary[other] * c
                    real[other] = real[start] - re
                    imaginary[other] = imaginary[start] - im
                    real[start] += re
                    imaginary[start] += im
                }
            }
            length *= 2
        }
    }
}
