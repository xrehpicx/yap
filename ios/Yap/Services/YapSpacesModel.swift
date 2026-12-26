import AVFoundation
import Combine
import Foundation
import UIKit
import YapCore
import YapMesh
import YapSpaces

/// Spaces and the table in the app: held to Privacy Lock and Ghost Mode.
///
/// What they do is decided in YapSpaces, where it is unit tested. This gives them the vault, the links of Chats, the
/// microphone, the recognizer and the Timeline. Nothing here is logged: who sits with whom is nobody's to know.
@MainActor
final class YapSpacesModel: YapSpaceDesk, @unchecked Sendable {
    let table: YapTableDesk
    let players: YapSpacePlayers
    /// Those who were asked to the meeting that goes on, and may still come. Gone with it.
    @Published private(set) var asked: [YapperCard] = []
    /// The card of the Meetings tab is not scrolled away.
    var isCardOnScreen = true
    /// The card has something to say to somebody who may have scrolled away from it.
    let cardIsWanted = PassthroughSubject<Void, Never>()

    private unowned let app: YapAppModel
    private let lock: YapYapperLock
    private let voices = YapTableVoiceMemory()
    private var observations: Set<AnyCancellable> = []

    /// App-local defaults (never App Group) remembering the last active Space and each Space's last Dimension.
    private static let lastSpaceKey = "yap.spaces.lastSpaceID"
    private static let lastDimensionsKey = "yap.spaces.lastDimensionsBySpace"

    init(app: YapAppModel) {
        self.app = app
        let lock = app.yapperLock, vault = app.yapper.vault, store = app.store, chats = app.chats
        self.lock = lock
        // The app's own container: no extension has any use for it.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapSpaces", isDirectory: true)
        let gate = YapSpaceGate { lock.isLocked }
        let engine = YapSpaceEngine(
            gate: gate, files: YapSpaceFolder(directory: folder), secrets: YapperKeychain(service: YapSpaceEngine.keychainService),
            people: {
                let snapshot = try vault.snapshot()
                guard snapshot.card != nil else { return nil }
                return YapSpacePeople(keys: try vault.meshKeys(), contacts: snapshot.book.contacts.map(\.card))
            })
        let session = YapTableSession(gate: gate, keys: { try vault.meshKeys() }, send: { data, devices in
            #if DEBUG && targetEnvironment(simulator)
            if YapSpaceSamples.takes(data, devices) { return }
            #endif
            chats.engine.tell(data, topic: Self.tableTopic, to: devices)
        })
        table = YapTableDesk(session: session, engine: engine, gate: gate, microphone: YapTableMicrophone(app: app))
        players = YapSpacePlayers(app: app)
        super.init(engine: engine, gate: gate, isGhost: {
            // Without the vault nobody knows whether this iPhone may be seen.
            guard let snapshot = try? vault.snapshot() else { return nil }
            return snapshot.visibility.mode(at: Date()) == .ghost ? true : store.ghostModeIfKnown()
        })
        YapSpaceTemporary.empty()
        wire(chats, session)
        // It begins shut. The lock as it was when Yap opened was said before this was made, and nobody says it again.
        if !lock.isLocked { setLocked(false) }
    }

    private nonisolated static let tableTopic: UInt8 = 1

