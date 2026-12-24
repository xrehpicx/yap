import Combine
import Foundation

/// Chats in the Mac app: the engine, held to the lock of People & Voices, to Ghost Mode and to who may see
/// this Mac. Main thread. Nothing here is logged: who was near and who writes to whom is nobody's to know.
///
/// Sendable only so that the engine can hold it weakly and come back to the main thread with what it has.
final class MeshDesk: ObservableObject, @unchecked Sendable {
    @Published private(set) var status = YapMeshStatus()
    /// The person's own switch. Off until they turn it on.
    @Published private(set) var isNearbyOn = false
    /// Goes up with every change in a chat.
    @Published private(set) var revision = 0

    private static let nearbyKey = "mesh.nearby"

    /// `UserDefaults` may be read from any thread, and does not say so.
    private struct Saved: @unchecked Sendable { let defaults: UserDefaults }

    private let engine: YapMeshEngine
    private let yapper: YapperModel
    private let defaults: UserDefaults
    /// The gate as it is, for the engine's own queue. Shut until it has been asked.
    private let isShut = PhoneSyncLiveFlag(true)
    /// What Ghost Mode has said last. On until it has said anything.
    private let isGhost = PhoneSyncLiveFlag(true)
    private var observations: Set<AnyCancellable> = []

    /// Nil unless Yap was started with `-YapMeshRehearsal YES`. Then nothing of Chats runs.
    static func rehearsal(gate: @autoclosure () -> PeoplePrivacyGate, yapper: @autoclosure () -> YapperModel) -> MeshDesk? {
        guard YapMeshRehearsal.isAsked, !TestDataGuard.isRunningUnderXCTest else { return nil }
        return MeshDesk(gate: gate(), yapper: yapper())
    }

    init(
        gate: PeoplePrivacyGate, yapper: YapperModel, folder: YapMeshFolderProviding = MeshFolder(), secrets: YapperSecretStoring? = nil,
        transport: YapMeshTransport = YapMeshNetworkTransport(), defaults: UserDefaults = .standard,
        ghostFile: URL = Paths.support.appendingPathComponent("ghost.json")
    ) {
        self.yapper = yapper
        self.defaults = defaults
        let isShut = isShut, isGhost = isGhost, vault = yapper.vault, key = Self.nearbyKey, saved = Saved(defaults: defaults)
        engine = YapMeshEngine(
            gate: YapMeshGate { isShut.isOn }, folder: folder,
            // A test must never read or change the Keychain of the user of this Mac.
            secrets: secrets ?? (TestDataGuard.isRunningUnderXCTest
                ? YapperMemorySecrets() : YapperKeychain(service: YapMeshEngine.keychainService) as YapperSecretStoring),
            transport: transport, app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            people: { YapMeshPeople(keys: try vault.meshKeys(), contacts: try vault.snapshot().book.contacts.map(\.card)) },
            conditions: {
                // Without the vault nobody knows whether this Mac may be seen.
                let snapshot = try? vault.snapshot()
                return YapMeshConditions(
                    isPrivacyLocked: snapshot == nil ? nil : isShut.isOn, visibility: snapshot?.visibility ?? YapperVisibility(.ghost),
                    isGhostModeOn: isGhost.isOn ? true : Self.savedGhostMode(ghostFile),
                    isNearbyOn: saved.defaults.object(forKey: key) as? Bool)
            })
        isNearbyOn = defaults.bool(forKey: key)
        engine.observe(
            changed: { [weak self] in DispatchQueue.main.async { self?.revision += 1 } },
            status: { [weak self] status in DispatchQueue.main.async { self?.status = status } })
        gate.watch { [weak self] in self?.setShut($0) }
        // The contacts, and who may see this Mac. Published before it is set, so a turn later.
        yapper.$snapshot.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &observations)
        setShut(gate.isShut)
    }

    /// Nil when something is saved and cannot be read.
    static func savedGhostMode(_ file: URL, now: Date = Date()) -> Bool? {
        do { return try JSONDecoder().decode(GhostState.self, from: Data(contentsOf: file)).isOn(at: now) } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch { return nil }
    }

    // MARK: What it is held to

    /// When this returns with the gate shut, nothing is seen, heard, open or in memory.
    private func setShut(_ shut: Bool) {
        isShut.set(shut)
        if shut { engine.lock() } else { engine.unlock() }
    }

    private func refresh() { if !isShut.isOn { engine.refresh() } }

    /// Ghost Mode, once it is there. Until then this Mac is one.
    @MainActor
    func follow(_ ghost: GhostService) { ghost.$state.sink { [weak self] in self?.setGhost($0) }.store(in: &observations) }

    func setGhost(_ state: GhostState) {
        isGhost.set(state.isOn(at: Date()))
        refresh()
    }

    func setNearby(_ isOn: Bool) {
        defaults.set(isOn, forKey: Self.nearbyKey)
        isNearbyOn = isOn
        refresh()
    }

    /// Yap is quitting.
    func stop() { engine.lock() }

    // MARK: For the thread

    func messages(with contact: YapperCard) async throws -> [YapMeshMessage] {
        let messages = try await engine.messages(with: contact)
        // It was locked while they were on their way here.
        guard !isShut.isOn else { throw YapMesh.Failure.locked }
        return messages
    }

    func send(_ text: String, to contact: YapperCard) async throws { try await engine.send(text, to: contact) }
    func markRead(_ contact: YapperCard) async { try? await engine.markRead(contact) }
    func deleteAll() throws { try engine.erase() }

    /// For tests.
    var holdings: YapMeshEngine.Holdings { engine.holdings }
}
