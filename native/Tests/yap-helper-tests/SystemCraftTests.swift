import AppKit
import XCTest

@testable import yap_helper

/// What Yap does with macOS itself: the seam every pack hangs on, and Pack 1, System Craft.
final class SystemCraftTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        // Without the links on the way: what writes here follows none.
        let base = try XCTUnwrap(NoFollowFile.canonicalPath(FileManager.default.temporaryDirectory.path))
        tmp = URL(fileURLWithPath: base).appendingPathComponent("yap-craft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - Info.plist fragments (build-native.mjs)

    func testBuildMergesPlistFragmentsInOrder() throws {
        let target = try plist(["LSUIElement": true, "CFBundleName": "Yap"], "Info.plist")
        let folder = try fragments(["b.plist": ["Second": ["x"]], "a.plist": ["First": "one"]])
        try Data("not a fragment".utf8).write(to: folder.appendingPathComponent("README.md"))
        let run = try merge(target, folder)
        XCTAssertEqual(run.status, 0, run.output)
        XCTAssertTrue(run.output.contains("merged a.plist, b.plist"), run.output)
        let merged = try XCTUnwrap(NSDictionary(contentsOf: target))
        XCTAssertEqual(merged, ["LSUIElement": true, "CFBundleName": "Yap", "First": "one", "Second": ["x"]] as NSDictionary)
    }

    func testBuildStopsAtADuplicateKey() throws {
        let base = try plist(["LSUIElement": true], "Info.plist")
        let againstBase = try merge(base, try fragments(["a.plist": ["LSUIElement": false]]))
        XCTAssertEqual(againstBase.status, 1)
        XCTAssertTrue(againstBase.output.contains("Duplicate Entry Was Skipped"), againstBase.output)

        let between = try merge(base, try fragments(["a.plist": ["Mine": "a"], "b.plist": ["Mine": "b"]]))
        XCTAssertEqual(between.status, 1)
        XCTAssertTrue(between.output.contains("b.plist: Duplicate Entry Was Skipped"), between.output)
    }

    /// PlistBuddy itself takes a damaged file for a string and exits 0.
    func testBuildStopsAtADamagedFragment() throws {
        for damage in ["broken", "<plist version=\"1.0\"><array/></plist>", ""] {
            let target = try plist(["CFBundleName": "Yap"], "Info.plist")
            let folder = try fragments([:])
            try Data(damage.utf8).write(to: folder.appendingPathComponent("a.plist"))
            let run = try merge(target, folder)
            XCTAssertEqual(run.status, 1, damage)
            XCTAssertEqual(NSDictionary(contentsOf: target), ["CFBundleName": "Yap"], damage)
        }
        let spaced = try fragments(["two words.plist": ["A": "a"]])
        XCTAssertEqual(try merge(try plist([:], "Info.plist"), spaced).status, 1)
    }

    func testBuildNativeMergesBeforeItSigns() throws {
        let script = try String(contentsOf: repository.appendingPathComponent("scripts/build-native.mjs"), encoding: .utf8)
        let written = try XCTUnwrap(script.range(of: "<key>NSUserActivityTypes</key>"))
        let merged = try XCTUnwrap(script.range(of: "mergePlistFragments(path.join(contents, 'Info.plist'))"))
        let signed = try XCTUnwrap(script.range(of: "function signingIdentity()"))
        XCTAssertLessThan(written.lowerBound, merged.lowerBound)
        XCTAssertLessThan(merged.lowerBound, signed.lowerBound)
        // The installed app is rebuilt when the merge changes.
        let inputs = try String(contentsOf: repository.appendingPathComponent("scripts/source-hash.mjs"), encoding: .utf8)
        XCTAssertTrue(inputs.contains("'scripts/plist-fragments.mjs'"))
    }

    // MARK: - Settings

    func testSystemSettingsHaveSafeDefaults() {
        let craft = Config().system.craft
        XCTAssertTrue(craft.systemLanguageModel)
        XCTAssertTrue(craft.trackpadFeedback)
        XCTAssertFalse(craft.personalVoiceReadBack, "Personal Voice is asked for, never assumed")
    }

    /// A config from before this, or one damaged by hand, costs no setting beside the damage.
    func testSystemSettingsAreReadTolerantly() throws {
        func decode(_ json: String) throws -> Config { try JSONDecoder().decode(Config.self, from: Data(json.utf8)) }
        XCTAssertEqual(try decode(#"{"history": false}"#).system, MacSystemConfig())
        for damaged in ["null", "7", "[]", #"{"craft": 3}"#, #"{"craft": {"trackpadFeedback": "no"}}"#, #"{"later": {"x": 1}}"#] {
            let config = try decode(#"{"history": false, "system": \#(damaged)}"#)
            XCTAssertEqual(config.system, MacSystemConfig(), damaged)
            XCTAssertFalse(config.history, damaged)
        }
        let partial = try decode(#"{"system": {"craft": {"trackpadFeedback": false, "personalVoiceReadBack": 1}, "captureHardware": 4}}"#)
        XCTAssertFalse(partial.system.craft.trackpadFeedback)
        XCTAssertFalse(partial.system.craft.personalVoiceReadBack)
        XCTAssertTrue(partial.system.craft.systemLanguageModel)

        var config = Config()
        config.system.craft.personalVoiceReadBack = true
        config.system.craft.systemLanguageModel = false
        let file = tmp.appendingPathComponent("config.json")
        config.save(to: file)
        XCTAssertEqual(Config.load(from: file), config)
    }

    // MARK: - The seam

    func testPacksComeInOrderAndNothingReachesThemBeforeInstall() {
        let packs = MacSystemPacks()
        XCTAssertEqual(packs.all.map { String(describing: type(of: $0)) }, ["SystemCraftPack", "CaptureHardwarePack", "SystemSurfacePack"])
        // All of these are safe before and after the app's life.
        packs.configChanged(from: Config(), to: Config())
        packs.dictationWillBegin(config: Config())
        XCTAssertFalse(packs.stopSpeaking())
        packs.shutdown()
    }

    /// Until the app has said what is open, everything is closed.
    func testActionsRefuseUntilTheyAreWired() async {
        let actions = MacSystemActions()
        XCTAssertTrue(actions.privacy().isClosed)
        XCTAssertFalse(actions.isRecordingMeeting())
        XCTAssertFalse(actions.startMeeting())
        XCTAssertFalse(actions.markMoment())
        XCTAssertFalse(actions.pinNote("text"))
        XCTAssertFalse(actions.jogPlayback(1))
        let rewritten = await actions.rewriteText("text", nil)
        XCTAssertNil(rewritten)
        XCTAssertFalse(MacSystemPrivacy.open.isClosed)
        for closed in [\MacSystemPrivacy.privacyLocked, \.vaultLocked, \.macLocked] {
            var privacy = MacSystemPrivacy.open
            privacy[keyPath: closed] = true
            XCTAssertTrue(privacy.isClosed)
        }
    }

    func testTheAppWiresEveryActionAndStage() throws {
        let app = try source("App.swift")
        let start = try XCTUnwrap(app.range(of: "private func makeSystemActions() -> MacSystemActions {"))
        let body = app[start.upperBound...]
        for action in Mirror(reflecting: MacSystemActions()).children.compactMap(\.label) {
            XCTAssertTrue(body.contains("actions.\(action) = "), action)
        }
        for stage in ["systemPacks.install(makeSystemActions(), config: config)", "systemPacks.configChanged(from: previous, to: normalized)",
                      "systemPacks.dictationWillBegin(config: config)", "systemPacks.shutdown()"] {
            XCTAssertTrue(app.contains(stage), stage)
        }
    }

    /// The microphone of a solo meeting and of Ambient alike is silent while Yap reads back, and
    /// until what was already captured has been drained.
    func testTheSourceIsSilentWhileYapReadsBack() {
        let gate = CollabSourceZeroGate()
        func heard(_ now: TimeInterval) -> [Float] {
            var samples: [Float] = [0.5, -0.5]
            gate.apply(&samples, now: now)
            return samples
        }
        XCTAssertEqual(heard(9), [0.5, -0.5])
        gate.setReadBack(true, now: 10)
        XCTAssertEqual(heard(10), [0, 0])
        gate.setReadBack(false, now: 20)
        XCTAssertEqual(heard(20.9), [0, 0])
        XCTAssertEqual(heard(21.1), [0.5, -0.5])
        // Not reading back is no reason to hold.
        gate.setReadBack(false, now: 30)
        XCTAssertEqual(heard(30), [0.5, -0.5])
    }

    func testFileTranscriptsComeFromAProcessThatEndedWell() {
        func result(_ json: String, _ status: Int32 = 0) -> Result<String, MacFileTranscriber.Failure> {
            MacFileTranscriber.result(Data(json.utf8), status: status)
        }
        XCTAssertEqual(result(#"{"text": " Hello there. ", "raw": "hello"}"#), .success("Hello there."))
        XCTAssertEqual(result(#"{"text": "  "}"#), .failure(.empty))
        XCTAssertEqual(result(#"{"text": "Hello"}"#, 1), .failure(.failed))
        XCTAssertEqual(result("no json"), .failure(.failed))
    }

    // MARK: - Helpers

    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent("native/Sources/yap-helper/\(path)"), encoding: .utf8)
    }

    private func plist(_ content: [String: Any], _ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? tmp).appendingPathComponent(name)
        try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0).write(to: url)
        return url
    }

    private func fragments(_ files: [String: [String: Any]]) throws -> URL {
        let folder = tmp.appendingPathComponent("with a space \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, content) in files { _ = try plist(content, name, in: folder) }
        return folder
    }

    /// Runs the very step the build runs.
    private func merge(_ target: URL, _ folder: URL) throws -> (status: Int32, output: String) {
        let places = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let node = places.map({ $0 + "/node" }).first(where: FileManager.default.isExecutableFile) else {
            throw XCTSkip("node is not installed")
        }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [repository.appendingPathComponent("scripts/plist-fragments.mjs").path, target.path, folder.path]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
