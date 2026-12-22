import XCTest
@testable import YapCore

/// One haptic profile, for the presets in Settings and for the keys.
final class YapHapticProfileTests: XCTestCase {
    func testThereIsOneProfileUnderBothNames() {
        XCTAssertTrue(YapPowerPackHapticProfile.self == YapKeyboardHapticProfile.self)
        XCTAssertEqual(YapKeyboardHapticProfile.allCases.map(\.rawValue), ["off", "whisper", "crisp", "mechanical"])
        XCTAssertEqual(YapKeyboardPowerPackPreferences.default.hapticProfile, YapKeyboardFeelTuning.balanced.hapticProfile)
        for profile in YapKeyboardHapticProfile.allCases {
            XCTAssertEqual(profile.displayName, profile.title)
            XCTAssertNotNil(YapTellsHapticProfile(rawValue: profile.rawValue))
        }
    }

    func testTheOldNamesReadAsTheirProfile() throws {
        let old: [(String, YapKeyboardHapticProfile)] = [("soft", .soft), ("light", .light), ("rigid", .rigid)]
        XCTAssertEqual(old.map(\.1), [.whisper, .crisp, .mechanical])
        for (word, profile) in old {
            XCTAssertEqual(try JSONDecoder().decode([YapKeyboardHapticProfile].self, from: Data("[\"\(word)\"]".utf8)), [profile])
            let saved = Data(#"{"hapticProfile":"\#(word)","soundLevelTrim":-2,"keyPopScale":1.2}"#.utf8)
            let tuning = try JSONDecoder().decode(YapKeyboardFeelTuning.self, from: saved)
            XCTAssertEqual(tuning, YapKeyboardFeelTuning(hapticProfile: profile, soundLevelTrim: -2, keyPopScale: 1.2))
            XCTAssertEqual(try JSONDecoder().decode(YapKeyboardFeelTuning.self, from: JSONEncoder().encode(tuning)), tuning)
            // What the key feels is the generator the old name stood for.
            XCTAssertEqual(profile.haptic(for: .character, event: .keyDown)?.style.rawValue, word)
        }
        XCTAssertThrowsError(try JSONDecoder().decode([YapKeyboardHapticProfile].self, from: Data(#"["loud"]"#.utf8)))
    }

    func testPresetsKeepTheirPlaces() throws {
        XCTAssertEqual(
            try YapKeyboardFeelPreset.choices.map { try XCTUnwrap($0.tuning).hapticProfile }, [.whisper, .crisp, .mechanical]
        )
    }
}