    private func wire(_ chats: YapChatsModel, _ session: YapTableSession) {
        chats.engine.observeAsides { [weak session] aside in
            guard aside.topic == Self.tableTopic else { return }
            DispatchQueue.main.async { session?.receive(aside.data, from: aside.from.device) }
        }
        chats.$status.map(\.near).removeDuplicates().sink { [weak session] near in
            #if DEBUG && targetEnvironment(simulator)
            if YapSpaceSamples.isAsked { return }
            #endif
            session?.setNear(near.filter { !$0.isOwn }.map { .init(identity: $0.identity, device: $0.device) })
        }.store(in: &observations)
        session.$phase.sink { [weak self] phase in
            MainActor.assumeIsolated {
                guard let self else { return }
                if phase != .seated, !self.asked.isEmpty { self.asked = [] }
                // So no longer, or taken away by the lock, under which it would say that there was one.
                for was in [YapTableSession.Phase.knocking, .seated] where was != phase && self.app.ambientStatusMessage == YapSpaceWords.recordingObstacle(was) {
                    self.app.ambientStatusMessage = nil
                }
            }
        }.store(in: &observations)
        session.onGuests = { [weak chats] in chats?.engine.setGuests($0) }
        session.playChime = { [weak chats] in chats?.player.chime($0) }
        session.onParting = { [weak chats] in chats?.engine.setParting($0, topic: Self.tableTopic, to: $1) }
        // Before the radio goes, so that the others may still hear of it.
        chats.willTurnGhost = { [weak self] in self?.table.setGhost(true) }
        chats.$isGhost.removeDuplicates().sink { [weak self] isGhost in
            self?.table.setGhost(isGhost)
            self?.settle()
        }.store(in: &observations)
        app.yapper.$snapshot.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.reloadPeople() }.store(in: &observations)
        table.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observations)
        table.read = { [weak self] in await self?.read($0) }
        table.recognize = { [weak self] in await self?.recognize($0) ?? .unknown }
        table.learn = { [weak self] in self?.voices.learn() }
        table.share = { [weak self] in self?.share($0) }
        table.hasChat = { [weak chats] in chats?.contact($0) != nil }
        table.onListening = { [weak self] in self?.listening($0) }
    }

    // MARK: What it is held to

    /// Said by whoever says it to Chats and to the vault, in the same turn.
    override func setLocked(_ locked: Bool) {
        // The table first: nobody is heard or written down while the rest goes.
        MainActor.assumeIsolated {
            table.setLocked(locked)
            if locked { voices.forget() }
        }
        super.setLocked(locked)
    }

    override func letGo() {
        MainActor.assumeIsolated {
            players.stop()
            // The pages with somebody's name on them.
            if app.meetingsNavigation.path.contains(where: \.isTogether) { app.meetingsNavigation.path.removeAll(where: \.isTogether) }
        }
        super.letGo()
    }

    /// Somebody nearby asked not to be recorded. The table goes on: this iPhone is only more careful whose words it takes.
    func somebodyNearbyIsOut(_ isOut: Bool, since cutoff: Date) { table.session.setSomebodyNearbyOut(isOut, since: cutoff) }

    // MARK: A meeting with contacts

    /// Whom this person can ask right now, and who asks them. The lock and Ghost Mode are read as they are saved.
    func circle() -> YapTableCircle {
        let chats = app.chats, book = app.yapper.snapshot.book
        var linked = chats.status.linked
        #if DEBUG && targetEnvironment(simulator)
        if YapSpaceSamples.isAsked { linked = YapSpaceSamples.near }
        #endif
        return YapTableCircle(
            book: book, linked: linked, invitations: table.session.invitations, isLocked: isLocked || lock.isLocked, hasIdentity: chats.hasIdentity,
            isGhost: !isOutOfGhostMode, isLooking: chats.isNearbyOn)
    }

    /// Asks those of the chosen who are still here. Nothing is asked of anybody else, and nobody is in it before they
    /// have said yes themselves.
    func meet(title: String, with chosen: [String]) -> Bool {
        let circle = circle(), cards = circle.cards(chosen)
        guard isOutOfGhostMode, app.activeMeeting == nil, !cards.isEmpty else { return false }
        // Of one that was not heard. It can still be joined later.
        if table.session.phase == .unheard { table.session.leave() }
        table.start(title: title.trimmingCharacters(in: .whitespacesAndNewlines), group: circle.group(chosen), inviting: cards)
        guard table.session.isSeated else { return false }
        asked = cards
        return true
    }

    /// Why this iPhone does not record on its own now.
    var recordingObstacle: String? { YapSpaceWords.recordingObstacle(table.session.phase) }

    /// As it is saved. When that cannot be read it counts as on.
    private var isOutOfGhostMode: Bool { !app.chats.isGhost && app.store.ghostModeIfKnown() == false }

    /// This person said yes.
    func join(_ invitation: YapTableInvitation) {
        guard isOutOfGhostMode, app.activeMeeting == nil, circle().invitations.contains(where: { $0.id == invitation.id }) else { return }
        table.join(invitation)
    }

    // MARK: The table

    private func listening(_ isOn: Bool) {
        app.isAtTable = isOn
        if isOn {
            if app.isGhostPaused { somebodyNearbyIsOut(true, since: Date()) }
            // Between two pieces the microphone would go, and in the background it could not be had again.
            Task { await app.speechService.beginKeepingWarm() }
        } else {
            voices.forget()
            if app.bridgeWarmUntil == nil { app.speechService.stopKeepingWarm() }
        }
    }

    private func read(_ samples: [Float]) async -> String? {
        guard let words = await app.speechService.readAtTable(samples, preferred: app.effectiveSpeechEngine), !lock.isLocked else { return nil }
        let text = app.formatter.format(words, config: app.settings.formatting, vocabulary: app.settings.activeVocabulary, snippets: [])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Asked before it is decided whose words they are: by then it is known whether somebody nearby asked not to be
    /// recorded.
    private func recognize(_ samples: [Float]) async -> YapTableVoice {
        await app.speechService.ambientWindow.settled()
        guard !lock.isLocked else { return .unknown }
        let seconds = Double(samples.count) / YapMeshVoiceCodec.sampleRate
        let print = await YapMobileDiarizer.shared.voiceprint(
            samples: samples, speechSeconds: seconds, meeting: YapMobileDiarizer.ambientSession)
        guard !lock.isLocked, let print else { return .unknown }
        return voices.whose(print) { app.people.recognize($0) }
    }

    /// Into the chat with each of them. There are no group chats yet: everybody gets the same card.
    private func share(_ record: YapTableRecord) {
        let me = app.yapper.snapshot.card?.yapperID
        guard let card = record.card(me: me) else { return }
        let engine = app.chats.engine
        for seat in table.recipients {
            guard let contact = app.chats.contact(seat.id) else { continue }
            Task { _ = try? await engine.send(card, to: contact.card) }
        }
    }

    // MARK: Active Space & Last-Selected Dimension

    /// Remembers the chosen Dimension for its Space whenever unlocked.
    override func open(_ dimension: UUID?) {
        super.open(dimension)
        MainActor.assumeIsolated {
            guard !isLocked, !lock.isLocked, let dimension, let found = self.dimension(dimension) else { return }
            remember(space: found.space, dimension: dimension)
        }
    }

    /// Remembers that the user entered or switched to this Space.
    func remember(space id: String, dimension: UUID? = nil) {
        guard !isLocked, !lock.isLocked else { return }
        UserDefaults.standard.set(id, forKey: Self.lastSpaceKey)
        if let dimension {
            var map = UserDefaults.standard.dictionary(forKey: Self.lastDimensionsKey) as? [String: String] ?? [:]
            map[id] = dimension.uuidString
            UserDefaults.standard.set(map, forKey: Self.lastDimensionsKey)
        }
    }

    /// Auto-picks the Space the user is most likely in right now:
    /// 1. A saved Space that is actively seen nearby over peer-to-peer discovery
    /// 2. A saved Space whose encrypted HMAC place tokens match the current stay
    /// 3. The last Space the user opened
    /// 4. The first saved Space
    func preferredRoom() -> YapSpaceRoom? {
        guard !isLocked, !lock.isLocked else { return nil }
        let rooms = contents.rooms
        guard !rooms.isEmpty else { return nil }
        let nearbyIDs = Set(contents.nearby.map(\.space.id))
        if let nearbyMatch = rooms.first(where: { nearbyIDs.contains($0.id) }) {
            return nearbyMatch
        }
        if let currentTokens = YapTraceService.shared.currentPlaceTokens, !currentTokens.isEmpty {
            let signatures = allSignatures()
            if let lastID = UserDefaults.standard.string(forKey: Self.lastSpaceKey),
               let lastRoom = rooms.first(where: { $0.id == lastID }),
               YapSpaceSignature.placePresence(currentTokens: currentTokens, signature: signatures[lastRoom.id]) == .here {
                return lastRoom
            }
            if let hereMatch = rooms.first(where: {
                YapSpaceSignature.placePresence(currentTokens: currentTokens, signature: signatures[$0.id]) == .here
            }) {
                return hereMatch
            }
        }
        if let lastID = UserDefaults.standard.string(forKey: Self.lastSpaceKey),
           let lastRoom = rooms.first(where: { $0.id == lastID }) {
            return lastRoom
        }
        return rooms.first
    }

    /// 0 ms presence check before opening the camera:
    /// returns `.here` if seen nearby or matching current HMAC place tokens, `.away` if >150m from saved place tokens, else `.unknown`.
    func instantPresence(for spaceID: String) -> YapSpaceSignature.PlacePresence {
        guard !isLocked, !lock.isLocked else { return .unknown }
        if contents.nearby.contains(where: { $0.space.id == spaceID }) { return .here }
        return YapSpaceSignature.placePresence(
            currentTokens: YapTraceService.shared.currentPlaceTokens,
            signature: signature(for: spaceID)
        )
    }

    /// Quietly refreshes HMAC place tokens (when Trace Places is already authorized) and attaches them to a confirmed Space.
    func recordCurrentPlaceIfAuthorized(for spaceID: String) {
        guard !isLocked, !lock.isLocked else { return }
        YapTraceService.shared.fetchCurrentPlaceTokensIfAuthorized { [weak self] tokens in
            guard let self, !self.isLocked, !self.lock.isLocked, let tokens, !tokens.isEmpty else { return }
            self.mergeSignature(visualPrints: [], placeTokens: tokens, for: spaceID)
        }
    }

    /// Returns the last-selected Dimension for `room`, falling back to its first group or first Dimension.
    func preferredDimension(in room: YapSpaceRoom) -> YapDimension? {
        guard !isLocked, !lock.isLocked else { return nil }
        if let map = UserDefaults.standard.dictionary(forKey: Self.lastDimensionsKey) as? [String: String],
           let raw = map[room.id], let savedID = UUID(uuidString: raw),
           let saved = room.dimensions.first(where: { $0.id == savedID }) {
            return saved
        }
        return room.dimensions.first { $0.access == .group } ?? room.dimensions.first
    }

    /// Opens the preferred Dimension of `room` and returns it.
    @discardableResult
    func openPreferredDimension(in room: YapSpaceRoom) -> YapDimension? {
        guard let dim = preferredDimension(in: room) else { return nil }
        open(dim.id)
        return dim
    }

    // MARK: The Timeline

    /// A picture of a Space, with every pin as it may be shown, among the photos of the day.
    ///
    /// - Parameter kept: whether it is there. Not called once Privacy Lock is on.
    func keepSnapshot(_ image: UIImage, kept: (@MainActor (Bool) -> Void)? = nil) {
        guard !lock.isLocked else { return }
        guard let data = image.jpegData(compressionQuality: 0.9) else {
            kept?(false)
            return
        }
        Task { [weak self] in
            let moment = await YapVisualCaptureService.shared.importFromLibrary(photoData: data)
            guard let self, !self.isLocked else { return }
            if moment == nil { self.problem = "The snapshot couldn’t be kept." } else { YapHaptics.success() }
            kept?(moment != nil)
        }
    }

    /// Imports a binary `.ply` 3D splat file onto a Dimension owned by this person.
    /// Fails closed under Privacy Lock both before and after reading the file off the main thread.
    @discardableResult
    func importSplat(_ url: URL, to dimension: UUID, done: ((Bool) -> Void)? = nil) -> Task<Void, Never>? {
        guard !isLocked, !gate.isLocked else {
            done?(false)
            return nil
        }
        return Task { @MainActor [weak self, gate] in
            let read = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard !gate.isLocked else { return nil }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard !gate.isLocked else { return nil }
                let file = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { return nil }
                let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
                var info = stat()
                let limit = YapSpaceAsset.Format.splat.maxBytes
                guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
                      let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
                      !gate.isLocked, (try? YapSplatCloud(ply: data)) != nil else { return nil }
                return data
            }.value
            guard let self, !self.isLocked, !self.gate.isLocked else {
                done?(false)
                return
            }
            guard let data = read else {
                self.problem = "That 3D scan couldn’t be read. Choose a binary .ply splat file."
                done?(false)
                return
            }
            let existingPhotos = self.dimension(dimension)?.look?.photos ?? []
            let saved: Void? = self.attempt { engine in
                let kept = try engine.keep(data, .splat)
                try engine.changeDimension(dimension, look: .some(YapSpaceLook(splat: kept, photos: existingPhotos)))
            }
            if saved != nil { YapHaptics.success() }
            done?(saved != nil)
        }
    }
}

