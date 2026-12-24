import XCTest
@testable import YapCore

/// Build 10, a meeting recorded on this iPhone.
///
///   Speakers   voiceprints are grouped as they arrive and gone over when the meeting
///              stops; a speaker can be given a name, and the name is still there after a
///              relaunch
///   Meanwhile  a speaker named while the stopped meeting is still being gone over keeps
///              the name; a meeting deleted in that time has nothing written for it
///   Voices     the model-free fingerprint tells a low voice from a high one and finds
///              nothing in noise
///   Covers     the same meeting always gets the same cover; six taps of "New Cover" show
///              six compositions; a cover is fills, glows and paths and nothing else
///   Deleted    a cover being drawn when its meeting is deleted is never written, and
///              neither is one asked for before the deletion
///   Room       a library with more meetings than there is room for covers settles: the
///              newest and the opened get one, once; removing a cover does not wait for
///              the directory to be gone through
///   Which      the Mac's cover unless the user asked for another; a photo while it may
///              be shown; nothing for a meeting still being recorded
///   App        every turn of a meeting gets its speaker; nothing measured of a voice
///              outlives the meeting; the new files are in the app and only there
final class YapBuild10MeetingTests: XCTestCase {

    // MARK: - Helpers

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild10-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build10.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    /// The same files, as a second launch would open them.
    private func reopened(_ store: YapSharedStore) -> YapSharedStore {
        YapSharedStore(
            customContainerURL: store.containerURL,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.build10.reopen.\(UUID().uuidString)")!,
            enableDarwinNotifications: false
        )
    }

    private let noon = Date(timeIntervalSince1970: 1_766_318_400)

    /// What the speaker model would give for one of a few made-up people: a direction
    /// of their own in 64 dimensions, a little off it on every utterance.
    private func embedding(person: Int, take: Int, noise: Double = 0.35, seconds: Double = 4) -> YapVoiceprint {
        var base = YapCoverRandom(seed: UInt64(1000 + person))
        var wobble = YapCoverRandom(seed: UInt64(person * 7919 + take * 104_729 + 13))
        let vector = (0..<64).map { _ in Float(base.range(-1, 1) + noise * wobble.range(-1, 1)) }
        return YapVoiceprint(engine: .neural, vector: vector, speechSeconds: seconds)
    }

    /// Two seconds of something like a voice: a pulse train at `pitch` with three
    /// resonances that move the way vowels do. Not speech, but periodic the way speech is.
    private func voice(pitch: Double, formants: (Double, Double, Double), seconds: Double = 2.4, seed: UInt64 = 1) -> [Float] {
        var random = YapCoverRandom(seed: seed)
        let rate = 16_000.0
        let count = Int(seconds * rate)
        var samples = [Float](repeating: 0, count: count)
        var phase = 0.0
        let wander = (random.range(0.6, 1.4), random.range(0, 6))
        for index in 0..<count {
            let time = Double(index) / rate
            // The pitch drifts a little, as anybody's does.
            let frequency = pitch * (1 + 0.025 * sin(2 * .pi * 3.1 * time + wander.1))
            phase += frequency / rate
            // The mouth moves between vowels a few times a second.
            let move = sin(2 * .pi * wander.0 * time)
            let first = formants.0 * (1 + 0.18 * move)
            let second = formants.1 * (1 - 0.14 * move)
            var value = 0.0
            var harmonic = 1.0
            while harmonic * frequency < 5_500 {
                let hertz = harmonic * frequency
                func bump(_ center: Double, _ width: Double) -> Double {
                    exp(-pow((hertz - center) / width, 2))
                }
                let gain = bump(first, 160) + 0.7 * bump(second, 220) + 0.4 * bump(formants.2, 300) + 0.04
                value += gain / harmonic.squareRoot() * sin(2 * .pi * harmonic * phase)
                harmonic += 1
            }
            samples[index] = Float(0.12 * value + 0.002 * random.range(-1, 1))
        }
        return samples
    }

