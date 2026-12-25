import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif
#if canImport(YapMesh)
import YapMesh
#endif

/// Hears in pieces: from where somebody begins to speak to where it is quiet again. It uses the microphone the way
/// a voice note does, and Ghost Mode never stopped one of those: what it takes in is one's own to begin with, and
/// `YapTableSession` lets nothing else through.
final class YapTableEar {
    struct Piece {
        let samples: [Float]
        let start: Date
        let end: Date
    }

    static let quiet: TimeInterval = 0.9
    static let longest: TimeInterval = 28
    /// With nobody speaking the recording begins anew in the place of the last, so that it never grows.
    static let patience: TimeInterval = 20
    /// Before the first loud moment, or the first word would lose its beginning.
    static let lead: TimeInterval = 0.35
    static let shortest: TimeInterval = 0.4
    private static let retry: TimeInterval = 2

    var onLevel: (Double) -> Void = { _ in }
    var onPiece: (Piece) -> Void = { _ in }
    /// Why nothing is heard, or nil once it is again.
    var onProblem: (String?) -> Void = { _ in }

    private let microphone: YapMeshMicrophone
    private let now: () -> Date
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private(set) var isOn = false
    private var isRecording = false
    /// Another one with every recording. What comes back for an earlier one is dropped.
    private var turn = 0
    private var began = Date.distantPast
    private var spoke: (from: Date, to: Date)?
    private var floor = 0.05
    private var isCutting = false

    init(
        microphone: YapMeshMicrophone, now: @escaping () -> Date = { Date() },
        after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    ) {
        self.microphone = microphone
        self.now = now
        self.after = after
    }

    func start() {
        guard !isOn else { return }
        isRecording = false
        isOn = true
        listen()
    }

    /// - Parameter keepsLast: what is being said right now still comes.
    func stop(keepsLast: Bool = false) {
        guard isOn else { return }
        if keepsLast, spoke != nil, !isCutting { cut(isLast: true) } else if !isCutting { microphone.cancel() }
        if !keepsLast { turn += 1 }
        isOn = false
        isCutting = false
        spoke = nil
    }

    private func listen() {
        turn += 1
        let turn = turn
        (began, spoke, isCutting) = (now(), nil, false)
        microphone.start(heard: { [weak self] level, _ in
            if self?.turn == turn { self?.heard(level) }
        }, lost: { [weak self] why in
            guard let self, self.turn == turn, self.isOn else { return }
            self.onProblem(why)
            self.after(Self.retry) { [weak self] in if self?.turn == turn, self?.isOn == true { self?.listen() } }
        })
    }

    private func heard(_ level: Double) {
        guard isOn, !isCutting else { return }
        let date = now(), level = level.isFinite ? min(max(level, 0), 1) : 0
        onProblem(nil)
        onLevel(level)
        // Down at once and up slowly: speech does not raise it, and a room that became louder does.
        floor = level < floor ? level : floor + (level - floor) * 0.01
        if level > floor + 0.08 { spoke = (spoke?.from ?? date, date) }
        if let spoke {
            if date.timeIntervalSince(spoke.to) >= Self.quiet || date.timeIntervalSince(began) >= Self.longest { cut(isLast: false) }
        } else if date.timeIntervalSince(began) >= Self.patience { listen() }
    }

    private func cut(isLast: Bool) {
        guard let spoke else { return }
        let turn = turn, began = began
        isCutting = true
        microphone.stop({ [weak self] samples in
            guard let self, self.turn == turn else { return }
            let rate = YapMeshVoiceCodec.sampleRate
            let first = max(0, spoke.from.timeIntervalSince(began) - Self.lead), last = spoke.to.timeIntervalSince(began) + Self.lead
            let from = min(samples.count, Int(first * rate)), to = min(samples.count, max(from, Int(last * rate)))
            if Double(to - from) / rate >= Self.shortest {
                self.onPiece(Piece(samples: Array(samples[from..<to]), start: spoke.from, end: spoke.to))
            }
            // A turn later: whoever handed this over is not done with it yet.
            if !isLast { self.after(0) { [weak self] in if self?.turn == turn, self?.isOn == true { self?.listen() } } }
        }, transcript: { _ in })
    }

