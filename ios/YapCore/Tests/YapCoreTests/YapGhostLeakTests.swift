import XCTest

/// Where Ghost Mode may reach, read from the sources. `otool -L` on the built extensions is the
/// other half of the first.
final class YapGhostLeakTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func swiftFiles(in folder: String) throws -> [String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: root.appendingPathComponent(folder).path))
        return enumerator.compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.hasPrefix(".build") }.map { "\(folder)/\($0)" }.sorted()
    }

    private func ghostFiles() throws -> [String] {
        try ["ios/YapCore/Sources", "ios/Yap", "ios/YapLiveActivity", "native/Sources"].flatMap(swiftFiles)
            .filter { ($0 as NSString).lastPathComponent.contains("Ghost") }
    }

    /// The body of whatever begins with `opening`, up to the brace that closes it.
    private func body(_ opening: String, in source: String) throws -> String {
        let tail = source[try XCTUnwrap(source.range(of: opening), opening).lowerBound...].utf8
        var depth = 0
        for index in tail.indices {
            if tail[index] == UInt8(ascii: "{") { depth += 1 }
            if tail[index] == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { return try XCTUnwrap(String(tail[...index])) }
            }
        }
        XCTFail("\(opening) is not closed")
        return ""
    }

    /// Bluetooth is the app's alone, and in one file of it (which is yet to come).
    func testNoExtensionAndNothingTheyShareKnowsOfBluetooth() throws {
        let folders = [
            "ios/YapKeyboard", "ios/YapLiveActivity", "ios/YapShareExtension", "ios/YapLockedCameraCapture", "ios/Shared",
            "ios/YapCore/Sources",
        ]
        let elsewhere = try (swiftFiles(in: "ios/Yap") + swiftFiles(in: "native/Sources"))
            .filter { !["YapGhostBluetooth.swift", "GhostBluetooth.swift"].contains(($0 as NSString).lastPathComponent) }
        for file in try folders.flatMap({ folder in
            let files = try swiftFiles(in: folder)
            XCTAssertFalse(files.isEmpty, folder)
            return files
        }) + elsewhere {
            let source = try text(file)
            XCTAssertNil(source.range(of: #"(?m)^\s*(@\w+\s+)*import\s+(\w+\s+)?CoreBluetooth\b"#, options: .regularExpression), file)
            XCTAssertNil(source.range(of: #"\bCB(Central|Peripheral)?Manager\b|\bCB(Peripheral|Central|UUID)\b"#, options: .regularExpression), file)
        }
        XCTAssertFalse(try text("ios/Yap.xcodeproj/project.pbxproj").contains("CoreBluetooth"))
    }

    func testTheProtocolIsFoundationAndCryptoKit() throws {
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapCore/Ghost") {
            let imports = try text(file).components(separatedBy: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertTrue(Set(imports).isSubset(of: ["import Foundation", "import CryptoKit"]), file)
        }
    }

    /// Ghost Mode takes back a stretch of this device's own recording. It cannot reach a person.
    func testNoGhostFileKnowsOfAnybody() throws {
        let files = try ghostFiles()
        XCTAssertGreaterThanOrEqual(files.count, 14, "\(files)")
        let model = try text("ios/Yap/Services/YapDictationBridge.swift")
        let ambient = try text("native/Sources/yap-helper/Meeting/AmbientRecordingController.swift")
        let engine = try text("native/Sources/yap-helper/Meeting/MeetingSliceEngine.swift")
        var sources = try files.map { ($0, try text($0)) }
        sources.append(("the iPhone's capture", try body("extension YapAppModel: YapGhostCapture {", in: model)))
        for opening in [
            "    func dropWindow(from cutoff: Date) {", "    private func scrubCommittedLocked(from cutoff: Date) {",
            "    private func ghostCutLocked(", "    private func withoutGhostWindowsLocked(",
        ] { sources.append((opening, try body(opening, in: ambient))) }
        for opening in ["    func trimTail(seconds: Double) {", "    func scrubWindow(from cutoff: Double) -> Bool {", "enum HeardWindow {"] {
            sources.append((opening, try body(opening, in: engine)))
        }
        for (name, source) in sources {
            for word in [
                "SpeakerVoiceprintStore", "SpeakerAdaptationStore", "YapPeopleStore", "YapPeopleModel", "PeopleVoices",
                "permanentlyDeleteSession", "forgetSession", "scrubSegments", "matchMutedPeer", "people.", "isYou", "embedding =",
            ] where source.contains(word) { XCTFail("\(name) says \(word)") }
            XCTAssertNil(source.range(of: #"\bforget\w*\("#, options: .regularExpression), name)
        }
    }

    /// The diagnostic log goes to a paired Mac: that somebody in Ghost Mode was near is not in it.
    func testNothingAboutItIsLogged() throws {
        let model = try text("ios/Yap/Services/YapDictationBridge.swift")
        let speech = try text("ios/Yap/Services/YapSpeechService.swift")
        let ambient = try text("native/Sources/yap-helper/Meeting/AmbientRecordingController.swift")
        let sources = try ghostFiles().map { ($0, try text($0)) } + [
            ("the iPhone's capture", try body("extension YapAppModel: YapGhostCapture {", in: model)),
            ("its clock", try body("    private func holdMeetingClockForGhost(", in: model)),
            ("its microphone", try body("    func dropAmbientWindow(from cutoff: Date) {", in: speech)),
            ("the Mac's capture", try body("    func dropWindow(from cutoff: Date) {", in: ambient)),
        ]
        for (name, source) in sources {
            for call in ["yapLog(", "Log.info(", "print(", "NSLog(", "Logger(", "os_log("] {
                XCTAssertFalse(source.contains(call), "\(name): \(call)")
            }
        }
        // And on the Mac it is "Paused" to `state.json` and the command line.
        let app = try text("native/Sources/yap-helper/App.swift")
        XCTAssertTrue(app.contains("state.ambientPhase = ambSnap.isEnabled ? ambSnap.phase.savedLabel : nil"))
        XCTAssertTrue(app.contains("(\\(snap.phase.savedLabel)\\(routePart)"))
    }

    /// Off with the words that are on their way: what is only made out later, what is being summed
    /// up, the voices of the meeting, the alerts, and what waits to be written or sent.
    func testEverythingOnItsWayIsStopped() throws {
        let model = try text("ios/Yap/Services/YapDictationBridge.swift")
        let drop = try body("    func dropWindow(from cutoff: Date) {", in: try body("extension YapAppModel: YapGhostCapture {", in: model))
        for step in [
            "speechService.dropAmbientWindow(from: cutoff)", "YapMeetingAudioRecorder.shared.dropWindow(from: cutoff)",
            "YapGhostQuarantine.taken(from: store.loadTurns(), since: cutoff)", "speakerSessions[meeting]?.remove(turnID: turn.id)",
            "privacyShutter.reset()", "summaryTickets.invalidate()", "notifier.withdraw(since: cutoff)", "deleteTurns(gone)",
        ] { XCTAssertTrue(drop.contains(step), step) }
        let append = try body("    private func appendCapturedTurn(", in: model)
        let refusal = try XCTUnwrap(append.range(of: "guard !speechService.isQuarantined(saidAt) else { return }"))
        XCTAssertLessThan(refusal.upperBound, try XCTUnwrap(append.range(of: "recordTurn(")).lowerBound)
        XCTAssertTrue(try text("ios/Yap/Services/YapSyncManager.swift").contains("settledBefore: settledBefore"))
        // A meeting is only saved once it is known what of it may be.
        let stop = try body("    private func stopMeetingRecording(announces: Bool = true) -> Task<Void, Never>? {", in: model)
        XCTAssertLessThan(
            try XCTUnwrap(stop.range(of: "ghost.settleHold()")).lowerBound,
            try XCTUnwrap(stop.range(of: "YapMeetingAudioRecorder.shared.end(")).lowerBound)
        // Dictation has no part in it.
        for opening in ["    func startDictation(", "    func stopDictation("] {
            XCTAssertFalse(try body(opening, in: try text("ios/Yap/Services/YapSpeechService.swift")).contains("isQuarantined"))
        }
    }

    /// Until there is a radio, a switch would be a promise nobody around is told of.
    func testItIsNotOfferedWithoutARadio() throws {
        let service = try text("ios/Yap/Services/YapGhostService.swift")
        let make = try body("    private static func makeTransport() -> YapGhostTransport? {", in: service)
        XCTAssertTrue(make.contains("#if DEBUG"))
        XCTAssertTrue(make.contains("#endif\n        return nil"))
        XCTAssertTrue(try text("native/Sources/yap-helper/Ghost/GhostService.swift")
            .contains("static func makeTransport() -> GhostTransport? { nil }"))
        let views = try text("ios/Yap/Views/YapGhostViews.swift")
        for view in ["struct YapGhostSettingsSection: View {", "struct YapGhostPill: View {"] {
            XCTAssertTrue(try body(view, in: views).contains("if ghost.isAvailable {"), view)
        }
        XCTAssertFalse(try text("ios/YapLiveActivity/YapLiveActivityWidget.swift").contains("YapGhostControl()"))
    }
}
