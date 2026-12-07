import AppKit
import XCTest

@testable import yap_helper

final class ConfigTests: XCTestCase {
    func testSwitchedOnUnlessTheConfigSaysOtherwise() throws {
        XCTAssertFalse(try decode("{}").paused)
        XCTAssertTrue(try decode(#"{"paused": true}"#).paused)
        // The rest of a partial config keeps its defaults.
        let config = try decode(#"{"paused": true, "hotkey": "right_option"}"#)
        XCTAssertEqual(config.hotkey, "right_option")
        XCTAssertTrue(config.format)
    }

    func testOffGlyphIsTheRestingGlyphDimmed() {
        let idle = coverage(of: .idle)
        let off = coverage(of: .off)
        XCTAssertGreaterThan(idle, 0)
        XCTAssertEqual(off / idle, 0.4, accuracy: 0.05)
    }

    func testConfigSaveAndLoadRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("config.json")

        var original = Config()
        original.hotkey = "right_option"
        original.mode = .toggle
        original.model = ModelID.ultra.rawValue
        original.paste = .clipboard
        original.vocabulary = ["Supabase", "FluidAudio"]
        original.replacements = ["clod code": "Claude Code"]
        original.sendApps = ["com.tinyspeck.slackmacgap"]
        original.save(to: file)

        let loaded = Config.load(from: file)
        XCTAssertEqual(loaded, original)
    }

    func testHistoryAppendEntriesAndClear() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("history.jsonl")

        History.append(text: "First dictation.", raw: "um first dictation", audioSeconds: 2.1, transcribeMs: 42, delivery: "pasted", to: file)
        History.append(text: "Second dictation.", raw: "Second dictation.", audioSeconds: 1.5, transcribeMs: 38, delivery: "copied", to: file)

        let entries = History.entries(from: file)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].text, "Second dictation.")
        XCTAssertNil(entries[0].raw)
        XCTAssertEqual(entries[0].delivery, "copied")
        XCTAssertEqual(entries[1].text, "First dictation.")
        XCTAssertEqual(entries[1].raw, "um first dictation")

