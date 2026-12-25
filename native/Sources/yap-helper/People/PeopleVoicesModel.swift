import AppKit
import Combine
import Foundation
import LocalAuthentication

/// Whether People & Voices and Sync History may show, play or copy anything. Main thread.
///
/// Shut while the screen is locked or another user is in front, and while the Ambient Vault is on
/// until the user has shown who they are. It shuts again when they leave the page. Whoever holds
/// anything private lets go of it in `onShut`, before `isShut` is seen by anybody else.
final class PeoplePrivacyGate: ObservableObject {
    @Published private(set) var isShut: Bool
    private(set) var isScreenLocked: Bool
    private(set) var isUserAway = false
    private(set) var isVaultOn = false { didSet { vaultSwitch.set(isVaultOn) } }
    /// The same, for any thread.
    let vaultSwitch = PhoneSyncLiveFlag(false)
    private var isUnlocked = false
    private var watchers: [(Bool) -> Void] = []
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var askedFor = 0

    /// Asks who is there. Tests bring their own.
    var authenticate: (@escaping (Bool) -> Void) -> Void = { answer in
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show the people Yap knows") { isOwner, _ in
            DispatchQueue.main.async { answer(isOwner) }
        }
    }

    init(isScreenLocked: Bool? = nil, observing: Bool = true) {
        let locked = isScreenLocked
            ?? !PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any])
        self.isScreenLocked = locked
        isShut = locked
        guard observing else { return }
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping (PeoplePrivacyGate) -> Void) {
            tokens.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if let self { body(self) }
            }))
        }
        on(DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked")) { $0.setScreenLocked(true) }
        on(DistributedNotificationCenter.default(), .init("com.apple.screenIsUnlocked")) { $0.setScreenLocked(false) }
        on(NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidResignActiveNotification) { $0.setUserAway(true) }
        on(NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidBecomeActiveNotification) { $0.setUserAway(false) }
        // Whoever opens the lid may not be who unlocked the page.
        on(NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification) { $0.leave() }
    }

    deinit { tokens.forEach { $0.0.removeObserver($0.1) } }

    /// The user can open it here. Not while the screen is locked.
    var canUnlock: Bool { isShut && isVaultOn && !isScreenLocked && !isUserAway }

    /// `body` is called with true when the gate shuts, at once, and with false when it opens.
    func watch(_ body: @escaping (Bool) -> Void) { watchers.append(body) }

    func setScreenLocked(_ locked: Bool) {
        isScreenLocked = locked
        if locked { isUnlocked = false }
        settle()
    }

    func setUserAway(_ away: Bool) {
        isUserAway = away
        if away { isUnlocked = false }
        settle()
    }

    func setVaultOn(_ on: Bool) {
        guard on != isVaultOn else { return }
        isVaultOn = on
        isUnlocked = false
        settle()
    }

    /// The page is no longer on screen.
    func leave() {
        isUnlocked = false
        settle()
    }

    func unlock() {
        guard canUnlock else { return }
        askedFor += 1
        let asked = askedFor
        authenticate { [weak self] isOwner in
            // Locked, or left, while macOS was asking.
            guard let self, isOwner, asked == self.askedFor, self.canUnlock else { return }
            self.isUnlocked = true
            self.settle()
        }
    }

    private func settle() {
        let shut = isScreenLocked || isUserAway || (isVaultOn && !isUnlocked)
        if shut { askedFor += 1 }
        guard shut != isShut else { return }
        if shut { watchers.forEach { $0(true) } }
        isShut = shut
        if !shut { watchers.forEach { $0(false) } }
    }
}

/// What ⌘Z does in Yap's window while a batch is open: what was typed into the name field first,
/// then the last answer. Without it ⌘Z would undo something done on another page.
final class QuickSortUndoManager: UndoManager, @unchecked Sendable {
    fileprivate weak var model: PeopleVoicesModel?