/// The microphone for a table: one dictation after another, on the engine that is there. The words of each are read
/// afterwards, and only of those that are this person's own.
@MainActor
final class YapTableMicrophone: @preconcurrency YapMeshMicrophone {
    private unowned let app: YapAppModel
    private var turn = 0
    /// This one's own dictation is still there, recording or being read.
    private var isMine = false
    private var recorded: (([Float]) -> Void)?

    init(app: YapAppModel) { self.app = app }

    private var obstacle: String? {
        if app.activeMeeting != nil { return "You’re recording another meeting. This one hears you again when that ends." }
        if app.isDictating || app.islandDictation != nil || (app.speechService.isDictating && !isMine) { return "The microphone is in use." }
        return nil
    }

    func start(heard: @escaping (Double, String) -> Void, lost: @escaping (String) -> Void) {
        if let obstacle { return DispatchQueue.main.async { lost(obstacle) } }
        turn += 1
        let turn = turn
        recorded = nil
        isMine = true
        app.speechService.startDictation(
            preferredEngine: app.effectiveSpeechEngine, livePartials: false, usesPairedMac: false,
            onRecorded: { [weak self] samples in
                guard let self, self.turn == turn else { return }
                let recorded = self.recorded
                self.recorded = nil
                recorded?(samples)
            },
            onTaken: { [weak self] in
                guard let self, self.turn == turn else { return }
                self.isMine = false
                lost("The microphone is in use.")
            },
            onPartial: { [weak self] _, level in if self?.turn == turn { heard(level, "") } },
            onComplete: { [weak self] _, _, _ in if self?.turn == turn { self?.isMine = false } },
            onError: { [weak self] problem in
                guard let self, self.turn == turn else { return }
                self.isMine = false
                lost(problem)
            })
    }

