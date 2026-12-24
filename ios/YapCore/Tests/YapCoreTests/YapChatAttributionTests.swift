import XCTest
@testable import YapCore
@testable import YapMesh

/// Whose it is, where it is from and who is in it. And what Ghost Mode held back is nowhere in it.
final class YapChatAttributionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func line(_ speaker: String, _ text: String, _ seconds: TimeInterval) -> YapMeshSpoken {
        YapMeshSpoken(
            speaker: speaker, text: text, time: start + seconds, isMe: speaker == "You", isUnnamed: speaker.hasPrefix("Speaker"))
    }

    private func attachment(_ kind: YapMeshAttachment.Kind, _ change: (inout YapMeshAttachment) -> Void = { _ in }) -> YapMeshAttachment {
        var one = YapMeshAttachment(
            kind: kind, mime: "", bytes: 0, digest: Data(count: 32), key: Data(count: 32),
            attribution: .init(owner: Data(repeating: 7, count: 32), source: .camera, time: start, device: .iPhone))
        change(&one)
        return one
    }

    func testEveryKindSaysWhoseItIs() throws {
        let photo = attachment(.photo) { $0.expires = self.start + 6 * 86_400 }
        XCTAssertEqual(YapMeshWords.strip(photo, isMine: false, name: "Maya", now: start), "Maya’s photo · expires in 6 days")
        XCTAssertEqual(YapMeshWords.strip(photo, isMine: true, name: "Maya", now: start), "Yours to take back · expires in 6 days")
        let moment = YapMeshWords.strip(attachment(.moment), isMine: false, name: "Maya", now: start)
        XCTAssertTrue(moment.hasPrefix("From Maya’s Ambient · "), moment)
        XCTAssertTrue(moment.hasSuffix(" · iPhone"), moment)
        let clip = attachment(.clip) { ($0.attribution.title, $0.attribution.start, $0.attribution.end) = ("Trip planning", 40, 130) }
        XCTAssertEqual(YapMeshWords.strip(clip, isMine: false, name: "Maya", now: start), "From Maya’s meeting “Trip planning” · 0:40 to 2:10")
        for kind in YapMeshAttachment.Kind.allCases {
            let read = try YapMeshAttachment(data: attachment(kind).data)
            XCTAssertEqual(read.attribution.owner, Data(repeating: 7, count: 32))
            XCTAssertEqual(read.attribution.time, start)
            XCTAssertEqual(read.attribution.source, .camera)
        }
    }

    func testWhoIsInItIsToldToTheSenderAndNamedOnlyWhenChosen() {
        let lines = [line("You", "Shall we?", 0), line("Maya", "Yes.", 2), line("Speaker 2", "Fine.", 4), line("maya", "Good.", 6)]
        XCTAssertEqual(YapMeshShare.notice(lines), "Includes 3 voices: you, Maya, and 1 other.")
        var outgoing = YapMeshShare.moment(lines, end: start + 8)!
        YapMeshShare.fill(&outgoing, with: lines, myName: "Ada", givesNames: false)
        XCTAssertEqual(outgoing.voices, 3)
        XCTAssertEqual(outgoing.names, ["Ada", "", ""])
        XCTAssertEqual(outgoing.transcript?.lines.map(\.voice), [0, 1, 2, 1])
        YapMeshShare.fill(&outgoing, with: lines, myName: "Ada", givesNames: true)
        XCTAssertEqual(outgoing.names, ["Ada", "Maya", ""])
        XCTAssertEqual(outgoing.source, .ambient)
        XCTAssertEqual(outgoing.time, start)
        XCTAssertEqual(YapMeshWords.voices(1, names: [], includesMe: true), "Includes 1 voice: you.")
        XCTAssertEqual(YapMeshWords.voices(2, names: ["Maya"], includesMe: true), "Includes 2 voices: you and Maya.")
        XCTAssertNil(YapMeshWords.voices(0, names: [], includesMe: false))
        XCTAssertNil(YapMeshShare.moment([], end: start))
    }

    /// Somebody in Ghost Mode came by at 60 seconds and was noticed at 75. What was heard in between was never kept.
    func testAMomentAcrossAGhostWindowHoldsNoneOfWhatWasHeldBack() throws {
        var quarantine = YapGhostQuarantine()
        quarantine.open(from: start + 60, at: start + 75)
        let heard = [
            YapTranscriptTurn(speaker: "You", text: "before", timestamp: start + 50),
            YapTranscriptTurn(speaker: "Speaker 1", text: "held back", timestamp: start + 65),
            YapTranscriptTurn(speaker: "You", text: "after", timestamp: start + 80)
        ]
        // As the timeline has it: `YapGhostQuarantine` is what keeps the rest out of it.
        let kept = heard.filter { !quarantine.contains($0.timestamp) }
        XCTAssertEqual(kept.map(\.text), ["before", "after"])
        let lines = kept.map { line($0.speaker, $0.text, $0.timestamp.timeIntervalSince(start)) }
        var outgoing = try XCTUnwrap(YapMeshShare.moment(lines, end: start + 85))
        YapMeshShare.fill(&outgoing, with: lines, myName: "Ada", givesNames: true)
        XCTAssertEqual(outgoing.transcript?.text, "before after")
        XCTAssertEqual(outgoing.voices, 1, "whoever was held back is not even counted")
        XCTAssertTrue(outgoing.file.isEmpty)
        // Neither the words nor who said them are in what goes over the link.
        XCTAssertNil(try XCTUnwrap(outgoing.transcript).data.range(of: Data("held".utf8)))
    }

    /// The same for the sound of a meeting. The delay before a file keeps what is held back from ever getting there.
    func testAClipAcrossAGhostWindowHoldsNoneOfTheHeldAudio() throws {
        var delay = YapMeetingAudioDelay(seconds: 30, sampleRate: 10), timeline = YapMeetingAudioTimeline(), file: [Float] = []
        func write(_ pieces: [YapMeetingAudioDelay.Piece]) {
            for piece in pieces {
                file += piece.samples
                timeline.append(seconds: Double(piece.samples.count) / 10, endingAt: piece.endingAt)
            }
        }
        // Each second is recorded as its own number. From 60 to 75 it is that of somebody in Ghost Mode.
        for second in 0..<120 where !(75..<90).contains(second) {
            if second == 90 { write(delay.takeAll()) }
            delay.append(.init(samples: Array(repeating: Float(second), count: 10), endingAt: start + Double(second) + 1))
            write(delay.due(at: start + Double(second) + 1))
            if second == 74 { delay.cut(from: start + 60) }
        }
        write(delay.takeAll())
        XCTAssertFalse(file.contains { (60..<75).contains($0) }, "the file never had it")
        let lines = [line("You", "before", 55), line("You", "after", 95), line("You", "later", 110)]
        let stretches = timeline.segments.map { YapMeshShare.Stretch(start: $0.startedAt, offset: $0.audioOffset, duration: $0.duration) }
        XCTAssertEqual(stretches.count, 2)
        let clip = try XCTUnwrap(YapMeshShare.clip(lines, from: 0, to: 1, startedAt: start, stretches: stretches))
        let audio = file[Int(clip.from * 10)..<Int(clip.to * 10)]
        XCTAssertEqual(Set(audio), Set((55..<60).map { Float($0) } + (90..<110).map { Float($0) }))
        XCTAssertEqual(clip.lines.map(\.text), ["before", "after"])
        XCTAssertEqual(clip.start, 55)
        XCTAssertEqual(clip.duration, 25, accuracy: 0.001)
    }

    func testAClipIsTwoMinutesAtMost() throws {
        let lines = (0..<40).map { line("You", "\($0)", Double($0) * 10) }
        let stretches = [YapMeshShare.Stretch(start: start, offset: 0, duration: 400)]
        let clip = try XCTUnwrap(YapMeshShare.clip(lines, from: 2, to: 39, startedAt: start, stretches: stretches))
        XCTAssertEqual([clip.from, clip.to], [20, 140])
        XCTAssertEqual(clip.lines.map(\.text), (2..<14).map(String.init), "and no words that are not to be heard in it")
        let silent = try XCTUnwrap(YapMeshShare.clip(lines, from: 2, to: 39, startedAt: start, stretches: []))
        XCTAssertEqual(silent.duration, 0)
        XCTAssertEqual(silent.lines.count, 12)
        XCTAssertNil(YapMeshShare.clip(lines, from: 5, to: 4, startedAt: start, stretches: []))
        XCTAssertNil(YapMeshShare.clip([], from: 0, to: 0, startedAt: start, stretches: []))
    }

    /// The iPhone hands on what is in the timeline and in the file, and reads neither the microphone nor a buffer.
    func testTheAppSharesOnlyWhatWasKept() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let media = try String(contentsOf: root.appendingPathComponent("Yap/Services/YapChatMediaService.swift"), encoding: .utf8)
        for word in ["recentlyRead", "speechService", "ambientBox", "YapGhost"] { XCTAssertFalse(media.contains(word), word) }
        XCTAssertTrue(media.contains("episode.turns"))
        XCTAssertTrue(media.contains("YapMeetingAudioRecorder.stored(for:"))
    }
}
