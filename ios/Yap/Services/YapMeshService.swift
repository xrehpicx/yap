import Combine
import Foundation
import YapCore
import YapMesh

/// Chats in the app: the engine, held to Privacy Lock, Ghost Mode and who may see this iPhone.
///
/// What it does is decided in YapMesh, where it is unit tested. This gives it the vault, the store and the
/// radio. Nothing here is logged: the diagnostic log goes to a paired Mac, and who was near and who writes to
/// whom is nobody's to know.
@MainActor
final class YapMeshService: ObservableObject {
    @Published private(set) var status = YapMeshStatus()
    /// The person's own switch. Off until they turn it on.
    @Published private(set) var isNearbyOn = false
    /// Goes up with every change in a chat.
    @Published private(set) var revision = 0

    /// In the app's own defaults: no extension has any use for it.
    private static let nearbyKey = "yap.mesh.nearby"

    private let engine: YapMeshEngine
    private let ghostMode: Said
    private var isLocked = true
    private var observations: Set<AnyCancellable> = []

    /// Something the main thread has said, for the engine's own queue.
    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// Nil unless Yap was started with `-YapMeshRehearsal YES`, and in every build that is given to anybody.
    /// Then nothing of Chats runs.
    static func rehearsal(
        store: YapSharedStore, lock: YapYapperLock, yapper: YapperModel, ghost: @autoclosure () -> YapGhostService
    ) -> YapMeshService? {
        #if DEBUG
        guard YapMeshRehearsal.isAsked else { return nil }
        return YapMeshService(store: store, lock: lock, yapper: yapper, ghost: ghost())
        #else
        return nil
        #endif
    }

    private init(store: YapSharedStore, lock: YapYapperLock, yapper: YapperModel, ghost: YapGhostService) {
        let ghostMode = Said(), vault = yapper.vault, key = Self.nearbyKey
        self.ghostMode = ghostMode
        // The app's own container: the keyboard and the share sheet must find nothing of Chats.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapMesh", isDirectory: true)
        engine = YapMeshEngine(
            gate: YapMeshGate { lock.isLocked }, folder: YapMeshFolder(directory: folder),
            secrets: YapperKeychain(service: YapMeshEngine.keychainService), transport: YapMeshNetworkTransport(),
            app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            people: { YapMeshPeople(keys: try vault.meshKeys(), contacts: try vault.snapshot().book.contacts.map(\.card)) },
            conditions: {
                // Without the vault nobody knows whether this iPhone may be seen.
                let snapshot = try? vault.snapshot()
                return YapMeshConditions(
                    isPrivacyLocked: snapshot == nil ? nil : lock.isLocked, visibility: snapshot?.visibility ?? YapperVisibility(.ghost),
                    isGhostModeOn: ghostMode.isOn ? true : store.ghostModeIfKnown(),
                    isNearbyOn: UserDefaults.standard.object(forKey: key) as? Bool)
            })
        isNearbyOn = UserDefaults.standard.bool(forKey: key)
        engine.observe(
            changed: { [weak self] in Task { @MainActor [weak self] in self?.revision += 1 } },
            status: { [weak self] status in Task { @MainActor [weak self] in self?.status = status } })
        // Before anything is started, and in the same turn as it changes.
        ghost.$state.sink { [weak self] state in
            guard let self else { return }
            self.ghostMode.isOn = state.isOn(at: Date())
            self.refresh()
        }.store(in: &observations)
        // The contacts, and who may see this iPhone. Published before it is set, so a turn later.
        yapper.$snapshot.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &observations)
        setLocked(lock.isLocked)
    }

    // MARK: - What it is held to

    /// When this returns with the lock on, nothing is seen, heard, open or in memory.
    func setLocked(_ locked: Bool) {
        isLocked = locked
        if locked { engine.lock() } else { engine.unlock() }
    }

    private func refresh() { if !isLocked { engine.refresh() } }

    func setNearby(_ isOn: Bool) {
        UserDefaults.standard.set(isOn, forKey: Self.nearbyKey)
        isNearbyOn = isOn
        refresh()
    }

    /// iOS does not keep a link of an app that is put away, except while it is recording.
    func sceneDidEnterBackground(isRecording: Bool) {
        guard !isRecording else { return }
        engine.suspend()
    }

    func sceneDidBecomeActive() { engine.resume() }

    // MARK: - For the thread

    func messages(with contact: YapperCard) async throws -> [YapMeshMessage] {
        let messages = try await engine.messages(with: contact)
        // It was locked while they were on their way here.
        guard !isLocked else { throw CancellationError() }
        return messages
    }

    func send(_ text: String, to contact: YapperCard) async throws {
        guard !isLocked else { throw CancellationError() }
        try await engine.send(text, to: contact)
    }

    func markRead(_ contact: YapperCard) async { try? await engine.markRead(contact) }

    func deleteAll() throws { try engine.erase() }
}