    override var canUndo: Bool { super.canUndo || (model?.batch?.canUndo == true && model?.isWorking == false) }
    override var undoMenuItemTitle: String { super.canUndo ? super.undoMenuItemTitle : "Undo Answer" }

    override func undo() {
        if super.canUndo { super.undo() } else { model?.undoLast() }
    }
}

/// What the People & Voices page and Quick Sort show, and what they do. Main thread; the files are
/// read and written off it, one thing at a time.
final class PeopleVoicesModel: ObservableObject {
    typealias Desk = QuickSortDesk

    let gate: PeoplePrivacyGate
    let player = AmbientClipPlayer()
    let undoManager = QuickSortUndoManager()
    @Published private(set) var contents = Desk.Contents()
    @Published private(set) var hasLoaded = false
    @Published private(set) var batch: YapQuickSortBatch<Desk.Receipt>?
    /// The page as it was when the batch began: what the cards' clips and words are from.
    @Published private(set) var deck = Desk.Contents()
    @Published private(set) var isWorking = false
    @Published var problem: String?
    /// "You approved 12 names", for as long as it can be undone.
    @Published private(set) var approved: (receipt: Desk.Receipt, count: Int)?
    @Published private(set) var isReminding = false

    /// Conversations or people changed on disk.
    var onChanged: (() -> Void)?
    /// A batch is over: what was learned can be looked for in the other conversations. Not before,
    /// so that every answer of the batch can still be taken back.
    var onLearned: (() -> Void)?
    /// Something else in Yap that must not be talked over.
    var isBusyRecording: () -> Bool = { false }

    private let root: URL
    private let queue = DispatchQueue(label: "yap.people-voices", qos: .userInitiated)
    /// Moves on when the gate shuts: what was being read by then is not shown.
    private var generation = 0
    private var taps = 0
    /// The voices of the open card whose clip has been played.
    private var heard = Set<String>()
    /// Proposals whose audio clip has been listened to (for teaching voiceprint on reassign).
    private var heardProposals = Set<String>()
    private var proposalClipIndex: [String: Int] = [:]
    @Published private(set) var playingProposalId: String?
    private var lookedAt = Date.distantPast
    /// Shows what it was given and reads nothing, for pictures of the page.
    private var isPreview = false
    private var relay: AnyCancellable?
    private var playingWatcher: AnyCancellable?

    init(root: URL = MeetingStore.rootDirectory, gate: PeoplePrivacyGate = PeoplePrivacyGate()) {
        self.root = root
        self.gate = gate
        undoManager.model = self
        relay = player.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        playingWatcher = player.$playingId.sink { [weak self] id in
            if id == nil, self?.playingProposalId != nil { self?.playingProposalId = nil }
        }
        gate.watch { [weak self] isShut in
            guard let self else { return }
            if isShut { self.letGo() } else if self.hasLoaded { self.reload() }
        }
    }

    /// The page with made-up contents.
    static func preview(_ contents: Desk.Contents, sorting: Bool = false) -> PeopleVoicesModel {
        let model = PeopleVoicesModel(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("yap-people-preview"),
            gate: PeoplePrivacyGate(isScreenLocked: false, observing: false))
        model.isPreview = true
        model.hasLoaded = true
        model.contents = contents
        if sorting { model.startSorting() }
        return model
    }

    private var desk: Desk { Desk(root: root) }

    /// Forgets everything that was read, and stops what is playing. What has been written stays.
    private func letGo() {
        generation &+= 1
        player.reset()
        batch = nil
        contents = Desk.Contents()
        deck = Desk.Contents()
        approved = nil
        heard = []
        heardProposals = []
        proposalClipIndex = [:]
        playingProposalId = nil
        problem = nil
        isWorking = false
        isReminding = false
    }

    // MARK: Reading

    func reload() { Task { @MainActor in await reloadNow() } }