    func stop(_ recorded: @escaping ([Float]) -> Void, transcript: @escaping (YapMeshAttachment.Transcript?) -> Void) {
        self.recorded = recorded
        app.speechService.stopDictation()
    }

    func cancel() {
        turn += 1
        recorded = nil
        guard isMine else { return }
        isMine = false
        app.speechService.cancelDictation()
    }
}

/// How the owner of this iPhone sounds, for as long as a table lasts. In memory only: learned from what was theirs
/// while everybody's device was there to say so, and asked once somebody's is not.
@MainActor
final class YapTableVoiceMemory {
    /// Of the speaker model. Two takes of one voice are closer than this, and two people hardly ever.
    static let likeness: Float = 0.7
    private var sum: [Float] = []
    private var count = 0
    private var last: YapVoiceprint?

    func whose(_ print: YapVoiceprint, recognize: ([Float]) -> String?) -> YapTableVoice {
        last = print
        // The simple fingerprint tells voices in one room apart, and is not good enough to say whose one is.
        guard print.engine == .neural else { return .unknown }
        if let name = recognize(print.vector) { return YapSpeakerPalette.isYou(name) ? .mine : .somebodyElse }
        guard count >= 3, let near = YapVoiceprintMath.cosine(print.vector, sum) else { return .unknown }
        return near >= Self.likeness ? .mine : .unknown
    }