    /// Everything for a while, for the chime. Nothing else may be heard meanwhile.
    func record(for seconds: TimeInterval, _ done: @escaping ([Float]?) -> Void) {
        turn += 1
        let turn = turn
        isRecording = true
        microphone.start(heard: { _, _ in }, lost: { [weak self] _ in
            guard let self, self.turn == turn else { return }
            self.turn += 1
            self.isRecording = false
            done(nil)
        })
        after(seconds) { [weak self] in
            guard let self, self.turn == turn else { return }
            self.microphone.stop({ [weak self] samples in
                guard let self, self.turn == turn else { return }
                self.isRecording = false
                done(samples)
            }, transcript: { _ in })
        }
    }

    func cancelRecord() {
        guard isRecording else { return }
        turn += 1
        isRecording = false
        microphone.cancel()
    }
}

/// A table on the screen: the session, the microphone, who reads what was said, and what is kept at the end.
open class YapTableDesk: ObservableObject, @unchecked Sendable {
    /// It is over, and what becomes of it is asked.
    public struct Ending: Identifiable, Equatable, Sendable {
        public let id: UUID
        /// Whoever ended it shares it, so that the group gets one card and not one from everybody.
        public let canShare: Bool
        /// On, unless somebody turns it off.
        public var isShared: Bool

        init(id: UUID, canShare: Bool) {
            self.id = id
            self.canShare = canShare
            isShared = canShare
        }
    }

    /// Long enough for a chime, and for the word that asked for it.
    static let chimeWait: TimeInterval = 4
    /// For whoever played it to answer. They may be gone by then.
    static let answerWait: TimeInterval = 6
    /// Until the others have told how loud it was at theirs.
    static let levelWait: TimeInterval = 1.4

    public let session: YapTableSession
    @Published public private(set) var problem: String?
    @Published public private(set) var ending: Ending?
    /// The microphone is closed by hand.
    @Published public private(set) var isMuted = false

    /// Reads what this person said: their own Mac when there is one, and this device otherwise.
    public var read: ([Float]) async -> String? = { _ in nil }
    /// Whether that is their voice.
    public var recognize: ([Float]) async -> YapTableVoice = { _ in .unknown }
    /// The piece that was asked about last is this person's own, by more than its voice.
    public var learn: () -> Void = {}
    /// Sends the card of a table that is over to `recipients`.
    public var share: (YapTableRecord) -> Void = { _ in }
    /// Whether there is a chat with somebody, by Yapper ID. A guest of somebody else's gets no card.
    public var hasChat: (String) -> Bool = { _ in true }
    /// Something is being taken down at a table, or no longer.
    public var onListening: (Bool) -> Void = { _ in }

    private let engine: YapSpaceEngine
    private let gate: YapSpaceGate
    private let ear: YapTableEar
    private var timer: Timer?
    private var isListening = false { didSet { if isListening != oldValue { onListening(isListening) } } }
    private var observations: Set<AnyCancellable> = []
    private var willSettle = false
    /// Pieces that are being read.
    private var reading = 0
    private let after: (TimeInterval, @escaping () -> Void) -> Void

    public convenience init(session: YapTableSession, engine: YapSpaceEngine, gate: YapSpaceGate, microphone: YapMeshMicrophone) {
        self.init(session: session, engine: engine, gate: gate, ear: YapTableEar(microphone: microphone)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
        }
    }

