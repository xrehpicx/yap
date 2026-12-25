import Combine
import Foundation

/// Chats in the Mac app: the engine, held to the lock of People & Voices, to Privacy Mute, to Ghost Mode and to
/// who may see this Mac. Main thread. Nothing here is logged: who was near and who writes to whom is nobody's
/// to know.
final class MeshDesk: YapMeshChats, @unchecked Sendable {
    /// There are chats with people: this Mac has a Yapper ID. Without one the tab has Makima in it. Saved: see
    /// `YapMeshTab`.
    @Published private(set) var hasIdentity: Bool
    /// The person's own switch. Off until they turn it on.
    @Published private(set) var isNearbyOn: Bool
    @Published private(set) var hasAnsweredNearby: Bool
    @Published private(set) var isGhost = false

    private static let nearbyKey = "mesh.nearby"
    private static let answeredKey = "mesh.nearby.answered"

    /// The lock and Ghost Mode as this Mac has them now, for any thread.
    struct Lock: Sendable {
        fileprivate let lock: @Sendable () -> Bool
        fileprivate let ghost: @Sendable () -> Bool?
        var isOn: Bool { lock() }
        /// Nil when nobody can tell.
        var isGhost: Bool? { ghost() }
    }

    /// `UserDefaults` may be read from any thread, and does not say so.
    private struct Saved: @unchecked Sendable { let defaults: UserDefaults }

    /// Privacy Mute, for any thread. On until somebody has said how it can be told.
    private final class Mute: @unchecked Sendable {
        private let lock = NSLock()
        private var ask: (@Sendable () -> Bool)?
        init(_ ask: (@Sendable () -> Bool)?) { self.ask = ask }
        var isOn: Bool { lock.withLock { ask }?() ?? true }
        func set(_ ask: @escaping @Sendable () -> Bool) { lock.withLock { self.ask = ask } }
    }

    let gate: PeoplePrivacyGate
    let yapper: YapperModel
    /// A chat like the others, that never leaves this Mac.
    let makima: YapMakimaChat
    /// For whatever else is held to the same lock.
    let lock: Lock
    /// The lock went on or off, in the same turn.
    var onLockChanged: (Bool) -> Void = { _ in }
    /// Ghost Mode is about to go on: before the links go, and before anybody is told.
    var willTurnGhost: () -> Void = {}
    /// "Make My Yapper ID": the setup, which is in People & Voices.
    var onSetUpIdentity: () -> Void = {}
    /// "My Yapper ID…": the card, the contacts and who can find this Mac.
    var onOpenIdentity: () -> Void = {}
    private let defaults: UserDefaults
    private let tab: YapMeshTab
    private let mute: Mute
    /// The gate as it is, for the engine's own queue. Shut until it has been asked.
    private let isShut = PhoneSyncLiveFlag(true)
    /// What Ghost Mode has said last. On until it has said anything.
    private let isGhostMode = PhoneSyncLiveFlag(true)
    private var ghost: AnyObject?
    /// Nothing of Chats is opened before somebody comes to the tab, or Nearby is on.
    private var isAwake = false
    private var observations: Set<AnyCancellable> = []

