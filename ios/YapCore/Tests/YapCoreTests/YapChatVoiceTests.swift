import XCTest
@testable import YapCore
@testable import YapMesh

/// A voice note, from the press to where it goes. The microphone is a stand-in.
final class YapChatVoiceTests: XCTestCase {
    private final class Microphone: YapMeshMicrophone {
        var heard: ((Double, String) -> Void)?, lost: ((String) -> Void)?
        var recorded: (([Float]) -> Void)?, transcript: ((YapMeshAttachment.Transcript?) -> Void)?
        var cancelled = 0, starts = 0, stops = 0

        func start(heard: @escaping (Double, String) -> Void, lost: @escaping (String) -> Void) {
            starts += 1
            (self.heard, self.lost) = (heard, lost)
        }
        func stop(_ recorded: @escaping ([Float]) -> Void, transcript: @escaping (YapMeshAttachment.Transcript?) -> Void) {
            stops += 1
            (self.recorded, self.transcript) = (recorded, transcript)
        }
        func cancel() { cancelled += 1 }
    }

    private final class Desk {
        let microphone = Microphone()
        var time: TimeInterval = 100, isLocked = false
        var sent: [YapMeshVoiceRecorder.Note] = [], late: [YapMeshAttachment.Transcript] = [], waits: [(TimeInterval, () -> Void)] = []
        lazy var recorder = YapMeshVoiceRecorder(
            microphone: microphone, isLocked: { [unowned self] in isLocked }, send: { [unowned self] in sent.append($0) },
            sendWords: { [unowned self] in late.append($0) }, after: { [unowned self] in waits.append(($0, $1)) }, now: { [unowned self] in time })

        func speak(_ seconds: TimeInterval, _ words: String = "") {
            time += seconds
            microphone.heard?(0.5, words)
        }
        func deliver(_ seconds: TimeInterval) { microphone.recorded?(YapChatVoiceTests.tone(seconds)) }
        func wait() { waits.removeFirst().1() }
    }

    static func tone(_ seconds: TimeInterval) -> [Float] { (0..<Int(seconds * 16_000)).map { 0.3 * Float(sin(Double($0) * 0.12)) } }

    func testLessThanSevenTenthsOfASecondIsNotSent() {
        for (seconds, isSent) in [(0.05, false), (0.69, false), (0.71, true)] {
            let desk = Desk()
            desk.recorder.start()
            desk.speak(seconds)
            desk.recorder.finish()
            desk.deliver(seconds)
            desk.microphone.transcript?(nil)
            XCTAssertEqual(desk.sent.count, isSent ? 1 : 0, "\(seconds)")
            XCTAssertEqual(desk.microphone.cancelled, isSent ? 0 : 1)
            XCTAssertEqual(desk.recorder.hint, isSent ? nil : "Hold to record.")
            XCTAssertEqual(desk.recorder.phase, .idle)
        }
    }

    func testItEndsAfterFiveMinutesAndIsNotSentByItself() {
        let desk = Desk()
        desk.recorder.start()
        desk.speak(289)
        XCTAssertFalse(desk.recorder.isNearlyOver)
        desk.speak(2)
        XCTAssertTrue(desk.recorder.isNearlyOver)
        XCTAssertEqual(desk.recorder.phase, .held)
        desk.speak(9)
        desk.microphone.recorded?(Array(repeating: 0.1, count: 16_000 * 301))
        desk.microphone.transcript?(nil)
        XCTAssertEqual(desk.recorder.phase, .preview)
        XCTAssertEqual(desk.recorder.note?.duration, 300)
        XCTAssertEqual(desk.sent.count, 0)
        desk.recorder.finish()
        XCTAssertEqual(desk.sent.count, 1)
    }

    func testTheWordsGoWithTheNoteWhenTheyAreReady() {
        let desk = Desk()
        desk.recorder.start()
        desk.speak(2, "bring the tripod")
        XCTAssertEqual(desk.recorder.words, "bring the tripod")
        XCTAssertEqual(desk.recorder.seconds, 2)
        desk.recorder.finish()
        desk.deliver(2)
        XCTAssertEqual(desk.sent.count, 0, "it waits a moment for its words")
        XCTAssertEqual(desk.waits.first?.0, 1.5)
        desk.microphone.transcript?(.init("Bring the tripod.", language: "en", engine: "Parakeet"))
        XCTAssertEqual(desk.sent.first?.transcript?.text, "Bring the tripod.")
        XCTAssertEqual(desk.sent.first?.waveform.count, 48)
        desk.wait()
        XCTAssertEqual(desk.sent.count, 1)
        XCTAssertEqual(desk.late, [])
    }

