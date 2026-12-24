import AVFoundation
import Combine
import Foundation
import YapCore

/// People & Voices, Quick Sort and Sync History, as the app shows them.
///
/// With Privacy Lock on it holds nothing: `setPrivacyLocked` lets go of every name, line and clip
/// in the same turn, stops what is playing or being recorded, and nothing is read until the lock
/// is off again.
@MainActor
final class YapPeopleModel: ObservableObject {
    enum Boost: Equatable {
        case idle
        case recording(since: Date)
        case working
        case done
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .recording, .working: return true
            case .idle, .done, .failed: return false
            }
        }
    }

    /// Something short enough to read, and long enough.
    static let sentence = "Hi, it’s me. I’m reading this out loud so that Yap knows my voice, in a quiet room or in a noisy one."

    @Published private(set) var contents = YapPeopleContents()
    /// `contents` is what the files say. Until then nobody in it does not mean that there is nobody.
    @Published private(set) var isRead = false
    @Published private(set) var isLocked: Bool
    @Published private(set) var batch: YapQuickSortBatch<YapSortReceipt>?
    @Published private(set) var isReminding = false
    @Published private(set) var boost: Boost = .idle
    @Published private(set) var playingVoice: String?
    @Published private(set) var syncs: [YapSyncReceipt] = []
    /// Items about to be reverted that were edited here since: the user is asked first.
    @Published var asking: (sync: UUID, items: Set<String>, edited: Int)?
    @Published var problem: String?
    /// The pairs of a person and a contact the user said are not the same, as their keys.
    @Published private(set) var dismissedSuggestions = Set(UserDefaults.standard.stringArray(forKey: YapPeopleModel.dismissedKey) ?? [])

    let journal: YapSyncJournal
    private let library: YapPeopleLibrary
    /// Read by the library and the journal wherever they run.
    private let lock: YapPrivacyLockState
    private let player = YapVoiceClipPlayer()
    private var recorder: YapVoiceBoostRecorder?
    private var boostTask: Task<Void, Never>?
    /// `nil` while no recording is on its way.
    private var boostStep: YapVoiceBoostStep?
    private var scene = YapVoiceBoostStep.Scene.active
    /// What the cards of the batch were made from.
    private var deck = YapPeopleContents()
    private var taps = 0
    /// Goes up when Privacy Lock comes on: what a Mac was asked before that is not taken in after it.
    private var lockCount = 0
    private var heard = Set<String>()

    /// The turns were changed: the app takes them over from the store.
    var onTurnsChanged: () -> Void = {}
    /// Somebody's voice was forgotten, or everybody's: who was recognized before that no longer counts.
    var onVoicesForgotten: () -> Void = {}
    /// Voices were learned, forgotten or asked for: the paired Mac is to hear of it, or to be asked.
    /// `true` when the user has just asked for it.
    var onVoicesChanged: (_ asked: Bool) -> Void = { _ in }
    /// The voices changed: who is who in the contact book is held against them again.
    var onLinksDue: () -> Void = {}
    /// Words, transcripts or people were kept or taken back.
    var onSyncDecided: () -> Void = {}
    var recordingMeeting: () -> UUID? = { nil }
    var isMicrophoneInUse: () -> Bool = { true } {
        didSet { player.isMicrophoneInUse = isMicrophoneInUse }
    }
    weak var speech: YapSpeechService? {
        didSet {
            player.releaseAudioSession = { [weak speech] in speech?.releaseAudioSession($0) }
        }
    }

    init(store: YapSharedStore, isLocked: Bool, directory: URL? = nil) {
        self.isLocked = isLocked
        let lock = YapPrivacyLockState(store: store, isLocked: isLocked)
        self.lock = lock
        // The app's own container: the keyboard and the widgets have no use for a voice.
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapPeople", isDirectory: true)
        let voiceprints = YapVoiceprintStore(directory: root.appendingPathComponent("voices", isDirectory: true))
        library = YapPeopleLibrary(
            store: store, voiceprints: voiceprints,
            memory: YapPeopleStore(directory: root.appendingPathComponent("people", isDirectory: true)), isLocked: { lock.isLocked }
        )
        journal = YapSyncJournal(
            directory: root.appendingPathComponent("sync", isDirectory: true), store: store, voiceprints: voiceprints,
            isLocked: { lock.isLocked }
        )
        player.onStopped = { [weak self] in self?.playingVoice = nil }
    }

    func setPrivacyLocked(_ locked: Bool) {
        lock.set(locked)
        if locked {
            lockCount += 1
            player.unload()
            cancelBoost()
            batch = nil
            deck = YapPeopleContents()
            isRead = false
            contents = YapPeopleContents()
            syncs = []
            asking = nil
            problem = nil
            heard = []
            isReminding = false
            boost = .idle
            library.releaseMemory()
        }
        isLocked = locked
        // Read again from the files, for a page that is still open.
        if !locked {
            reload()
            reloadSyncs()
        }
    }

    // MARK: Reading

    func reload() {
        guard !isLocked else { return }
        let read = library.contents(recording: recordingMeeting())
        if read != contents { contents = read }
        if !isRead { isRead = true }
    }

    /// Runs a change, and says so when it could not be made.
    private func attempt<T>(_ body: () throws -> T) -> T? {
        guard !isLocked else { return nil }
        problem = nil
        do {
            return try body()
        } catch {
            switch error {
            case YapPeopleError.changed: problem = "This was changed meanwhile. Look at it again."
            case YapPeopleError.emptyName: problem = "Type their name."
            case YapSyncJournalError.expired: problem = "Older than 30 days: it can no longer be taken back."
            default: problem = "That couldn’t be saved. Try again."
            }
            yapLog(.app, "people.failed", ["code": YapDiagnosticLog.code(for: error)])
            return nil
        }
    }

    // MARK: Meetings

    /// A meeting was saved: what its speakers sounded like is kept, for somebody who asked for that.
    /// Returns whether any of them was recognised. With Privacy Lock on they are not even looked at.
    func remember(_ voices: [YapHeardVoice]) -> Bool {
        guard !isLocked else { return false }
        do {
            return try library.remember(voices) > 0
        } catch {
            yapLog(.app, "people.remember_failed", ["code": YapDiagnosticLog.code(for: error)])
            return false
        }
    }

    /// Who sounds like this, when Remember Voices is on and it is clear. Nobody under Privacy Lock.
    func recognize(_ vector: [Float]) -> String? { isLocked ? nil : library.recognize(vector) }

    func forget(meeting: UUID) {
        do {
            try library.forget(meeting: meeting)
        } catch {
            yapLog(.app, "people.forget_failed", ["code": YapDiagnosticLog.code(for: error)])
        }
        reload()
    }

    func timelineCleared() {
        try? library.removeOrphans()
        reload()
    }

    func noteNamed(meeting: UUID, from old: String, to name: String) {
        try? library.noteNamed(meeting: meeting, from: old, to: name)
        reload()
    }

    func newVoices(in meeting: UUID) -> Int {
        library.newVoices(in: meeting, contents: contents)
    }

    // MARK: Quick Sort

    func startSorting(meeting: UUID? = nil) {
        guard !isLocked else { return }
        reload()
        let cards = contents.cards.filter { card in
            meeting.map { id in card.voices.contains { $0.conversationID == id.uuidString } } ?? true
        }
        guard !cards.isEmpty else { return }
        deck = contents
        batch = YapQuickSortBatch(cards: cards)
        isReminding = false
        openCard()
    }

    func endSorting(startNext: Bool = false) {
        guard let ended = batch else { return }
        player.stop()
        batch = nil
        if ended.isFinished, ended.sortedCount > 0 { remind(YapSortReminder.finishedBatch) }
        reload()
        if startNext { startSorting() }
    }

    /// Voices this batch did not have.
    var hasMore: Bool {
        let done = Set(batch?.cards.flatMap(\.voices).map(\.id) ?? [])
        return contents.cards.contains { card in !card.voices.contains { done.contains($0.id) } }
    }

    var details: [YapVoiceDetail] { batch?.current.map(deck.details) ?? [] }
    /// The voices of the open card that have audio, the biggest first.
    private var audible: [YapVoiceDetail] { details.filter { YapMeetingAudioRecorder.stored(for: $0.conversationID) != nil } }
    var hasAudio: Bool { !audible.isEmpty }
    var choices: [YapVoiceCandidate] { batch?.current?.choices(among: contents.choices) ?? [] }

    private func openCard() {
        taps = 0
        heard = []
        player.stop()
        play()
    }

    /// Tapped: the clip once more, then one from another conversation. While one plays, it stops.
    func tapClip() {
        if playingVoice != nil { return player.stop() }
        taps += 1
        play()
    }

    private func play() {
        let audible = audible
        guard !isLocked, !audible.isEmpty else { return }
        let voice = audible[taps <= 1 ? 0 : (taps - 1) % audible.count]
        guard let turn = voice.turnIDs.first,
              player.play(turn: turn, of: library.turns(of: voice.conversationID), meeting: voice.conversationID) else { return }
        playingVoice = voice.id
        heard.insert(voice.id)
    }

    func accept() {
        guard let suggestion = batch?.current?.suggestion else { return }
        name(suggestion.name)
    }

    func name(_ name: String) {
        guard let card = batch?.current else { return }
        let heard = heard
        answer(.named(name)) { try self.library.name(card, name, heard: heard) }
    }

    func markNotAPerson() {
        guard let card = batch?.current else { return }
        answer(.notAPerson) { try self.library.markNotAPerson(card) }
    }

    func skip() {
        guard let card = batch?.current else { return }
        answer(.notSure) { try self.library.skip(card) }
    }

    private func answer(_ answer: YapQuickSortAnswer, _ work: () throws -> YapSortReceipt) {
        player.stop()
        guard let receipt = attempt(work) else { return }
        batch?.record(answer, receipt: receipt)
        changed()
        openCard()
    }

    func undoLast() {
        guard let batch, batch.canUndo else { return }
        player.stop()
        if let receipt = batch.lastReceipt, attempt({ try library.undo(receipt) }) == nil { return }
        self.batch?.takeBackLast()
        changed()
        openCard()
    }

    func undoAll() {
        while batch?.canUndo == true {
            if let receipt = batch?.lastReceipt, attempt({ try library.undo(receipt) }) == nil { break }
            batch?.takeBackLast()
        }
        changed()
        openCard()
    }

    private func changed() {
        onTurnsChanged()
        reload()
    }

    // MARK: People

    func setRemembersVoices(_ on: Bool) {
        // Or saving what is being recorded would turn it on again.
        if !on { cancelBoost() }
        _ = attempt { try library.setRemembersVoices(on) }
        // Also when a file could not be written: nobody is to be recognized from here on.
        if !on { onVoicesForgotten() }
        if !on { forgetInHistory(nil) }
        reload()
        // Those on the user's Mac come back. Turned off, the Mac is told nothing.
        if on, contents.remembersVoices { onVoicesChanged(true) }
    }

    /// People & Voices was opened.
    func opened() {
        reload()
        if !isLocked { onVoicesChanged(false) }
    }

    /// Brings the voices here and on the user's own Mac in step. Nothing is said when that does not
    /// work: a Mac from before it could do this, or out of reach, changes nothing here.
    func syncVoices(with mac: YapPairedMac, over client: YapMacParityClient, isCurrent: @escaping @MainActor () -> Bool) async {
        guard !isLocked else { return }
        let locks = lockCount
        do {
            let outcome = try await YapPeopleVoiceSync.run(
                with: mac, over: client, library: library, journal: journal, isCurrent: { [weak self] in
                    self?.isLocked == false && self?.lockCount == locks && isCurrent()
                }
            )
            guard outcome.changedPeople else { return }
            // Or a voice that was deleted on the Mac would go on being named in Ambient Listening.
            if outcome.removed > 0 { onVoicesForgotten() }
            reload()
            // A voice that came may be a contact's, as another device said.
            onLinksDue()
            // It has a receipt too.
            reloadSyncs(quietly: true)
        } catch {
            yapLog(.sync, "people.sync_failed", ["code": YapDiagnosticLog.code(for: error)])
        }
    }

    /// A receipt has the voices of whoever a sync brought. `nil` is everybody.
    private func forgetInHistory(_ ids: Set<String>?) {
        do {
            try journal.forgetPeople(ids)
        } catch {
            problem = "Some of it is still in Sync History. Try again."
            yapLog(.app, "people.forget_history_failed", ["code": YapDiagnosticLog.code(for: error)])
        }
    }

    func merge(_ person: YapPersonSummary, into other: YapPersonSummary) {
        _ = attempt { try library.merge(person, into: other) }
        changed()
    }

    func split(_ person: YapPersonSummary, conversations: Set<UUID>) {
        _ = attempt { try library.split(person, conversations: conversations) }
        changed()
    }

    /// Says that a person is a contact, here and in the contact book, which takes it to the user's other
    /// devices. One contact is one person: whoever was them before no longer is.
    func link(_ person: YapPersonSummary, to contact: YapperContact, in yapper: YapperModel) {
        guard attempt({ try library.link(person, toYapperID: contact.id, known: contact.allIDs) }) != nil else { return }
        let ids = library.linkIDs(of: person)
        yapper.attempt { try $0.changeBook { try $0.setVoice(ids, contact.id) } }
        reload()
    }

    /// Says that a contact is nobody in People & Voices, here and on the user's other devices.
    func unlink(_ contact: YapperContact, in yapper: YapperModel) {
        if let person = contents.people.first(where: { $0.linkedYapperID.map(contact.allIDs.contains) == true }) {
            _ = attempt { try library.link(person, toYapperID: nil, known: contact.allIDs) }
        }
        // Only when it was said before: there is nothing to take back otherwise.
        if contact.voice?.isLinked == true { yapper.attempt { try $0.changeBook { try $0.setVoice([], contact.id) } } }
        reload()
    }

    /// The contact book changed, or the voices did: who is who is the same in both from here on. A link from
    /// before links were synced is told to the book, once.
    func reconcileLinks(with yapper: YapperModel) {
        guard !isLocked, !yapper.isLocked, yapper.hasLoaded, yapper.snapshot.card != nil else { return }
        let plan = yapper.snapshot.book.voiceLinks(for: library.linkedVoices())
        guard !plan.isEmpty else { return }
        if !plan.link.isEmpty || !plan.unlink.isEmpty, attempt({ try library.apply(plan) }) == true { reload() }
        guard !plan.publish.isEmpty else { return }
        yapper.attempt { vault in
            try vault.changeBook { book in
                for (contact, ids) in plan.publish.sorted(by: { $0.key < $1.key }) { try? book.setVoice(ids, contact) }
            }
        }
    }

    /// Who may be which contact, going by their names, less those the user said no to.
    func suggestions(in book: YapperBook) -> [YapPeopleContactMatch.Suggestion] {
        guard !isLocked else { return [] }
        return YapPeopleContactMatch.suggestions(
            people: contents.people.map {
                .init(id: $0.id, name: $0.name, isYou: $0.isYou, hasVoice: $0.profileID != nil, isLinked: $0.linkedYapperID != nil)
            },
            contacts: book.contacts, linked: Set(contents.people.compactMap(\.linkedYapperID)), dismissed: dismissedSuggestions)
    }

    /// "Not Them". What is kept names nobody.
    func dismiss(_ suggestion: YapPeopleContactMatch.Suggestion) {
        var kept = UserDefaults.standard.stringArray(forKey: Self.dismissedKey) ?? []
        guard !kept.contains(suggestion.dismissalKey) else { return }
        kept.append(suggestion.dismissalKey)
        UserDefaults.standard.set(Array(kept.suffix(Self.dismissedLimit)), forKey: Self.dismissedKey)
        dismissedSuggestions = Set(kept)
    }

    #if DEBUG && targetEnvironment(simulator)
    /// A voice nobody was heard with, for `YapYapperSamples`.
    func addSample(_ name: String, _ vector: [Float]) {
        _ = try? library.voiceprints.confirm(name: name, embedding: vector, optingIn: true)
    }
    #endif

    /// In the app's own defaults: no extension has any use for them.
    private static let dismissedKey = "yap.people.contactSuggestions.dismissed"
    private static let dismissedLimit = 400

    func forget(_ person: YapPersonSummary) {
        let ids = library.voiceIDs(of: person)
        if attempt({ try library.forget(person) }) != nil { forgetInHistory(ids) }
        onVoicesForgotten()
        changed()
        onVoicesChanged(false)
    }

    // MARK: Ten Seconds of You

    /// The speaker model is what a voice is known by from one day to the next.
    var canBoost: Bool { YapMobileDiarizer.isNeuralInstalled }

    func startBoost() {
        guard !isLocked, !boost.isBusy, canBoost, let speech else { return }
        guard !isMicrophoneInUse() else {
            boost = .failed("Yap is using the microphone. Stop that first.")
            return
        }
        player.stop()
        // Remember Voices is turned on by a voice that is kept (`YapPeopleLibrary.boost`), not here:
        // whoever says no to the microphone, or stops, has agreed to nothing.
        boost = .working
        boostStep = .asking
        boostTask = Task { [weak self] in
            let isAllowed = await AVAudioApplication.requestRecordPermission()
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.boostStep = nil } }
            guard isAllowed else {
                self.boost = .failed("Allow the microphone for Yap in iOS Settings.")
                return
            }
            // Yap is not active again the moment the question is gone.
            for _ in 0..<20 where self.scene != .active && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            guard YapVoiceBoostStep.mayRecord(scene: self.scene, isPrivacyLocked: self.isLocked), !self.isMicrophoneInUse() else {
                self.boost = .failed("The microphone couldn’t be started. Try again.")
                return
            }
            self.boostStep = .recording
            let recorder = YapVoiceBoostRecorder(speech: speech)
            self.recorder = recorder
            guard await recorder.start(), !Task.isCancelled else {
                recorder.cancel()
                self.recorder = nil
                if !Task.isCancelled { self.boost = .failed("The microphone couldn’t be started. Try again.") }
                return
            }
            self.boost = .recording(since: Date())
            let end = Date().addingTimeInterval(YapVoiceBoostRecorder.seconds)
            while Date() < end, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !self.isMicrophoneInUse() else {
                    // A dictation or a meeting was started: the microphone is theirs.
                    recorder.cancel()
                    self.recorder = nil
                    self.boost = .failed("Yap needed the microphone for something else. Try again.")
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self.boost = .working
            self.boostStep = .learning
            let samples = recorder.finish()
            self.recorder = nil
            await self.learn(samples)
        }
    }

    /// Yap goes to the back, or comes to the front again. A recording of the user's voice ends here
    /// and is thrown away: Yap may listen in the background, and this must not.
    func sceneChanged(to scene: YapVoiceBoostStep.Scene) {
        self.scene = scene
        guard boostStep?.mustStop(scene: scene, isPrivacyLocked: isLocked) == true else { return }
        cancelBoost()
        boost = .failed("Stopped, because Yap was no longer in front. Nothing was kept.")
    }

    func cancelBoost() {
        boostTask?.cancel()
        boostTask = nil
        boostStep = nil
        recorder?.cancel()
        recorder = nil
        if boost.isBusy { boost = .idle }
    }

    private func learn(_ samples: [Float]) async {
        let speechSeconds = YapVoiceBoostRecorder.speechSeconds(in: samples)
        guard speechSeconds >= 5 else {
            boost = .failed("That was too quiet to learn from. Hold the iPhone closer and read the whole sentence.")
            return
        }
        // A meeting of its own, so the model is loaded for it and let go of after it.
        let id = UUID()
        let voice = await YapMobileDiarizer.shared.voiceprint(samples: samples, speechSeconds: speechSeconds, meeting: id)
        await YapMobileDiarizer.shared.end(meeting: id)
        guard !Task.isCancelled, !isLocked else { return }
        guard let voice, voice.engine == .neural else {
            boost = .failed("Yap couldn’t make out a voice. Try again somewhere quieter.")
            return
        }
        guard let result = attempt({ try library.boost(voice.vector, speechSeconds: speechSeconds) }) else {
            boost = .failed("That couldn’t be saved. Try again.")
            return
        }
        if case .keptOut = result {
            boost = .failed("That didn’t sound like the voice Yap knows as you, so nothing was changed.")
        } else {
            boost = .done
            onVoicesChanged(false)
        }
        reload()
    }

    // MARK: Reminders

    private func remind(_ change: (YapSortReminderState) -> YapSortReminderState) {
        try? library.changeReminder(change)
        reload()
    }

    /// Yap was opened: brings up unnamed voices on the Meetings page when it is time to.
    func appOpened(now: Date = Date()) {
        // Also with Privacy Lock on: what is too old goes.
        try? journal.removeExpired(now: now)
        library.protectFiles()
        guard !isLocked else { return }
        // Meetings that ended while the iPhone was locked.
        if let named = try? library.rememberWaiting(now: now), named > 0 { onTurnsChanged() }
        guard batch == nil else { return }
        reload()
        guard YapSortReminder.shouldShow(
            contents.reminder, sortable: contents.cards.count, unnamedTurns: contents.recentUnnamedTurns,
            isRecording: isMicrophoneInUse(), isLocked: isLocked, now: now
        ) else { return }
        isReminding = true
        remind { YapSortReminder.shown($0, now: now) }
    }

    func dismissReminder() {
        isReminding = false
        remind { YapSortReminder.dismissed($0, now: Date()) }
    }

    func setRemindersOff(_ off: Bool) {
        if off { isReminding = false }
        remind { YapSortReminder.setOff($0, off) }
    }

    // MARK: Sync History

    /// - Parameter quietly: after a sync, which nobody here asked for: what the page says went wrong
    ///   stays as it is.
    ///
    /// The lock is read from the store here too: one that was saved and has not got here yet, or
    /// that cannot be read, takes away what the page has.
    func reloadSyncs(quietly: Bool = false) {
        guard !isLocked, !lock.isLocked else {
            if !syncs.isEmpty { syncs = [] }
            return
        }
        let read = quietly ? try? journal.receipts() : attempt { try journal.receipts() }
        if let read, read != syncs { syncs = read }
    }

    func canRevert(_ sync: YapSyncReceipt) -> Bool { journal.canRevert(sync) }

    func keep(_ sync: YapSyncReceipt, items: Set<String>) {
        _ = attempt { try journal.keep(sync.id, items: items) }
        decided()
    }

    /// What was edited here since is left alone, and asked about.
    func revert(_ sync: YapSyncReceipt, items: Set<String>) {
        if let outcome = attempt({ try journal.revert(sync.id, items: items) }), !outcome.edited.isEmpty {
            asking = (sync.id, outcome.edited, outcome.edited.count)
        }
        decided()
    }

    func revertEdited() {
        guard let asked = asking else { return }
        asking = nil
        _ = attempt { try journal.revert(asked.sync, items: asked.items, overwritingEdits: true) }
        decided()
    }

    private func decided() {
        onSyncDecided()
        reloadSyncs()
        reload()
    }
}