        History.clear(at: file)
        XCTAssertTrue(History.entries(from: file).isEmpty)
    }

    func testHistoryTelemetryRoundTripAndLegacyCompatibility() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("history.jsonl")

        // 1) Legacy row with no telemetry fields must still decode cleanly.
        History.append(text: "Legacy row.", raw: nil, audioSeconds: 1.2, transcribeMs: 55, delivery: "pasted", to: file)
        // 2) Enriched row with full timing & context telemetry.
        let telemetry = HistoryTelemetry(
            model: "parakeet-unified-streaming",
            path: "speculative_hit",
            keyUpMs: 0.44,
            tailMs: 0,
            asrMs: 0,
            formatMs: 0,
            insertMs: 0.16,
            speculateMs: 18.2,
            silenceAtKeyUpMs: 142.6,
            appBundleID: "com.t3.code",
            handsFree: false,
            lowLatencyAudio: false,
            sent: true)
        History.append(
            text: "Instant row.", raw: "um instant row", audioSeconds: 2.34, transcribeMs: 0,
            delivery: "pasted", telemetry: telemetry, to: file)

        let entries = History.entries(from: file)
        XCTAssertEqual(entries.count, 2)
        // Newest first
        let rich = entries[0]
        XCTAssertEqual(rich.model, "parakeet-unified-streaming")
        XCTAssertEqual(rich.path, "speculative_hit")
        XCTAssertEqual(rich.keyUpMs ?? -1, 0.4, accuracy: 0.05)
        XCTAssertEqual(rich.tailMs ?? -1, 0.0, accuracy: 0.05)
        XCTAssertEqual(rich.insertMs ?? -1, 0.2, accuracy: 0.05)
        XCTAssertEqual(rich.speculateMs ?? -1, 18.2, accuracy: 0.05)
        XCTAssertEqual(rich.silenceAtKeyUpMs ?? -1, 142.6, accuracy: 0.05)
        XCTAssertEqual(rich.appBundleID, "com.t3.code")
        XCTAssertEqual(rich.handsFree, false)
        XCTAssertEqual(rich.lowLatencyAudio, false)
        XCTAssertEqual(rich.sent, true)

        let legacy = entries[1]
        XCTAssertEqual(legacy.text, "Legacy row.")
        XCTAssertNil(legacy.path)
        XCTAssertNil(legacy.keyUpMs)
    }

    func testHotkeyReverseTokenLookups() {
        XCTAssertEqual(HotkeySpec.modifierToken(for: 63), "fn")
        XCTAssertEqual(HotkeySpec.modifierToken(for: 61), "right_option")
        XCTAssertEqual(HotkeySpec.keyToken(for: 49), "space")
        XCTAssertEqual(HotkeySpec.keyToken(for: 79), "f18")
    }

    func testDisfluencyCleanerRemovesFillerLikeWithoutInventingWords() throws {
        guard DisfluencyCleaner.shared.isAvailable else {
            throw XCTSkip("FDT Core ML model not installed")
        }
        let cleaned = DisfluencyCleaner.shared.clean("I'm imagining, like, a way where the a creator can start a chat.")
        XCTAssertFalse(cleaned.lowercased().contains("like"))
        XCTAssertTrue(cleaned.contains("creator"))
        // Real non-filler "like" is preserved
        let preserved = DisfluencyCleaner.shared.clean("I like pizza.")
        XCTAssertEqual(preserved, "I like pizza.")
    }

    func testFillerPairPreservationVetoes() {
        // Short utterances and short sentences keep "I mean" / "you know".
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: ["I", "mean", "no."], at: 0))
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: ["I", "mean", "now."], at: 0))
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: ["Wait", "a", "second.", "I", "mean", "now."], at: 3))

        // Quoting/reporting verbs immediately before "I mean" keep it even in longer sentences.
        let quoted = ["I", "told", "I", "mean", "now,", "but", "it", "just", "showed", "up", "as", "no."]
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: quoted, at: 2))
        let quotedComma = ["He", "said,", "I", "mean", "we", "should", "ship", "it", "today."]
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: quotedComma, at: 2))

        // Longer non-quoted sentences still allow normal filler cleanup.
        let longFiller = ["So,", "I", "mean,", "we", "should", "ship", "the", "release", "tomorrow."]
        XCTAssertFalse(DisfluencyCleaner.shouldPreserveFillerPair(words: longFiller, at: 1))
    }

    func testDisfluencyCleanerPreservesShortAndQuotedIMean() throws {
        guard DisfluencyCleaner.shared.isAvailable else {
            throw XCTSkip("FDT Core ML model not installed")
        }
        XCTAssertEqual(DisfluencyCleaner.shared.clean("I mean no."), "I mean no.")
        XCTAssertEqual(DisfluencyCleaner.shared.clean("I mean now."), "I mean now.")
        let quoted = DisfluencyCleaner.shared.clean(
            "Check the recent uh audio notes for dictation. I told I mean now, but it just showed up as no."
        )
        XCTAssertTrue(quoted.contains("I told I mean now"), "Expected quoted 'I mean' to be preserved, got: \(quoted)")
        XCTAssertFalse(quoted.lowercased().contains(" uh "), "Expected filler 'uh' to still be removed, got: \(quoted)")
    }

    func testMeetingMomentHotkeysDecodeTolerantly() throws {
        let cfg = try decode(#"{"meetingBookmarkHotkey": " right_command ", "meetingNoteHotkey": "double:right_command"}"#)
        XCTAssertEqual(cfg.meetingBookmarkHotkey, "right_command")
        XCTAssertEqual(cfg.meetingNoteHotkey, "double:right_command")

        let blank = try decode(#"{"meetingBookmarkHotkey": "  ", "meetingNoteHotkey": 42, "hotkey": "right_option"}"#)
        XCTAssertNil(blank.meetingBookmarkHotkey)
        XCTAssertNil(blank.meetingNoteHotkey)
        XCTAssertEqual(blank.hotkey, "right_option", "a bad meeting key must not wipe other settings")

        let defaults = try decode("{}")
        XCTAssertEqual(defaults.meetingBookmarkHotkey, "right_command")
        XCTAssertEqual(defaults.meetingNoteHotkey, "double:right_command")
        XCTAssertTrue(defaults.meetingCaptureAuto)

        // Explicitly clearing defaulted bookmark hotkeys persists as nil across save/load.
        let cleared = try decode(#"{"meetingBookmarkHotkey": null, "meetingNoteHotkey": null, "meetingCaptureAuto": false}"#)
        XCTAssertNil(cleared.meetingBookmarkHotkey)
        XCTAssertNil(cleared.meetingNoteHotkey)
        XCTAssertFalse(cleared.meetingCaptureAuto)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-bmk-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        cleared.save(to: tmp)
        let reloadedCleared = Config.load(from: tmp)
        XCTAssertNil(reloadedCleared.meetingBookmarkHotkey)
        XCTAssertNil(reloadedCleared.meetingNoteHotkey)
        XCTAssertFalse(reloadedCleared.meetingCaptureAuto)

        // Round-trips through save/load.
        var saved = Config()
        saved.meetingBookmarkHotkey = "f18"
        saved.meetingNoteHotkey = "double:f18"
        let data = try JSONEncoder().encode(saved)
        let reloaded = try JSONDecoder().decode(Config.self, from: data)
        XCTAssertEqual(reloaded.meetingBookmarkHotkey, "f18")
        XCTAssertEqual(reloaded.meetingNoteHotkey, "double:f18")
    }

    func testReadClipboardHotkeyAndSpeechRateConfigRoundTrip() throws {
        let cfg = try decode(#"{"readClipboardHotkey": " ctrl+opt+r ", "speechRate": 1.5}"#)
        XCTAssertEqual(cfg.readClipboardHotkey, "ctrl+opt+r")
        XCTAssertEqual(cfg.speechRate, 1.5, accuracy: 0.001)

        let blank = try decode(#"{"readClipboardHotkey": "   ", "speechRate": 9.9}"#)
        XCTAssertNil(blank.readClipboardHotkey)
        XCTAssertEqual(blank.speechRate, 2.5, accuracy: 0.001)

        let defaults = try decode("{}")
        XCTAssertEqual(defaults.meetingHotkey, "double:right_option")
        XCTAssertEqual(defaults.readClipboardHotkey, "right_option")
        XCTAssertEqual(defaults.speechRate, 1.0, accuracy: 0.001)
        XCTAssertTrue(defaults.autoCopyWhenNoField)

        // Explicitly clearing a defaulted optional hotkey persists as nil across save/load.
        let cleared = try decode(#"{"meetingHotkey": null, "readClipboardHotkey": null}"#)
        XCTAssertNil(cleared.meetingHotkey)
        XCTAssertNil(cleared.readClipboardHotkey)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        cleared.save(to: tmp)
        let reloaded = Config.load(from: tmp)
        XCTAssertNil(reloaded.meetingHotkey)
        XCTAssertNil(reloaded.readClipboardHotkey)

        let noAutoCopy = try decode(#"{"autoCopyWhenNoField": false}"#)
        XCTAssertFalse(noAutoCopy.autoCopyWhenNoField)
    }

    func testNearbyKeysDefaultOnDecodeTolerantlyAndRoundTrip() throws {
        let defaults = try decode("{}")
        XCTAssertTrue(defaults.collabEnabled, "Nearby is on by default; the walkthrough explains it before it starts")
        XCTAssertTrue(defaults.collabVisible)
        XCTAssertEqual(defaults.collabDisplayName, "")
        XCTAssertFalse(defaults.collabAutoAcceptTrusted)
        XCTAssertTrue(defaults.collabShareSystemAudio)
        XCTAssertFalse(defaults.resolvedCollabDisplayName.isEmpty)

        let custom = try decode(#"{"collabEnabled": false, "collabVisible": false, "collabDisplayName": "  Studio  ", "collabAutoAcceptTrusted": true, "collabShareSystemAudio": false}"#)
        XCTAssertFalse(custom.collabEnabled)
        XCTAssertFalse(custom.collabVisible)
        XCTAssertEqual(custom.collabDisplayName, "Studio")
        XCTAssertEqual(custom.resolvedCollabDisplayName, "Studio")
        XCTAssertTrue(custom.collabAutoAcceptTrusted)
        XCTAssertFalse(custom.collabShareSystemAudio)

        // A malformed value falls back to its default without touching anything else.
        let broken = try decode(#"{"collabEnabled": "yes please", "collabDisplayName": 42, "history": false}"#)
        XCTAssertTrue(broken.collabEnabled)
        XCTAssertEqual(broken.collabDisplayName, "")
        XCTAssertFalse(broken.history)

        let long = try decode(#"{"collabDisplayName": "\#(String(repeating: "a", count: 100))"}"#)
        XCTAssertEqual(long.collabDisplayName.count, 48)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("config.json")
        custom.save(to: file)
        XCTAssertEqual(Config.load(from: file), custom)
    }

    @MainActor
    func testAppStoreUndoAndRedoForSettingsAndModelChanges() {
        var applied: [Config] = []
        var selectedModels: [ModelID] = []
        let store = AppStore(config: Config(), state: DaemonState())
        store.onApplyConfig = { applied.append($0) }
        store.onSelectModel = { model in
            selectedModels.append(model)
            store.config.model = model.rawValue
        }

        // Toggle a setting -> Undo -> Redo.
        XCTAssertTrue(store.config.format)
        store.updateConfig { $0.format = false }
        XCTAssertFalse(store.config.format)
        XCTAssertTrue(store.undoManager.canUndo)

        store.undoManager.undo()
        XCTAssertTrue(store.config.format)
        XCTAssertTrue(store.undoManager.canRedo)

        store.undoManager.redo()
        XCTAssertFalse(store.config.format)
        XCTAssertEqual(applied.count, 3)

        // Model switch -> Undo -> Redo.
        store.selectModel(.fluidMini)
        XCTAssertEqual(store.config.model, ModelID.fluidMini.rawValue)
        store.undoManager.undo()
        XCTAssertEqual(store.config.model, ModelID.fluidPro.rawValue)
        store.undoManager.redo()
        XCTAssertEqual(store.config.model, ModelID.fluidMini.rawValue)
        XCTAssertEqual(selectedModels, [.fluidMini, .fluidPro, .fluidMini])

        // Home stats header style -> Undo -> Redo across all 10 styles.
        XCTAssertEqual(HomeStatsStyle.allCases.count, 10)
        let originalStyle = store.homeStatsStyle
        let nextStyle: HomeStatsStyle = originalStyle == .waveform ? .telemetry : .waveform
        store.setHomeStatsStyle(nextStyle)
        XCTAssertEqual(store.homeStatsStyle, nextStyle)
        store.undoManager.undo()
        XCTAssertEqual(store.homeStatsStyle, originalStyle)
        store.undoManager.redo()
        XCTAssertEqual(store.homeStatsStyle, nextStyle)
        // Restore UserDefaults so tests leave user preference untouched.
        store.setHomeStatsStyle(originalStyle)
    }

    private func decode(_ json: String) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    /// Sum of the glyph's alpha, drawn at 4×.
    private func coverage(of state: MenuBarIcon.State) -> Double {
        let size = 72
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: 4, y: 4)
        MenuBarIcon.draw(state, in: context)
        let pixels = context.data!.bindMemory(to: UInt8.self, capacity: size * size * 4)
        return (0..<(size * size)).reduce(0.0) { $0 + Double(pixels[$1 * 4 + 3]) / 255 }
    }
}