    @MainActor
    func reloadNow() async {
        hasLoaded = true
        guard !gate.isShut, !isPreview else { return }
        let asked = generation, desk = desk
        // Nothing of Ambient is read while the vault is on, also not once the page is open.
        let includingAmbient = !gate.isVaultOn
        let read = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: desk.load(includingAmbient: includingAmbient)) }
        }
        guard asked == generation, !gate.isShut else { return }
        if read != contents { contents = read }
    }

    /// Runs `work` on the files, and `done` with what came of it when the page is still open.
    private func carryOut<Result>(_ work: @escaping (Desk) throws -> Result, _ done: @escaping (Result) -> Void) {
        guard !gate.isShut, !isWorking else { return }
        isWorking = true
        problem = nil
        let asked = generation, desk = desk
        queue.async { [weak self] in
            let result = Swift.Result { try work(desk) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.onChanged?()
                guard asked == self.generation else { return }
                self.isWorking = false
                switch result {
                case .success(let value): done(value)
                case .failure(let error): self.problem = error.localizedDescription
                }
                self.reload()
            }
        }
    }

    // MARK: Quick Sort

    /// - Parameter meeting: only the voices heard in this one.
    func startSorting(meeting: String? = nil) {
        guard !gate.isShut else { return }
        let cards = contents.cards.filter { card in
            meeting.map { id in card.voices.contains { $0.conversationID == id } } ?? true
        }
        guard !cards.isEmpty else { return }
        deck = contents
        batch = YapQuickSortBatch(cards: cards)
        isReminding = false
        openCard()
    }

    /// Leaves Quick Sort, or goes on to the next eight.
    func endSorting(startNext: Bool = false) {
        guard let ended = batch else { return }
        player.stop()
        batch = nil
        if ended.isFinished, ended.sortedCount > 0 { remember(YapSortReminder.finishedBatch) }
        if ended.turnsNamed > 0 { onLearned?() }
        guard startNext else { return reload() }
        Task { @MainActor in
            await reloadNow()
            startSorting()
        }
    }

    private func openCard() {
        // The field that was typed in is gone with the last card.
        undoManager.removeAllActions()
        taps = 0
        heard = []
        player.stop()
        play()
    }

    var clips: [Desk.Clip] { batch?.current.map(deck.clips) ?? [] }

    /// The clip a tap plays next, or the one playing now.
    var clip: Desk.Clip? {
        let clips = clips
        return Desk.clipIndex(tap: taps, count: clips.count).map { clips[$0] }
    }

    var playingClip: String? { player.playingId }

    /// Tap or Space: the clip once more, then one from another conversation. While one plays, it
    /// stops.
    func tapClip() {
        if player.playingId != nil { return player.stop() }
        taps += 1
        play()
    }

    private func play() {
        guard !gate.isShut, !isBusyRecording(), let clip else { return }
        player.toggle(clip.sample, url: clip.audio)
        // Heard for speaking over somebody else, it says little about whose voice it is.
        if player.playingId != nil, !clip.sample.isOverlap { heard.insert(clip.voiceId) }
    }

    /// Who the number keys stand for: 1 is Me, 2 to 9 are these.
    var choices: [YapVoiceCandidate] { batch?.current?.choices(among: contents.choices) ?? [] }

    func accept() {
        guard let suggestion = batch?.current?.suggestion else { return }
        name(suggestion.isSelf ? "me" : suggestion.name)
    }

    func choose(_ number: Int) {
        if number == 1 { return name("me") }
        let choices = choices
        if choices.indices.contains(number - 2) { name(choices[number - 2].name) }
    }

    /// Also "Someone new". Without a name nothing happens.
    func name(_ typed: String) {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let card = batch?.current, !name.isEmpty else { return }
        let heard = heard, deck = deck
        answer(.named(name)) { try $0.name(card, name, in: deck, heard: heard) }
    }

    func markNotAPerson() {
        guard let card = batch?.current else { return }
        answer(.notAPerson) { try $0.markNotAPerson(card) }
    }

    func skip() {
        guard let card = batch?.current else { return }
        answer(.notSure) { try $0.skip(card) }
    }

    /// The later cards of this batch the open one can be put together with.
    var mergeTargets: [YapVoiceGroup] { batch.map { Array($0.cards.dropFirst($0.index + 1)) } ?? [] }

    func merge(into id: String) {
        guard !isWorking, batch?.mergeCurrent(into: id) == true else { return }
        openCard()
    }

    private func answer(_ answer: YapQuickSortAnswer, _ work: @escaping (Desk) throws -> Desk.Receipt) {
        player.stop()
        carryOut(work) { [weak self] receipt in
            self?.batch?.record(answer, receipt: receipt)
            self?.openCard()
        }
    }

    func undoLast() {
        guard let batch, batch.canUndo else { return }
        guard let receipt = batch.lastReceipt else {
            self.batch?.takeBackLast()
            return openCard()
        }
        player.stop()
        carryOut({ try $0.undo(receipt) }) { [weak self] in
            self?.batch?.takeBackLast()
            self?.openCard()
        }
    }

    func undoAll() {
        guard var going = batch, going.canUndo else { return }
        player.stop()
        carryOut({ desk -> YapQuickSortBatch<Desk.Receipt> in
            while going.canUndo {
                do {
                    if let receipt = going.lastReceipt { try desk.undo(receipt) }
                } catch {
                    // Those already taken back are: the batch stands where it got to.
                    return going
                }
                going.takeBackLast()
            }
            return going
        }) { [weak self] result in
            self?.batch = result
            if result.canUndo { self?.problem = "Some answers were changed since, and stay as they are." }
            self?.openCard()
        }
    }

    // MARK: Agents

    /// For "Copy Prompt for Agent": identifiers only. `nil` while there is nothing to sort, or
    /// nothing may leave the page.
    var agentPrompt: String? {
        let ids = contents.cards.flatMap(\.voices).map(\.id)
        return gate.isShut || ids.isEmpty ? nil : AgentReviewPrompt.sortVoices(ids: ids)
    }

    func isPlayingProposal(_ id: String) -> Bool {
        playingProposalId == id && player.playingId != nil
    }

    func stopProposalPlayback() {
        if playingProposalId != nil {
            player.stop()
            playingProposalId = nil
        }
    }

    /// Plays the next clip of one agent-sorted proposal, or stops if it is already playing.
    func toggleProposalClip(_ proposal: Desk.Proposal) {
        guard !gate.isShut, !isBusyRecording(), !proposal.clips.isEmpty else { return }
        if isPlayingProposal(proposal.id) {
            stopProposalPlayback()
            return
        }
        let idx = proposalClipIndex[proposal.id, default: 0] % proposal.clips.count
        let clip = proposal.clips[idx]
        proposalClipIndex[proposal.id] = (idx + 1) % proposal.clips.count
        player.stop()
        player.toggle(clip.sample, url: clip.audio)
        if player.playingId != nil {
            playingProposalId = proposal.id
            if !clip.sample.isOverlap { heardProposals.insert(proposal.id) }
        } else {
            playingProposalId = nil
        }
    }

    func approveAll() {
        approve(contents.proposals)
    }

    func approve(_ proposal: Desk.Proposal) {
        approve([proposal])
    }

    func approve(_ proposals: [Desk.Proposal]) {
        guard !proposals.isEmpty else { return }
        stopProposalPlayback()
        carryOut({ $0.approve(proposals) }) { [weak self] receipt, failed in
            let count = proposals.count - failed
            self?.approved = count > 0 ? (receipt, count) : nil
            if failed > 0 { self?.problem = "\(failed) could not be approved: they were changed since." }
            if count > 0 { self?.onLearned?() }
        }
    }

    func undoApproval() {
        guard let receipt = approved?.receipt else { return }
        stopProposalPlayback()
        carryOut({ try $0.undo(receipt) }) { [weak self] in self?.approved = nil }
    }

    func rejectAll() {
        reject(contents.proposals)
    }

    func reject(_ proposal: Desk.Proposal) {
        reject([proposal])
    }

    func reject(_ proposals: [Desk.Proposal]) {
        guard !proposals.isEmpty else { return }
        stopProposalPlayback()
        carryOut({ $0.reject(proposals) }) { [weak self] failed in
            if failed > 0 { self?.problem = "\(failed) could not be undone: they were changed since." }
        }
    }

    func reassignProposal(_ proposal: Desk.Proposal, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stopProposalPlayback()
        let didHear = heardProposals.contains(proposal.id)
        carryOut({ try $0.reassign(proposal, to: trimmed, heard: didHear) }) { [weak self] receipt in
            self?.approved = (receipt, 1)
            self?.onLearned?()
        }
    }

    func markProposalNotAPerson(_ proposal: Desk.Proposal) {
        stopProposalPlayback()
        carryOut({ try $0.markProposalNotAPerson(proposal) }) { [weak self] receipt in
            self?.approved = (receipt, 1)
        }
    }

    // MARK: People

    func split(_ person: Desk.Person, conversations: [Desk.Conversation]) {
        carryOut({ $0.split(person, conversations: conversations) }) { [weak self] failed in
            if failed > 0 { self?.problem = "\(failed) of these conversations could not be changed right now." }
        }
    }

    // MARK: Reminders

    private func remember(_ change: @escaping (YapSortReminderState) -> YapSortReminderState) {
        contents.reminder = change(contents.reminder)
        let store = PeopleVoicesStore(root: root)
        queue.async { store.change { $0.reminder = change($0.reminder) } }
    }

    /// Yap's window was opened: brings up unnamed voices when it is time to, inside the window.
    @MainActor
    func windowOpened(now: Date = Date()) async {
        guard !gate.isShut, !isBusyRecording(), batch == nil, !isPreview, abs(now.timeIntervalSince(lookedAt)) > 3600 else { return }
        lookedAt = now
        // While it is not time to remind, the conversations are not even read.
        let root = root
        let state = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: PeopleVoicesStore(root: root).load().reminder) }
        }
        guard YapSortReminder.shouldShow(
            state, sortable: .max, unnamedTurns: 0, isRecording: false, isLocked: gate.isShut, now: now) else { return }
        await reloadNow()
        guard YapSortReminder.shouldShow(
            contents.reminder, sortable: contents.cards.count, unnamedTurns: contents.recentUnnamedTurns,
            isRecording: isBusyRecording(), isLocked: gate.isShut, now: now) else { return }
        isReminding = true
        remember { YapSortReminder.shown($0, now: now) }
    }

    func dismissReminder(now: Date = Date()) {
        isReminding = false
        remember { YapSortReminder.dismissed($0, now: now) }
    }

    func setRemindersOff(_ isOff: Bool) {
        if isOff { isReminding = false }
        remember { YapSortReminder.setOff($0, isOff) }
    }

    /// How many voices of a meeting that has just ended can be sorted.
    @MainActor
    func newVoices(inMeeting id: String) async -> Int {
        guard !gate.isScreenLocked, !gate.isUserAway else { return 0 }
        let desk = desk
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: desk.newVoices(inMeeting: id)) }
        }
    }
}