/// Plays a few seconds of one turn of a saved meeting, out loud, and stops by itself.
@MainActor
final class YapVoiceClipPlayer {
    var isMicrophoneInUse: () -> Bool = { true }
    var releaseAudioSession: @Sendable (YapAudioSessionClaims.Claim) -> Void = { _ in }
    var onStopped: () -> Void = {}

    private var player: AVAudioPlayer?
    private var claim: YapAudioSessionClaims.Claim?
    private var ending: Task<Void, Never>?

    init() {
        // Privacy Lock, or the audio being deleted, stops this one like any other player.
        YapMeetingPlaybackGate.shared.register(self) { [weak self] in self?.unload() }
        YapAudiblePlayback.shared.register(self) { [weak self] in self?.player != nil }
    }

    func play(turn: UUID, of turns: [YapTranscriptTurn], meeting: UUID) -> Bool {
        stop()
        guard !YapMeetingPlaybackGate.shared.isLocked, !isMicrophoneInUse(), let stored = YapMeetingAudioRecorder.stored(for: meeting),
              let picked = YapSourceTapeSelection(turn: turn, of: turns, timeline: stored.timeline) else { return false }
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { _ in }
        self.claim = claim
        let session = AVAudioSession.sharedInstance()
        guard !mustWait, (try? session.setCategory(.playback, mode: .spokenAudio)) != nil, (try? session.setActive(true)) != nil,
              let player = try? AVAudioPlayer(contentsOf: stored.url) else {
            stop()
            return false
        }
        player.currentTime = picked.segmentStart
        guard player.play() else {
            stop()
            return false
        }
        self.player = player
        // Not into what the next one said.
        let length = min(YapQuickSort.clipSeconds, picked.segmentEnd.map { max(0.5, $0 - picked.segmentStart) } ?? YapQuickSort.clipSeconds)
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(length))
            if !Task.isCancelled { self?.stop() }
        }
        return true
    }

    func stop() {
        ending?.cancel()
        ending = nil
        let wasPlaying = player != nil
        player?.stop()
        player = nil
        if let claim {
            self.claim = nil
            // Something started listening meanwhile: the session is theirs.
            if isMicrophoneInUse() { YapAudioSessionClaims.shared.relinquish(claim) } else { releaseAudioSession(claim) }
        }
        if wasPlaying { onStopped() }
    }

    func unload() { stop() }
}

