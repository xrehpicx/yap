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
    private let mesh: MeshDesk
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
        // Before the radio goes, so that the others may still hear of it.
        mesh.willTurnGhost = { [weak self] in self?.table.setGhost($0) }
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
        let profiles = LylaSpeaker.available(in: SpeakerVoiceprintStore.load())
        guard let own = profiles.first(where: \.isSelfProfile), let span = LylaSpeakerVerifier.voiceSpan(samples),
              let embedding = try? await LylaSpeakerVerifier.shared.embeddings(samples, spans: [span.samples]).first else { return .unknown }
        if LylaSpeaker(own).matches(embedding, against: profiles, seconds: span.seconds) { return .mine }
        return profiles.contains { !$0.isSelfProfile && LylaSpeaker($0).matches(embedding, against: profiles, seconds: span.seconds) } ? .somebodyElse : .unknown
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
        for seat in table.session.seats.dropFirst() where seat.state == .here || seat.state == .left {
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
            ) { [weak player] _ in
                player?.seek(to: .zero)
                player?.play()
            })
        }
        return player
    }

    func stopPlayers() {
        players.forEach { $0.pause() }
        players = []
        ends.forEach(NotificationCenter.default.removeObserver)
        ends = []
    }

    // MARK: Scans

    /// A scan of a room, made elsewhere: the splat, and the photos it was made from. The photos are kept only when
    /// the user said so, and never leave this Mac. A few of them, small, are for whoever has no way to draw a splat.
    func addScan(_ urls: [URL], to dimension: UUID) {
        let pictures = Set(["jpg", "jpeg", "png", "heic"])
        guard let ply = urls.first(where: { $0.pathExtension.lowercased() == "ply" }) else { return problem = "Choose the .ply file of the scan too." }
        let photos = urls.filter { pictures.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        Task { @MainActor [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> (Data, [Data], [Data])? in
                guard let size = (try? ply.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= YapSpaceAsset.Format.splat.maxBytes,
                      let data = try? Data(contentsOf: ply), (try? YapSplatCloud(ply: data)) != nil else { return nil }
                let step = max(1, photos.count / 24)
                let walk = stride(from: 0, to: photos.count, by: step).compactMap { (try? Data(contentsOf: photos[$0])).flatMap(YapSpacePicture.forPin) }
                let sources = photos.prefix(400).compactMap { (try? Data(contentsOf: $0)).flatMap { YapSpacePicture.displayCopy($0, side: 4_096, maxBytes: 10 * 1_024 * 1_024) } }
                return (data, walk, sources)
            }.value
            guard let self else { return }
            guard let (splat, walk, sources) = read else { return self.problem = "That scan can’t be read. Yap takes the binary .ply that splat trainers write." }
            self.attempt { engine in
                let kept = try engine.keep(splat, .splat), steps = try walk.prefix(24).map { try engine.keep($0, .jpeg) }
                try engine.changeDimension(dimension, look: YapSpaceLook(splat: kept, photos: steps))
                try engine.keepSources(sources, of: dimension)
            }
        }
    }
}
