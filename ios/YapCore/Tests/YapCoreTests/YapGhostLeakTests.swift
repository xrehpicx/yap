import XCTest
import YapCore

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

    /// Bluetooth is the app's alone, and in one file of it.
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
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        XCTAssertFalse(project.contains("CoreBluetooth"))
        // Compiled once, with the app.
        let phases = project.components(separatedBy: "isa = PBXSourcesBuildPhase;").dropFirst()
            .map { $0.components(separatedBy: "runOnlyForDeploymentPostprocessing")[0] }
            .filter { $0.contains("/* YapGhostBluetooth.swift in Sources */") }
        XCTAssertEqual(phases.count, 1)
        XCTAssertTrue(phases[0].contains("/* YapGhostService.swift in Sources */"))
        // Only the app gives a reason for it, and only the app goes on with it in the background.
        for target in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
            let info = try text("ios/\(target)/Info.plist")
            XCTAssertNil(info.range(of: "bluetooth", options: .caseInsensitive), target)
        }
    }

    /// One service that is everybody's is all there is in an advertisement. No name, no number.
    func testNothingOnTheAirIsAboutThisDevice() throws {
        let file = try text("ios/Yap/Services/YapGhostBluetooth.swift")
        XCTAssertTrue(file.contains(
            "static var advertisement: [String: Any] { [CBAdvertisementDataServiceUUIDsKey: [service]] }"))
        XCTAssertEqual(file.components(separatedBy: "startAdvertising(").count, 3)
        XCTAssertEqual(file.components(separatedBy: "startAdvertising(Self.advertisement)").count, 3)
        for word in [
            "LocalNameKey", "ManufacturerData", "ServiceDataKey", ".name", "UIDevice", "Host.current", "identifierForVendor",
            "UUID()", "Yapper", "UserDefaults", "FileManager", "advertisementData[",
        ] { XCTAssertFalse(file.contains(word), word) }
        XCTAssertTrue(file.contains("properties: .read, value: nil, permissions: .readable"), "asked for every time")
    }

    func testTheReasonForBluetoothIsPlain() throws {
        for (path, device) in [("ios/Yap/Info.plist", "iPhone"), ("native/Resources/InfoPlist.d/bluetooth.plist", "Mac")] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(
                info["NSBluetoothAlwaysUsageDescription"] as? String,
                "Ghost Mode asks people nearby who use Yap not to record you, and lets this \(device) notice when they ask the same. Yap uses Bluetooth for that and nothing else. It never sends your name or anything that says who you are.")
        }
    }

    /// App Store Connect turns a build away for these words in what an intent says (ITMS-90626).
    func testNoIntentDescriptionNamesThePlatform() throws {
        var count = 0
        for file in try ["ios/Shared", "ios/Yap", "ios/YapLiveActivity"].flatMap(swiftFiles) {
            for part in try text(file).components(separatedBy: "IntentDescription(").dropFirst() {
                let words = part.components(separatedBy: ")")[0]
                count += 1
                XCTAssertNil(
                    words.range(of: #"iPhone|iPad|Apple|Siri|iOS|macOS"#, options: [.regularExpression, .caseInsensitive]),
                    "\(file): \(words)")
            }
        }
        XCTAssertGreaterThan(count, 30)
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
            ("its microphone", try body("    func dropAmbientWindow(from cutoff: Date) -> [UUID] {", in: speech)),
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
            "YapGhostQuarantine.taken(from: saved, since: cutoff)", "heard.contains($0.id)", "speakerSessions[meeting]?.remove(turnID: turn.id)",
            "privacyShutter.reset()", "summaryTickets.invalidate()", "notifier.withdraw(since: cutoff)", "deleteTurns(gone)",
        ] { XCTAssertTrue(drop.contains(step), step) }
        let append = try body("    private func appendCapturedTurn(", in: model)
        let refusal = try XCTUnwrap(append.range(of: "guard !speechService.isQuarantined(saidAt) else { return nil }"))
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

    /// While it is being found out whose beacon it is, nothing is read, sent to a Mac or measured,
    /// and Ambient Listening does not hand its last words over before it is.
    func testNothingIsReadOrMeasuredWhileItIsBeingFoundOut() throws {
        let speech = try text("ios/Yap/Services/YapSpeechService.swift")
        let read = try body("    private func read(\n        _ first: YapCapturedUtterance,", in: speech)
        let steps = read.components(separatedBy: "await ambientWindow.settled()")
        XCTAssertEqual(steps.count, 3, "before it is read, and before it is handed over")
        for call in ["transcribe(", "measureVoice(", "detectSounds("] {
            XCTAssertFalse(steps[0].contains(call), call)
            XCTAssertTrue(steps[1].contains(call), call)
            XCTAssertFalse(steps[2].contains(call), call)
        }
        XCTAssertTrue(steps[1].contains("guard let kept = ambientBox.kept(of: captured) else { return }"))
        XCTAssertTrue(steps[2].contains("guard let still = ambientBox.kept(of: captured) else { return }"))
        for call in ["onTurn(", "onSound("] {
            XCTAssertFalse(steps[1].contains(call), call)
            XCTAssertTrue(steps[2].contains(call), call)
        }
        XCTAssertFalse(steps[2].contains("await "), "nobody turns up in between")
        // Those three are called from nowhere else that Ambient Listening has.
        XCTAssertEqual(speech.components(separatedBy: "Self.measureVoice(").count, 2)
        XCTAssertEqual(speech.components(separatedBy: "await transcribeOnPairedMac(").count, 3, "and from a table, which waits as well")
        let table = try body("    func readAtTable(_ samples: [Float], preferred: YapSpeechEngine) async -> String? {", in: speech)
        XCTAssertLessThan(
            try XCTUnwrap(table.range(of: "await ambientWindow.settled()")).lowerBound,
            try XCTUnwrap(table.range(of: "await transcribeOnPairedMac(")).lowerBound)

        let model = try text("ios/Yap/Services/YapDictationBridge.swift")
        let end = try body("    private func endAmbientListening() {", in: model)
        XCTAssertLessThan(
            try XCTUnwrap(end.range(of: "if activeMeeting == nil { ghost.settleHold() }")).lowerBound,
            try XCTUnwrap(end.range(of: "isAmbientListening = false")).lowerBound)
        let capture = try body("extension YapAppModel: YapGhostCapture {", in: model)
        XCTAssertTrue(try body("    func holdWindow() {", in: capture).contains("ambientWindow.set(true)"))
        XCTAssertTrue(try body("    func releaseWindow() {", in: capture).contains("ambientWindow.set(false)"))
        XCTAssertTrue(try body("    func dropAmbientWindow(from cutoff: Date) -> [UUID] {", in: speech).contains("ambientWindow.set(false)"))
    }

    /// Without a transport nothing is held back: not on its way to a file, nor to a Mac.
    func testNothingWaitsWithoutARadio() throws {
        let model = try text("ios/Yap/Services/YapDictationBridge.swift")
        let setup = try body("    private func setupGhostMode() {", in: model)
        for line in [
            "ghost.$isWatching.removeDuplicates().sink", "setWriteDelay(isWatching ? YapMeetingAudioDelay.standard : 0)",
            "sync.settleTime = isWatching ? YapGhostQuarantine.settleTime : 0", "keepsAmbientAudioForGhost = isWatching",
        ] { XCTAssertTrue(setup.contains(line), line) }
        XCTAssertTrue(try text("ios/Yap/Services/YapGhostService.swift").contains("isWatching = session.reach.mayNotice"))
        XCTAssertTrue(try text("ios/Yap/Services/YapMeetingAudio.swift").contains("writeDelay: TimeInterval = 0\n"))
        XCTAssertTrue(try text("ios/Yap/Services/YapSyncManager.swift").contains("var settleTime: TimeInterval = 0\n"))
    }

    /// Without a radio, a switch would be a promise nobody around is told of.
    func testItIsNotOfferedWithoutARadio() throws {
        let service = try text("ios/Yap/Services/YapGhostService.swift")
        let make = try body("    private static func makeTransport(store: YapSharedStore) -> YapGhostTransport? {", in: service)
        XCTAssertTrue(make.contains("YapGhostRadio(hardware: YapGhostBluetooth(), isLocked: { store.loadPrivacyLockEnabled() })"))
        let rehearsal = try XCTUnwrap(make.range(of: "YapGhostFakeTransport()"))
        XCTAssertLessThan(try XCTUnwrap(make.range(of: "#if DEBUG")).upperBound, rehearsal.lowerBound)
        XCTAssertGreaterThan(try XCTUnwrap(make.range(of: "#endif")).lowerBound, rehearsal.upperBound)
        let views = try text("ios/Yap/Views/YapGhostViews.swift")
        for view in ["struct YapGhostSettingsSection: View {", "struct YapGhostPill: View {"] {
            XCTAssertTrue(try body(view, in: views).contains("if ghost.isOffered"), view)
        }
        XCTAssertFalse(views.contains(".alert("))
        XCTAssertTrue(try text("ios/YapLiveActivity/YapLiveActivityWidget.swift").contains("YapGhostControl()"))
    }

    /// What iOS kept on the air is taken over before anything is taken down: somebody may be reading.
    func testWhatIOSKeptOnTheAirIsNotTakenDownFirst() throws {
        let file = try text("ios/Yap/Services/YapGhostBluetooth.swift")
        XCTAssertTrue(file.contains("isStillOnTheAir = Self.isWhole(restored: dict)"))
        let publish = try body("    func publish() {", in: file)
        let taken = try XCTUnwrap(publish.range(of: "if isStillOnTheAir {")).lowerBound
        XCTAssertLessThan(taken, try XCTUnwrap(publish.range(of: "stopAdvertising()")).lowerBound)
        XCTAssertLessThan(taken, try XCTUnwrap(publish.range(of: "removeAllServices()")).lowerBound)
        let unpublish = try body("    func unpublish() {", in: file)
        for step in ["isStillOnTheAir = false", "stopAdvertising()", "removeAllServices()"] { XCTAssertTrue(unpublish.contains(step), step) }
    }

    /// Nothing on the Ambient tab says that it listens while it does not, nor that Bluetooth is waited
    /// for when it is off or not allowed.
    func testTheAmbientTabSaysWhatIsSo() throws {
        let tab = try text("ios/Yap/Views/AmbientTabView.swift")
        let empty = try body("    private func emptyState(_ day: YapAmbientDay) -> some View {", in: tab)
        XCTAssertTrue(empty.contains(#"Text(isCapturePaused ? "Paused" : isCapturing ? "Listening""#))
        XCTAssertTrue(empty.contains(#"Text(isCapturePaused ? "Nothing is recorded while paused." : isCapturing"#))
        XCTAssertTrue(try body("    private var isCapturePaused: Bool {", in: tab).contains("model.isAmbientPaused"))
        let deck = try body("    var placeholder: String {", in: try text("ios/Yap/Views/YapAmbientDeckView.swift"))
        XCTAssertTrue(deck.contains(#"case .paused: return "Paused""#))
        let pill = try body("struct YapGhostPill: View {", in: try text("ios/Yap/Views/YapGhostViews.swift"))
        XCTAssertTrue(try body("    private var label: String {", in: pill).contains("ghost.status ??"))
        for (reach, words) in [
            (YapGhostReach.unknown, YapGhostCopy.waiting), (.off, YapGhostCopy.unheard), (.denied, YapGhostCopy.unheard),
        ] {
            XCTAssertEqual(YapGhostCopy.status(YapGhostState(active: true), reach: reach, at: Date()) { _ in "" }, words)
        }
    }

    /// Privacy Lock has the audio of what was just read go in the turn it is switched on in, and none
    /// is kept while it is on or cannot be read.
    func testTheAudioOfWhatWasReadGoesWithTheLock() throws {
        let speech = try text("ios/Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(try body("    func setPrivacyLocked(_ locked: Bool) {", in: speech).contains("if locked { recentlyRead.lock() }"))
        XCTAssertTrue(try body("    private func remember(", in: speech)
            .contains("isLocked: isPrivacyLocked || YapSharedStore.shared.loadPrivacyLockEnabled()"))
        XCTAssertTrue(try body("    private func scheduleRecentExpiry() {", in: speech).contains("recentlyRead.expire(at: Date())"))
        XCTAssertTrue(speech.contains("didSet { scheduleRecentExpiry() }"))
        XCTAssertTrue(try body("    func stopAmbientCapture() {", in: speech).contains("recentlyRead.clear()"))
        let model = try text("ios/Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(try body("    private func applyPrivacyLockEffects(", in: model)
            .contains("speechService.setPrivacyLocked(settings.privacyLockEnabled)"))
    }

    /// What was left over for later is called off by a hold, and by one that came during the sync.
    func testAHoldCallsOffWhatWasLeftOver() throws {
        let sync = try text("ios/Yap/Services/YapSyncManager.swift")
        let hold = try body("    private func hold(for requirement: YapPeerUpdateRequirement) {", in: sync)
        XCTAssertTrue(hold.contains("leftOverSync?.cancel()\n        leftOverSync = nil"))
        let queue = try body("    private func syncLeftOver(", in: sync)
        XCTAssertLessThan(
            try XCTUnwrap(queue.range(of: "guard peerUpdateRequirement == nil else { return }")).upperBound,
            try XCTUnwrap(queue.range(of: "leftOverSync = Task")).lowerBound)
    }
}