/// Ten seconds from the microphone, in memory and nowhere else.
final class YapVoiceBoostRecorder: @unchecked Sendable {
    static let seconds = 10.0
    private static let sampleRate = YapVoiceFingerprint.sampleRate

    private let speech: YapSpeechService
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "yap.voice-boost", qos: .userInitiated)
    private let lock = NSLock()
    private var samples: [Float] = []
    private var inputRate = 0.0
    private var claim: YapAudioSessionClaims.Claim?
    private var isOver = false

    init(speech: YapSpeechService) { self.speech = speech }

    /// Takes its turn behind everything else that switches the audio session on, so it is not
    /// waited for on the main thread.
    func start() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.open()) }
        }
    }

    private func open() -> Bool {
        guard !lock.withLock({ isOver }) else { return false }
        let claim = YapAudioSessionClaims.shared.claim()
        self.claim = claim
        do {
            try speech.activateClipAudioSession(claim) {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement)
                try session.setActive(true)
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw CocoaError(.featureUnsupported) }
            inputRate = format.sampleRate
            let limit = Int((Self.seconds + 1) * format.sampleRate)
            input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
                guard let self, let channel = buffer.floatChannelData?[0] else { return }
                self.lock.withLock {
                    guard !self.isOver, self.samples.count < limit else { return }
                    self.samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
                }
            }
            engine.prepare()
            try engine.start()
            return true
        } catch {
            yapLog(.audio, "voice_boost.start_failed", ["code": YapDiagnosticLog.code(for: error)])
            close()
            return false
        }
    }

    private func close() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let claim { speech.releaseAudioSession(claim) }
        claim = nil
    }

    /// Stops, and hands over what was heard at 16 kHz.
    func finish() -> [Float] {
        let heard = lock.withLock { () -> [Float] in
            isOver = true
            defer { samples = [] }
            return samples
        }
        let rate = inputRate
        queue.async { self.close() }
        return Self.resampled(heard, from: rate)
    }

    /// Stops, and throws away what was heard.
    func cancel() {
        lock.withLock {
            isOver = true
            samples = []
        }
        queue.async { self.close() }
    }

    static func resampled(_ samples: [Float], from rate: Double) -> [Float] {
        guard rate > 0, !samples.isEmpty else { return [] }
        guard rate != sampleRate else { return samples }
        guard let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: from, to: to),
              let input = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(samples.count) * sampleRate / rate) + 1_024)
        else { return [] }
        input.frameLength = input.frameCapacity
        samples.withUnsafeBufferPointer { input.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        var isGiven = false
        // All of it in one go, and then the end: nothing is held back.
        converter.convert(to: output, error: nil) { _, status in
            status.pointee = isGiven ? .endOfStream : .haveData
            defer { isGiven = true }
            return isGiven ? nil : input
        }
        guard let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    /// How much of it is louder than the room: frames of 30 ms well above the quietest tenth.
    static func speechSeconds(in samples: [Float]) -> Double {
        let frame = 480
        guard samples.count >= frame * 10 else { return 0 }
        let levels = stride(from: 0, to: samples.count - frame + 1, by: frame).map { start in
            (samples[start..<(start + frame)].reduce(Float(0)) { $0 + $1 * $1 } / Float(frame)).squareRoot()
        }
        let floor = levels.sorted()[levels.count / 10]
        let gate = max(0.004, floor * 2.5)
        // The gaps between words belong to it.
        let voiced = levels.indices.filter { index in
            levels[max(0, index - 5)...min(levels.count - 1, index + 5)].contains { $0 >= gate }
        }
        return Double(voiced.count * frame) / sampleRate
    }
}