    func testTheWordsFollowWhenTheyTakeLonger() {
        let desk = Desk()
        desk.recorder.start()
        desk.speak(2)
        desk.recorder.finish()
        desk.deliver(2)
        desk.wait()
        XCTAssertEqual(desk.sent.count, 1)
        XCTAssertNil(desk.sent[0].transcript)
        desk.microphone.transcript?(.init("Late."))
        XCTAssertEqual(desk.late.map(\.text), ["Late."])
        // Nothing was made out: nothing follows.
        let quiet = Desk()
        quiet.recorder.start()
        quiet.speak(1)
        quiet.recorder.finish()
        quiet.deliver(1)
        quiet.wait()
        quiet.microphone.transcript?(nil)
        XCTAssertEqual(quiet.sent.count, 1)
        XCTAssertEqual(quiet.late, [])
    }

    func testPrivacyLockThrowsItAwayWhereverItIs() {
        for moment in 0..<4 {
            let desk = Desk()
            desk.recorder.start(isHeld: false)
            desk.speak(3, "nobody is to hear this")
            if moment >= 1 { moment == 3 ? desk.recorder.stopForPreview() : desk.recorder.finish() }
            if moment >= 2 { desk.deliver(3) }
            if moment == 3 { desk.microphone.transcript?(nil) }
            desk.isLocked = true
            if moment % 2 == 0 { desk.recorder.cancel() }
            if moment == 0 { XCTAssertEqual(desk.microphone.cancelled, 1) }
            desk.deliver(3)
            desk.microphone.transcript?(.init("nobody is to hear this"))
            desk.waits.forEach { $0.1() }
            if moment == 3 { desk.recorder.cancel() }
            XCTAssertEqual(desk.sent.count, 0, "moment \(moment)")
            XCTAssertEqual(desk.late, [], "moment \(moment)")
            XCTAssertEqual(desk.recorder.phase, .idle, "moment \(moment)")
            XCTAssertNil(desk.recorder.note)
            XCTAssertEqual(desk.recorder.words, "")
            XCTAssertEqual(desk.recorder.levels, [])
            desk.recorder.start()
            XCTAssertEqual(desk.microphone.starts, 1, "and none begins under it")
        }
        // The lock is on and nobody has said so to the recorder.
        let desk = Desk()
        desk.recorder.start()
        desk.isLocked = true
        desk.speak(1, "x")
        XCTAssertEqual(desk.recorder.phase, .idle)
        XCTAssertEqual(desk.microphone.cancelled, 1)
    }

