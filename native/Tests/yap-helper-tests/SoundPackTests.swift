import AppKit
import XCTest

@testable import yap_helper

/// Yap's sounds: what is in each pack, that all of them are as loud as Classic, and that the
/// chosen one is remembered. `YapSoundPackTests` has the same for the iPhone.
final class SoundPackTests: XCTestCase {
    // MARK: The samples

    func testEveryCueIsCleanAndTheSameEveryTime() {
        for (pack, cue) in Self.everyCue {
            let samples = pack.samples(cue)
            let name = "\(pack.rawValue) \(cue.rawValue)"
            XCTAssertTrue(samples.allSatisfy(\.isFinite), name)
            let peak = samples.map(abs).max() ?? 0
            XCTAssertGreaterThan(peak, 0.20, name)
            XCTAssertLessThanOrEqual(peak, 0.95, name)
            let mean = samples.map(Double.init).reduce(0, +) / Double(samples.count)
            XCTAssertEqual(mean, 0, accuracy: 0.0001, name)
            // The end fades to nothing, so there is no pop.
            XCTAssertEqual(samples.last ?? 1, 0, accuracy: 0.00001, name)
            XCTAssertLessThan(samples.suffix(20).map(abs).max() ?? 1, 0.002, name)
            XCTAssertEqual(samples, pack.samples(cue), name)
        }
    }

    func testAllOriginalSevenIDsArePreservedAlongsideNewPacks() {
        let legacyIDs = ["classic", "shutter", "walnut", "detent", "transport", "frost-tap", "felt-halo"]
        let allIDs = Set(SoundPack.allCases.map(\.rawValue))
        for id in legacyIDs {
            XCTAssertTrue(allIDs.contains(id), "Missing preserved pack ID: \(id)")
        }
        for id in ["ceramic", "brass", "ribbon", "typewriter", "marimba"] {
            XCTAssertTrue(allIDs.contains(id), "Missing new pack ID: \(id)")
        }
        for id in ["pencil", "droplet", "singing-bowl", "split-flap", "pixel"] {
            XCTAssertTrue(allIDs.contains(id), "Missing new pack ID: \(id)")
        }
        XCTAssertEqual(SoundPack.allCases.count, 17)
        for pack in SoundPack.allCases {
            XCTAssertFalse(pack.name.isEmpty, pack.rawValue)
            XCTAssertFalse(pack.subtitle.isEmpty, pack.rawValue)
            XCTAssertFalse(pack.character.isEmpty, pack.rawValue)
            XCTAssertFalse(pack.symbol.isEmpty, pack.rawValue)
        }
    }

    /// How long each cue is and how high it peaks. The other platform's tests expect the same.
    func testEveryPackHasTheShapeItHasOnTheOtherPlatform() {
        let expected: [(SoundPack, counts: [Int], peaks: [Float])] = [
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
            (.pencil, [5_204, 4_586, 11_113], [0.4498, 0.2619, 0.4765]),
            (.droplet, [6_262, 6_439, 13_230], [0.2806, 0.2477, 0.2334]),
            (.singingBowl, [8_114, 7_762, 14_553], [0.3069, 0.2275, 0.3365]),
            (.splitFlap, [5_998, 4_939, 11_025], [0.4933, 0.5409, 0.6731]),
            (.pixel, [3_528, 3_704, 7_585], [0.2624, 0.2051, 0.2084]),
        ]
        XCTAssertEqual(expected.map(\.0), SoundPack.allCases)
        for (pack, counts, peaks) in expected {
            for (index, cue) in SoundCue.allCases.enumerated() {
                let samples = pack.samples(cue)
                XCTAssertEqual(samples.count, counts[index], "\(pack) \(cue)")
                XCTAssertEqual(samples.map(abs).max() ?? 0, peaks[index], accuracy: 0.0005, "\(pack) \(cue)")
            }
        }
    }

    /// Changing packs never changes the volume.
    func testEveryCueIsAsLoudAsItIsInClassic() {
        for cue in SoundCue.allCases {
            let classic = Self.loudness(SoundPack.classic.samples(cue))
            for pack in SoundPack.allCases {
                XCTAssertEqual(Self.loudness(pack.samples(cue)), classic, accuracy: 0.25, "\(pack) \(cue)")
            }
        }
    }