/// What other devices changed on this Mac, for Sync History. Main thread.
final class SyncHistoryModel: ObservableObject {
    let gate: PeoplePrivacyGate
    /// Newest first. While the gate is shut there is nothing in it: not even whose device it was.
    @Published private(set) var syncs: [SyncReceipt] = []
    @Published private(set) var isWorking = false
    @Published var problem: String?
    /// Items about to be reverted that were changed on this Mac since: the user is asked first.
    @Published var asking: (syncId: String, items: [String], edited: Int)?

    /// The app reads its settings and words again.
    var onChanged: (() -> Void)?

    private let ledger: SyncProvenanceLedger
    private let targets: SyncLedgerTargets
    private let queue = DispatchQueue(label: "yap.sync-history", qos: .userInitiated)
    private var generation = 0
    private var isOpen = false
    /// `problem` is that the ledger could not be read, and goes when it can be.
    private(set) var isUnreadable = false

    init(ledger: SyncProvenanceLedger = SyncProvenanceLedger(), targets: SyncLedgerTargets = .files(), gate: PeoplePrivacyGate) {
        self.ledger = ledger
        self.targets = targets
        self.gate = gate
        gate.watch { [weak self] isShut in
            guard let self else { return }
            if isShut { self.letGo() } else if self.isOpen { self.reload() }
        }
    }