    init(
        session: YapTableSession, engine: YapSpaceEngine, gate: YapSpaceGate, ear: YapTableEar,
        after: @escaping (TimeInterval, @escaping () -> Void) -> Void
    ) {
        self.session = session
        self.engine = engine
        self.gate = gate
        self.ear = ear
        self.after = after
        ear.onLevel = { [weak session] in session?.note(level: $0) }
        ear.onPiece = { [weak self] in self?.take($0) }
        ear.onProblem = { [weak self] why in if self?.problem != why { self?.problem = why } }
        session.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
            self?.settleSoon()
        }.store(in: &observations)
    }

    // MARK: What it is held to

    /// After whatever is changing has changed, and once for all of it.
    private func settleSoon() {
        guard !willSettle else { return }
        willSettle = true
        DispatchQueue.main.async { [weak self] in
            self?.willSettle = false
            self?.settle()
        }
    }

    /// The microphone is open only at a table, and not while this person sits out, is muted, or has Privacy Lock on.
    func settle() {
        guard !gate.isLocked else { return setLocked(true) }
        if session.wasEnded, ending == nil, session.isSeated, let id = session.id { ending = Ending(id: id, canShare: false) }
        let listens = session.isSeated && !session.isOut && !isMuted && ending == nil && !session.wasEnded
        if session.phase != .knocking { ear.cancelRecord() }
        if listens { ear.start() } else { ear.stop(keepsLast: ending != nil && !session.isOut) }
        isListening = listens
        if session.isSeated, timer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if !session.isSeated {
            timer?.invalidate()
            timer = nil
            if ending != nil { ending = nil }
            if isMuted { isMuted = false }
        }
    }

    private func tick() {
        guard !gate.isLocked else { return setLocked(true) }
        session.tick()
    }

    open func setLocked(_ locked: Bool) {
        guard locked else { return }
        ear.stop()
        ear.cancelRecord()
        isListening = false
        timer?.invalidate()
        timer = nil
        // Only what is there: everything that is set is told, and whoever hears of it asks again.
        if ending != nil { ending = nil }
        if problem != nil { problem = nil }
        if isMuted { isMuted = false }
        session.lock()
    }

    public func setMuted(_ muted: Bool) {
        guard isMuted != muted else { return }
        isMuted = muted
        settle()
    }

    /// This person's Ghost Mode went on or off.
    public func setGhost(_ isOn: Bool) {
        // Nobody sits down as a ghost.
        if isOn, session.phase == .knocking || session.phase == .unheard { session.leave() }
        session.setOut(isOn)
        settle()
    }

    // MARK: Sitting down

    /// Listens for the chime, and sits down when it is made out.
    public func join(_ invitation: YapTableInvitation) {
        guard !gate.isLocked else { return setLocked(true) }
        problem = nil
        do { try session.knock(invitation) } catch { return problem = YapSpaceWords.problem(error) }
        ear.record(for: Self.chimeWait) { [weak self] samples in
            guard let self, self.session.phase == .knocking, !self.gate.isLocked else { return }
            if samples == nil { self.problem = "The microphone isn’t free. Try again in a moment." }
            self.session.heard(samples ?? [])
            guard self.session.phase == .knocking else { return }
            let stay = self.session.stay
            self.after(Self.answerWait) { [weak self] in if self?.session.stay == stay { self?.session.stopWaiting() } }
        }
    }

    public func start(title: String, group: String, inviting cards: [YapperCard]) {
        problem = nil
        do { try session.start(title: title.isEmpty ? "Meeting" : title, group: group, inviting: cards) } catch {
            problem = YapSpaceWords.problem(error)
        }
        settle()
    }

    // MARK: What was said

    private func take(_ piece: YapTableEar.Piece) {
        reading += 1
        let stay = session.stay
        after(Self.levelWait) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.read(piece, in: stay)
                self?.reading -= 1
            }
        }
    }

    /// Whether this person still sits at the table at which something began, and has not been out since. Asked after
    /// everything that takes a moment.
    private func isStill(_ stay: Int) -> Bool { !gate.isLocked && session.isSeated && !session.isOut && session.stay == stay }

    private func read(_ piece: YapTableEar.Piece, in stay: Int) async {
        guard isStill(stay) else { return }
        let voice = await recognize(piece.samples)
        guard isStill(stay) else { return }
        let isMine = session.isMine(voice: voice, from: piece.start, to: piece.end)
        if session.mayRecordWholeTable, let sound = YapMeshVoiceCodec.encode(piece.samples) { session.add(tableSound: sound, start: piece.start) }
        // What somebody else said is not even read.
        guard isMine else { return }
        var text: String?
        if session.reader != nil, let sound = YapMeshVoiceCodec.encode(piece.samples) { text = await session.readElsewhere(sound) }
        guard isStill(stay) else { return }
        if text == nil { text = await read(piece.samples) }
        guard let text, isStill(stay) else { return }
        let turn = session.add(.init(text: text, start: piece.start, end: piece.end, voice: voice), sound: { YapMeshVoiceCodec.encode(piece.samples) })
        if turn != nil { learn() }
    }

    /// The photo stays with whoever took it. What goes round is a small copy.
    public func add(photo data: Data, takenAt: Date = Date()) {
        let stay = session.stay
        guard isStill(stay) else { return }
        Task { @MainActor [weak self] in
            let copy = await Task.detached(priority: .userInitiated) { YapSpacePicture.displayCopy(data) }.value
            guard let self, let copy, self.isStill(stay) else { return }
            do { try self.session.add(photo: copy, takenAt: takenAt) } catch { self.problem = YapSpaceWords.problem(error) }
        }
    }

    // MARK: The end

    /// The question what becomes of it. The others may still take something back until it is answered.
    public func askToEnd() {
        guard session.isSeated, ending == nil, let id = session.id else { return }
        ending = Ending(id: id, canShare: true)
        settle()
    }

    /// The table goes on after all.
    public func carryOn() {
        guard !session.wasEnded else { return }
        ending = nil
        settle()
    }

    /// Who gets the card.
    public var recipients: [YapTableSeat] { session.others.filter { hasChat($0.id) } }

    /// What the switch says. Nil when nobody would get it, and then there is none.
    public var shareLabel: String? {
        let to = recipients
        guard !to.isEmpty else { return nil }
        if !session.group.isEmpty { return "Share with \(session.group)" }
        return "Share with \(to.count > 2 && to.count == session.others.count ? "Everybody" : YapSpaceWords.firstNames(to.map(\.name)))"
    }

    public func setShared(_ isShared: Bool) { if ending?.canShare == true { ending?.isShared = isShared } }

    /// Keeps it on this device, sealed, and sends the card if that was left on. What was being read is waited for,
    /// but not for long.
    public func finish() {
        guard var ending else { return }
        // Somebody who comes back while the last of it is read was never on the switch.
        if recipients.isEmpty { ending.isShared = false }
        if ending.canShare, !session.wasEnded { session.end() }
        finish(ending, tries: 20)
    }

    private func finish(_ ending: Ending, tries: Int) {
        guard session.isSeated, !gate.isLocked else { return }
        guard reading == 0 || tries == 0 else {
            return after(0.25) { [weak self] in self?.finish(ending, tries: tries - 1) }
        }
        guard var record = session.record() else { return }
        let files = session.files
        do {
            record.photos = try files.photos.map {
                .init(id: $0.id, author: $0.author, takenAt: $0.takenAt, asset: try engine.keep($0.jpeg, .jpeg))
            }
            record.sounds = try files.sounds.map { .init(turn: $0.turn, start: $0.start, asset: try engine.keep($0.data, .aac)) }
            if !record.turns.isEmpty || !record.photos.isEmpty { try engine.keep(record) }
        } catch { return problem = YapSpaceWords.problem(error) }
        if ending.isShared, !record.turns.isEmpty { share(record) }
        close()
    }

    /// Nothing of it is kept here.
    public func discard() {
        if ending?.canShare == true, !session.wasEnded { session.end() }
        close()
    }

    public func leave() {
        session.leave()
        close()
    }

    private func close() {
        session.clear()
        ending = nil
        problem = nil
        settle()
    }
}