    func testWaveformBarsAreNormalizedAndLegible() {
        for (pack, cue) in Self.everyCue {
            let bars = SoundSynth.waveformBars(pack, cue, count: 24)
            XCTAssertEqual(bars.count, 24)
            XCTAssertTrue(bars.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
            XCTAssertEqual(bars.max() ?? 0, 1.0, accuracy: 0.001)
        }
    }

    /// In a preview no cue cuts off the one before it: `SoundPlayer` stops what is playing.
    func testPreviewsLetEachCueFinish() {
        for pack in SoundPack.allCases {
            for (cue, usual) in [(SoundCue.press, 185.0), (.press, 250), (.latch, 340)] {
                let length = Double(pack.samples(cue).count) / SoundSynth.sampleRate * 1_000
                let gap = SoundSynth.previewGap(after: cue, in: pack, usually: usual)
                XCTAssertGreaterThan(gap, length + 40, "\(pack) \(cue)")
                XCTAssertGreaterThanOrEqual(gap, usual, "\(pack) \(cue)")
            }
        }
    }

    /// `yap config set soundPack` takes every pack the app has, and the README lists them.
    func testTheCommandLineKnowsEveryPack() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("bin/yap.js"), encoding: .utf8)
        let choices = try XCTUnwrap(script.range(of: #"soundPack: \[[^\]]*\]"#, options: .regularExpression))
        let ids = script[choices].split(separator: "'").enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        XCTAssertEqual(ids, SoundPack.allCases.map(\.rawValue))
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let row = try XCTUnwrap(readme.components(separatedBy: .newlines).first { $0.hasPrefix("| `soundPack` |") })
        for pack in SoundPack.allCases { XCTAssertTrue(row.contains("`\(pack.rawValue)`"), pack.rawValue) }
    }

    func testWavFilesAreWellFormed() {
        for (pack, cue) in Self.everyCue {
            let samples = pack.samples(cue)
            let wav = [UInt8](SoundSynth.wav(pack, cue))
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
    }

    /// The synthesis is in two files, one for each platform, and is the same text in both.
    func testBothPlatformsHaveTheSameSynthesis() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "native/Sources/yap-helper/Sounds.swift", "ios/YapCore/Sources/YapCore/YapSoundPack.swift",
        ].map { root.appendingPathComponent($0) }
        guard FileManager.default.fileExists(atPath: files[1].path) else {
            throw XCTSkip("The iPhone's sources are not in the npm package.")
        }
        let shared = try files.map { file -> String in
            let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "// MARK: - Shared synthesis\n")
            XCTAssertEqual(parts.count, 2, file.lastPathComponent)
            return parts.last ?? ""
        }
        XCTAssertGreaterThan(shared[0].count, 10_000)
        XCTAssertTrue(shared[0] == shared[1], "Sounds.swift and YapSoundPack.swift no longer sound the same")
    }

    // MARK: Playing

    func testSoundsArePlayableAndMadeOnce() throws {
        let player = SoundPlayer()
        for pack in SoundPack.allCases {
            for cue in SoundCue.allCases {
                let sound = try XCTUnwrap(player.sound(cue, in: pack), "\(pack) \(cue)")
                XCTAssertEqual(sound.duration, Double(pack.samples(cue).count) / 44_100, accuracy: 0.002)
                XCTAssertTrue(player.sound(cue, in: pack) === sound, "made again for a second click")
            }
        }
    }

    // MARK: Config

    func testConfigRemembersTheSoundPack() throws {
        XCTAssertEqual(Config().soundPack, "classic")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.json")
        for pack in SoundPack.allCases {
            var config = Config()
            config.soundPack = pack.rawValue
            config.save(to: file)
            let loaded = Config.load(from: file)
            XCTAssertEqual(loaded.soundPack, pack.rawValue)
            XCTAssertEqual(SoundPack.named(loaded.soundPack), pack)
        }
    }

    func testConfigWithAnUnknownSoundPackPlaysClassic() throws {
        func decode(_ json: String) throws -> Config { try JSONDecoder().decode(Config.self, from: Data(json.utf8)) }
        XCTAssertEqual(SoundPack.named(try decode("{}").soundPack), .classic)
        XCTAssertEqual(SoundPack.named(try decode(#"{"soundPack": "obsidian-future-pack"}"#).soundPack), .classic)
        let malformed = try decode(#"{"soundPack": 7, "sounds": false, "history": false}"#)
        XCTAssertEqual(SoundPack.named(malformed.soundPack), .classic)
        XCTAssertFalse(malformed.sounds)
        XCTAssertFalse(malformed.history)
    }

    // MARK: Measuring

    private static let everyCue = SoundPack.allCases.flatMap { pack in SoundCue.allCases.map { (pack, $0) } }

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

private extension SoundPack {
    func samples(_ cue: SoundCue) -> [Float] { SoundSynth.samples(self, cue) }
}