    private func turn(_ speaker: String, _ text: String, session: UUID?, at offset: TimeInterval, origin: YapTurnOrigin? = nil) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: noon.addingTimeInterval(offset),
            source: session == nil ? .ambient : .meeting, sessionId: session, origin: origin
        )
    }

    // MARK: - Speakers: Clustering

    func testTwoVoicesBecomeTwoSpeakersInTheOrderTheyFirstSpoke() {
        var clusterer = YapMobileSpeakerClusterer(engine: .neural)
        // B speaks first, so B is "Speaker 1".
        let order = [1, 0, 1, 1, 0, 0, 1, 0, 0, 1, 0, 1]
        var live: [Int] = []
        var ids: [UUID] = []
        for (take, person) in order.enumerated() {
            let id = UUID()
            ids.append(id)
            live.append(clusterer.assign(embedding(person: person, take: take), turnID: id) ?? -1)
        }
        XCTAssertEqual(clusterer.speakerCount, 2)
        XCTAssertEqual(live, order.map { $0 == 1 ? 0 : 1 })
        let refined = clusterer.refined()
        XCTAssertEqual(refined.map(\.turnID), ids)
        XCTAssertEqual(refined.map(\.speaker), order.map { $0 == 1 ? 0 : 1 })
        XCTAssertEqual(YapSpeakerLabel.generated(0), "Speaker 1")
        XCTAssertEqual(YapSpeakerLabel.generated(1), "Speaker 2")
    }

    func testThreeVoicesAreThreeSpeakersWithEitherKindOfVoiceprint() {
        let order = [0, 1, 2, 0, 2, 1, 1, 0, 2, 2, 0, 1, 0, 1, 2, 2, 1, 0]
        for engine in YapSpeakerEngine.allCases {
            var clusterer = YapMobileSpeakerClusterer(engine: engine)
            var live: [Int] = []
            for (take, person) in order.enumerated() {
                let print = engine == .neural
                    ? embedding(person: person, take: take)
                    : YapVoiceFingerprint.scripted(voice: person, take: take)
                live.append(clusterer.assign(print, turnID: UUID()) ?? -1)
            }
            XCTAssertEqual(clusterer.speakerCount, 3, engine.rawValue)
            XCTAssertEqual(live, order, engine.rawValue)
            XCTAssertEqual(clusterer.refined().map(\.speaker), order, engine.rawValue)
        }
    }

    func testOneVoiceStaysOneSpeakerHoweverLongItTalks() {
        for engine in YapSpeakerEngine.allCases {
            var clusterer = YapMobileSpeakerClusterer(engine: engine)
            for take in 0..<60 {
                let print = engine == .neural
                    ? embedding(person: 4, take: take, seconds: Double(1 + take % 9))
                    : YapVoiceFingerprint.scripted(voice: 2, take: take, speechSeconds: Double(2 + take % 7))
                XCTAssertEqual(clusterer.assign(print, turnID: UUID()), 0, "\(engine.rawValue) take \(take)")
            }
            XCTAssertEqual(clusterer.speakerCount, 1, engine.rawValue)
            XCTAssertEqual(Set(clusterer.refined().map(\.speaker)), [0], engine.rawValue)
        }
    }

    func testCosineSimilarityAndFragmentsOfOneVoiceAreJoinedWhenTheMeetingStops() {
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([1, 0, 0], [1, 0, 0]), 1, accuracy: 1e-6)
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([1, 0, 0], [0, 1, 0]), 0, accuracy: 1e-6)
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([1, 0], [-1, 0]), -1, accuracy: 1e-6)
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([3, 4], [6, 8]), 1, accuracy: 1e-6)
        // Nothing to compare: not alike.
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([], []), 0)
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([1, 2], [1, 2, 3]), 0)
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine([0, 0], [1, 1]), 0)
        // Length does not matter to an embedding; distance is what matters to a fingerprint.
        XCTAssertEqual(YapMobileSpeakerClusterer.similarity([2, 0], [9, 0], engine: .neural), 1, accuracy: 1e-6)
        XCTAssertEqual(YapMobileSpeakerClusterer.similarity([2, 0], [2, 0], engine: .acoustic), 1, accuracy: 1e-6)
        XCTAssertLessThan(YapMobileSpeakerClusterer.similarity([2, 0], [9, 0], engine: .acoustic), 0.001)

        // A listener that is too particular hears one person as several while the
        // meeting runs...
        let strict = YapMobileSpeakerClusterer.Config(joinSimilarity: 0.93, mergeSimilarity: 0.6, absorbSimilarity: 0.4)
        var clusterer = YapMobileSpeakerClusterer(engine: .neural, config: strict)
        let order = [0, 0, 1, 0, 1, 1, 0, 1, 0, 0, 1, 1]
        for (take, person) in order.enumerated() {
            clusterer.assign(embedding(person: person, take: take, noise: 0.5), turnID: UUID())
        }
        XCTAssertGreaterThan(clusterer.speakerCount, 2)
        // ...and puts them back together once it has heard everything.
        let refined = clusterer.refined().map(\.speaker)
        XCTAssertEqual(refined, order)
        XCTAssertEqual(Set(refined).count, 2)
    }

    func testAShortWordNeverStartsASpeakerAndAStrayGoesToWhoeverItSoundsLike() {
        var clusterer = YapMobileSpeakerClusterer(engine: .neural)
        XCTAssertEqual(clusterer.assign(embedding(person: 0, take: 0), turnID: UUID()), 0)
        XCTAssertEqual(clusterer.assign(embedding(person: 1, take: 1), turnID: UUID()), 1)
        // "Yeah." from somebody else entirely: too little to say who. It is counted with
        // one of the two there are.
        let short = clusterer.assign(embedding(person: 5, take: 2, seconds: 0.5), turnID: UUID())
        XCTAssertNotNil(short)
        XCTAssertEqual(clusterer.speakerCount, 2)
        // The very first utterance is somebody, however short.
        var fresh = YapMobileSpeakerClusterer(engine: .neural)
        XCTAssertEqual(fresh.assign(embedding(person: 3, take: 0, seconds: 0.4), turnID: UUID()), 0)

        // A voiceprint of the other kind, or an empty one, belongs to nobody.
        XCTAssertNil(clusterer.assign(YapVoiceFingerprint.scripted(voice: 0, take: 0), turnID: UUID()))
        XCTAssertNil(clusterer.assign(YapVoiceprint(engine: .neural, vector: [], speechSeconds: 3), turnID: UUID()))
        XCTAssertNil(clusterer.assign(YapVoiceprint(engine: .neural, vector: [.nan, 1], speechSeconds: 3), turnID: UUID()))
        XCTAssertNil(clusterer.assign(YapVoiceprint(engine: .neural, vector: [0, 0, 0], speechSeconds: 3), turnID: UUID()))
        XCTAssertEqual(clusterer.observationCount, 3)

        // Never more speakers than the room is allowed to hold, and never more
        // voiceprints kept than the limit.
        var crowded = YapMobileSpeakerClusterer(
            engine: .neural,
            config: .init(joinSimilarity: 0.46, mergeSimilarity: 0.58, absorbSimilarity: 0.36, maxSpeakers: 3, maxObservations: 10)
        )
        for person in 0..<9 {
            crowded.assign(embedding(person: person, take: person), turnID: UUID())
        }
        XCTAssertEqual(crowded.speakerCount, 3)
        for take in 0..<30 {
            crowded.assign(embedding(person: 0, take: 100 + take), turnID: UUID())
        }
        XCTAssertEqual(crowded.observationCount, 10)

        // A deleted turn is forgotten.
        var forgetful = YapMobileSpeakerClusterer(engine: .neural)
        let id = UUID()
        forgetful.assign(embedding(person: 0, take: 0), turnID: id)
        forgetful.remove(turnID: id)
        XCTAssertTrue(forgetful.isEmpty)
        XCTAssertEqual(forgetful.refined(), [])
    }

    // MARK: - Speakers: One Meeting

    func testAMeetingNamesItsSpeakersAndANameGivenMeanwhileIsKept() {
        let meeting = UUID()
        var session = YapMeetingSpeakerSession(meetingID: meeting)
        XCTAssertNil(session.engine)
        XCTAssertFalse(session.hasVoiceprints)
        // With nothing measured yet, a turn is still somebody's.
        XCTAssertEqual(session.speaker(for: nil, turnID: UUID()), "Speaker 1")

        var current: [UUID: String] = [:]
        func say(_ person: Int, _ take: Int) -> String {
            let id = UUID()
            let name = session.speaker(for: embedding(person: person, take: take), turnID: id)
            current[id] = name
            return name
        }
        XCTAssertEqual(say(0, 0), "Speaker 1")
        XCTAssertEqual(say(1, 1), "Speaker 2")
        XCTAssertEqual(say(0, 2), "Speaker 1")
        XCTAssertEqual(session.engine, .neural)
        XCTAssertEqual(session.speakerCount, 2)
        // Too short to measure: whoever spoke last.
        XCTAssertEqual(session.speaker(for: nil, turnID: UUID()), "Speaker 1")

        // Named while the meeting is still going: the next thing they say has the name.
        session.rename(from: "speaker 2", to: "  Raj \n")
        for (id, name) in current where name == "Speaker 2" { current[id] = "Raj" }
        XCTAssertEqual(say(1, 3), "Raj")
        XCTAssertEqual(say(2, 4), "Speaker 3")
        XCTAssertEqual(say(0, 5), "Speaker 1")

        // When it stops, Raj is still Raj, and the others are numbered round him in the
        // order they first spoke.
        let changed = session.refinedLabels(current: current)
        XCTAssertEqual(Set(changed.values), ["Speaker 2"], "only the third voice moves up a number")
        var settled = current
        for (id, name) in changed { settled[id] = name }
        XCTAssertEqual(Set(settled.values), ["Speaker 1", "Raj", "Speaker 2"])
        // A turn that is no longer in the transcript is not given a name.
        XCTAssertTrue(session.refinedLabels(current: [:]).isEmpty)
    }

    func testSpeakerNamesAreCleanedAndGeneratedOnesAreTold() {
        for name in ["Speaker", "speaker 1", " Speaker 12 ", "SPEAKER 3"] {
            XCTAssertTrue(YapSpeakerLabel.isGenerated(name), name)
        }
        for name in ["Raj", "Speaker Raj", "Speaker 1a", "You", "Remote", ""] {
            XCTAssertFalse(YapSpeakerLabel.isGenerated(name), name)
        }
        XCTAssertEqual(YapSpeakerLabel.cleaned("  Raj\nKumar  "), "Raj Kumar")
        XCTAssertNil(YapSpeakerLabel.cleaned("  \n "))
        XCTAssertEqual(YapSpeakerLabel.cleaned(String(repeating: "x", count: 90))?.count, YapSpeakerLabel.nameLimit)
    }

    // MARK: - Speakers: Renaming, Kept

    func testRenamingASpeakerChangesEveryTurnOfTheirsInThatMeetingAndIsThereAfterARelaunch() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let meeting = UUID()
        let other = UUID()
        store.saveTurns([
            turn("Speaker 1", "Let's start.", session: meeting, at: 0),
            turn("Speaker 2", "Ready when you are.", session: meeting, at: 10),
            turn("Speaker 1", "First item is the launch date.", session: meeting, at: 20),
            turn("Speaker 1", "Another meeting altogether.", session: other, at: 30),
            turn("Speaker 1", "Heard by Ambient Listening.", session: nil, at: 40),
            turn("Speaker 1", "Heard on the Mac.", session: meeting, at: 50, origin: .mac),
        ])
        let id = YapMeetingLibrary.localID(meeting)

        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "speaker 1 ", to: " Raj "), 2)
        func speakers(_ store: YapSharedStore) -> [String] { store.loadTurns().map(\.speaker) }
        XCTAssertEqual(speakers(store), ["Raj", "Speaker 2", "Raj", "Speaker 1", "Speaker 1", "Speaker 1"])
        // A second launch reads the same names.
        XCTAssertEqual(speakers(reopened(store)), ["Raj", "Speaker 2", "Raj", "Speaker 1", "Speaker 1", "Speaker 1"])
        // Nothing but the name was touched.
        XCTAssertEqual(store.loadTurns().map(\.text).first, "Let's start.")

        // Done twice it changes nothing; an empty name changes nothing; a meeting that
        // is not one of this iPhone's has no turns here to rename.
        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "Speaker 1", to: "Raj"), 0)
        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "Raj", to: "   "), 0)
        XCTAssertEqual(store.renameSpeaker(inMeetingID: "sample-mac-customer-call", from: "Raj", to: "Ravi"), 0)
        XCTAssertEqual(speakers(store).first, "Raj")

        // Given the name somebody else in the meeting has, the two are one person.
        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "Speaker 2", to: "Raj"), 1)
        let entry = YapMeetingLibrary.entries(
            sessions: [YapMeetingSession(id: meeting, title: "Sync", startedAt: noon, endedAt: noon.addingTimeInterval(60), isActive: false)],
            vibes: [], turns: reopened(store).loadTurns()
        ).first
        XCTAssertEqual(entry?.speakers, ["Raj"])
    }

    // MARK: - Speakers: Named Or Deleted While Being Gone Over

    /// A meeting of three voices as the app has it when it stops: its turns in the
    /// store under the names they got as they were said, and the session that heard them.
    private func recordedMeeting(
        in store: YapSharedStore, session meeting: UUID, voices order: [Int]
    ) -> (session: YapMeetingSpeakerSession, turns: [YapTranscriptTurn]) {
        var session = YapMeetingSpeakerSession(meetingID: meeting)
        var turns: [YapTranscriptTurn] = []
        for (take, person) in order.enumerated() {
            let id = UUID()
            let name = session.speaker(for: embedding(person: person, take: take), turnID: id)
            turns.append(YapTranscriptTurn(
                id: id, speaker: name, text: "Turn \(take).", timestamp: noon.addingTimeInterval(Double(take) * 10),
                source: .meeting, sessionId: meeting
            ))
        }
        store.saveTurns(store.loadTurns() + turns)
        return (session, turns)
    }

    private func names(_ store: YapSharedStore, in meeting: UUID) -> [String] {
        store.loadTurns().filter { $0.sessionId == meeting }.map(\.speaker)
    }

    func testASpeakerNamedWhileTheMeetingIsBeingGoneOverKeepsTheName() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let meeting = UUID()
        let id = YapMeetingLibrary.localID(meeting)
        var (session, turns) = recordedMeeting(in: store, session: meeting, voices: [0, 1, 2, 0, 1, 2, 2])
        XCTAssertEqual(names(store, in: meeting), ["Speaker 1", "Speaker 2", "Speaker 3", "Speaker 1", "Speaker 2", "Speaker 3", "Speaker 3"])

        // The second voice was named while the meeting was still being recorded.
        session.rename(from: "Speaker 2", to: "Raj")
        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "Speaker 2", to: "Raj"), 2)

        // The meeting stops. What the app did until now: note what everybody is called...
        let noted = Dictionary(uniqueKeysWithValues: store.loadTurns().map { ($0.id, $0.speaker) })
        // ...and go over the voices, away from the main thread, which takes a moment.
        let assignments = session.refinedAssignments()
        XCTAssertEqual(assignments.map(\.speaker), [0, 1, 2, 0, 1, 2, 2])

        // In that moment the user names the third voice.
        session.rename(from: "Speaker 3", to: "Maya")
        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "Speaker 3", to: "Maya"), 3)

        // The names worked out from what was noted are out of date: they call the third
        // voice "Speaker 2", the number left over once Raj has a name, and writing them
        // down is what used to take "Maya" away again.
        let stale = YapMeetingSpeakerSession.labels(for: assignments, current: noted)
        XCTAssertEqual(stale, [turns[2].id: "Speaker 2", turns[5].id: "Speaker 2", turns[6].id: "Speaker 2"])

        // Read when they are written, the names are the ones there are now.
        XCTAssertEqual(store.settleSpeakers(assignments, inSession: meeting), 0)
        let kept = ["Speaker 1", "Raj", "Maya", "Speaker 1", "Raj", "Maya", "Maya"]
        XCTAssertEqual(names(store, in: meeting), kept)
        XCTAssertEqual(names(reopened(store), in: meeting), kept)
        // Done again it is the same.
        XCTAssertEqual(store.settleSpeakers(assignments, inSession: meeting), 0)
        XCTAssertEqual(names(reopened(store), in: meeting), kept)
    }

    func testAVoiceHeardAsTwoIsJoinedRoundTheNameGivenMeanwhile() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let meeting = UUID()
        let id = YapMeetingLibrary.localID(meeting)
        // The first voice, the second, and one turn that was put down under the wrong
        // one of them as it was said.
        let (session, turns) = recordedMeeting(in: store, session: meeting, voices: [0, 1, 0, 1, 0])
        var stored = store.loadTurns()
        stored[4].speaker = "Speaker 2"
        store.saveTurns(stored)

        let assignments = session.refinedAssignments()
        XCTAssertEqual(assignments.map(\.speaker), [0, 1, 0, 1, 0])
        // Named while that was being worked out: "Speaker 2", three turns of it.
        XCTAssertEqual(store.renameSpeaker(inMeetingID: id, from: "Speaker 2", to: "Raj"), 3)

        // The turn that was the first voice's all along goes back to them; the name
        // stays with the voice that has most of it.
        XCTAssertEqual(store.settleSpeakers(assignments, inSession: meeting), 1)
        XCTAssertEqual(names(reopened(store), in: meeting), ["Speaker 1", "Raj", "Speaker 1", "Raj", "Speaker 1"])
        XCTAssertEqual(store.loadTurns().map(\.id), turns.map(\.id))

        // Two voices the user gave one name to, to make them one person, stay one person.
        let both = UUID()
        let (pair, _) = recordedMeeting(in: store, session: both, voices: [3, 4, 3, 4])
        let heard = pair.refinedAssignments()
        XCTAssertEqual(store.renameSpeaker(inMeetingID: YapMeetingLibrary.localID(both), from: "Speaker 1", to: "Asha"), 2)
        XCTAssertEqual(store.renameSpeaker(inMeetingID: YapMeetingLibrary.localID(both), from: "Speaker 2", to: "Asha"), 2)
        XCTAssertEqual(store.settleSpeakers(heard, inSession: both), 0)
        XCTAssertEqual(names(reopened(store), in: both), ["Asha", "Asha", "Asha", "Asha"])
    }

    func testAMeetingDeletedWhileItIsBeingGoneOverHasNothingWrittenForIt() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let meeting = UUID()
        let other = UUID()
        let (session, turns) = recordedMeeting(in: store, session: meeting, voices: [0, 1, 2, 0, 1, 2])
        let (_, others) = recordedMeeting(in: store, session: other, voices: [5, 6, 5])
        let assignments = session.refinedAssignments()
        XCTAssertFalse(assignments.isEmpty)

        // Deleted while its voices were being gone over.
        store.deleteTurns(ids: turns.map(\.id))
        let before = store.loadTurns()
        XCTAssertEqual(before.map(\.id), others.map(\.id))

        XCTAssertEqual(store.settleSpeakers(assignments, inSession: meeting), 0)
        XCTAssertEqual(store.loadTurns(), before)
        XCTAssertTrue(names(reopened(store), in: meeting).isEmpty)
        XCTAssertEqual(names(reopened(store), in: other), ["Speaker 1", "Speaker 2", "Speaker 1"])

        // What was worked out for one meeting never names a turn of another, even one
        // it has the id of.
        let foreign = others.enumerated().map { YapMobileSpeakerClusterer.Assignment(turnID: $1.id, speaker: 2 - $0) }
        XCTAssertEqual(store.settleSpeakers(foreign, inSession: meeting), 0)
        XCTAssertEqual(YapMeetingSpeakers.settling(before, foreign, inSession: meeting).changed, 0)
        XCTAssertEqual(store.loadTurns(), before)
        // Nothing heard, nothing written.
        XCTAssertEqual(store.settleSpeakers([], inSession: other), 0)
        XCTAssertEqual(store.loadTurns(), before)
    }

    func testTalkShareIsEachSpeakersPartOfTheWordsInTheOrderTheySpoke() {
        let meeting = UUID()
        let turns = [
            turn("Maya", "one two three four five six", session: meeting, at: 0),
            turn("You", "one two", session: meeting, at: 5),
            turn("maya", "one two", session: meeting, at: 9),
        ]
        let shares = YapMeetingSpeakers.shares(turns: turns)
        XCTAssertEqual(shares.map(\.speaker), ["Maya", "You"])
        XCTAssertEqual(shares.map(\.words), [8, 2])
        XCTAssertEqual(shares.map(\.turns), [2, 1])
        XCTAssertEqual(shares.map(\.fraction).reduce(0, +), 1, accuracy: 1e-9)
        XCTAssertEqual(shares.map(\.percentLabel), ["80%", "20%"])
        XCTAssertEqual(YapMeetingSpeakers.shares(turns: []), [])
        // Somebody who said one word in a thousand is not shown as having said nothing.
        let quiet = YapSpeakerTalkShare(speaker: "Priya", words: 1, turns: 1, fraction: 0.001)
        XCTAssertEqual(quiet.percentLabel, "1%")
    }

    func testAMeetingSavedBeforeSpeakersWereToldApartStillOpens() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func session(_ extra: String) throws -> YapMeetingSession {
            let json = """
            {"id":"\(UUID().uuidString)","title":"Sync","startedAt":"2026-12-20T10:00:00Z","isActive":false,\
            "participants":["You"],"notes":"n"\(extra)}
            """
            return try decoder.decode(YapMeetingSession.self, from: Data(json.utf8))
        }
        XCTAssertNil(try session("").speakerEngine)
        XCTAssertEqual(try session(",\"speakerEngine\":\"acoustic\"").speakerEngine, .acoustic)
        XCTAssertEqual(try session(",\"speakerEngine\":\"neural\"").speakerEngine, .neural)
        // A kind of engine a later build knows and this one does not costs nothing.
        XCTAssertNil(try session(",\"speakerEngine\":\"quantum\"").speakerEngine)
        XCTAssertEqual(try session(",\"speakerEngine\":7").title, "Sync")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let saved = YapMeetingSession(title: "A", startedAt: noon, speakerEngine: .neural)
        XCTAssertEqual(try decoder.decode(YapMeetingSession.self, from: encoder.encode(saved)), saved)
    }

    // MARK: - Voices

    func testTheFingerprintTellsALowVoiceFromAHighOneAndFindsNothingInNoise() throws {
        let low = (140.0, 620.0, 1_150.0)
        let high = (230.0, 780.0, 1_900.0)
        let lowOne = try XCTUnwrap(YapVoiceFingerprint.measure(samples: voice(pitch: 112, formants: (low.1, low.2, 2_500), seed: 1)))
        let lowTwo = try XCTUnwrap(YapVoiceFingerprint.measure(samples: voice(pitch: 114, formants: (low.1, low.2, 2_500), seed: 2)))
        let highOne = try XCTUnwrap(YapVoiceFingerprint.measure(samples: voice(pitch: 221, formants: (high.1, high.2, 2_900), seed: 3)))
        // The pitch is read to within a few percent, and not an octave off.
        XCTAssertEqual(lowOne.pitch, 112, accuracy: 6)
        XCTAssertEqual(lowTwo.pitch, 114, accuracy: 6)
        XCTAssertEqual(highOne.pitch, 221, accuracy: 10)
        XCTAssertGreaterThan(lowOne.voicedSeconds, 1.5)
        XCTAssertEqual(lowOne.cepstrum.count, 12)

        func alike(_ a: YapVoiceFingerprint.Measurement, _ b: YapVoiceFingerprint.Measurement) -> Float {
            YapMobileSpeakerClusterer.similarity(
                YapVoiceFingerprint.vector(a), YapVoiceFingerprint.vector(b), engine: .acoustic
            )
        }
        let config = YapMobileSpeakerClusterer.Config.acoustic
        XCTAssertGreaterThan(alike(lowOne, lowTwo), config.joinSimilarity)
        XCTAssertLessThan(alike(lowOne, highOne), config.absorbSimilarity)

        // And through the whole of it: two voices taking turns come out as two speakers.
        var clusterer = YapMobileSpeakerClusterer(engine: .acoustic)
        var heard: [Int] = []
        for take in 0..<6 {
            let isLow = take % 2 == 0
            let samples = voice(
                pitch: isLow ? 110 + Double(take) : 224 - Double(take),
                formants: isLow ? (low.1, low.2, 2_500) : (high.1, high.2, 2_900),
                seed: UInt64(20 + take)
            )
            let print = try XCTUnwrap(YapVoiceFingerprint.voiceprint(samples: samples))
            XCTAssertEqual(print.engine, .acoustic)
            XCTAssertEqual(print.vector.count, YapVoiceFingerprint.dimensions)
            heard.append(clusterer.assign(print, turnID: UUID()) ?? -1)
        }
        XCTAssertEqual(heard, [0, 1, 0, 1, 0, 1])

        // Nothing to measure in silence, in noise, in a click, or at another sample rate.
        XCTAssertNil(YapVoiceFingerprint.voiceprint(samples: []))
        XCTAssertNil(YapVoiceFingerprint.voiceprint(samples: [Float](repeating: 0, count: 32_000)))
        var random = YapCoverRandom(seed: 9)
        let noise = (0..<32_000).map { _ in Float(random.range(-0.2, 0.2)) }
        XCTAssertNil(YapVoiceFingerprint.voiceprint(samples: noise))
        XCTAssertNil(YapVoiceFingerprint.voiceprint(samples: Array(voice(pitch: 120, formants: (600, 1_200, 2_500)).prefix(1_200))))
        XCTAssertNil(YapVoiceFingerprint.voiceprint(samples: voice(pitch: 120, formants: (600, 1_200, 2_500)), sampleRate: 48_000))
    }

    func testAScriptedVoiceIsTheSameVoiceOnEveryTakeAndNotAnotherOnes() {
        let config = YapMobileSpeakerClusterer.Config.acoustic
        for voice in 0..<6 {
            let first = YapVoiceFingerprint.scripted(voice: voice, take: 1)
            XCTAssertEqual(first, YapVoiceFingerprint.scripted(voice: voice, take: 1))
            for take in 2..<12 {
                let again = YapVoiceFingerprint.scripted(voice: voice, take: take)
                XCTAssertGreaterThan(
                    YapMobileSpeakerClusterer.similarity(first.vector, again.vector, engine: .acoustic), config.joinSimilarity
                )
            }
            for other in 0..<6 where other != voice {
                let theirs = YapVoiceFingerprint.scripted(voice: other, take: 1)
                XCTAssertLessThan(
                    YapMobileSpeakerClusterer.similarity(first.vector, theirs.vector, engine: .acoustic), config.absorbSimilarity
                )
            }
        }
    }

    // MARK: - Covers: Recipes

    private let moods: [YapVibeMood?] = [.neutral, .happy, .surprised, .sad, .angry, nil]

    private func fingerprint(
        _ id: String = "iphone-0b8e6c0e-3f8f-4d0a-9c4e-1b6c2a7d9e10",
        mood: YapVibeMood? = .happy,
        speakers: Int = 3,
        duration: Double = 1_450,
        hour: Int = 14
    ) -> YapMeetingCoverFingerprint {
        YapMeetingCoverFingerprint(
            meetingID: id,
            title: "Design Review",
            dominantMood: mood,
            moodShares: mood.map { [($0, 0.6), (.neutral, 0.3), (.sad, 0.1)] } ?? [],
            speakerCount: speakers,
            durationSeconds: duration,
            hour: hour,
            sounds: ["Laughter", "Typing"]
        )
    }

    func testTheSameMeetingAlwaysGetsTheSameCover() {
        for mood in moods {
            for variant in 0..<8 {
                let first = YapMeetingCoverArt.recipe(for: fingerprint(mood: mood), variant: variant)
                let again = YapMeetingCoverArt.recipe(for: fingerprint(mood: mood), variant: variant)
                XCTAssertEqual(first, again, "\(mood?.rawValue ?? "none") \(variant)")
                XCTAssertEqual(first.signature, YapMeetingCoverArt.signature(for: fingerprint(mood: mood), variant: variant))
                XCTAssertEqual(first.style, YapMeetingCoverArt.style(for: fingerprint(mood: mood), variant: variant))
                XCTAssertEqual(first.palette, YapMeetingCoverArt.palette(for: fingerprint(mood: mood), variant: variant))
            }
        }
        // Another meeting, another cover; a minute more of the same meeting, the same one.
        let one = YapMeetingCoverArt.recipe(for: fingerprint("iphone-a"))
        let two = YapMeetingCoverArt.recipe(for: fingerprint("iphone-b"))
        XCTAssertNotEqual(one.signature, two.signature)
        XCTAssertNotEqual(one.passes, two.passes)
        XCTAssertEqual(fingerprint(duration: 1_450), fingerprint(duration: 1_510))
        XCTAssertNotEqual(
            YapMeetingCoverArt.signature(for: fingerprint(mood: .happy)), YapMeetingCoverArt.signature(for: fingerprint(mood: .angry))
        )
        XCTAssertNotEqual(
            YapMeetingCoverArt.signature(for: fingerprint(hour: 9)), YapMeetingCoverArt.signature(for: fingerprint(hour: 22))
        )
        // The title only stands in for an id that is missing: a rename keeps the cover.
        var renamed = fingerprint()
        renamed.title = "Design Review, Renamed"
        XCTAssertEqual(YapMeetingCoverArt.signature(for: renamed), YapMeetingCoverArt.signature(for: fingerprint()))
        XCTAssertNotEqual(
            YapMeetingCoverArt.signature(for: YapMeetingCoverFingerprint(meetingID: "", title: "A")),
            YapMeetingCoverArt.signature(for: YapMeetingCoverFingerprint(meetingID: "", title: "B"))
        )
        // A negative variant is the first cover.
        XCTAssertEqual(YapMeetingCoverArt.recipe(for: fingerprint(), variant: -3), YapMeetingCoverArt.recipe(for: fingerprint(), variant: 0))
    }

    func testSixTapsOfNewCoverShowSixCompositions() {
        XCTAssertGreaterThanOrEqual(YapMeetingCoverStyle.allCases.count, 6)
        XCTAssertEqual(Set(YapMeetingCoverStyle.allCases.map(\.displayName)).count, YapMeetingCoverStyle.allCases.count)
        XCTAssertEqual(YapMeetingCoverStyle.allCases.map(\.displayName), [
            "Optical Prism", "Nocturne Horizon", "Acoustic Rings", "Architectural Light", "Liquid Glass Caustics", "Botanical Shadow",
        ])
        for mood in moods {
            // Every style is on every mood's list, once.
            let order = YapMeetingCoverStyle.order(for: mood)
            XCTAssertEqual(order.count, YapMeetingCoverStyle.allCases.count)
            XCTAssertEqual(Set(order), Set(YapMeetingCoverStyle.allCases))
            for id in ["iphone-a", "iphone-b", "iphone-c", "sample-mac-investor-update"] {
                let print = fingerprint(id, mood: mood)
                let styles = (0..<6).map { YapMeetingCoverArt.style(for: print, variant: $0) }
                XCTAssertEqual(Set(styles), Set(YapMeetingCoverStyle.allCases), "\(mood?.rawValue ?? "none") \(id)")
                let signatures = (0..<12).map { YapMeetingCoverArt.signature(for: print, variant: $0) }
                XCTAssertEqual(Set(signatures).count, 12)
                // The first cover is one of the three that suit the mood best.
                XCTAssertTrue(order.prefix(3).contains(styles[0]))
                // Round the styles once, the colors have moved on.
                XCTAssertEqual(styles[0], YapMeetingCoverArt.style(for: print, variant: 6))
                XCTAssertNotEqual(
                    YapMeetingCoverArt.recipe(for: print, variant: 0).passes, YapMeetingCoverArt.recipe(for: print, variant: 6).passes
                )
            }
        }
        // Meetings in one mood do not all open on one composition.
        for mood in moods {
            let first = Set((0..<40).map { YapMeetingCoverArt.style(for: fingerprint("iphone-\($0)", mood: mood)) })
            XCTAssertEqual(first.count, 3, mood?.rawValue ?? "none")
        }
        // Different moods open on different compositions.
        XCTAssertGreaterThanOrEqual(Set(moods.map { YapMeetingCoverStyle.order(for: $0)[0] }).count, 5)
    }

    func testACoverIsFillsGlowsAndPathsFromEdgeToEdgeOnADarkGround() {
        var seen = Set<YapMeetingCoverStyle>()
        for mood in moods {
            for variant in 0..<6 {
                for (id, speakers, hour) in [("iphone-a", 1, 7), ("iphone-b", 6, 23), ("sample-mac-customer-call", 0, 18)] {
                    let recipe = YapMeetingCoverArt.recipe(
                        for: fingerprint(id, mood: mood, speakers: speakers, duration: Double(variant) * 900, hour: hour),
                        variant: variant
                    )
                    let name = "\(recipe.style.rawValue) \(mood?.rawValue ?? "none") \(id)"
                    seen.insert(recipe.style)
                    XCTAssertGreaterThanOrEqual(recipe.passes.count, 4, name)
                    XCTAssertLessThanOrEqual(recipe.passes.count, 60, name)
                    XCTAssertGreaterThanOrEqual(recipe.layerCount, 10, name)
                    XCTAssertLessThanOrEqual(recipe.layerCount, 400, name)

                    // Full bleed: the first thing drawn covers the whole square, opaquely.
                    let ground = recipe.passes[0]
                    XCTAssertEqual(ground.blend, .normal, name)
                    XCTAssertEqual(ground.blur, 0, name)
                    XCTAssertEqual(ground.opacity, 1, name)
                    XCTAssertEqual(ground.layers.first?.shape, .fill, name)
                    XCTAssertEqual(ground.layers.first?.stops.allSatisfy { $0.alpha == 1 }, true, name)
                    // Dark-grounded: what is under everything is nearly black, with a tint.
                    XCTAssertLessThan(recipe.palette.ground.luminance, 0.1, name)
                    XCTAssertGreaterThan(recipe.palette.spark.luminance, recipe.palette.body.luminance, name)
                    XCTAssertFalse(recipe.palette.tones.isEmpty, name)

                    XCTAssertTrue((0...1).contains(recipe.grain), name)
                    XCTAssertTrue((0...1).contains(recipe.vignette), name)
                    for pass in recipe.passes {
                        XCTAssertTrue((0...0.15).contains(pass.blur), name)
                        XCTAssertTrue((0...1).contains(pass.opacity) && pass.opacity > 0, name)
                        XCTAssertFalse(pass.layers.isEmpty, name)
                        for layer in pass.layers {
                            XCTAssertFalse(layer.stops.isEmpty, name)
                            for stop in layer.stops {
                                XCTAssertTrue((0...1).contains(stop.alpha) && (0...1).contains(stop.location), name)
                            }
                            XCTAssertEqual(layer.stops.map(\.location), layer.stops.map(\.location).sorted(), name)
                            // The whole vocabulary of a cover. There is no case for a
                            // letter, a face or a picture, and this switch would stop
                            // compiling the day one was added.
                            var points = [layer.from, layer.to]
                            switch layer.shape {
                            case .fill:
                                break
                            case .glow(let center, let radius):
                                points.append(center)
                                XCTAssertTrue(radius > 0 && radius < 2, name)
                            case .path(let path, _, let stroke, _):
                                XCTAssertGreaterThanOrEqual(path.count, 2, name)
                                points += path
                                if let stroke { XCTAssertTrue(stroke > 0 && stroke < 0.05, name) }
                            }
                            for point in points {
                                XCTAssertTrue(point.x.isFinite && point.y.isFinite, name)
                                XCTAssertTrue((-1.5...2.5).contains(point.x) && (-1.5...2.5).contains(point.y), name)
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(seen, Set(YapMeetingCoverStyle.allCases))
    }

    func testTheRendererDrawsShapesAndNothingElse() throws {
        let renderer = code(try source("Yap/Services/YapMeetingCoverRenderer.swift"))
        // Nothing that sets type, loads a picture, or looks for a person.
        for banned in [
            "import UIKit", "import SwiftUI", "import Vision", "import CoreText", "import AVFoundation", "import CoreML",
            "NSAttributedString", "CTLine", "CTFrame", "UIFont", "showText", "drawText", "UIImage", "contentsOfFile",
            "CGImageSourceCreate", "VNDetect", "CIDetector", "CIQRCode", "CITextImageGenerator", "CIAttributedText",
        ] {
            XCTAssertFalse(renderer.contains(banned), banned)
        }
        // What it is made with: Core Graphics for the shapes, Core Image for the light.
        for used in [
            "drawLinearGradient", "drawRadialGradient", "replacePathWithStrokedPath", "applyingGaussianBlur",
            "CIScreenBlendMode", "CIHardLightBlendMode", "CISoftLightBlendMode", "CIMultiplyBlendMode", "CIAdditionCompositing",
            "CIRadialGradient", "CIRandomGenerator", "CIColorControls", ".useSoftwareRenderer: software",
        ] {
            XCTAssertTrue(renderer.contains(used), used)
        }
        // Every blend a recipe can ask for is one the renderer knows.
        for blend in YapCoverPass.Blend.allCases {
            XCTAssertTrue(renderer.contains("case .\(blend.rawValue)"), blend.rawValue)
        }
        XCTAssertEqual(YapMeetingCoverArt.pixels, 1024)

        // The recipe itself is arithmetic: nothing in it can draw.
        let art = code(try source("YapCore/Sources/YapCore/YapMeetingCoverArt.swift"))
        XCTAssertTrue(art.hasPrefix("import Foundation"))
        XCTAssertEqual(art.components(separatedBy: "\nimport ").count - 1, 0)
    }

    func testACoversColorsFollowItsMoodAndItsHour() {
        let calm = YapMeetingCoverArt.palette(for: fingerprint(mood: .neutral))
        let heated = YapMeetingCoverArt.palette(for: fingerprint(mood: .angry))
        XCTAssertTrue(YapMeetingCoverArt.triadNames(for: .neutral).contains(calm.name))
        XCTAssertTrue(YapMeetingCoverArt.triadNames(for: .angry).contains(heated.name))
        XCTAssertNotEqual(calm.name, heated.name)
        // Every ground named is one of the ten curated ones.
        let curated = Set(YapCuratedCovers.triads.map(\.name))
        for mood in moods {
            XCTAssertTrue(Set(YapMeetingCoverArt.triadNames(for: mood)).isSubset(of: curated))
        }
        // The same meeting at night is darker than at noon.
        let noon = YapMeetingCoverArt.palette(for: fingerprint(hour: 12))
        let night = YapMeetingCoverArt.palette(for: fingerprint(hour: 23))
        XCTAssertEqual(noon.name, night.name)
        XCTAssertGreaterThan(noon.body.luminance, night.body.luminance)
        // One tone per tenth of the meeting, so a mood that was most of it is most of
        // the colors.
        XCTAssertEqual(calm.tones.count, 10)
        XCTAssertEqual(YapMeetingCoverArt.palette(for: fingerprint(mood: nil)).tones.count, 3)
        // As a Vibes palette: the body, the ground, the glow.
        XCTAssertEqual(calm.vibesPalette, YapVibesPalette(dominant: calm.body, secondary: calm.ground, accent: calm.glow))
        XCTAssertTrue(calm.vibesPalette.dominant.hex.hasPrefix("#"))

        // What it is made from is kept coarse.
        let print = fingerprint(speakers: 40, duration: 99_999, hour: 3)
        XCTAssertEqual(print.speakers, 6)
        XCTAssertEqual(print.length, 3)
        XCTAssertEqual(print.daypart, .night)
        XCTAssertEqual(print.sounds, ["laughter", "typing"])
        XCTAssertEqual(print.moods.map(\.tenths), [6, 3, 1])
        XCTAssertEqual(print.moods.first?.mood, .happy)
        XCTAssertEqual([5, 9, 16, 20].map { YapMeetingCoverFingerprint.Daypart(hour: $0) }, [.dawn, .day, .dusk, .night])
        XCTAssertLessThan(fingerprint(mood: .neutral).energy, fingerprint(mood: .angry).energy)
        XCTAssertTrue((0...1).contains(fingerprint(mood: .angry).energy))
    }

    func testEveryPointOfThePoolIsInExactlyOneCell() {
        var random = YapCoverRandom(seed: 5)
        let sites = (0..<25).map { _ in YapCoverPoint(random.range(-0.2, 1.2), random.range(-0.2, 1.2)) }
        func area(_ polygon: [YapCoverPoint]) -> Double {
            var sum = 0.0
            for index in polygon.indices {
                let a = polygon[index]
                let b = polygon[(index + 1) % polygon.count]
                sum += a.x * b.y - b.x * a.y
            }
            return abs(sum) / 2
        }
        var total = 0.0
        for index in sites.indices {
            let cell = YapCoverComposer.cell(of: index, in: sites)
            XCTAssertGreaterThanOrEqual(cell.count, 3)
            total += area(cell)
            // Every corner of a cell is at least as near its own site as any other.
            for corner in cell {
                let own = hypot(corner.x - sites[index].x, corner.y - sites[index].y)
                for other in sites {
                    XCTAssertLessThanOrEqual(own, hypot(corner.x - other.x, corner.y - other.y) + 1e-9)
                }
            }
        }
        // Together they are the square they were cut from: -0.6 to 1.6 each way.
        XCTAssertEqual(total, 2.2 * 2.2, accuracy: 1e-6)
    }

    // MARK: - Covers: Which One A Meeting Shows

    func testWhichCoverAMeetingShows() throws {
        let sample = YapSampleLibrary.make(now: noon)
        let entries = YapMeetingLibrary.entries(sessions: sample.sessions, vibes: sample.macMeetings, turns: sample.turns, now: noon)
        let local = try XCTUnwrap(entries.first { $0.title.hasPrefix("Design Review") })
        var mac = try XCTUnwrap(entries.first { $0.id == "sample-mac-investor-update" })

        // Recorded here, nothing chosen: a cover composed from the meeting.
        let composed = YapMeetingCover.resolve(entry: local, choice: nil, photos: [])
        XCTAssertEqual(composed.source, .generated)
        XCTAssertEqual(composed.variant, 0)
        XCTAssertFalse(composed.isChosen)
        XCTAssertNil(composed.localCoverURL, "the file is the app's to make")
        let print = YapMeetingCoverFingerprint(entry: local)
        XCTAssertEqual(print.meetingID, local.id)
        XCTAssertEqual(print.speakers, 3)
        XCTAssertEqual(composed.signature, YapMeetingCoverArt.signature(for: print))
        XCTAssertEqual(composed.style, YapMeetingCoverArt.style(for: print))
        XCTAssertEqual(composed.palette, YapMeetingCoverArt.palette(for: print).vibesPalette)
        XCTAssertEqual(local.cover, YapMeetingCover(), "nothing until the library works it out")
        XCTAssertNil(local.localCoverURL)

        // "New Cover" twice: the third of its covers.
        let third = YapMeetingCover.resolve(entry: local, choice: YapMeetingCoverChoice(variant: 2), photos: [])
        XCTAssertEqual(third.variant, 2)
        XCTAssertTrue(third.isChosen)
        XCTAssertNotEqual(third.signature, composed.signature)
        XCTAssertNotEqual(third.style, composed.style)

        // A photo taken during it, while it is here and may be shown.
        let photo = YapVisualMoment(capturedAt: noon, kind: .whiteboard, imageFilename: "a.jpg", dateKey: "2026-12-21", meetingId: local.uuid)
        let withPhoto = YapMeetingCoverChoice(variant: 2, photoID: photo.id)
        let shown = YapMeetingCover.resolve(entry: local, choice: withPhoto, photos: [photo])
        XCTAssertEqual(shown.source, .photo)
        XCTAssertEqual(shown.photoFilename, "a.jpg")
        XCTAssertEqual(shown.photoID, photo.id)
        // Privacy Lock hides the photos, or the photo was deleted: the cover composed
        // before it is back.
        let hidden = YapMeetingCover.resolve(entry: local, choice: withPhoto, photos: [])
        XCTAssertEqual(hidden.source, .generated)
        XCTAssertEqual(hidden.variant, 2)
        XCTAssertNil(hidden.photoFilename)

        // From the Mac with nothing painted: composed here too.
        XCTAssertEqual(YapMeetingCover.resolve(entry: mac, choice: nil, photos: []).source, .generated)
        // From the Mac with a painted cover: that one.
        mac.vibes?.artworkId = String(repeating: "ab", count: 16)
        mac.vibes?.artworkEtag = "\"v1\""
        mac.vibes?.palette = YapVibesPalette(
            dominant: YapVibesRGBColor(r: 0.2, g: 0.3, b: 0.4), secondary: YapVibesRGBColor(r: 0, g: 0, b: 0),
            accent: YapVibesRGBColor(r: 1, g: 1, b: 1)
        )
        let painted = YapMeetingCover.resolve(entry: mac, choice: nil, photos: [])
        XCTAssertEqual(painted.source, .mac)
        XCTAssertEqual(painted.reference, YapArtworkReference(id: String(repeating: "ab", count: 16), etag: "\"v1\""))
        XCTAssertEqual(painted.palette, mac.vibes?.palette)
        XCTAssertFalse(painted.isChosen)
        // Also over one composed here that was asked for before.
        XCTAssertEqual(YapMeetingCover.resolve(entry: mac, choice: YapMeetingCoverChoice(variant: 2), photos: []), painted)

        // Still being recorded: no cover yet. Locked: nothing at all.
        var recording = local
        recording.isRecording = true
        XCTAssertEqual(YapMeetingCover.resolve(entry: recording, choice: YapMeetingCoverChoice(variant: 1), photos: []).source, .pending)
        var locked = mac
        locked.isLocked = true
        XCTAssertEqual(YapMeetingCover.resolve(entry: locked, choice: withPhoto, photos: [photo]), YapMeetingCover(source: .hidden))
    }

    func testTheCoverTheUserPickedIsKeptAndForgottenWithTheChoice() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let photo = UUID()
        XCTAssertTrue(store.loadMeetingAnnotations().covers.isEmpty)
        store.setMeetingCover(id: "iphone-a", YapMeetingCoverChoice(variant: 3))
        store.setMeetingCover(id: "sample-mac", YapMeetingCoverChoice(variant: 0, photoID: photo))
        let kept = reopened(store).loadMeetingAnnotations().covers
        XCTAssertEqual(kept["iphone-a"], YapMeetingCoverChoice(variant: 3))
        XCTAssertEqual(kept["sample-mac"], YapMeetingCoverChoice(variant: 0, photoID: photo))
        // Reset, or a choice with nothing in it: gone.
        store.setMeetingCover(id: "iphone-a", nil)
        store.setMeetingCover(id: "sample-mac", YapMeetingCoverChoice())
        XCTAssertTrue(reopened(store).loadMeetingAnnotations().covers.isEmpty)
        // What was there before covers is still read, and a cover saved wrongly costs
        // only itself.
        let old = try JSONDecoder().decode(YapMeetingAnnotations.self, from: Data(#"{"completedActions":["a"],"titles":{"m":"T"}}"#.utf8))
        XCTAssertEqual(old.completedActions, ["a"])
        XCTAssertTrue(old.covers.isEmpty)
        let odd = try JSONDecoder().decode(YapMeetingCoverChoice.self, from: Data(#"{"variant":-4,"photoID":"not-a-uuid"}"#.utf8))
        XCTAssertEqual(odd, YapMeetingCoverChoice(variant: 0))
        XCTAssertTrue(YapMeetingCoverChoice().isEmpty)
    }

    // MARK: - The Sample

    func testTheSampleHasAMeetingWhoseSpeakersAreStillToBeNamed() throws {
        let sample = YapSampleLibrary.make(now: noon)
        let entries = YapMeetingLibrary.entries(sessions: sample.sessions, vibes: sample.macMeetings, turns: sample.turns, now: noon)
        let standup = try XCTUnwrap(entries.first { $0.title.hasPrefix("Stand-up") })
        XCTAssertEqual(standup.speakers, ["You", "Speaker 2", "Speaker 3"])
        XCTAssertEqual(standup.speakerEngine, .acoustic)
        XCTAssertEqual(standup.speakers.filter(YapSpeakerLabel.isGenerated), ["Speaker 2", "Speaker 3"])
        // The two with no name yet are counted, in the row and in the summary.
        XCTAssertEqual(standup.speakerLine, "You +2")
        XCTAssertEqual(standup.brief.summary?.hasPrefix("You and 2 others · 9m · 7 turns."), true)
        XCTAssertEqual(entries.first { $0.title.hasPrefix("Design Review") }?.speakerLine, "Maya, Alex, You")
        let shares = YapMeetingSpeakers.shares(turns: standup.turns)
        XCTAssertEqual(shares.count, 3)
        XCTAssertEqual(shares.map(\.fraction).reduce(0, +), 1, accuracy: 1e-9)
        XCTAssertEqual(entries.first { $0.title.hasPrefix("Design Review") }?.speakerEngine, .neural)
        XCTAssertNil(entries.first { $0.title.hasPrefix("1:1") }?.speakerEngine)
        // Every one of them gets a cover of its own, and no two the same.
        let meetings = YapMeetingLibrary.filtered(entries)
        let covers = meetings.map { YapMeetingCover.resolve(entry: $0, choice: nil, photos: []) }
        XCTAssertTrue(covers.allSatisfy { $0.source == .generated })
        XCTAssertEqual(Set(covers.compactMap(\.signature)).count, meetings.count)
    }

    // MARK: - Covers: Deleted While Being Drawn

    /// A drawing that takes as long as the test says, and does not stop for anything:
    /// the worst a renderer can be. What keeps its cover out is not that it was asked
    /// to stop.
    private final class SlowDrawing: @unchecked Sendable {
        private let entered = AsyncStream<Void>.makeStream()
        private let released = AsyncStream<Void>.makeStream()
        private let lock = NSLock()
        private var runs = 0
        let bytes: Data

        init(_ text: String) {
            bytes = Data(text.utf8)
        }

        var timesDrawn: Int { lock.withLock { runs } }

        func draw() async -> Data? {
            lock.withLock { runs += 1 }
            entered.continuation.yield()
            let released = self.released.stream
            // Not this task's child: cancelling the drawing does not end the wait.
            await Task.detached { for await _ in released { break } }.value
            return bytes
        }

        func hasBegun() async {
            for await _ in entered.stream { break }
        }

        func finish() {
            released.continuation.yield()
        }
    }

    private func makeCoverDirectory() -> (URL, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild10Covers-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(YapMeetingCoverFiles.directoryName, isDirectory: true)
        return (directory, {
            try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
        })
    }

    private func makeCoverFiles() -> (YapMeetingCoverFiles, () -> Void) {
        let (directory, cleanup) = makeCoverDirectory()
        return (YapMeetingCoverFiles(directory: directory), cleanup)
    }

    /// A value two threads may both look at.
    private final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func get() -> Value {
            lock.withLock { value }
        }

        func set(_ change: (inout Value) -> Void) {
            lock.withLock { change(&value) }
        }
    }

    private func onDisk(_ files: YapMeetingCoverFiles) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: files.directory.path)) ?? []).sorted()
    }

    func testACoverIsWrittenAsTwoFilesAndOneDrawingIsShared() async {
        let (files, cleanup) = makeCoverFiles()
        defer { cleanup() }
        XCTAssertNil(files.record(for: "iphone-a"))
        let drawing = SlowDrawing("picture a")
        async let first = files.make(meetingID: "iphone-a", signature: "s1", record: "0:s1:#000000:#111111:#222222") { await drawing.draw() }
        await drawing.hasBegun()
        // Asked for again while it is being drawn: the same drawing.
        async let second = files.make(meetingID: "iphone-a", signature: "s1", record: "0:s1:#000000:#111111:#222222") { await drawing.draw() }
        while await files.pendingCount() != 1 { await Task.yield() }
        drawing.finish()
        let urls = await [first, second]
        XCTAssertEqual(urls, [files.coverURL(for: "iphone-a"), files.coverURL(for: "iphone-a")])
        XCTAssertEqual(drawing.timesDrawn, 1)
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])
        XCTAssertEqual(try? Data(contentsOf: files.coverURL(for: "iphone-a")), drawing.bytes)
        XCTAssertEqual(files.record(for: "iphone-a"), "0:s1:#000000:#111111:#222222")
        XCTAssertEqual(files.count(), 1)
        let pending = await files.pendingCount()
        XCTAssertEqual(pending, 0)

        // A drawing that comes to nothing writes nothing.
        let failed = await files.make(meetingID: "iphone-b", signature: "s1", record: "0:s1:#000000:#111111:#222222") { nil }
        XCTAssertNil(failed)
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])

        // No id becomes a path, and a file name is its own file name.
        for id in ["iphone-a", "../../etc/passwd", "a b", "", String(repeating: "x", count: 200)] {
            let name = YapMeetingCoverFiles.fileName(for: id)
            XCTAssertFalse(name.contains("/") || name.contains(".") || name.isEmpty, id)
            XCTAssertEqual(YapMeetingCoverFiles.fileName(for: name), name, id)
        }
    }

    func testACoverBeingDrawnWhenItsMeetingIsDeletedIsNeverWritten() async {
        let (files, cleanup) = makeCoverFiles()
        defer { cleanup() }
        // A neighbour's cover, already there, which nothing of this may touch.
        let kept = await files.make(meetingID: "iphone-kept", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("kept".utf8) }
        XCTAssertNotNil(kept)

        let drawing = SlowDrawing("picture of a deleted meeting")
        let token = files.token(for: "iphone-gone")
        async let made = files.make(meetingID: "iphone-gone", signature: "s1", record: "0:s1:#000000:#111111:#222222", token: token) {
            await drawing.draw()
        }
        // It is in the middle of being drawn...
        await drawing.hasBegun()
        XCTAssertTrue(files.isCurrent(token, for: "iphone-gone"))
        // ...when the meeting is deleted. That is done by the time this returns.
        files.remove(meetingID: "iphone-gone")
        XCTAssertFalse(files.isCurrent(token, for: "iphone-gone"))
        XCTAssertEqual(onDisk(files), ["iphone-kept.jpg", "iphone-kept.sig"])

        // The drawing finishes afterwards, with a picture in hand.
        drawing.finish()
        let url = await made
        XCTAssertNil(url, "a cover for a deleted meeting was handed back")
        XCTAssertEqual(drawing.timesDrawn, 1)
        // Neither file is there, nothing says the meeting has a cover, and a copy of it
        // read into memory meanwhile is not kept.
        XCTAssertEqual(onDisk(files), ["iphone-kept.jpg", "iphone-kept.sig"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.coverURL(for: "iphone-gone").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.recordURL(for: "iphone-gone").path))
        XCTAssertNil(files.record(for: "iphone-gone"))
        var cached = false
        XCTAssertFalse(files.ifCurrent(token, for: "iphone-gone") { cached = true })
        XCTAssertFalse(cached)
        XCTAssertEqual(files.record(for: "iphone-kept"), "0:s:#000000:#111111:#222222")
        // Nothing is left waiting, and nothing turns up later.
        while await files.pendingCount() != 0 { await Task.yield() }
        XCTAssertEqual(onDisk(files), ["iphone-kept.jpg", "iphone-kept.sig"])
    }

    func testACoverDecidedOnBeforeItsMeetingWasDeletedIsNotDrawnAfterIt() async {
        let (files, cleanup) = makeCoverFiles()
        defer { cleanup() }
        // The list decides a meeting needs a cover...
        let decided = files.token(for: "iphone-gone")
        // ...the meeting is deleted before the drawing is even asked for...
        files.remove(meetingID: "iphone-gone")
        // ...and the asking arrives late.
        let late = SlowDrawing("late")
        late.finish()
        let url = await files.make(meetingID: "iphone-gone", signature: "s1", record: "0:s1:#000000:#111111:#222222", token: decided) {
            await late.draw()
        }
        XCTAssertNil(url)
        XCTAssertEqual(late.timesDrawn, 0)
        XCTAssertEqual(onDisk(files), [])

        // One that is waiting its turn behind another when its meeting goes is not
        // drawn either.
        let ahead = SlowDrawing("ahead")
        let waiting = SlowDrawing("waiting")
        waiting.finish()
        async let first = files.make(meetingID: "iphone-ahead", signature: "s", record: "0:s:#000000:#111111:#222222") { await ahead.draw() }
        await ahead.hasBegun()
        async let second = files.make(meetingID: "iphone-waiting", signature: "s", record: "0:s:#000000:#111111:#222222") { await waiting.draw() }
        while await files.pendingCount() != 2 { await Task.yield() }
        files.remove(meetingID: "iphone-waiting")
        ahead.finish()
        let urls = await [first, second]
        XCTAssertEqual(urls, [files.coverURL(for: "iphone-ahead"), nil])
        XCTAssertEqual(waiting.timesDrawn, 0)
        XCTAssertEqual(onDisk(files), ["iphone-ahead.jpg", "iphone-ahead.sig"])
    }

    func testACoverAskedForAfterTheDeletionIsKeptAndTheOldDrawingDoesNotReplaceIt() async {
        let (files, cleanup) = makeCoverFiles()
        defer { cleanup() }
        // The same id again (a sample meeting loaded a second time), and the same picture
        // asked for: the drawing begun before the deletion is not the one it shares.
        let old = SlowDrawing("old picture")
        async let before = files.make(meetingID: "sample-standup", signature: "s1", record: "0:s1:#000000:#111111:#222222") { await old.draw() }
        await old.hasBegun()
        files.remove(meetingID: "sample-standup")

        let new = SlowDrawing("new picture")
        new.finish()
        async let after = files.make(meetingID: "sample-standup", signature: "s1", record: "0:s1:#AAAAAA:#BBBBBB:#CCCCCC") { await new.draw() }
        while await files.pendingCount() == 0 { await Task.yield() }
        // The old drawing is done only now, after the new one was asked for.
        old.finish()
        let urls = await [before, after]
        XCTAssertEqual(urls, [nil, files.coverURL(for: "sample-standup")])
        XCTAssertEqual(new.timesDrawn, 1)
        XCTAssertEqual(try? Data(contentsOf: files.coverURL(for: "sample-standup")), new.bytes)
        XCTAssertEqual(files.record(for: "sample-standup"), "0:s1:#AAAAAA:#BBBBBB:#CCCCCC")
        XCTAssertEqual(onDisk(files), ["sample-standup.jpg", "sample-standup.sig"])

        // "New Cover" twice in a row: the one asked for last is the one that stays.
        let slow = SlowDrawing("variant 1")
        let quick = SlowDrawing("variant 2")
        quick.finish()
        async let one = files.make(meetingID: "sample-standup", signature: "s2", record: "1:s2:#000000:#111111:#222222") { await slow.draw() }
        await slow.hasBegun()
        async let two = files.make(meetingID: "sample-standup", signature: "s3", record: "2:s3:#000000:#111111:#222222") { await quick.draw() }
        while await files.pendingCount() != 2 { await Task.yield() }
        slow.finish()
        _ = await [one, two]
        XCTAssertEqual(try? Data(contentsOf: files.coverURL(for: "sample-standup")), quick.bytes)
        XCTAssertEqual(files.record(for: "sample-standup"), "2:s3:#000000:#111111:#222222")

        // Every cover removed at once, with one being drawn: none comes back.
        let last = SlowDrawing("last")
        let token = files.token(for: "iphone-last")
        async let lost = files.make(meetingID: "iphone-last", signature: "s", record: "0:s:#000000:#111111:#222222", token: token) { await last.draw() }
        await last.hasBegun()
        files.removeAll()
        XCTAssertFalse(files.isCurrent(token, for: "iphone-last"))
        XCTAssertNil(files.record(for: "sample-standup"))
        last.finish()
        let gone = await lost
        XCTAssertNil(gone)
        XCTAssertEqual(onDisk(files), [])
        XCTAssertEqual(files.count(), 0)
    }

    // MARK: - Covers: More Meetings Than Room

    /// Puts a cover on disk as an earlier run of the app left it.
    private func leave(_ id: String, in files: YapMeetingCoverFiles, made: Date) throws {
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try Data("left \(id)".utf8).write(to: files.coverURL(for: id))
        try Data("0:left:#000000:#111111:#222222".utf8).write(to: files.recordURL(for: id))
        try FileManager.default.setAttributes([.modificationDate: made], ofItemAtPath: files.coverURL(for: id).path)
    }

    /// What `YapEditorialLibraryModel.resolveCovers` does, over and over as it does: the
    /// covers that are wanted and not there are composed, and after each one the library
    /// is gone through again. Ends when nothing is missing, or when `limit` covers have
    /// been composed. Returns the meetings composed for, in order.
    private func settle(
        _ meetings: [String],
        wanting wanted: ([String]) -> [String],
        in files: YapMeetingCoverFiles,
        limit: Int
    ) async -> [String] {
        var composed: [String] = []
        while composed.count < limit {
            let wanted = wanted(meetings)
            files.keep(wanted)
            let missing = wanted.filter { files.record(for: $0) == nil }
            if missing.isEmpty { break }
            for id in missing where composed.count < limit && files.record(for: id) == nil {
                let made = await files.make(meetingID: id, signature: "s", record: "0:s:#000000:#111111:#222222") {
                    Data("composed \(id)".utf8)
                }
                XCTAssertNotNil(made, id)
                composed.append(id)
            }
        }
        return composed
    }

    func testALibraryWithMoreMeetingsThanThereIsRoomForCoversSettles() async throws {
        let (files, cleanup) = makeCoverFiles()
        defer { cleanup() }
        // 101 meetings, the newest first, and room for 96 covers.
        let meetings = (0..<101).map { String(format: "iphone-%03d", $0) }
        XCTAssertGreaterThan(meetings.count, YapMeetingCoverFiles.maxImages)
        // The directory is full already. The five newest meetings have no cover yet,
        // and of the others the newer the meeting the longer ago its cover was made:
        // the covers of the newest meetings are the first that would go.
        let longAgo = Date(timeIntervalSinceNow: -86_400)
        for (index, id) in meetings.enumerated() where index >= 5 {
            try leave(id, in: files, made: longAgo.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(files.count(), 96)

        var schedule = YapMeetingCoverSchedule()
        let first = await settle(meetings, wanting: { schedule.wanted(newestFirst: $0) }, in: files, limit: 1_000)
        // The five that were missing, once each, and that was all.
        XCTAssertEqual(first, Array(meetings.prefix(5)))
        XCTAssertEqual(files.count(), YapMeetingCoverFiles.maxImages)
        // Room was made by the covers of meetings nobody is shown first, not by the
        // ones just composed for or about to be looked for again.
        for id in meetings.prefix(YapMeetingCoverSchedule.newestLimit) {
            XCTAssertNotNil(files.record(for: id), id)
        }
        let gone = meetings.filter { files.record(for: $0) == nil }
        XCTAssertEqual(gone, Array(meetings[40..<45]))
        // Gone through again, any number of times: nothing more is composed.
        for _ in 0..<3 {
            let again = await settle(meetings, wanting: { schedule.wanted(newestFirst: $0) }, in: files, limit: 1_000)
            XCTAssertEqual(again, [])
        }

        // An older meeting gets its cover when its page is opened, and only then: one
        // page opened is one cover composed at the most. (Here it is one each time:
        // the cover that makes room is the next page's, the worst order there is.)
        var opened: [String] = []
        for id in meetings[40..<70] {
            XCTAssertTrue(schedule.open(id))
            let composed = await settle(meetings, wanting: { schedule.wanted(newestFirst: $0) }, in: files, limit: 1_000)
            XCTAssertLessThanOrEqual(composed.count, 1, id)
            opened += composed
            XCTAssertNotNil(files.record(for: id), id)
            XCTAssertEqual(files.count(), YapMeetingCoverFiles.maxImages)
        }
        XCTAssertEqual(opened, Array(meetings[40..<70]))
        // The pages still in mind have theirs, and none was composed twice.
        for id in schedule.opened {
            XCTAssertNotNil(files.record(for: id), id)
        }
        // The newest still have theirs, with thirty pages opened since.
        for id in meetings.prefix(YapMeetingCoverSchedule.newestLimit) {
            XCTAssertNotNil(files.record(for: id), id)
        }
        let settled = await settle(meetings, wanting: { schedule.wanted(newestFirst: $0) }, in: files, limit: 1_000)
        XCTAssertEqual(settled, [])

        // What this replaced, for comparison: a cover for every meeting that has none.
        // There is always one that has none, and it never ends.
        let endless = await settle(meetings, wanting: { $0 }, in: files, limit: 250)
        XCTAssertEqual(endless.count, 250, "a cover for every meeting settled, with more meetings than room")
        XCTAssertGreaterThan(endless.count, Set(endless).count, "no cover was composed twice")
    }

    func testCoversAreComposedForTheNewestMeetingsAndTheOpenedOnes() {
        // With the moments a list shows, as many as are kept hold of, and those are fewer
        // than there is room for.
        let most = YapMeetingCoverSchedule.newestLimit + YapMeetingCoverSchedule.openedLimit
        XCTAssertEqual(most + YapMeetingCoverSchedule.momentLimit, YapMeetingCoverFiles.maxKept)
        XCTAssertLessThan(YapMeetingCoverFiles.maxKept, YapMeetingCoverFiles.maxImages)

        let meetings = (0..<500).map { "m\($0)" }
        var schedule = YapMeetingCoverSchedule()
        XCTAssertEqual(schedule.wanted(newestFirst: meetings), Array(meetings.prefix(40)))
        XCTAssertEqual(schedule.wanted(newestFirst: ["a", "b"]), ["a", "b"])
        XCTAssertEqual(schedule.wanted(newestFirst: []), [])

        // An opened page comes first, and is not counted twice when it is a new one.
        XCTAssertTrue(schedule.open("m300"))
        XCTAssertFalse(schedule.open("m300"), "opening the page that is open changes nothing")
        XCTAssertTrue(schedule.open("m2"))
        XCTAssertEqual(schedule.opened, ["m2", "m300"])
        let wanted = schedule.wanted(newestFirst: meetings)
        XCTAssertEqual(wanted.count, 41)
        XCTAssertEqual(Array(wanted.prefix(2)), ["m2", "m300"])
        XCTAssertEqual(Set(wanted).count, wanted.count)
        // An Ambient moment is no candidate, and is wanted once its page is opened.
        XCTAssertTrue(schedule.open("moment"))
        XCTAssertTrue(schedule.wanted(newestFirst: meetings).contains("moment"))

        // However many pages are opened, the last sixteen are the ones kept in mind.
        for index in 100..<400 {
            schedule.open("m\(index)")
        }
        XCTAssertEqual(schedule.opened.count, YapMeetingCoverSchedule.openedLimit)
        XCTAssertEqual(schedule.opened.first, "m399")
        XCTAssertFalse(schedule.opened.contains("m300"))
        XCTAssertEqual(schedule.wanted(newestFirst: meetings).count, most)
        // Opened again, it is the first again.
        XCTAssertTrue(schedule.open("m390"))
        XCTAssertEqual(schedule.opened.first, "m390")
        XCTAssertEqual(schedule.opened.count, YapMeetingCoverSchedule.openedLimit)
    }

    func testTheCoversKeptHoldOfAreNotTheOnesThatGo() async throws {
        let (directory, cleanup) = makeCoverDirectory()
        defer { cleanup() }
        let files = YapMeetingCoverFiles(directory: directory, maxImages: 3)
        let longAgo = Date(timeIntervalSinceNow: -86_400)
        for (index, id) in ["a", "b", "c"].enumerated() {
            try leave(id, in: files, made: longAgo.addingTimeInterval(Double(index)))
        }
        // "a" is the oldest, and is kept hold of: "b" goes for the new one.
        files.keep(["a"])
        _ = await files.make(meetingID: "d", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("d".utf8) }
        XCTAssertEqual(onDisk(files), ["a.jpg", "a.sig", "c.jpg", "c.sig", "d.jpg", "d.sig"])
        XCTAssertNil(files.record(for: "b"))
        // What is named takes the place of what was named before.
        files.keep(["d"])
        _ = await files.make(meetingID: "e", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("e".utf8) }
        XCTAssertEqual(onDisk(files), ["c.jpg", "c.sig", "d.jpg", "d.sig", "e.jpg", "e.sig"])

        // More kept hold of than there is room for: the room is what counts, and the most
        // wanted have it, after the one just made. (The app never names that many.)
        files.keep(["c", "d", "e", "f"])
        _ = await files.make(meetingID: "f", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("f".utf8) }
        _ = await files.make(meetingID: "g", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("g".utf8) }
        XCTAssertEqual(onDisk(files), ["c.jpg", "c.sig", "d.jpg", "d.sig", "g.jpg", "g.sig"])
        _ = await files.make(meetingID: "h", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("h".utf8) }
        XCTAssertEqual(onDisk(files), ["c.jpg", "c.sig", "d.jpg", "d.sig", "h.jpg", "h.sig"])

        // No more than `maxKept` are held on to, the first ones named.
        let (wide, cleanupWide) = makeCoverFiles()
        defer { cleanupWide() }
        let many = (0..<200).map { "k\($0)" }
        wide.keep(many)
        for (index, id) in many.enumerated() {
            try leave(id, in: wide, made: longAgo.addingTimeInterval(Double(index)))
        }
        _ = await wide.make(meetingID: "new", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("new".utf8) }
        XCTAssertEqual(wide.count(), YapMeetingCoverFiles.maxImages)
        for id in many.prefix(YapMeetingCoverFiles.maxKept) {
            XCTAssertNotNil(wide.record(for: id), id)
        }
        XCTAssertNil(wide.record(for: "k\(YapMeetingCoverFiles.maxKept)"))
        XCTAssertNotNil(wide.record(for: "k199"))

        // Anything else found in the directory is cleared out, and so is a signature
        // with no picture.
        try Data("x".utf8).write(to: files.directory.appendingPathComponent("notes.txt"))
        try Data("0:s:#000000:#111111:#222222".utf8).write(to: files.recordURL(for: "orphan"))
        _ = await files.make(meetingID: "h", signature: "s2", record: "0:s2:#000000:#111111:#222222") { Data("h2".utf8) }
        XCTAssertFalse(onDisk(files).contains("notes.txt"))
        XCTAssertFalse(onDisk(files).contains("orphan.sig"))
        XCTAssertEqual(try? Data(contentsOf: files.coverURL(for: "h")), Data("h2".utf8))
        // Nothing of a cover is left under the name it was written under first, made or
        // not: not next to the covers, and not in the temporary directory, where it is
        // no longer written at all.
        let unique = "staged-" + UUID().uuidString
        _ = await files.make(meetingID: unique, signature: "s", record: "0:s:#000000:#111111:#222222") { Data("u".utf8) }
        let late = files.token(for: unique)
        files.remove(meetingID: unique)
        _ = await files.make(meetingID: unique, signature: "s", record: "0:s:#000000:#111111:#222222", token: late) { Data("u".utf8) }
        let staged = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.contains(unique) }
        XCTAssertEqual(staged, [])
        XCTAssertEqual(onDisk(files).filter { $0.contains(unique) }, [])
        XCTAssertEqual(onDisk(files).filter { $0.hasSuffix(".part") }, [])

        // A picture left on its way in by a run that ended first is cleared out. One
        // that is on its way in now is not.
        let left = files.directory.appendingPathComponent("gone-\(UUID().uuidString).part")
        let arriving = files.directory.appendingPathComponent("coming-\(UUID().uuidString).part")
        for file in [left, arriving] {
            try Data("half".utf8).write(to: file)
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -2 * YapMeetingCoverFiles.stagedLifetime)], ofItemAtPath: left.path
        )
        _ = await files.make(meetingID: "h", signature: "s3", record: "0:s3:#000000:#111111:#222222") { Data("h3".utf8) }
        XCTAssertFalse(onDisk(files).contains(left.lastPathComponent))
        XCTAssertTrue(onDisk(files).contains(arriving.lastPathComponent))
        // And it is not counted as a cover.
        XCTAssertEqual(files.count(), onDisk(files).filter { $0.hasSuffix(".jpg") }.count)
    }

    func testAPictureThatCannotBePutInPlaceIsNoCoverAndIsNotWrittenAnotherWay() async throws {
        let (directory, cleanup) = makeCoverDirectory()
        defer { cleanup() }
        // Where each picture was when it was to be put in place, and whether it may be.
        let asked = OSAllocatedUnfairLockBox<[(from: String, to: String)]>([])
        let fails = OSAllocatedUnfairLockBox(false)
        let files = YapMeetingCoverFiles(directory: directory, place: { from, to in
            asked.set { $0.append((from, to)) }
            return fails.get() ? -1 : rename(from, to)
        })
        let first = await files.make(meetingID: "iphone-a", signature: "s1", record: "0:s1:#000000:#111111:#222222") { Data("first".utf8) }
        XCTAssertEqual(first, files.coverURL(for: "iphone-a"))
        // Written next to where it goes, on the same volume, and complete by then.
        let placed = try XCTUnwrap(asked.get().first)
        XCTAssertEqual(placed.to, files.coverURL(for: "iphone-a").path)
        XCTAssertEqual(URL(fileURLWithPath: placed.from).deletingLastPathComponent().standardizedFileURL.path,
                       directory.standardizedFileURL.path)
        XCTAssertTrue(placed.from.hasSuffix(".part"))
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])

        // The next one cannot be put in place. There is no other way in: the cover that
        // was there is still the cover, and nothing of the new picture stays.
        fails.set { $0 = true }
        let second = await files.make(meetingID: "iphone-a", signature: "s2", record: "0:s2:#000000:#111111:#222222") { Data("second".utf8) }
        XCTAssertNil(second)
        XCTAssertEqual(asked.get().count, 2)
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])
        XCTAssertEqual(try? Data(contentsOf: files.coverURL(for: "iphone-a")), Data("first".utf8))
        XCTAssertEqual(files.record(for: "iphone-a"), "0:s1:#000000:#111111:#222222")
        // A meeting with no cover yet has none after it, either.
        let other = await files.make(meetingID: "iphone-b", signature: "s1", record: "0:s1:#000000:#111111:#222222") { Data("b".utf8) }
        XCTAssertNil(other)
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])
        XCTAssertNil(files.record(for: "iphone-b"))
        let pending = await files.pendingCount()
        XCTAssertEqual(pending, 0)

        // A picture in place whose line could not be written is taken away again: it
        // would be told by the line of the picture before it.
        fails.set { $0 = false }
        let line = files.recordURL(for: "iphone-c")
        try FileManager.default.createDirectory(at: line.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        let unsigned = await files.make(meetingID: "iphone-c", signature: "s1", record: "0:s1:#000000:#111111:#222222") { Data("c".utf8) }
        XCTAssertNil(unsigned)
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])
        XCTAssertNil(files.record(for: "iphone-c"))
        fails.set { $0 = true }

        // Nor when the picture cannot be written at all: the directory's place is taken
        // by a file.
        let (blocked, cleanupBlocked) = makeCoverDirectory()
        defer { cleanupBlocked() }
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: blocked)
        let reached = OSAllocatedUnfairLockBox(0)
        let nowhere = YapMeetingCoverFiles(directory: blocked, place: { from, to in
            reached.set { $0 += 1 }
            return rename(from, to)
        })
        let none = await nowhere.make(meetingID: "iphone-a", signature: "s1", record: "0:s1:#000000:#111111:#222222") { Data("a".utf8) }
        XCTAssertNil(none)
        XCTAssertEqual(reached.get(), 0)
        XCTAssertEqual(try? Data(contentsOf: blocked), Data("not a directory".utf8))

        // Once it can be put in place again, it is.
        fails.set { $0 = false }
        let third = await files.make(meetingID: "iphone-a", signature: "s2", record: "0:s2:#000000:#111111:#222222") { Data("third".utf8) }
        XCTAssertEqual(third, files.coverURL(for: "iphone-a"))
        XCTAssertEqual(try? Data(contentsOf: files.coverURL(for: "iphone-a")), Data("third".utf8))
        XCTAssertEqual(files.record(for: "iphone-a"), "0:s2:#000000:#111111:#222222")
        XCTAssertEqual(onDisk(files), ["iphone-a.jpg", "iphone-a.sig"])

        // The picture's bytes are written with `disk` held and never before, and under a
        // name in the covers' own directory.
        let source = code(try source("YapCore/Sources/YapCore/YapMeetingCoverFiles.swift"))
        let write = block(in: source, from: "private nonisolated func write(_ data: Data, record: String, name: String, token: Token) -> URL? {")
        let heldAt = try XCTUnwrap(write.range(of: "disk.withLock"))
        XCTAssertEqual(write.components(separatedBy: "stage(data, staged)").count, 2)
        for onDisk in ["createDirectory(", "stage(", "place(", ".write("] {
            XCTAssertFalse(write[..<heldAt.lowerBound].contains(onDisk), onDisk)
            XCTAssertTrue(write[heldAt.lowerBound...].contains(onDisk), onDisk)
        }
        XCTAssertTrue(write.contains("let staged = directory.appendingPathComponent("))
        XCTAssertFalse(source.contains("temporaryDirectory"))
    }

    /// Stops the pruning where the test says, after it has read the directory, and
    /// lets it go on when told to.
    private final class ParkedScan: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = false
        private var parked = false
        private let entered = DispatchSemaphore(value: 0)
        private let released = DispatchSemaphore(value: 0)

        func arm() {
            lock.withLock { armed = true }
        }

        var isParked: Bool { lock.withLock { parked } }

        /// Called by the pruning.
        func park() {
            let stops = lock.withLock { () -> Bool in
                guard armed else { return false }
                armed = false
                parked = true
                return true
            }
            guard stops else { return }
            entered.signal()
            released.wait()
            lock.withLock { parked = false }
        }

        func waitUntilParked(seconds: Double) -> Bool {
            entered.wait(timeout: .now() + seconds) == .success
        }

        func release() {
            released.signal()
        }
    }

    func testRemovingACoverDoesNotWaitForTheDirectoryToBeGoneThrough() async throws {
        let (directory, cleanup) = makeCoverDirectory()
        defer { cleanup() }
        let scan = ParkedScan()
        let files = YapMeetingCoverFiles(directory: directory, maxImages: 2, pruneScanned: { scan.park() })
        for id in ["iphone-1", "iphone-2"] {
            let made = await files.make(meetingID: id, signature: "s", record: "0:s:#000000:#111111:#222222") { Data(id.utf8) }
            XCTAssertNotNil(made)
        }
        // "iphone-1" is the one that goes when a third cover is made.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -200)], ofItemAtPath: files.coverURL(for: "iphone-1").path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: files.coverURL(for: "iphone-2").path
        )

        // What the main thread does when two meetings are deleted, on a thread of its
        // own: it waits until the directory is being gone through, removes two covers,
        // and only then lets the going-through go on.
        struct Outcome: Sendable {
            var wasParked = false
            var returnedWhileParked = false
            var seconds = 0.0
            var onDiskAfter: [String] = []
        }
        let outcome = OSAllocatedUnfairLockBox(Outcome())
        let removed = DispatchSemaphore(value: 0)
        let deleting = Thread {
            let parked = scan.waitUntilParked(seconds: 20)
            let startedAt = Date()
            // The cover just written, and the one the pruning is about to remove.
            files.remove(meetingID: "iphone-3")
            files.remove(meetingID: "iphone-1")
            let stillParked = scan.isParked
            let listing = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
            outcome.set {
                $0.wasParked = parked
                $0.returnedWhileParked = stillParked
                $0.seconds = Date().timeIntervalSince(startedAt)
                $0.onDiskAfter = listing
            }
            // Once for the watchdog, once for the test.
            removed.signal()
            removed.signal()
            scan.release()
        }
        // If removing did wait for the pruning, nothing would ever let it go on: this
        // does, so that the test fails instead of standing still.
        let watchdog = Thread {
            if removed.wait(timeout: .now() + 30) != .success {
                scan.release()
            }
        }
        deleting.start()
        watchdog.start()

        scan.arm()
        let token = files.token(for: "iphone-3")
        let made = await files.make(meetingID: "iphone-3", signature: "s", record: "0:s:#000000:#111111:#222222", token: token) {
            Data("iphone-3".utf8)
        }
        XCTAssertEqual(removed.wait(timeout: .now() + 30), .success)
        let result = outcome.get()
        XCTAssertTrue(result.wasParked, "the directory was never gone through")
        XCTAssertTrue(result.returnedWhileParked, "removing a cover waited for the directory to be gone through")
        XCTAssertLessThan(result.seconds, 5)
        // Both were gone the moment `remove` returned, with the pruning still under way.
        XCTAssertEqual(result.onDiskAfter, ["iphone-2.jpg", "iphone-2.sig"])
        // The cover was written, and then removed: it is not there, and the pruning
        // that went on afterwards did not bring anything back.
        XCTAssertEqual(made, files.coverURL(for: "iphone-3"))
        XCTAssertFalse(files.isCurrent(token, for: "iphone-3"))
        XCTAssertEqual(onDisk(files), ["iphone-2.jpg", "iphone-2.sig"])
        XCTAssertNil(files.record(for: "iphone-3"))
        XCTAssertNil(files.record(for: "iphone-1"))
        XCTAssertEqual(files.record(for: "iphone-2"), "0:s:#000000:#111111:#222222")
        // And a cover asked for after that is made and kept like any other.
        let again = await files.make(meetingID: "iphone-3", signature: "s", record: "0:s:#000000:#111111:#222222") { Data("again".utf8) }
        XCTAssertEqual(again, files.coverURL(for: "iphone-3"))
        XCTAssertEqual(onDisk(files), ["iphone-2.jpg", "iphone-2.sig", "iphone-3.jpg", "iphone-3.sig"])

        // The directory is read with nothing held: what `remove` can wait for is one picture
        // being written, or one cover being removed.
        let source = code(try source("YapCore/Sources/YapCore/YapMeetingCoverFiles.swift"))
        let prune = block(in: source, from: "private nonisolated func prune(keeping made: String) {")
        let firstHeld = try XCTUnwrap(prune.range(of: "disk.withLock"))
        for unheld in ["contentsOfDirectory(", "resourceValues(", "pruneScanned?()"] {
            let step = try XCTUnwrap(prune.range(of: unheld), unheld)
            XCTAssertLessThan(step.lowerBound, firstHeld.lowerBound, unheld)
        }
        for held in prune.components(separatedBy: "disk.withLock {").dropFirst() {
            let body = String(held[..<(held.range(of: "\n            }")?.lowerBound ?? held.endIndex)])
            XCTAssertFalse(body.contains("contentsOfDirectory") || body.contains("for "), body)
        }
        let write = block(in: source, from: "private nonisolated func write(_ data: Data, record: String, name: String, token: Token) -> URL? {")
        // The token is looked at first of all in there: nothing is on disk before it.
        let heldAt = try XCTUnwrap(write.range(of: "disk.withLock"))
        let looked = try XCTUnwrap(write.range(of: "guard ledger.isCurrent(token, name) else { return nil }"))
        let createdAt = try XCTUnwrap(write.range(of: "createDirectory("))
        let stagedAt = try XCTUnwrap(write.range(of: "stage(data, staged)"))
        XCTAssertLessThan(heldAt.lowerBound, looked.lowerBound)
        XCTAssertLessThan(looked.lowerBound, createdAt.lowerBound)
        XCTAssertLessThan(createdAt.lowerBound, stagedAt.lowerBound)
        XCTAssertTrue(write[heldAt.lowerBound...].contains("guard place(staged.path, url.path) == 0 else { return nil }"))
        // What is known of a cover is not read from disk under the lock a removal takes.
        let record = block(in: source, from: "func record(_ name: String, read: () -> String?) -> String? {")
        let read = try XCTUnwrap(record.range(of: "let found = read()"))
        XCTAssertFalse(record[..<read.lowerBound].hasSuffix("lock.withLock {\n                "))
        XCTAssertEqual(record.components(separatedBy: "read()").count, 2)
    }

    // MARK: - The App

    func testEveryTurnOfAMeetingGetsItsSpeakerAndNothingOfAVoiceOutlivesTheMeeting() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        // Nobody is called "Speaker" any more by default.
        XCTAssertFalse(model.contains("speaker: \"Speaker\""))
        let captured = block(in: model, from: "private func appendCapturedTurn(")
        XCTAssertTrue(captured.contains("speakerName(for: acoustics.voiceprint, meeting: $0, turnID: turnID)"))
        XCTAssertTrue(captured.contains("?? YapSpeakerLabel.unknown"))
        // The last words of a meeting deleted before they were transcribed are not
        // written down after it, and it is not announced as saved.
        let dropped = try XCTUnwrap(captured.range(of: "if let meetingId, !meetings.contains(where: { $0.id == meetingId }) { return nil }"))
        XCTAssertLessThan(dropped.lowerBound, try XCTUnwrap(captured.range(of: "recordTurn(")).lowerBound)
        XCTAssertTrue(model.contains("announces: announces && kept"))
        // A turn that came to nothing is not counted as somebody's voice.
        XCTAssertTrue(captured.contains("speakerSessions[meetingId]?.remove(turnID: turnID)"))

        // A meeting has its speakers from the moment it starts...
        let begin = block(in: model, from: "private func beginMeetingRecording() -> Bool {")
        XCTAssertTrue(begin.contains("speakerSessions[meeting.id] = YapMeetingSpeakerSession(meetingID: meeting.id)"))
        // ...they are settled after its last words are in and before it is counted...
        let stop = block(in: model, from: "private func stopMeetingRecording(announces: Bool = true) -> Task<Void, Never>? {")
        let drained = try XCTUnwrap(stop.range(of: "awaitAmbientDrain(meetingId: meeting.id)"))
        let settled = try XCTUnwrap(stop.range(of: "await self.settleSpeakers(ofMeeting: meeting.id)"))
        let finished = try XCTUnwrap(stop.range(of: "self.finishMeetingRecording("))
        XCTAssertLessThan(drained.lowerBound, settled.lowerBound)
        XCTAssertLessThan(settled.lowerBound, finished.lowerBound)
        XCTAssertTrue(stop.contains("identifyingSpeakersMeetingID = meeting.id"))
        // ...and then everything measured is let go of, whatever came of it.
        let settle = block(in: model, from: "private func settleSpeakers(ofMeeting id: UUID) async {")
        let cleanup = block(in: settle, from: "defer {")
        XCTAssertTrue(cleanup.contains("speakerSessions[id] = nil"))
        XCTAssertTrue(cleanup.contains("identifyingSpeakersMeetingID = nil"))
        XCTAssertTrue(cleanup.contains("YapMobileDiarizer.shared.end(meeting: id)"))
        // Going over the voices is done away from the main thread, and nothing a
        // speaker is called is read before it: only which turn was which voice comes
        // back. The names are read in the store, in the step that writes them...
        XCTAssertFalse(settle.contains("refinedLabels("))
        XCTAssertFalse(model.contains("relabelSpeakers"))
        let away = try XCTUnwrap(settle.range(of: "await YapMeetingSpeakerSession.settledAssignments(of: current)"))
        XCTAssertFalse(settle[..<away.lowerBound].contains("$0.speaker"), "names are noted before the wait")
        let written = try XCTUnwrap(settle.range(of: "store.settleSpeakers(assignments, inSession: id)"))
        // ...and not at all for a meeting that was deleted while it was away: the session is asked
        // for again after every wait (`YapMeetingSpeakerSession.settled`), and there is none then.
        let current = block(in: settle, from: "let current: @MainActor () async -> YapMeetingSpeakerSession? = {")
        XCTAssertTrue(current.contains("guard let self, self.meetings.contains(where: { $0.id == id }) else { return nil }"))
        XCTAssertTrue(current.contains("return self.speakerSessions[id]"))
        XCTAssertLessThan(away.lowerBound, written.lowerBound)
        XCTAssertFalse(settle[away.upperBound..<written.lowerBound].contains("await"), "nothing changes in between")
        let speakers = code(try source("YapCore/Sources/YapCore/YapMobileSpeakerClusterer.swift"))
        XCTAssertFalse(speakers.contains("func relabelSpeakers"))
        XCTAssertFalse(speakers.contains("func relabeling"))
        XCTAssertTrue(settle.contains("meetings[index].speakerEngine = engine"))

        // Deleting a meeting takes its voices, the cover picked for it and the cover made.
        let delete = block(in: model, from: "func deleteMeeting(id: String) {")
        XCTAssertTrue(delete.contains("speakerSessions[uuid] = nil"))
        XCTAssertTrue(delete.contains("store.setMeetingCover(id: id, nil)"))
        XCTAssertTrue(delete.contains("YapMobileDiarizer.shared.end(meeting: uuid)"))
        // The cover goes at once, not when a task gets round to it, and after the
        // meeting has left every list: nothing asks for its cover again after that.
        let removed = try XCTUnwrap(delete.range(of: "\n        YapMeetingArtworkGenerator.shared.remove(meetingID: id)"))
        XCTAssertFalse(delete.contains("await YapMeetingArtworkGenerator"))
        for earlier in ["meetings.removeAll { $0.id == uuid }", "store.setMeetingCover(id: id, nil)", "deleteTurns(turns.filter { $0.sessionId == uuid })"] {
            let step = try XCTUnwrap(delete.range(of: earlier), earlier)
            XCTAssertLessThan(step.lowerBound, removed.lowerBound, earlier)
        }

        // A cover is asked for under the token taken when it was decided on, while the
        // meeting was still listed; and a decoded copy is kept only under one too.
        let library = code(try source("Yap/Services/YapEditorialLibraryModel.swift"))
        let compose = block(in: library, from: "private func compose(_ cover: YapMeetingCover, for entry: YapMeetingLibraryEntry) {")
        let taken = try XCTUnwrap(compose.range(of: "let token = covers.token(for: entry.id)"))
        let task = try XCTUnwrap(compose.range(of: "Task { @MainActor [weak self] in"))
        XCTAssertLessThan(taken.lowerBound, task.lowerBound)
        XCTAssertTrue(compose.contains("usesGPU: usesGPU, token: token"))
        // A cover is composed for the meetings the schedule wants one for and no
        // others, and those are the covers kept hold of on disk: with more meetings
        // than there is room for covers, going through them again finds none missing.
        let resolve = block(in: library, from: "private func resolveCovers() {")
        XCTAssertTrue(resolve.contains("let wanted = schedule.wanted(\n            newestFirst: resolved.filter { $0.cover.source == .generated && !$0.isAmbient }.map(\\.id),\n            moments: schedule.listedMoments.filter(composable.contains)\n        )"))
        XCTAssertTrue(resolve.contains("covers.keep(wanted)"))
        XCTAssertTrue(resolve.contains("} else if isWanted.contains(entry.id) {\n                compose(cover, for: entry)"))
        XCTAssertEqual(resolve.components(separatedBy: "compose(").count, 2, "a cover is composed in one place")
        XCTAssertEqual(library.components(separatedBy: "compose(cover").count, 2)
        // An older meeting gets its cover when its page is opened.
        let prepare = block(in: library, from: "func prepareCover(for id: String) {")
        XCTAssertTrue(prepare.contains("schedule.open(id)"))
        XCTAssertFalse(prepare.contains("isAmbient"))
        XCTAssertTrue(code(try source("Yap/Views/MeetingDetailView.swift")).contains("library.prepareCover(for: entry.id)"))
        let generator = code(try source("Yap/Services/YapMeetingArtworkGenerator.swift"))
        XCTAssertTrue(generator.contains("files.make(meetingID: meetingID, signature: signature, record: record, token: token)"))
        let decode = block(in: generator, from: "func image(at url: URL, signature: String, maxPixel: Int) async -> UIImage? {")
        XCTAssertTrue(decode.contains("let token = files.token(for: name)"))
        XCTAssertTrue(decode.contains("files.ifCurrent(token, for: name) {\n                decoded.setImage(image, key)"))
        // Nothing but `YapMeetingCoverFiles` writes a cover.
        for writes in [".write(to:", "createDirectory", "createFile"] {
            XCTAssertFalse(generator.contains(writes), writes)
        }

        // A rename reaches the store, and the meeting still going on.
        let rename = block(in: model, from: "func renameSpeaker(inMeetingID id: String, from old: String, to new: String) {")
        XCTAssertTrue(rename.contains("speakerSessions[uuid]?.rename(from: old, to: name)"))
        XCTAssertTrue(rename.contains("store.renameSpeaker(inMeetingID: id, from: old, to: name)"))

        // What is logged: how many and which way. Never a name, a word or a number of a voice.
        // (Looked for in what each line logs, not in what the event is called.)
        for event in ["meeting.speakers", "meeting.speaker_renamed"] {
            let start = try XCTUnwrap(model.range(of: "yapLog(.app, \"\(event)\", ["))
            let end = try XCTUnwrap(model.range(of: "])", range: start.upperBound..<model.endIndex))
            let payload = String(model[start.upperBound..<end.lowerBound])
            // Counts and which engine, and nothing a person could be told by.
            for leak in ["name", "old", "new", "text", "vector", "voiceprint", "labels"] {
                XCTAssertFalse(payload.contains(leak), "\(event) logs \(leak)")
            }
            XCTAssertTrue(payload.contains("changed") || payload.contains(".count"), event)
        }

        // The microphone path measures the voice of a meeting's utterance, and in Ambient Listening
        // only what tells its speakers apart in memory (`YapCatchUpPhoneTests`).
        let speech = code(try source("Yap/Services/YapSpeechService.swift"))
        let measure = block(in: speech, from: "private nonisolated static func measureVoice(of captured: YapCapturedUtterance) async -> YapVoiceprint? {")
        XCTAssertTrue(measure.contains("guard let meeting = captured.meetingId else { return nil }"))
        XCTAssertTrue(speech.contains("YapTurnAcoustics(sounds: sounds, prosody: prosody, voiceprint: voiceprint)"))

        // The speaker model is read from disk and never fetched; it runs on the CPU, off
        // the main thread, against a deadline; no audio and no voiceprint is kept.
        let diarizer = code(try source("Yap/Services/YapMobileDiarizer.swift"))
        XCTAssertTrue(diarizer.contains("actor YapMobileDiarizer {"))
        XCTAssertTrue(diarizer.contains("DiarizerModels.load(\n                localSegmentationModel:"))
        XCTAssertFalse(diarizer.contains("DiarizerModels.download"))
        XCTAssertFalse(diarizer.contains("downloadIfNeeded"))
        XCTAssertTrue(diarizer.contains("configuration.computeUnits = .cpuOnly"))
        XCTAssertTrue(diarizer.contains("YapVoiceFingerprint.voiceprint(samples: samples)"))
        XCTAssertTrue(diarizer.contains("try? await Task.sleep(for: .seconds(Self.deadline))"))
        for kept in ["[Float]]", "var samples", "var voiceprints", "FileManager.default.createFile", ".write(to:"] {
            XCTAssertFalse(diarizer.contains(kept), kept)
        }
        XCTAssertFalse(diarizer.contains("@MainActor"))
    }

    func testTheMeetingPageKeepsItsNamesAndHidesWhoSpokeUnderPrivacyLock() throws {
        let detail = code(try source("Yap/Views/MeetingDetailView.swift"))
        for identifier in [
            "meeting_detail", "meeting_detail_title", "meeting_detail_tabs", "meeting_detail_deck", "meeting_detail_menu",
            "meeting_detail_locked_note", "meeting_detail_done", "meeting_transcript", "meeting_transcript_search",
            "meeting_transcript_on_mac_note", "meeting_bookmarks", "meeting_notes_editor", "meeting_brief_empty",
            "meeting_brief_summary", "meeting_brief_decisions", "meeting_brief_actions", "meeting_brief_questions",
            "meeting_brief_visuals", "meeting_action_checkbox", "meeting_turn_row", "meeting_visual_card",
            // New with this page.
            "meeting_detail_cover", "meeting_detail_actions", "meeting_detail_speakers", "meeting_detail_speaker_row",
            "meeting_detail_talk_share", "meeting_detail_identifying", "meeting_detail_install_speaker_model",
            "meeting_transcript_filter", "meeting_cover_sheet",
        ] {
            XCTAssertEqual(detail.components(separatedBy: ".accessibilityIdentifier(\"\(identifier)\")").count - 1, 1, identifier)
        }
        // The page is drawn with what iOS gives. Its section switcher is the system's
        // segmented control...
        let tabs = block(in: detail, from: "private var tabBar: some View {")
        XCTAssertTrue(tabs.contains("Picker(\"Section\", selection: $tab) {"))
        XCTAssertTrue(tabs.contains(".pickerStyle(.segmented)"))
        XCTAssertTrue(tabs.contains(".accessibilityIdentifier(\"meeting_detail_tabs\")"))
        // ...its actions the system's capsule buttons, glass where there is glass...
        let buttons = block(in: detail, from: "struct MeetingActionButtons: ViewModifier {")
        XCTAssertTrue(buttons.contains("if #available(iOS 26.0, *) {"))
        XCTAssertTrue(buttons.contains(".buttonStyle(.glass)"))
        XCTAssertTrue(buttons.contains(".buttonStyle(.bordered)"))
        XCTAssertEqual(buttons.components(separatedBy: ".buttonBorderShape(.capsule)").count - 1, 2)
        // ...its cards the grouped surface with dividers between rows, its empty state,
        // alert and sheet the system's, and its text the system's styles.
        for native in [
            "Color(.secondarySystemGroupedBackground)", "Divider()", "ContentUnavailableView {", "ProgressView(value:",
            ".alert(\"Rename Speaker\", isPresented: isRenamingSpeaker) {", ".presentationDetents([.medium, .large])",
            ".presentationDragIndicator(.visible)", "ShareLink(item:", ".contextMenu {", "Label(\"All Speakers\"",
            ".font(.title2.bold())", ".font(.headline)", ".font(.body)", ".font(.subheadline)", ".font(.footnote)",
        ] {
            XCTAssertTrue(detail.contains(native), native)
        }
        for ported in [
            ".font(.yap(", "YapMatteButtonStyle", "YapChipButtonStyle", "YapQuietActionStyle", "yapEditorialCard",
            "YapEditorialSectionHeader", "YapEditorialSearchField", "YapEditorialTag", "matchedGeometryEffect",
        ] {
            XCTAssertFalse(detail.contains(ported), ported)
        }
        // What stays Yap's own drawing: the cover, the talk-share bar, the mood ribbon.
        for bespoke in ["YapEditorialCoverSleeve(meeting:", "YapCoverCrownBackdrop(meeting:", "MeetingTalkShareBar(", "YapEditorialMoodRibbon("] {
            XCTAssertTrue(detail.contains(bespoke), bespoke)
        }
        // A row is forty-four points to hit.
        XCTAssertGreaterThanOrEqual(detail.components(separatedBy: "minHeight: 44").count - 1, 5)

        // Who spoke is on the page only while the lock is off...
        let page = block(in: detail, from: "private func pageLayout(_ entry: YapMeetingLibraryEntry) -> some View {")
        XCTAssertTrue(page.contains("if !isPrivacyLocked {\n                        speakersCard("))
        XCTAssertEqual(detail.components(separatedBy: "speakersCard(").count - 1, 2, "declared once, drawn once")
        // ...the lock takes down everything that names a speaker or quotes one...
        let locking = block(in: detail, from: ".onChange(of: isPrivacyLocked) { _, locked in")
        for cleared in ["speakerFilter = nil", "renamingSpeaker = nil", "speakerNameDraft = \"\"", "query = \"\"", "viewing = nil"] {
            XCTAssertTrue(locking.contains(cleared), cleared)
        }
        // ...and neither the line of facts nor the three actions say anything of it.
        let meta = block(in: detail, from: "private func meta(_ entry: YapMeetingLibraryEntry) -> String {")
        XCTAssertTrue(meta.contains("if !isPrivacyLocked {\n            if entry.speakerCount > 0"))
        let actions = block(in: detail, from: "private func actions(_ entry: YapMeetingLibraryEntry) -> some View {")
        XCTAssertTrue(actions.contains("if !isPrivacyLocked {\n                Button {\n                    if entry.brief.isEmpty {"))
        XCTAssertTrue(block(in: detail, from: "private func photos(of entry: YapMeetingLibraryEntry) -> [YapVisualMoment] {")
            .contains("guard !isPrivacyLocked, !visual.isPrivacyLocked, let uuid = entry.uuid else { return [] }"))

        // The library shows no cover while the lock is on, a photo chosen as one included.
        let library = code(try source("Yap/Services/YapEditorialLibraryModel.swift"))
        XCTAssertTrue(library.contains("privacyLockEnabled: isPrivacyLocked\n"))
        // Every row of the Meetings list wears the meeting's cover.
        XCTAssertTrue(code(try source("Yap/Views/MeetingsTabView.swift")).contains("YapEditorialCoverSleeve(meeting: entry, style: .crispThumb)"))
        // The page's cover: large on its own, a small sleeve in the title block of a deck.
        XCTAssertTrue(detail.contains("YapEditorialCoverSleeve(meeting: entry, style: style"))
        XCTAssertTrue(detail.contains("coverButton(entry, style: .heroLarge)"))
        XCTAssertTrue(detail.contains("coverButton(entry, style: .crispThumb)"))
        XCTAssertTrue(detail.contains("YapCoverCrownBackdrop(meeting: entry"))
    }

    func testTheNewFilesAreInTheAppAndOnlyThere() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let lines = project.components(separatedBy: .newlines)
        for file in [
            "YapMobileDiarizer.swift", "YapMeetingArtworkGenerator.swift", "YapMeetingCoverRenderer.swift", "YapBuild10MeetingTests.swift",
        ] {
            let mentions = lines.filter { $0.contains("/* \(file)") }
            XCTAssertEqual(mentions.count, 4, file)
            // Ids of this track's own, so the project file merges with the other track's.
            for line in mentions {
                XCTAssertTrue(line.trimmingCharacters(in: .whitespaces).hasPrefix("DA10A"), line)
            }
        }
        // Compiled into Yap itself and into nothing else: not the keyboard, not the Live
        // Activity, not the Lock Screen camera.
        func sources(ofTarget name: String) throws -> String {
            let target = block(in: project, from: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;")
            let phase = try XCTUnwrap(target.range(of: #"[0-9A-F]{24} /\* Sources \*/"#, options: .regularExpression))
            let id = String(target[phase].prefix(24))
            return block(in: project, from: "\(id) /* Sources */ = {\n\t\t\tisa = PBXSourcesBuildPhase;")
        }
        let app = try sources(ofTarget: "Yap")
        for file in ["YapMobileDiarizer.swift", "YapMeetingArtworkGenerator.swift", "YapMeetingCoverRenderer.swift"] {
            XCTAssertTrue(app.contains("/* \(file) in Sources */"), file)
            for other in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
                XCTAssertFalse(try sources(ofTarget: other).contains(file), "\(file) in \(other)")
            }
        }
        // What the extensions do compile from YapCore stays free of what they may not
        // link: the new files there import Foundation and nothing else.
        for file in ["YapMobileSpeakerClusterer.swift", "YapVoiceFingerprint.swift", "YapMeetingCoverArt.swift", "YapMeetingCoverFiles.swift"] {
            let imports = code(try source("YapCore/Sources/YapCore/\(file)"))
                .components(separatedBy: .newlines)
                .filter { $0.hasPrefix("import ") || $0.hasPrefix("@preconcurrency import ") }
            XCTAssertEqual(imports, ["import Foundation"], file)
        }
    }
}