extension YapSpaceWords {
    /// Why this device does not record on its own now. Whoever sits at a table was told that only words are taken down,
    /// and a recording would take their voices.
    public static func recordingObstacle(_ phase: YapTableSession.Phase) -> String? {
        switch phase {
        case .seated: return "You’re in a meeting with contacts. End it before you record on your own."
        case .knocking: return "You’re joining a meeting with contacts. Wait a moment before you record on your own."
        case .idle, .unheard: return nil
        }
    }

    public static let shareNote = "Each of them gets a card in your chat with them, with what everybody said. No sound."

    /// "Maya and Dev". In full when two of them have the same first name.
    public static func firstNames(_ names: [String]) -> String {
        let first = names.map { $0.split(separator: " ").first.map(String.init) ?? $0 }
        return self.names(Set(first).count == first.count ? first : names)
    }
}

extension YapTableRecord {
    /// The card of a table for a chat: what was said, by whom, as far as they are in it.
    public func card(me: String?) -> YapMeshOutgoing? {
        guard let first = turns.first else { return nil }
        let lines = turns.map { turn in
            YapMeshSpoken(speaker: name(of: turn), text: turn.text, time: turn.start, isMe: turn.author == me, isUnnamed: name(of: turn).isEmpty)
        }
        var card = YapMeshOutgoing(kind: .moment, file: Data(), mime: "", source: .meeting, time: first.start)
        card.title = title
        card.duration = duration
        card.end = duration
        YapMeshShare.fill(&card, with: lines, myName: me.flatMap { names[$0] } ?? "", givesNames: true)
        return card
    }
}
