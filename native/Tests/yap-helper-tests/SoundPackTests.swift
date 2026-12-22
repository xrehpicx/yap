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
            XCTAssertGreaterThan(peak, 0.05, name)
            XCTAssertLessThan(peak, 0.6, name)
            // Classic leans very slightly to one side, and always has.
            let mean = samples.map(Double.init).reduce(0, +) / Double(samples.count)
            XCTAssertEqual(mean, 0, accuracy: pack == .classic ? 0.006 : 0.0001, name)
            // The end fades to nothing, so there is no pop.
            XCTAssertEqual(samples.last ?? 1, 0, accuracy: 0.00001, name)
            XCTAssertLessThan(samples.suffix(20).map(abs).max() ?? 1, 0.002, name)
            XCTAssertEqual(samples, pack.samples(cue), name)
        }
    }

    /// The samples Yap has always played. Classic is the default and does not change.
    func testClassicIsTheOriginalClick() {
        let expected: [(SoundCue, peak: Float, rms: Double, samples: [Float])] = [
            (.press, 0.55, -21.41, [0.2594296, 0.0370741, 0.0794722, 0.0017790]),
            (.release, 0.35, -25.11, [0.2396523, 0.2524264, -0.0606530, 0.0029570]),
            (.latch, 0.45, -24.98, [0.1432640, -0.1550341, -0.0566170, -0.0001178]),
        ]
        for (cue, peak, rms, values) in expected {
            let samples = SoundPack.classic.samples(cue)
            XCTAssertEqual(samples.count, 1_984)
            XCTAssertEqual(samples.map(abs).max() ?? 0, peak, accuracy: 0.00001)
            XCTAssertEqual(Self.rms(samples), rms, accuracy: 0.01)
            for (index, value) in zip([10, 100, 500, 1_500], values) {
                XCTAssertEqual(samples[index], value, accuracy: 0.000001, "\(cue) \(index)")
            }
        }
    }

    /// How long each cue is and how high it peaks. The other platform's tests expect the same.
    func testEveryPackHasTheShapeItHasOnTheOtherPlatform() {
        let expected: [(SoundPack, counts: [Int], peaks: [Float])] = [
            (.classic, [1_984, 1_984, 1_984], [0.5500, 0.3500, 0.4500]),
            (.shutter, [2_470, 2_646, 4_851], [0.2966, 0.1964, 0.1670]),
            (.walnut, [3_087, 3_352, 5_557], [0.2444, 0.1746, 0.1269]),
            (.detent, [2_469, 2_293, 4_321], [0.3680, 0.2491, 0.2034]),
            (.transport, [3_439, 3_175, 5_468], [0.3876, 0.3009, 0.1752]),
            (.frostTap, [3_175, 3_704, 5_115], [0.1304, 0.0706, 0.0899]),
            (.feltHalo, [3_792, 4_233, 5_468], [0.1968, 0.1417, 0.1078]),
        ]
        XCTAssertEqual(expected.map(\.0), SoundPack.allCases)
        for (pack, counts, peaks) in expected {
            for (index, cue) in SoundCue.allCases.enumerated() {
                let samples = pack.samples(cue)
                XCTAssertEqual(samples.count, counts[index], "\(pack) \(cue)")
                XCTAssertEqual(samples.map(abs).max() ?? 0, peaks[index], accuracy: 0.0002, "\(pack) \(cue)")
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
        XCTAssertEqual(SoundPack.named(try decode(#"{"soundPack": "brass"}"#).soundPack), .classic)
        let malformed = try decode(#"{"soundPack": 7, "sounds": false, "history": false}"#)
        XCTAssertEqual(SoundPack.named(malformed.soundPack), .classic)
        XCTAssertFalse(malformed.sounds)
        XCTAssertFalse(malformed.history)
    }

    // MARK: Measuring

    private static let everyCue = SoundPack.allCases.flatMap { pack in SoundCue.allCases.map { (pack, $0) } }

    private static func rms(_ samples: [Float]) -> Double {
        10 * log10(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count))
    }

    /// A-weighted energy over the whole cue, in decibels. The ear adds up sounds this short, so it
    /// is the energy that counts and not the level.
    private static func loudness(_ samples: [Float]) -> Double {
        let size = 8_192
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
