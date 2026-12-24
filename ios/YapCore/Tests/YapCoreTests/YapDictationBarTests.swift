import XCTest
@testable import YapCore

/// Yap Keyboard's bar while a dictation is taken, Undo of a cancelled one, Scratchpad drafts and
/// "Continue in Yap": and that none of it is there once Privacy Lock is on, or nobody can tell.
@MainActor
final class YapDictationBarTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!

    override func setUp() async throws {
        suite = "yap-dictation-bar-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        setLock(false)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func setLock(_ isOn: Bool) {
        var settings = store.loadSettings()
        settings.privacyLockEnabled = isOn
        XCTAssertTrue(store.saveSettings(settings, explicitUnlock: !isOn))
    }

    private func breakSettings() throws {
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("yap.shared.settings.v1.json"))
    }

    private var notes: YapNotesStore { YapNotesStore(store: store) }

    private func settle(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func pause() async { try? await Task.sleep(for: .milliseconds(80)) }

    // MARK: - The Bar

    private func bar(
        _ phase: YapKeyboardVoicePhase, onLetters: Bool = true, drafts: Bool = true,
        to destination: YapDictationBar.Destination = .field, words: String = "", takes: Int = 9
    ) -> YapDictationBar? {
        YapDictationBar.resolve(
            phase: phase, isHeld: phase == .listening(hold: true), hasMicOnBar: onLetters, offersDrafts: drafts,
            destination: destination, words: words, takesSoFar: takes)
    }

    func testTheMicrophoneIsTheOnlyThingThatFinishes() throws {
        let live = YapKeyboardVoicePhase.listening(hold: false)
        XCTAssertEqual(YapMicKeyGesture.tap(in: live), .finish)
        XCTAssertTrue(live.micKey.isAccentFilled)
        XCTAssertEqual(live.micKey.symbolName, "stop.fill")
        // The bar has a way out and two ways on, and none that finishes.
        XCTAssertEqual(YapDictationBar.Control.allCases, [.cancel, .talkIntoDraft, .continueInYap])
        let bar = try XCTUnwrap(bar(live))
        XCTAssertEqual(bar.leading, [.cancel], "at the far end from the microphone")
        XCTAssertEqual(bar.trailing, [.talkIntoDraft, .continueInYap])
        for phase in [YapKeyboardVoicePhase.ready, .needsWake, .processing, .needsFullAccess] {
            XCTAssertNil(self.bar(phase), "\(phase)")
        }
    }

    func testWhatIsOnTheBar() {
        XCTAssertEqual(bar(.connecting), .init(leading: [.cancel], trailing: [], line: .starting), "nothing to move yet")
        XCTAssertEqual(bar(.listening(hold: true)), .init(leading: [], trailing: [], line: .listening), "no finger is free")
        XCTAssertEqual(bar(.listening(hold: false), drafts: false)?.trailing, [], "absent, and not greyed out")
        XCTAssertEqual(bar(.listening(hold: false), to: .draft)?.trailing, [.continueInYap], "it is one already")
        XCTAssertEqual(bar(.listening(hold: false), to: .draft, words: "hi")?.line, .intoDraft, "the pad has the words")
        XCTAssertEqual(bar(.listening(hold: false), to: .note)?.trailing, [])
        XCTAssertEqual(bar(.listening(hold: false), to: .note)?.line, .intoNote)
        XCTAssertEqual(bar(.listening(hold: false), words: "on my way")?.line.text, "on my way")
        // On the voice-only keyboard the pad finishes, and nothing on the bar is near it.
        let voice = bar(.listening(hold: false), onLetters: false)
        XCTAssertEqual(voice?.leading, [])
        XCTAssertEqual(voice?.trailing, [.talkIntoDraft, .continueInYap, .cancel])
    }

    func testTheWayToFinishIsSaidThreeTimes() {
        let live = YapKeyboardVoicePhase.listening(hold: false)
        for take in 0..<3 { XCTAssertEqual(bar(live, takes: take)?.line.text, "Tap mic to finish") }
        XCTAssertEqual(bar(live, takes: 3)?.line.text, "Listening…")
        XCTAssertEqual(bar(live, words: "so", takes: 0)?.line.text, "so", "the words are more to the point")
        XCTAssertEqual(bar(.listening(hold: true), takes: 0)?.line.text, "Listening…")
    }

    func testANarrowBarLosesItsWaveformAndNeverAControl() throws {
        let bar = try XCTUnwrap(bar(.listening(hold: false)))
        // What the microphone leaves of an iPhone's width.
        for (screen, shows) in [(440.0, true), (402, true), (393, true), (375, true), (320, false)] {
            XCTAssertEqual(bar.showsWaveform(width: screen - 58), shows, "\(screen)")
        }
        XCTAssertGreaterThanOrEqual(YapDictationBar.controlWidth, 44)
        XCTAssertGreaterThan(320 - 58 - 3 * YapDictationBar.controlWidth, 80, "and there is still room for words")
    }

    func testAHeldMicrophoneIsSlidUpForADraft() {
        XCTAssertTrue(YapMicKeyGesture.drafts(dx: 0, dy: -44))
        XCTAssertTrue(YapMicKeyGesture.drafts(dx: -30, dy: -60))
        for (dx, dy) in [(0.0, -43.0), (0, 60), (-60, -60), (-80, 0), (60, -55)] {
            XCTAssertFalse(YapMicKeyGesture.drafts(dx: dx, dy: dy), "\(dx) \(dy)")
        }
        // One way or the other, and never both.
        for dx in stride(from: -90.0, through: 90, by: 10) {
            for dy in stride(from: -90.0, through: 90, by: 10) {
                XCTAssertFalse(YapMicKeyGesture.drafts(dx: dx, dy: dy) && YapMicKeyGesture.discards(dx: dx, dy: dy))
            }
        }
    }

    // MARK: - Undo of a Cancelled Dictation

    private func cancel(
        _ heard: String = "a long message", seconds: TimeInterval = 40, listening: Bool = true, spoken: Bool = false,
        generation: UInt64?, now: Date
    ) -> YapCancelledTake? {
        YapCancelledTake(
            requestID: UUID(), noteID: UUID(), isDraft: true, heard: heard, startedAt: now.addingTimeInterval(-seconds),
            wasListening: listening, generation: generation, isSpoken: spoken, now: now)
    }

    func testACancelledDictationCanBeHadBackForAMoment() throws {
        let now = Date(), generation = try XCTUnwrap(store.draftsUnlockedGeneration)
        let take = try XCTUnwrap(cancel(generation: generation, now: now))
        func isThere(_ seconds: TimeInterval, grace: TimeInterval = 0) -> Bool {
            take.isRestorable(generation: store.draftsUnlockedGeneration, grace: grace, now: now.addingTimeInterval(seconds))
        }
        XCTAssertTrue(isThere(0))
        XCTAssertTrue(isThere(4.9))
        XCTAssertFalse(isThere(5), "its time is up")
        XCTAssertTrue(isThere(6.9, grace: YapCancelledTake.grace), "Yap waits for a word that is on its way")
        XCTAssertFalse(isThere(7, grace: YapCancelledTake.grace))
        XCTAssertFalse(isThere(-60), "the clock was set back")
        let spoken = try XCTUnwrap(cancel(spoken: true, generation: generation, now: now))
        XCTAssertTrue(spoken.isRestorable(generation: generation, now: now.addingTimeInterval(14)), "VoiceOver takes longer")
        XCTAssertFalse(String(describing: take).contains("message"), "nothing said is in a log")
    }

    func testASlipOfAFingerIsNotKept() {
        let now = Date()
        XCTAssertNil(cancel("", seconds: 0.4, generation: 0, now: now))
        XCTAssertNil(cancel(" \n", seconds: 0.4, generation: 0, now: now))
        XCTAssertNotNil(cancel("", seconds: 5, generation: 0, now: now), "the words may only be late")
        XCTAssertNotNil(cancel("yes", seconds: 0.4, generation: 0, now: now))
        XCTAssertNil(cancel(listening: false, generation: 0, now: now), "nothing was recorded")
    }

    func testPrivacyLockTakesACancelledDictationForGood() throws {
        let now = Date()
        let take = try XCTUnwrap(cancel(generation: store.draftsUnlockedGeneration, now: now))
        setLock(true)
        XCTAssertNil(store.draftsUnlockedGeneration)
        XCTAssertFalse(take.isRestorable(generation: store.draftsUnlockedGeneration, now: now))
        XCTAssertNil(cancel(generation: store.draftsUnlockedGeneration, now: now), "nor is one kept")
        setLock(false)
        XCTAssertNotNil(store.draftsUnlockedGeneration)
        XCTAssertFalse(take.isRestorable(generation: store.draftsUnlockedGeneration, now: now), "it was on in between")
    }

    func testSettingsThatCannotBeReadCountAsLocked() throws {
        let take = try XCTUnwrap(cancel(generation: store.draftsUnlockedGeneration, now: Date()))
        try breakSettings()
        XCTAssertNil(store.draftsUnlockedGeneration)
        XCTAssertFalse(take.isRestorable(generation: store.draftsUnlockedGeneration))
        XCTAssertThrowsError(try notes.load()) { XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked) }
        XCTAssertThrowsError(try notes.change([(UUID(), { @Sendable in $0.drafting("secret") })]))
    }

    /// Reading it, or finding out that Yap is gone, takes longer than Undo is on the bar. The time is
    /// not asked for any more then, and the lock still is.
    func testATakeThatIsBeingBroughtBackOutlivesTheBarButNotTheLock() throws {
        let long = Date().addingTimeInterval(-600)
        let take = try XCTUnwrap(cancel(generation: store.draftsUnlockedGeneration, now: long))
        XCTAssertFalse(take.isRestorable(generation: store.draftsUnlockedGeneration))
        XCTAssertTrue(take.isUntouchedByLock(generation: store.draftsUnlockedGeneration))
        // Anything else that is saved is no reason to lose it.
        var settings = store.loadSettings()
        settings.bridgeKeepWarmMinutes += 1
        XCTAssertTrue(store.saveSettings(settings))
        XCTAssertTrue(take.isUntouchedByLock(generation: store.draftsUnlockedGeneration))
        setLock(true)
        XCTAssertFalse(take.isUntouchedByLock(generation: store.draftsUnlockedGeneration))
        setLock(false)
        XCTAssertNotNil(store.draftsUnlockedGeneration)
        XCTAssertFalse(take.isUntouchedByLock(generation: store.draftsUnlockedGeneration), "on and off again")
        let next = try XCTUnwrap(cancel(generation: store.draftsUnlockedGeneration, now: Date()))
        XCTAssertTrue(next.isUntouchedByLock(generation: store.draftsUnlockedGeneration), "one from after it")
        try breakSettings()
        XCTAssertFalse(next.isUntouchedByLock(generation: store.draftsUnlockedGeneration))
    }

    func testDraftsAreOpenOnlyWhereEverythingSaysSo() {
        func isOpen(_ locked: Bool = false, _ generation: UInt64? = 3, _ field: YapFieldSensitivity = .ordinary, _ storage: Bool = true) -> Bool {
            YapDraftAccess.isOpen(isPrivacyLocked: locked, generation: generation, sensitivity: field, hasStorage: storage)
        }
        XCTAssertTrue(isOpen())
        XCTAssertFalse(isOpen(true))
        XCTAssertFalse(isOpen(false, nil), "the keyboard has not heard of the lock yet, and the file has it")
        XCTAssertFalse(isOpen(false, 3, .restricted))
        XCTAssertFalse(isOpen(false, 3, .unknown))
        XCTAssertFalse(isOpen(false, 3, .ordinary, false))
    }

    // MARK: - What Is Said Between the Two

    func testCommandsAndRequestsCarryADraft() throws {
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let (request, note, cancelled) = (UUID(), UUID(), UUID())
        for action in [YapKeyboardCommandAction.restoreDictation, .retargetDictation, .stopDictation, .cancelDictation] {
            store.postKeyboardCommand(YapKeyboardCommand(
                action: action, requestId: request, noteID: note, isDraft: true, cancelledRequestId: cancelled))
            let read = try XCTUnwrap(store.consumePendingKeyboardCommand())
            XCTAssertEqual(read.action, action)
            XCTAssertEqual([read.requestId, read.noteID, read.cancelledRequestId], [request, note, cancelled])
            XCTAssertEqual(read.isDraft, true)
        }
        store.savePendingKeyboardRequest(YapKeyboardPendingRequest(noteID: note, isDraft: true, isContinued: true))
        let saved = try XCTUnwrap(store.loadPendingKeyboardRequest())
        XCTAssertEqual([saved.isDraft, saved.isContinued], [true, true])
        // One saved by a build from before drafts.
        let old = try encoder.encode(YapKeyboardPendingRequest())
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("raft"))
        XCTAssertNil(try decoder.decode(YapKeyboardPendingRequest.self, from: old).isDraft)
    }

    func testContinueInYapIsALinkWithNothingOfWhatWasSaid() throws {
        let (request, note) = (UUID(), UUID())
        let url = YapKeyboardWakeLink.continueURL(requestID: request, noteID: note)
        XCTAssertEqual(url.absoluteString, "yap://dictate?source=keyboard&continue=\(request.uuidString)&note=\(note.uuidString)")
        XCTAssertEqual(YapKeyboardWakeLink.request(from: url), .continueDraft(requestId: request, noteID: note))
        // One that is cut short is nothing, and above all not a new recording.
        for broken in [
            "continue=\(request.uuidString)", "continue=&note=\(note.uuidString)", "continue=x&note=\(note.uuidString)",
            "continue=\(request.uuidString)&note=x"
        ] {
            XCTAssertNil(YapKeyboardWakeLink.request(from: try XCTUnwrap(URL(string: "yap://dictate?source=keyboard&\(broken)"))), broken)
        }
    }

    // MARK: - Drafts in the Notes' Store

    func testADraftIsANoteInTheOneStoreThereIs() throws {
        let id = UUID()
        let text = "Hi Sam,\n\nrunning late. Two things:\n- the keys\n- the dog"
        try notes.change([(id, { @Sendable in $0.drafting("  \(text)\n") })])
        let draft = try XCTUnwrap(notes.load().first)
        XCTAssertEqual(draft.id, id)
        XCTAssertEqual(draft.draft?.state, .open)
        XCTAssertEqual(draft.text, text)
        XCTAssertEqual(YapNoteCard(draft).text, text, "it is pasted as it was said, empty lines and all")
        XCTAssertEqual(YapNoteSummary(draft).title, "Hi Sam,")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("Notes").path)
            .filter { $0.hasSuffix(".json") }, ["notes.json"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Pocket").path))
        XCTAssertNil(YapNote(id: id).drafting(" \n "), "nothing was said")
    }

    func testWhatIsSaidIntoAPastedDraftOpensItAgain() throws {
        let draft = try XCTUnwrap(YapNote().drafting("one", now: 10))
        let pasted = try XCTUnwrap(draft.marked(.pasted, now: 20))
        XCTAssertEqual(pasted.draft, YapNoteDraft(.pasted, changedAtMillis: 20))
        XCTAssertEqual(pasted.updatedAtMillis, 10, "it says what it did")
        XCTAssertNil(pasted.marked(.pasted, now: 30), "the first time counts")
        let more = try XCTUnwrap(pasted.drafting("two", now: 40))
        XCTAssertEqual(YapNoteCard(more).text, "one\ntwo")
        XCTAssertEqual(more.draft, YapNoteDraft(.open, changedAtMillis: 40))
        // A note that was kept is never made a draft again by the keyboard.
        let kept = YapNote(text: "Trip", isTitled: true)
        XCTAssertNil(kept.drafting("more")?.draft)
        XCTAssertNil(kept.marked(.done))
    }

    func testDoneDraftsStayForSevenDaysAndThenAreGoneFromTheFile() throws {
        let day: Int64 = 24 * 3_600 * 1_000, now = YapNote.now()
        func draft(_ text: String, _ state: YapNoteDraft.State, days: Int64) -> YapNote {
            YapNote(text: text, createdAtMillis: 1, draft: YapNoteDraft(state, changedAtMillis: now - days * day))
        }
        try notes.save([
            .put(draft("fresh", .done, days: 6)), .put(draft("old", .open, days: 60)), .put(draft("used", .pasted, days: 60)),
            .put(YapNote(text: "note", createdAtMillis: 1))
        ])
        XCTAssertEqual(try Set(notes.load().map(\.text)), ["fresh", "old", "used", "note"])
        let gone = draft("gone", .done, days: 8)
        XCTAssertTrue(gone.isExpiredDraft())
        XCTAssertFalse(gone.isExpiredDraft(now: 0), "the clock was set back")
        try notes.save([.put(gone)])
        let file = folder.appendingPathComponent("Notes/notes.json")
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("gone"))
        // One that is there when its time is up is not shown, and goes with the next change.
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        let place = try XCTUnwrap(archive.firstIndex { $0["text"] as? String == "fresh" })
        archive[place]["draft"] = ["state": "done", "changedAtMillis": now - 8 * day]
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        XCTAssertEqual(try Set(notes.load().map(\.text)), ["old", "used", "note"])
        try notes.change([(UUID(), { @Sendable in $0.adding("new") })])
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("fresh"))
    }

    func testADamagedTimeOfADraftStopsNothing() throws {
        func done(_ millis: Int64) -> YapNote {
            YapNote(text: "hi", createdAtMillis: 1, draft: YapNoteDraft(.done, changedAtMillis: millis))
        }
        for long in [Int64.min, Int64.min + 1, -1] as [Int64] { XCTAssertTrue(done(long).isExpiredDraft(), "\(long)") }
        XCTAssertFalse(done(.max).isExpiredDraft(), "from the future")
        XCTAssertFalse(done(.max).isExpiredDraft(now: .min))
        for state in [YapNoteDraft.State.open, .pasted] {
            for (then, now) in [(Int64.min, Int64.max), (Int64.max, Int64.min), (Int64.min, 0)] as [(Int64, Int64)] {
                XCTAssertFalse(YapDraftAge.text(
                    for: YapNoteDraft(state, changedAtMillis: then), updatedAtMillis: then, now: now).isEmpty)
            }
        }
        // As it comes from the file, with another note that is not to be lost for it.
        try notes.save([.put(YapNote(text: "kept", createdAtMillis: 1)), .put(done(YapNote.now()))])
        let file = folder.appendingPathComponent("Notes/notes.json")
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        let place = try XCTUnwrap(archive.firstIndex { $0["text"] as? String == "hi" })
        archive[place]["draft"] = ["state": "done", "changedAtMillis": Int64.min]
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        XCTAssertEqual(try notes.load().map(\.text), ["kept"])
    }

    func testNotesFromBeforeDraftsAndStrangeStatesAreStillRead() throws {
        let id = UUID().uuidString
        let old = try JSONDecoder().decode(YapNote.self, from: Data(#"{"id":"\#(id)","text":"hi"}"#.utf8))
        XCTAssertNil(old.draft)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("draft"))
        let odd = try JSONDecoder().decode(
            YapNote.self, from: Data(#"{"id":"\#(id)","text":"hi","draft":{"state":"later","changedAtMillis":1}}"#.utf8))
        XCTAssertEqual(odd.text, "hi", "the words are worth more than how far along they were")
        XCTAssertNil(odd.draft)
    }

    func testYapAndTheKeyboardDoNotUndoEachOther() throws {
        let one = try XCTUnwrap(YapNote().drafting("one", now: 10))
        try notes.save([.put(one)])
        let writer = YapNotesWriter(store: notes)
        var desk = YapNotesDesk { 50 }
        desk.unseal(try writer.load())
        _ = desk.editing(one.id)
        // Pasted on the keyboard while it is being written in here.
        try notes.change([(one.id, { @Sendable in $0.marked(.pasted, now: 30) })])
        desk.edit(one.id) { $0.append("two") }
        desk.keep(one.id)
        XCTAssertNil(writer.saveNow(desk.takeChanges()))
        var stored = try XCTUnwrap(notes.load().first)
        XCTAssertEqual(YapNoteCard(stored).text, "one\ntwo")
        XCTAssertEqual(stored.draft?.state, .pasted)
        // Keep as Note, with the page open.
        desk.refresh(try writer.load())
        desk.setDraft(one.id, nil)
        XCTAssertNil(writer.saveNow(desk.takeChanges()))
        stored = try XCTUnwrap(notes.load().first)
        XCTAssertNil(stored.draft)
        try notes.change([(one.id, { @Sendable in $0.marked(.done) })])
        XCTAssertNil(try notes.load().first?.draft, "the keyboard's card is behind: the note is kept")
    }

    // MARK: - Dictated Into

    func testADictationIntoADraftIsWrittenByYapAndForgottenUnderTheLock() throws {
        let writer = YapNotesWriter(store: notes), id = UUID()
        let speech = writer.listen(for: id, asDraft: true)
        XCTAssertNil(writer.add("On my way.\n\nTen minutes.", for: speech))
        let draft = try XCTUnwrap(notes.load().first)
        XCTAssertEqual(draft.id, id)
        XCTAssertEqual(draft.draft?.state, .open)
        XCTAssertEqual(draft.text, "On my way.\n\nTen minutes.")
        // Begun before the lock, and done after it is off again.
        let late = writer.listen(for: UUID(), asDraft: true)
        writer.seal([])
        writer.unseal()
        XCTAssertEqual(writer.add("secret", for: late), .privacyLocked)
        setLock(true)
        XCTAssertEqual(writer.add("secret", for: writer.listen(for: UUID(), asDraft: true)), .privacyLocked)
        setLock(false)
        XCTAssertEqual(try writer.load().map(\.text), ["On my way.\n\nTen minutes."])
    }

    // MARK: - On the Keyboard

    private func drawers() -> YapKeyboardDrawerModel {
        let model = YapKeyboardDrawerModel(store: store)
        model.setField(.ordinary)
        return model
    }

    func testDraftsComeFirstAndDoneOnesAreNotThere() async throws {
        let drafts = ["a", "b", "c"].enumerated().map { index, text in
            YapNote(text: text, createdAtMillis: Int64(index + 1), draft: YapNoteDraft([.open, .pasted, .done][index]))
        }
        try notes.save(drafts.map { .put($0) } + [.put(YapNote(text: "Shopping", isTitled: true, createdAtMillis: 9))])
        let model = drawers(), card = model.notes
        model.show(.notes)
        await settle { card.page == .list }
        XCTAssertEqual(YapNoteCardModel.Side.allCases, [.drafts, .notes])
        XCTAssertEqual(card.side, .drafts)
        XCTAssertEqual(card.drafts.map(\.title), ["b", "a"])
        XCTAssertEqual(card.shelf.map(\.title), ["Shopping"], "a draft is not among the notes")
        card.show(.notes)
        card.refresh()
        await pause()
        XCTAssertEqual(card.side, .notes, "where the user went")
        card.openNote(drafts[0].id)
        await settle { card.page == .note }
        XCTAssertEqual(card.card?.draft?.state, .open)
        // Whoever has no drafts sees their notes, as before there were any.
        try notes.save(drafts.map { .remove($0.id) })
        model.close()
        model.show(.notes)
        await settle { card.page == .list }
        XCTAssertEqual(card.side, .notes)
        XCTAssertEqual(card.drafts, [])
    }

    func testThePadIsOpenOnADraftThatIsNotThereYet() async throws {
        let model = drawers(), id = UUID()
        XCTAssertTrue(model.offersDrafts)
        model.openDraft(id)
        XCTAssertEqual(model.open, .notes)
        XCTAssertEqual(model.notes.page, .note)
        XCTAssertEqual(model.notes.card?.id, id)
        model.notes.setDictating(id)
        await pause()
        XCTAssertEqual(model.notes.card?.id, id, "and the list that was being read does not take its place")
        XCTAssertEqual(model.notes.card?.draft?.state, .open)
        XCTAssertEqual(try notes.load(), [], "nothing is written before there is something")
        // Yap has written it.
        try notes.change([(id, { @Sendable in $0.drafting("there") })])
        model.notes.setDictating(nil)
        await settle { model.notes.card?.text == "there" }
    }

    func testSaveReadAndMark() async throws {
        let card = drawers().notes, id = UUID()
        var saved: Bool?, read: (text: String, state: YapNoteDraft.State)?
        card.saveDraft("lifted", id: id) { saved = $0 }
        await settle { saved != nil }
        XCTAssertEqual(saved, true)
        card.readDraft(id) { read = $0 }
        await settle { read != nil }
        XCTAssertEqual(read?.text, "lifted")
        XCTAssertEqual(read?.state, .open)
        card.mark(id, as: .pasted)
        await settle { (try? notes.load().first?.draft?.state) == .pasted }
        card.mark(id, as: .done)
        await settle { (try? notes.load().first?.draft?.state) == .done }
        XCTAssertEqual(try notes.load().count, 1, "done is not deleted")
        var answered = false
        card.readDraft(UUID()) { read = $0; answered = true }
        await settle { answered }
        XCTAssertNil(read, "one that was deleted in Yap")
    }

    func testWhatIsTypedInANewDraftIsADraft() async throws {
        let model = drawers(), card = model.notes
        model.show(.notes)
        await settle { card.page == .list }
        XCTAssertEqual(card.side, .notes, "there are none")
        card.show(.drafts)
        card.openNewNote()
        XCTAssertNotNil(card.card?.draft)
        model.beginJotting()
        card.type(before: "typed", after: "")
        model.endJotting()
        await settle { (try? notes.load().count) == 1 }
        XCTAssertEqual(try notes.load().first?.draft?.state, .open)
        XCTAssertEqual(try notes.load().first?.text, "typed")
    }

    func testPrivacyLockShutsDraftsAtOnceWhoeverHearsOfItFirst() async throws {
        let id = UUID()
        try notes.change([(id, { @Sendable in $0.drafting("secret") })])
        let model = drawers(), card = model.notes
        model.openDraft(id)
        await settle { card.card?.text == "secret" }
        var answers = 0
        // On in the file, and this keyboard has not heard.
        setLock(true)
        XCTAssertNil(card.textToInsert())
        XCTAssertNil(card.card)
        XCTAssertNil(model.open)
        XCTAssertFalse(model.offersDrafts)
        card.saveDraft("more", id: UUID()) { XCTAssertFalse($0); answers += 1 }
        card.readDraft(id) { _ in answers += 10 }
        card.mark(id, as: .done)
        model.openDraft(id)
        await pause()
        XCTAssertEqual(answers, 1, "refused, and nothing was read")
        XCTAssertEqual(card.page, .closed)
        setLock(false)
        XCTAssertEqual(try notes.load().map(\.text), ["secret"])
        XCTAssertEqual(try notes.load().first?.draft?.state, .open)
    }

    func testALockThatComesOnInTheMiddleIsNotMissed() async throws {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var jobs: [@Sendable () -> Void] = []
            func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { jobs.append(job) } }
            func open() { lock.withLock { defer { jobs = [] }; return jobs }.forEach { $0() } }
        }
        let id = UUID(), gate = Gate()
        try notes.change([(id, { @Sendable in $0.drafting("secret") })])
        let model = YapKeyboardDrawerModel(store: store, worker: { gate.add($0) })
        model.setField(.ordinary)
        var answers = 0
        model.notes.readDraft(id) { _ in answers += 1 }
        model.notes.saveDraft("more", id: UUID()) { _ in answers += 1 }
        model.setPrivacyLocked(true)
        model.setPrivacyLocked(false)
        gate.open()
        await pause()
        XCTAssertEqual(answers, 0, "asked for before it, and answered after")
        XCTAssertEqual(try notes.load().map(\.text), ["secret"])
        // The same for a field that turns out to be a password's.
        model.notes.readDraft(id) { _ in answers += 1 }
        model.setField(.restricted)
        gate.open()
        await pause()
        XCTAssertEqual(answers, 0)
        XCTAssertFalse(model.offersDrafts)
    }

    // MARK: - After Paste

    func testWhatTheBarSaysOfADraft() {
        let id = UUID()
        XCTAssertEqual(YapDraftBar.ready(id).actions, [.continueInYap, .paste])
        XCTAssertNil(YapDraftBar.ready(id).lifetime(isSpoken: false), "it is what the user came back for")
        XCTAssertEqual(YapDraftBar.pasted(id).actions, [.undo, .markDone])
        XCTAssertEqual(YapDraftBar.pasted(id).lifetime(isSpoken: false), 6)
        XCTAssertEqual(YapDraftBar.sent(id).actions, [.undo])
        XCTAssertEqual(YapDraftBar.sent(id).message, "Sent · Draft cleared")
    }

    func testADraftIsClearedOnlyByACertainSend() {
        func pasted(_ steps: (inout YapPastedDraft) -> Bool) -> Bool {
            var draft = YapPastedDraft(id: UUID(), previous: .open, length: 20, at: 100)
            return steps(&draft)
        }
        XCTAssertTrue(pasted {
            _ = $0.fieldChanged(at: 100.1, before: 20, after: 0, hadRecentDelete: false)
            return $0.fieldChanged(at: 102, before: 0, after: 0, hadRecentDelete: false)
        }, "the app's own Send")
        XCTAssertTrue(pasted { $0.returnPressed(at: 102, returnKeyType: 7) }, "Send on the keyboard")
        XCTAssertFalse(pasted { $0.returnPressed(at: 102, returnKeyType: 0) }, "Return is a new line")
        XCTAssertFalse(pasted {
            _ = $0.fieldChanged(at: 100.1, before: 20, after: 0, hadRecentDelete: false)
            return $0.fieldChanged(at: 102, before: 0, after: 0, hadRecentDelete: true)
        }, "the user deleted it")
        XCTAssertFalse(pasted { $0.fieldChanged(at: 102, before: 0, after: 0, hadRecentDelete: false) }, "it never showed any text")
        XCTAssertFalse(pasted {
            _ = $0.fieldChanged(at: 100.1, before: 20, after: 0, hadRecentDelete: false)
            $0.leftTheField()
            return $0.fieldChanged(at: 102, before: 0, after: 0, hadRecentDelete: false)
        }, "another field")
    }

    func testAgesAreShort() {
        let minute: Int64 = 60_000
        func age(_ minutes: Int64, _ state: YapNoteDraft.State = .open) -> String {
            YapDraftAge.text(for: YapNoteDraft(state, changedAtMillis: 0), updatedAtMillis: 0, now: minutes * minute)
        }
        XCTAssertEqual([age(0), age(2), age(90), age(60 * 50)], ["now", "2m", "1h", "2d"])
        XCTAssertEqual([age(0, .pasted), age(2, .pasted)], ["Pasted", "Pasted 2m ago"])
        XCTAssertEqual(age(-5), "now")
    }

    // MARK: - Sources

    private func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { ios.deleteLastPathComponent() }
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func function(_ start: String, in text: String) throws -> Substring {
        let from = try XCTUnwrap(text.range(of: start), start)
        let end = try XCTUnwrap(text.range(of: "\n    }\n", range: from.upperBound..<text.endIndex), start)
        return text[from.lowerBound..<end.lowerBound]
    }

    /// Each of them after the one before it.
    private func assertOrder(_ parts: [String], in text: Substring, file: StaticString = #filePath, line: UInt = #line) {
        var rest = text
        for part in parts {
            guard let found = rest.range(of: part) else { return XCTFail("missing, or too early: \(part)", file: file, line: line) }
            rest = rest[found.upperBound...]
        }
    }

    func testYapHoldsACancelledDictationInMemoryAndAsksTheLockAgain() throws {
        let app = try source("Yap/Services/YapDictationBridge.swift")
        let keep = try function("private func dictationToKeep(", in: app)
        XCTAssertTrue(keep.contains("!settings.privacyLockEnabled"))
        XCTAssertTrue(keep.contains("generation: store.draftsUnlockedGeneration"))
        let restore = try function("private func restoreCancelledDictation(", in: app)
        XCTAssertTrue(restore.contains("cancelled.take.isRestorable(generation: store.draftsUnlockedGeneration"))
        assertOrder([
            "speechService.read(", "guard !Task.isCancelled,",
            "cancelled.take.isUntouchedByLock(generation: self.store.draftsUnlockedGeneration) else {",
            "deliverToKeyboardNote("
        ], in: restore)
        XCTAssertTrue(try function("private func cancelKeyboardNoteDictation()", in: app).contains("forgetCancelledDictation()"))
        XCTAssertTrue(try function("private func cancelKeyboardNoteDictation()", in: app).contains("continuedDraft = nil"))
        let held = keep + (try function("private func keepCancelledDictation(", in: app)) + restore
        for word in ["appendDictation", "saveKeyboardSession(", "copyAutomatically", "finalText", ".write("] {
            XCTAssertFalse(held.contains(word), word)
        }
        // What was thrown away once goes to no Mac, nor does what became a draft on the way.
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let read = try function("func read(_ recording: YapCancelledRecording)", in: speech)
        XCTAssertFalse(read.contains("offerToPairedMac"))
        XCTAssertFalse(read.contains("compute"))
        XCTAssertTrue(try function("private func retargetDictation(", in: app).contains("speechService.keepDictationOnThisIPhone()"))
        XCTAssertTrue(try function("private func retargetDictation(", in: app).contains("!store.loadPrivacyLockEnabled()"))
        XCTAssertTrue(try function("private func continueDraft(", in: app).contains("store.draftsUnlockedGeneration != nil"))
    }

    /// On and off again elsewhere is no change of the switch, and the audio goes all the same. So it
    /// does with any new dictation: the Action Button and Yap itself post no command.
    func testWhatIsHeldForUndoGoesWithTheLockAndWithAnyNewDictation() throws {
        let app = try source("Yap/Services/YapDictationBridge.swift")
        assertOrder([
            "store.loadSettingsWithSource()", "!cancelled.take.isUntouchedByLock(generation: store.draftsUnlockedGeneration)",
            "forgetCancelledDictation()", "guard loaded != settings else { return }"
        ], in: try function("private func adoptStoredSettings()", in: app))
        assertOrder(["forgetCancelledDictation()", "if isDictating {", "context = DictationContext("],
                    in: try function("    func startDictation(\n        source:", in: app))
    }

    /// A dictation that was moved to a draft and may not go there is thrown away. Finished as one for
    /// the field it would be typed, kept in history and sent to a paired Mac.
    func testADictationThatMayNotGoIntoItsDraftGoesNowhere() throws {
        let app = try source("Yap/Services/YapDictationBridge.swift")
        assertOrder(["!store.loadPrivacyLockEnabled(), store.draftsUnlockedGeneration != nil", "return false",
                     "if mine.keyboardNote?.noteID == noteID { return true }"],
                    in: try function("private func retargetDictation(", in: app))
        let put = try function("private func putWhereItGoes(", in: app)
        assertOrder(["context?.requestId == requestId else { return true }", "guard !retargetDictation(", "cancelDictation()",
                     "publishSession(status: .idle, requestId: requestId)", "return false"], in: put)
        XCTAssertFalse(put.contains("stopDictation()"))
        let commands = try function("private func processPendingKeyboardCommand()", in: app)
        let cases = commands.components(separatedBy: "\n        case ")
        func handler(_ name: String) throws -> Substring {
            try XCTUnwrap(cases.first { $0.hasPrefix(".\(name):") }, name)[...]
        }
        assertOrder(["guard putWhereItGoes(command) else { return }", "stopDictation()"], in: try handler("stopDictation"))
        XCTAssertTrue(try handler("retargetDictation").contains("putWhereItGoes(command)"))
        XCTAssertFalse(commands.contains("retargetDictation(command"), "nobody passes over what it answers")
        assertOrder(["speech != nil && !settings.privacyLockEnabled && store.draftsUnlockedGeneration != nil", "Notes are locked",
                     "return", "startDictation("], in: try handler("startDictation"))
    }

    func testTheKeyboardAsksAgainOnceADraftIsSaved() throws {
        let keyboard = try source("YapKeyboard/KeyboardViewController.swift")
        let keep = try function("private func keepWhatWasOnScreen(", in: keyboard)
        assertOrder([
            "mayUseDrafts, take.isUntouchedByLock(generation: store.draftsUnlockedGeneration)", "drafts.save(",
            "self.mayUseDrafts, take.isUntouchedByLock(generation: self.store.draftsUnlockedGeneration)", "show(.ready(id))"
        ], in: keep)
        XCTAssertFalse(keep.contains("isRestorable"), "its time may well be up by now")
        assertOrder(["generation = store.draftsUnlockedGeneration", "drafts.save(",
                     "self.mayUseDrafts, self.store.draftsUnlockedGeneration == generation", "takeBackInsertion?()", "show(.ready(id))"],
                    in: try function("func liftLastResult()", in: keyboard))
        let goOn = try function("func continueInYap()", in: keyboard)
        assertOrder(["generation = store.draftsUnlockedGeneration", "drafts.save(", "self.store.draftsUnlockedGeneration == generation",
                     "self.dropWhatWaits()", "guard self.mayUseDrafts", "show(.ready(id))"], in: goOn)
        assertOrder(["show(.ready(id))", "self.openInYap("], in: goOn)
        assertOrder(["guard mayUseDrafts else { return dropAftermath() }", "draftBar = bar"],
                    in: try function("private func show(_ bar: YapDraftBar", in: keyboard))
        assertOrder(["guard mayUseDrafts else {", "guard request.noteID == nil else {"],
                    in: try function("private func moveToDraft()", in: keyboard))
        assertOrder(["cancelledTake ?? restoring?.take", "take?.isUntouchedByLock(generation: generation) == false", "dropAftermath()"],
                    in: try function("private func dropWhatWaitsIfLocked()", in: keyboard))
        // Undo on "Pasted" while it is still landing a word at a time.
        assertOrder(["finishLanding()", "viewModel.popUndo()"], in: try function("private func performUndo()", in: keyboard))
    }

    func testTheKeyboardAsksBeforeEveryThingItDoesWithADraft() throws {
        let keyboard = try source("YapKeyboard/KeyboardViewController.swift")
        for name in [
            "func undoCancel()", "private func moveToDraft()", "func perform(_ action: YapDraftBar.Action)", "func pasteDraft(", "func copyDraft(",
            "private func draftWasSent()", "func liftLastResult()", "func continueInYap()", "private func noteWasWritten(",
            "private func keepWhatWasOnScreen("
        ] {
            XCTAssertTrue(try function(name, in: keyboard).contains("mayUseDrafts"), name)
        }
        XCTAssertTrue(try function("func enteredRestrictedField()", in: keyboard).contains("dropAftermath()"))
        for name in ["YapKeyboard/KeyboardViewController.swift", "YapCore/Sources/YapCore/Keyboard/YapDictationBar.swift"] {
            XCTAssertFalse(try source(name).contains("FoundationModels"), name)
        }
    }
}