    func learn() {
        guard let last, last.engine == .neural else { return }
        sum = sum.count == last.vector.count ? zip(sum, last.vector).map { $0 + $1 } : last.vector
        count += 1
    }

    func forget() {
        (sum, count, last) = ([], 0, nil)
    }
}

/// The videos on the walls. A loop is silent, and only one of the others is heard at a time.
@MainActor
final class YapSpacePlayers {
    private unowned let app: YapAppModel
    private var players: [AVPlayer] = []
    private var ends: [NSObjectProtocol] = []
    /// The one that is heard, and the audio session it is heard through.
    private var heard: AVPlayer?
    private var claim: YapAudioSessionClaims.Claim?
    /// The session is being switched off for whoever had it before. It begins once that is over.
    private var isWaiting = false
    private var watch: AnyCancellable?

    /// Privacy Lock as it is saved, and the lock of whatever plays in Yap.
    private var isLocked: Bool { app.yapperLock.isLocked || YapMeetingPlaybackGate.shared.isLocked }
    private var isMicrophoneInUse: Bool { YapVisualCaptureService.shared.isMicrophoneInUse }

    init(app: YapAppModel) {
        self.app = app
        YapMeetingPlaybackGate.shared.register(self) { [weak self] in self?.stop() }
        YapAudiblePlayback.shared.register(self) { [weak self] in
            self?.players.contains { !$0.isMuted && $0.timeControlStatus == .playing } == true
        }
    }