    /// - Parameter isMuted: Privacy Mute, on any thread. Without it the desk is shut until `follow(mute:)`.
    init(
        gate: PeoplePrivacyGate, yapper: YapperModel, folder: YapMeshFolderProviding = MeshFolder(),
        makimaFolder: YapMeshFolderProviding = MeshFolder(directory: Paths.support.appendingPathComponent("Lyla", isDirectory: true)), secrets: YapperSecretStoring? = nil,
        transport: YapMeshTransport = YapMeshNetworkTransport(), defaults: UserDefaults = .standard,
        ghostFile: URL = Paths.support.appendingPathComponent("ghost.json"), isMuted: (@Sendable () -> Bool)? = nil
    ) {
        self.gate = gate
        self.yapper = yapper
        self.defaults = defaults
        let mute = Mute(isMuted)
        self.mute = mute
        tab = YapMeshTab(defaults: defaults)
        hasIdentity = tab.isShown
        isNearbyOn = defaults.bool(forKey: Self.nearbyKey)
        hasAnsweredNearby = defaults.bool(forKey: Self.answeredKey)
        let isShut = isShut
        let makimaGate = YapMeshGate { isShut.isOn || mute.isOn }
        makima = YapMakimaChat(store: YapMakimaStore(
            folder: makimaFolder, secrets: secrets ?? (TestDataGuard.isRunningUnderXCTest
                ? YapperMemorySecrets() : YapperKeychain(service: YapMakimaStore.keychainService) as YapperSecretStoring),
            gate: makimaGate), gate: makimaGate)
        let isGhost = isGhostMode, vault = yapper.vault, key = Self.nearbyKey, saved = Saved(defaults: defaults)
        lock = Lock(lock: { isShut.isOn || mute.isOn }, ghost: {
            // Without the vault nobody knows whether this Mac may be seen.
            guard let snapshot = try? vault.snapshot() else { return nil }
            return isGhost.isOn || snapshot.visibility.mode(at: Date()) == .ghost ? true : Self.savedGhostMode(ghostFile)
        })
        super.init(engine: YapMeshEngine(
            gate: YapMeshGate { isShut.isOn || mute.isOn }, folder: folder,
            // A test must never read or change the Keychain of the user of this Mac.
            secrets: secrets ?? (TestDataGuard.isRunningUnderXCTest
                ? YapperMemorySecrets() : YapperKeychain(service: YapMeshEngine.keychainService) as YapperSecretStoring),
            transport: transport, app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            people: { YapMeshPeople(keys: try vault.meshKeys(), contacts: try vault.snapshot().book.contacts) },
            conditions: {
                // Without the vault nobody knows whether this Mac may be seen.
                let snapshot = try? vault.snapshot()
                return YapMeshConditions(
                    isPrivacyLocked: snapshot == nil ? nil : isShut.isOn || mute.isOn,
                    visibility: snapshot?.visibility ?? YapperVisibility(.ghost),
                    isGhostModeOn: isGhost.isOn ? true : Self.savedGhostMode(ghostFile), isNearbyOn: saved.defaults.object(forKey: key) as? Bool)
            }))
        gate.watch { [weak self] shut in
            self?.isShut.set(shut)
            self?.settle()
        }
        isShut.set(gate.isShut)
        // The contacts, and who may see this Mac. Published before it is set, so a turn later.
        yapper.$snapshot.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.identityChanged() }.store(in: &observations)
        // What Makima said from it goes with it.
        NotificationCenter.default.publisher(for: MeetingSearchIndex.didDelete).compactMap { $0.object as? String }.receive(on: DispatchQueue.main)
            .sink { [weak self] id in self?.makima.forget { $0.session == id } }.store(in: &observations)
        NotificationCenter.default.publisher(for: YapGlobalSearchIndex.didRemoveVisuals).compactMap { $0.object as? Set<String> }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] gone in self?.makima.forget { $0.kind == .visual && gone.contains($0.item) } }.store(in: &observations)
        if isNearbyOn { wake() }
    }

    /// Nil when something is saved and cannot be read.
    static func savedGhostMode(_ file: URL, now: Date = Date()) -> Bool? {
        do { return try JSONDecoder().decode(GhostState.self, from: Data(contentsOf: file)).isOn(at: now) } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch { return nil }
    }

    // MARK: What it is held to

    var isMuted: Bool { mute.isOn }
    var isLockedNow: Bool { isShut.isOn || mute.isOn }

    func follow(mute ask: @escaping @Sendable () -> Bool) {
        mute.set(ask)
        settle()
    }

    /// Privacy Mute was asked for, or is over. With it on, nothing is left when this returns.
    func privacyChanged() { settle() }

    private func settle() {
        let locked = isLockedNow
        makima.setLocked(locked)
        onLockChanged(locked)
        if locked { return setLocked(true) }
        if isAwake, isLocked { setLocked(false) }
    }

    /// The tab was opened, or Nearby is on.
    func wake() {
        guard !isAwake else { return }
        isAwake = true
        settle()
    }

    private func identityChanged() {
        guard !yapper.isLocked, yapper.hasLoaded, yapper.problem == nil else { return }
        tab.learn(hasIdentity: yapper.snapshot.card != nil)
        if hasIdentity != tab.isShown { hasIdentity = tab.isShown }
        refresh()
    }

    private func refresh() {
        let isGhost = isGhostMode.isOn || yapper.snapshot.visibility.mode(at: Date()) == .ghost
        if self.isGhost != isGhost { self.isGhost = isGhost }
        if isAwake, !isLockedNow { engine.refresh() }
    }

    /// Ghost Mode, once it is there. Until then this Mac is one.
    @MainActor
    func follow(_ ghost: GhostService) {
        self.ghost = ghost
        ghost.$state.sink { [weak self] in self?.setGhost($0) }.store(in: &observations)
    }

    func setGhost(_ state: GhostState) {
        let isOn = state.isOn(at: Date())
        // Off is for `refresh` to say: this person may be a ghost in My Yapper ID as well.
        if isOn, !isGhostMode.isOn { willTurnGhost() }
        isGhostMode.set(isOn)
        refresh()
    }

    /// Whichever of the two it is.
    @MainActor
    func turnOffGhost() {
        if isGhostMode.isOn { (ghost as? GhostService)?.set(false) }
        if yapper.snapshot.visibility.mode(at: Date()) == .ghost { yapper.attempt { try $0.setVisibility(.contactsOnly) } }
    }

    func setNearby(_ isOn: Bool) {
        defaults.set(isOn, forKey: Self.nearbyKey)
        isNearbyOn = isOn
        answerNearby()
        if isOn { wake() }
        refresh()
    }

    func answerNearby() {
        guard !hasAnsweredNearby else { return }
        defaults.set(true, forKey: Self.answeredKey)
        hasAnsweredNearby = true
    }

    // MARK: Who can find this Mac

    /// What the one setting shows. Nobody while the person has not said that this Mac may be looked for.
    func reach(at now: Date = Date()) -> YapperReach { YapperReach.shown(yapper.snapshot.visibility, hasConsent: isNearbyOn, now: now) }

    /// A click on one of the three. The two that can be found are what says that the radio may be used: nothing
    /// else does. Hiding leaves that as it was.
    func choose(_ reach: YapperReach) {
        guard !isLockedNow, yapper.attempt({ try $0.setVisibility(reach.mode) }) != nil else { return }
        guard reach.givesConsent else {
            answerNearby()
            return refresh()
        }
        setNearby(true)
    }

    /// "Start Chatting", on the card that asks: this Mac may be looked for, by whoever the setting says.
    func startChatting() {
        guard !isLockedNow else { return }
        setNearby(true)
    }

    /// "Be Visible": Everyone (the default), and out of Ghost Mode when that is what hides this Mac.
    @MainActor
    func beVisible() {
        if isGhostMode.isOn { (ghost as? GhostService)?.set(false) }
        choose(.everyone)
    }

    /// Yap is quitting.
    func stop() {
        engine.lock()
        makima.setLocked(true)
    }

    // MARK: People

    func contact(_ id: String) -> YapperContact? { yapper.snapshot.book.contact(id) }
    var myID: String? { yapper.snapshot.card?.yapperID }
    func group(_ id: String) -> YapMeshGroup? { YapMeshGroup.isKey(id) ? conversation(id)?.group : nil }
    /// The name in the contacts, before the one they gave themselves in a group.
    func name(_ member: YapMeshMember) -> String { contact(member.id)?.name ?? member.name }
    func isNear(_ member: YapMeshMember) -> Bool { status.linked.contains(member.id) }
    func card(_ id: String) -> YapperCard? { id == YapMakima.id ? YapMakima.card : contact(id)?.card ?? conversation(id)?.card }

    func messages(with contact: YapperCard) async throws -> [YapMeshMessage] {
        let messages = try await engine.messages(with: contact)
        // It was locked while they were on their way here.
        guard !isLockedNow else { throw YapMesh.Failure.locked }
        return messages
    }

    func send(_ text: String, to contact: YapperCard) async throws { try await engine.send(text, to: contact) }

    func eraseAll() { do { try engine.erase() } catch { problem = "They couldn’t be deleted. Try again." } }

    /// For tests.
    var holdings: YapMeshEngine.Holdings { engine.holdings }
}
