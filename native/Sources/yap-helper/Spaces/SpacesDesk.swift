import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI

/// Spaces and the table in the Mac app: held to the lock of People & Voices, to Privacy Mute and to Ghost Mode, the
/// same as Chats, whose links the table uses. Main thread. Nothing here is logged: who sits with whom is nobody's to
/// know.
final class SpacesDesk: YapSpaceDesk, @unchecked Sendable {
    let table: YapTableDesk
    let voice = ChatVoice()
    let chimes: ChatPlayer
    private(set) lazy var player = ChatPlayer(isLocked: { [gate] in gate.isLocked })
    let mesh: MeshDesk
    /// This Mac records a meeting on its own. Nobody joins one with contacts then: their voices would be in it.
    var isRecordingAlone: () -> Bool = { false }
    private var observations: Set<AnyCancellable> = []
    private var ends: [NSObjectProtocol] = []
    private var players: [AVPlayer] = []

    private static let topic: UInt8 = 1

    /// - Parameter usesPeerToPeer: off in a test.
    init(mesh: MeshDesk, files: YapSpaceFiling = SpaceFolder(), secrets: YapperSecretStoring? = nil, usesPeerToPeer: Bool = true) {
        self.mesh = mesh
        let vault = mesh.yapper.vault, lock = mesh.lock
        let gate = YapSpaceGate { lock.isOn }
        let engine = YapSpaceEngine(
            gate: gate, files: files,
            // A test must never read or change the Keychain of the user of this Mac.
            secrets: secrets ?? (TestDataGuard.isRunningUnderXCTest
                ? YapperMemorySecrets() : YapperKeychain(service: YapSpaceEngine.keychainService) as YapperSecretStoring),
            people: {
                let snapshot = try vault.snapshot()
                guard snapshot.card != nil else { return nil }
                return YapSpacePeople(keys: try vault.meshKeys(), contacts: snapshot.book.contacts.map(\.card))
            })
        let session = YapTableSession(
            gate: gate, keys: { try vault.meshKeys() }, send: { [engine = mesh.engine] in engine.tell($0, topic: Self.topic, to: $1) })
        table = YapTableDesk(session: session, engine: engine, gate: gate, microphone: voice)
        chimes = ChatPlayer(isLocked: { gate.isLocked })
        super.init(engine: engine, gate: gate, usesPeerToPeer: usesPeerToPeer, isGhost: { lock.isGhost })
        // What a Yap that did not quit by itself has left there.
        YapSpaceTemporary.empty()
        wire(session)
        setLocked(mesh.isLockedNow)
    }