    /// Nothing that was said is ever written: neither the recorder nor the codec knows a file.
    func testNoFileIsMade() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let recorder = try String(contentsOf: root.appendingPathComponent("Sources/YapMesh/YapMeshVoiceNote.swift"), encoding: .utf8)
        let service = try String(contentsOf: root.deletingLastPathComponent().appendingPathComponent("Yap/Services/YapChatVoiceService.swift"), encoding: .utf8)
        for word in ["AVAudioFile", "AVAudioRecorder", "temporaryDirectory", "URL(", ".write(to", "FileManager", "AVAudioEngine"] {
            XCTAssertFalse(recorder.contains(word), word)
            XCTAssertFalse(service.contains(word), word)
        }
        XCTAssertFalse(service.contains(".playAndRecord"), "there is one owner of the microphone")
        XCTAssertTrue(service.contains("app.speechService.startDictation("))
        XCTAssertTrue(service.contains("usesPairedMac: false"))
        XCTAssertTrue(service.contains("if app.activeMeeting != nil"))
        // And in truth: a whole note, encoded, leaves nothing behind.
        let folder = FileManager.default.temporaryDirectory
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        XCTAssertNotNil(YapMeshVoiceCodec.encode(Self.tone(2)))
        let new = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).subtracting(before)
        XCTAssertFalse(new.contains { $0.hasSuffix(".aac") || $0.hasSuffix(".m4a") || $0.hasSuffix(".caf") })
    }

    func testANoteCanBeStoppedHeardAndThrownAway() {
        let desk = Desk()
        desk.recorder.start()
        desk.recorder.lock()
        XCTAssertEqual(desk.recorder.phase, .locked)
        desk.speak(2)
        desk.recorder.stopForPreview()
        desk.deliver(2)
        desk.wait()
        XCTAssertEqual(desk.recorder.phase, .preview)
        desk.microphone.transcript?(.init("Found later."))
        XCTAssertEqual(desk.recorder.note?.transcript?.text, "Found later.")
        desk.recorder.cancel()
        XCTAssertEqual(desk.sent.count, 0)
        XCTAssertNil(desk.recorder.note)
    }

    func testAFingerTakenAwayStopsTheMicrophoneAndSendsNothing() {
        let desk = Desk()
        desk.recorder.start()
        desk.speak(3)
        desk.recorder.interrupt()
        XCTAssertNotNil(desk.microphone.recorded, "still listening")
        desk.deliver(3)
        desk.microphone.transcript?(nil)
        XCTAssertEqual(desk.recorder.phase, .preview)
        XCTAssertEqual(desk.sent.count, 0)
        desk.recorder.cancel()
        // One that goes on without a finger is not stopped by it.
        desk.recorder.start(isHeld: false)
        desk.speak(3)
        desk.recorder.interrupt()
        XCTAssertEqual(desk.recorder.phase, .locked)
    }

    func testSomethingElseTakesTheMicrophone() {
        let desk = Desk()
        desk.recorder.start()
        desk.speak(2)
        desk.microphone.lost?("The microphone was needed for something else.")
        XCTAssertEqual(desk.recorder.phase, .idle)
        XCTAssertEqual(desk.recorder.hint, "The microphone was needed for something else.")
        desk.speak(1)
        XCTAssertEqual(desk.recorder.seconds, 0)
    }

    func testSpeechSurvivesTheCodec() throws {
        let samples = Self.tone(3), file = try XCTUnwrap(YapMeshVoiceCodec.encode(samples))
        XCTAssertLessThan(file.count, 14_000, "about 24 kbit a second")
        XCTAssertGreaterThan(file.count, 2_000)
        let back = try XCTUnwrap(YapMeshVoiceCodec.decode(file))
        XCTAssertEqual(Double(back.count) / 16_000, 3, accuracy: 0.2)
        func loudness(_ part: ArraySlice<Float>) -> Float { (part.reduce(0) { $0 + $1 * $1 } / Float(part.count)).squareRoot() }
        XCTAssertEqual(loudness(back[8_000..<40_000]), loudness(samples[8_000..<40_000]), accuracy: 0.04)
        XCTAssertNil(YapMeshVoiceCodec.encode([]))
        XCTAssertNil(YapMeshVoiceCodec.decode(Data("not audio at all".utf8)))
        XCTAssertNil(YapMeshVoiceCodec.decode(Data()))
        for _ in 0..<300 {
            var broken = file
            broken[Int.random(in: 0..<broken.count)] ^= UInt8.random(in: 1...255)
            _ = YapMeshVoiceCodec.decode(broken.prefix(Int.random(in: 1...broken.count)))
        }
    }

    // MARK: What somebody else can send as a note

    /// Where each packet begins, from the lengths in their headers.
    private func packets(_ file: Data) -> [Range<Int>] {
        var found: [Range<Int>] = [], place = 0
        while place + 7 <= file.count {
            let length = Int(file[place + 3] & 3) << 11 | Int(file[place + 4]) << 3 | Int(file[place + 5] >> 5)
            found.append(place..<place + length)
            place += length
        }
        return found
    }

    func testAFileOfMorePacketsThanANoteHasIsNotUnpacked() throws {
        let file = try XCTUnwrap(YapMeshVoiceCodec.encode(Array(repeating: 0, count: 16_000))), packet = file[try XCTUnwrap(packets(file).last)]
        func repeated(_ count: Int) -> Data { (0..<count).reduce(into: Data(capacity: count * packet.count)) { data, _ in data.append(packet) } }
        let most = YapMeshVoiceCodec.maxPackets(16_000)
        XCTAssertEqual(most, 4_696)
        XCTAssertNil(YapMeshVoiceCodec.decode(repeated(most + 1)))
        // Two hours out of a few bytes each.
        XCTAssertNil(YapMeshVoiceCodec.decode(repeated(112_500)))
        // The most there can be comes out no longer than a note.
        let samples = try XCTUnwrap(YapMeshVoiceCodec.decode(repeated(most)))
        XCTAssertLessThanOrEqual(samples.count, YapMeshVoiceCodec.maxSamples)
        XCTAssertGreaterThan(samples.count, YapMeshVoiceCodec.maxSamples - 16_000)
    }

    func testTheLongestNoteStillComesBackWhole() throws {
        let file = try XCTUnwrap(YapMeshVoiceCodec.encode(Self.tone(YapMeshVoiceRecorder.longest)))
        XCTAssertEqual(Double(try XCTUnwrap(YapMeshVoiceCodec.decode(file)).count) / 16_000, 300, accuracy: 0.2)
    }

    func testEveryPacketIsOfTheSameKindAndNothingComesAfterTheLast() throws {
        let file = try XCTUnwrap(YapMeshVoiceCodec.encode(Self.tone(1))), all = packets(file)
        XCTAssertEqual(all.last?.upperBound, file.count)
        XCTAssertNotNil(YapMeshVoiceCodec.decode(file))
        func changed(_ change: (inout Data, Int) -> Void) -> Data {
            var copy = file
            change(&copy, all[3].lowerBound)
            return copy
        }
        XCTAssertNil(YapMeshVoiceCodec.decode(changed { $0[$1 + 2] = $0[$1 + 2] & 0xC3 | 4 << 2 }), "another rate")
        XCTAssertNil(YapMeshVoiceCodec.decode(changed { $0[$1 + 3] = $0[$1 + 3] & 0x3F | 2 << 6 }), "another number of channels")
        XCTAssertNil(YapMeshVoiceCodec.decode(changed { $0[$1 + 6] |= 3 }), "four blocks in one packet")
        for more in [1, 6, 7, 40] { XCTAssertNil(YapMeshVoiceCodec.decode(file + Data(count: more)), "\(more) bytes after it") }
        XCTAssertNil(YapMeshVoiceCodec.decode(file.dropLast()))
    }

    // MARK: Ending once

    func testASecondPressDoesNotStopItTwiceNorLoseIt() {
        let desk = Desk()
        desk.recorder.start(isHeld: false)
        desk.speak(3)
        desk.recorder.finish()
        // Pressed again, the five minutes are over, the app is put away, and the finger is taken: all before the samples are here.
        desk.time += 400
        desk.recorder.finish()
        desk.recorder.stopForPreview()
        desk.recorder.interrupt()
        desk.speak(0)
        XCTAssertEqual(desk.microphone.stops, 1)
        XCTAssertEqual(desk.microphone.cancelled, 0)
        desk.deliver(3)
        desk.microphone.transcript?(.init("Once."))
        XCTAssertEqual(desk.sent.map { $0.transcript?.text }, ["Once."])
        XCTAssertEqual(desk.recorder.phase, .idle)
        // And the next one can be ended as well, also after one that was thrown away while it ended.
        for isThrownAway in [true, false] {
            desk.recorder.start(isHeld: false)
            desk.speak(2)
            desk.recorder.finish()
            if isThrownAway { desk.recorder.cancel() }
            desk.deliver(2)
            desk.microphone.transcript?(nil)
        }
        XCTAssertEqual(desk.microphone.stops, 3)
        XCTAssertEqual(desk.sent.count, 2)
    }

    func testSendInThePreviewAsksTheLock() {
        let desk = Desk()
        desk.recorder.start(isHeld: false)
        desk.speak(2)
        desk.recorder.stopForPreview()
        desk.deliver(2)
        desk.microphone.transcript?(nil)
        XCTAssertEqual(desk.recorder.phase, .preview)
        desk.isLocked = true
        desk.recorder.finish()
        XCTAssertEqual(desk.sent.count, 0)
        XCTAssertNil(desk.recorder.note)
        XCTAssertEqual(desk.recorder.phase, .idle)
    }
}