    private func letGo() {
        generation &+= 1
        syncs = []
        asking = nil
        (isUnreadable, problem) = (false, nil)
        isWorking = false
    }

    func open() {
        isOpen = true
        reload()
    }

    func close() {
        isOpen = false
        letGo()
    }

    var needsReview: Int { syncs.filter { $0.status == .needsReview }.count }

    func reload() { Task { @MainActor in await reloadNow() } }

    @MainActor
    func reloadNow() async {
        guard !gate.isShut else { return }
        let asked = generation, ledger = ledger
        let read = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Result { try ledger.history() }) }
        }
        guard asked == generation, !gate.isShut else { return }
        switch read {
        case .success(let read):
            if isUnreadable { (isUnreadable, problem) = (false, nil) }
            let syncs = SyncHistoryFormat.joined(read)
            if syncs != self.syncs { self.syncs = syncs }
        case .failure(let error):
            (isUnreadable, problem) = (true, error.localizedDescription)
            // Nothing can be decided about them either.
            syncs = []
        }
    }

    func canRevert(_ sync: SyncReceipt) -> Bool { ledger.canRevert(sync) }

    /// Keeps these items, and turns down none.
    func keep(_ sync: SyncReceipt, items: [String]) {
        decide { ledger, targets in _ = try ledger.keep(sync.syncId, items: items, targets: targets) }
    }

    /// Reverts these items, and asks first about any that were edited since.
    func revert(_ sync: SyncReceipt, items: [String]) {
        guard !gate.isShut, !isWorking else { return }
        let asked = generation, ledger = ledger, targets = targets
        queue.async { [weak self] in
            let edited = ledger.editedSince(sync, targets: targets).intersection(items)
            DispatchQueue.main.async {
                guard let self, asked == self.generation else { return }
                if edited.isEmpty {
                    self.revertNow(sync.syncId, items: items, overwritingEdits: false)
                } else {
                    self.asking = (sync.syncId, items, edited.count)
                }
            }
        }
    }

    /// The answer to `asking`: revert those too, or only the others.
    func answer(overwritingEdits: Bool) {
        guard let asked = asking else { return }
        asking = nil
        revertNow(asked.syncId, items: asked.items, overwritingEdits: overwritingEdits)
    }

    private func revertNow(_ id: String, items: [String], overwritingEdits: Bool) {
        decide { ledger, targets in
            _ = try ledger.revert(id, items: items, overwritingEdits: overwritingEdits, targets: targets)
        }
    }

    private func decide(_ work: @escaping (SyncProvenanceLedger, SyncLedgerTargets) throws -> Void) {
        guard !gate.isShut, !isWorking else { return }
        isWorking = true
        problem = nil
        let asked = generation, ledger = ledger, targets = targets
        queue.async { [weak self] in
            let result = Result { try work(ledger, targets) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.onChanged?()
                guard asked == self.generation else { return }
                self.isWorking = false
                if case .failure(let error) = result { self.problem = error.localizedDescription }
                self.reload()
            }
        }
    }

    func agentPrompt(for sync: SyncReceipt) -> String? {
        gate.isShut ? nil : AgentReviewPrompt.reviewSync(id: sync.syncId, items: sync.items.filter(\.kind.isRevertible).map(\.id))
    }
}