    private func wire(_ session: YapTableSession) {
        mesh.engine.observeAsides { [weak session] aside in
            guard aside.topic == Self.topic else { return }
            DispatchQueue.main.async { session?.receive(aside.data, from: aside.from.device) }
        }
        mesh.$status.map(\.near).removeDuplicates().sink { [weak session] near in
            session?.setNear(near.filter { !$0.isOwn }.map { .init(identity: $0.identity, device: $0.device) })
        }.store(in: &observations)
        session.onGuests = { [weak mesh] in mesh?.engine.setGuests($0) }
        session.playChime = { [weak self] in self?.chime($0) }
        session.onParting = { [weak mesh] in mesh?.engine.setParting($0, topic: Self.topic, to: $1) }
        // Before the radio goes, so that the others may still hear of it.
        mesh.willTurnGhost = { [weak self] in self?.table.setGhost(true) }
        mesh.$isGhost.removeDuplicates().sink { [weak self] isGhost in
            self?.table.setGhost(isGhost)
            self?.settle()
        }.store(in: &observations)
        mesh.onLockChanged = { [weak self] in self?.setLocked($0) }
        mesh.yapper.$snapshot.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.reloadPeople()
        }.store(in: &observations)
        table.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observations)
        table.recognize = { await Self.recognize($0) }
        table.share = { [weak self] in self?.share($0) }
        table.hasChat = { [weak mesh] in mesh?.contact($0) != nil }
    }

    /// How this Mac turns a voice into words. The same for its owner and for somebody at the table it was offered to.
    func follow(transcribe: @escaping ([Float]) async -> String?) {
        table.read = transcribe
        table.session.readForOthers = { sound in
            guard let samples = await Task.detached(priority: .userInitiated, operation: { YapMeshVoiceCodec.decode(sound) }).value else { return nil }
            return await transcribe(samples)
        }
    }

    // MARK: What it is held to

    override func setLocked(_ locked: Bool) {
        // The table first: nobody is heard or written down while the rest goes.
        table.setLocked(locked)
        super.setLocked(locked)
    }

    override func letGo() {
        stopPlayers()
        chimes.stop()
        player.stop()
        super.letGo()
    }

    /// Yap is quitting.
    func stop() { setLocked(true) }

    /// Somebody nearby asked not to be recorded. The table goes on, and is only more careful whose words it takes.
    func somebodyNearbyIsOut(_ isOut: Bool, since cutoff: Date) { table.session.setSomebodyNearbyOut(isOut, since: cutoff) }

    // MARK: The table

    /// Whether this is the voice of the user of this Mac. Only when they enrolled it, and the model is here.
    private static func recognize(_ samples: [Float]) async -> YapTableVoice {
        let profiles = MakimaSpeaker.available(in: SpeakerVoiceprintStore.load())
        guard let own = profiles.first(where: \.isSelfProfile), let span = MakimaSpeakerVerifier.voiceSpan(samples),
              let embedding = try? await MakimaSpeakerVerifier.shared.embeddings(samples, spans: [span.samples]).first else { return .unknown }
        if MakimaSpeaker(own).matches(embedding, against: profiles, seconds: span.seconds) { return .mine }
        return profiles.contains { !$0.isSelfProfile && MakimaSpeaker($0).matches(embedding, against: profiles, seconds: span.seconds) } ? .somebodyElse : .unknown
    }

    private func chime(_ token: UInt32) {
        let quiet = [Float](repeating: 0, count: Int(YapMeshVoiceCodec.sampleRate * 0.4))
        guard let file = YapMeshVoiceCodec.encode(
            quiet + YapTableChime.synthesize(token: token, sampleRate: YapMeshVoiceCodec.sampleRate) + quiet, bitRate: 64_000) else { return }
        chimes.stop()
        chimes.toggle(Data("chime".utf8) + withUnsafeBytes(of: token) { Data($0) }, duration: 1.6, file: { file }, failed: { _ in })
    }

    /// Into the chat with each of them. There are no group chats yet: everybody gets the same card.
    private func share(_ record: YapTableRecord) {
        guard let card = record.card(me: mesh.yapper.snapshot.card?.yapperID) else { return }
        for seat in table.recipients {
            guard let contact = mesh.contact(seat.id) else { continue }
            Task { [engine = mesh.engine] in _ = try? await engine.send(card, to: contact.card) }
        }
    }

    // MARK: Players

    func makePlayer(_ url: URL, _ loops: Bool) -> AVPlayer? {
        guard !gate.isLocked else { return nil }
        let player = AVPlayer(url: url)
        player.isMuted = loops
        players.append(player)
        if loops {
            ends.append(NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main
            ) { [weak self, weak player] _ in
                guard let self else { return }
                guard !self.gate.isLocked else { return self.stopPlayers() }
                player?.seek(to: .zero)
                player?.play()
            })
        }
        return player
    }

    /// Asked right before somebody starts a video. One that is heard ends every other one that is.
    func willPlay(_ player: AVPlayer) -> Bool {
        guard !isLocked, !gate.isLocked else {
            stopPlayers()
            return false
        }
        if !player.isMuted { for other in players where other !== player && !other.isMuted { other.pause() } }
        return true
    }

    func stopPlayers() {
        players.forEach { $0.pause() }
        players = []
        ends.forEach(NotificationCenter.default.removeObserver)
        ends = []
    }

    // MARK: Scans

    /// A file the user chose, if it is one and no larger than this. What it is and how large is asked of the file
    /// that was opened: not of its name, which may be a link, and not of something that still grows.
    static func contents(of url: URL, upTo limit: Int) -> Data? {
        // Without waiting for somebody to write into a pipe.
        let file = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    /// A scan of a room, made elsewhere: the splat, and the photos it was made from. The photos are only looked at when
    /// the user said that they are kept, and never leave this Mac. A few of them, small, are then for whoever has no
    /// way to draw a splat.
    @discardableResult
    func addScan(_ urls: [URL], to dimension: UUID) -> Task<Void, Never>? {
        guard !isLocked, !gate.isLocked else { return nil }
        let pictures = Set(["jpg", "jpeg", "png", "heic"])
        guard let ply = urls.first(where: { $0.pathExtension.lowercased() == "ply" }) else {
            problem = "Choose the .ply file of the scan too."
            return nil
        }
        let photos = contents.splatPhotos == .keepEncrypted
            ? urls.filter { pictures.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent } : []
        return Task { @MainActor [weak self, gate] in
            let read = await Task.detached(priority: .userInitiated) { () -> (Data, [Data], [Data])? in
                /// Nothing more is read once the lock is on.
                func photo(_ url: URL) -> Data? { gate.isLocked ? nil : Self.contents(of: url, upTo: YapSpacePicture.maxSource) }
                guard let data = Self.contents(of: ply, upTo: YapSpaceAsset.Format.splat.maxBytes), (try? YapSplatCloud(ply: data)) != nil
                else { return nil }
                let step = max(1, photos.count / 24)
                let walk = stride(from: 0, to: photos.count, by: step).compactMap { photo(photos[$0]).flatMap(YapSpacePicture.forPin) }
                let sources = photos.prefix(400).compactMap { photo($0).flatMap { YapSpacePicture.displayCopy($0, side: 4_096, maxBytes: 10 * 1_024 * 1_024) } }
                return (data, walk, sources)
            }.value
            // The lock may have come on meanwhile. Then there is nothing to keep, and nothing to say either.
            guard let self, !self.isLocked, !self.gate.isLocked else { return }
            guard let (splat, walk, sources) = read else { return self.problem = "That scan can’t be read. Yap takes the binary .ply that splat trainers write." }
            self.attempt { engine in
                let kept = try engine.keep(splat, .splat), steps = try walk.prefix(24).map { try engine.keep($0, .jpeg) }
                try engine.changeDimension(dimension, look: YapSpaceLook(splat: kept, photos: steps))
                try engine.keepSources(sources, of: dimension)
            }
        }
    }
}