    func make(_ url: URL, loops: Bool) -> AVPlayer? {
        guard !isLocked else { return nil }
        let player = AVPlayer(url: url)
        player.isMuted = loops
        players.append(player)
        if loops {
            ends.append(NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main
            ) { [weak self, weak player] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard !self.isLocked else { return self.stop() }
                    player?.seek(to: .zero)
                    player?.play()
                }
            })
        }
        return player
    }

    /// Whether it may begin now. One that is heard needs the audio session, and begins by itself when it has to wait.
    func willPlay(_ player: AVPlayer) -> Bool {
        guard !isLocked else {
            stop()
            return false
        }
        guard !player.isMuted else { return true }
        // Also one in another view of the same room.
        for other in players where other !== player && !other.isMuted { other.pause() }
        letGoOfSession()
        heard = player
        // While Yap has the microphone the session is the recorder's, and this plays through it as it is.
        guard !isMicrophoneInUse else { return true }
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { [weak self] claim in
            Task { @MainActor in self?.sessionIsFree(claim) }
        }
        self.claim = claim
        isWaiting = mustWait
        return !mustWait && switchSessionOn(for: player)
    }

    private func sessionIsFree(_ claim: YapAudioSessionClaims.Claim) {
        guard isWaiting, self.claim == claim, let heard else { return }
        isWaiting = false
        guard !isLocked else { return stop() }
        // Somebody else has begun with it meanwhile.
        guard YapAudioSessionClaims.shared.isCurrent(claim) else { return letGoOfSession() }
        if isMicrophoneInUse || switchSessionOn(for: heard) { heard.play() }
    }

    private func switchSessionOn(for player: AVPlayer) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            letGoOfSession()
            return false
        }
        // At its end, or paused by whoever it was: the session goes back.
        watch = player.publisher(for: \.timeControlStatus).dropFirst().filter { $0 == .paused }.receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] _ in
                MainActor.assumeIsolated {
                    guard let self, let player, self.heard === player, player.timeControlStatus == .paused else { return }
                    self.letGoOfSession()
                }
            }
        return true
    }

    private func letGoOfSession() {
        watch = nil
        heard = nil
        isWaiting = false
        guard let claim else { return }
        self.claim = nil
        // Something started listening meanwhile: the session is theirs.
        if isMicrophoneInUse { YapAudioSessionClaims.shared.relinquish(claim) } else { app.speechService.releaseAudioSession(claim) }
    }

    func stop() {
        players.forEach { $0.pause() }
        letGoOfSession()
        players = []
        ends.forEach(NotificationCenter.default.removeObserver)
        ends = []
    }
}
