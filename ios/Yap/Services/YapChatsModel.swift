import Combine
import Foundation
import UIKit
import YapCore
import YapMesh

/// A page of the Chats tab, pushed on `YapAppModel.chatsNavigation`. By Yapper ID.
enum YapChatsRoute: Hashable {
    case thread(String)
    case info(String)
    case codes(String)
}

/// Chats in the app: held to Privacy Lock, Ghost Mode and who may see this iPhone.
///
/// What it does is decided in YapMesh, where it is unit tested. This gives it the vault, the store, the radio,
/// the microphone and the notifications. Nothing here is logged: the diagnostic log goes to a paired Mac, and
/// who was near and who writes to whom is nobody's to know.
@MainActor
final class YapChatsModel: YapMeshChats, @unchecked Sendable {
    /// There are chats with people: this iPhone has a Yapper ID. Without one the tab has Lyla in it. Saved: see
    /// `YapMeshTab`.
    @Published private(set) var hasIdentity: Bool
    /// The person's own switch. Off until they turn it on.
    @Published private(set) var isNearbyOn: Bool
    /// "Not Now" on the card that asks for it: it is one row from then on.
    @Published private(set) var hasAnsweredNearby: Bool
    @Published private(set) var isGhost = false
    /// Something from another tab, waiting for whom it is to go to.
    @Published var sharing: YapChatDraft?

    let voice: YapChatVoiceService
    let player: YapChatPlayer
    /// A chat like the others, that never leaves this iPhone.
    let lyla: YapLylaService
    private(set) var media: YapChatMediaService!

    private unowned let app: YapAppModel
    private let notifier: YapChatNotifier
    private let tab = YapMeshTab()
    private let ghostMode: Said
    private let lock: YapYapperLock
    /// Nothing of Chats is opened before somebody comes to the tab, or Nearby is on.
    private var isAwake = false
    private var kept: [String: YapChatThreadModel] = [:]
    private var observations: Set<AnyCancellable> = []

    /// In the app's own defaults: no extension has any use for them.
    private static let nearbyKey = "yap.mesh.nearby"
    private static let answeredKey = "yap.chats.nearby.answered"

    /// Something the main thread has said, for the engine's own queue.
    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    init(app: YapAppModel) {
        let ghostMode = Said(), lock = app.yapperLock, vault = app.yapper.vault, store = app.store, key = Self.nearbyKey
        self.app = app
        self.ghostMode = ghostMode
        self.lock = lock
        voice = YapChatVoiceService(app: app)
        player = YapChatPlayer(app: app)
        notifier = YapChatNotifier()
        let defaults = UserDefaults.standard
        hasIdentity = tab.isShown
        lyla = YapLylaService(app: app)
        isNearbyOn = defaults.bool(forKey: key)
        hasAnsweredNearby = defaults.bool(forKey: Self.answeredKey)
        // The app's own container: the keyboard and the share sheet must find nothing of Chats.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapMesh", isDirectory: true)
        super.init(engine: YapMeshEngine(
            gate: YapMeshGate { lock.isLocked }, folder: YapMeshFolder(directory: folder),
            secrets: YapperKeychain(service: YapMeshEngine.keychainService), transport: Self.makeTransport(),
            app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            people: { YapMeshPeople(keys: try vault.meshKeys(), contacts: try vault.snapshot().book.contacts.map(\.card)) },
            conditions: {
                // Without the vault nobody knows whether this iPhone may be seen.
                let snapshot = try? vault.snapshot()
                return YapMeshConditions(
                    isPrivacyLocked: snapshot == nil ? nil : lock.isLocked, visibility: snapshot?.visibility ?? YapperVisibility(.ghost),
                    isGhostModeOn: ghostMode.isOn ? true : store.ghostModeIfKnown(),
                    isNearbyOn: UserDefaults.standard.object(forKey: key) as? Bool)
            }))
        media = YapChatMediaService(app: app, isLocked: { lock.isLocked })
        notices = YapMeshNotices(poster: notifier, isLocked: { lock.isLocked })
        YapLocalNotifier.shared.isChatLocked = { lock.isLocked }
        YapLocalNotifier.shared.onOpenChat = { [weak self] in self?.open(notice: $0) }
        // Before anything is started, and in the same turn as it changes.
        app.ghost.$state.sink { [weak self] state in
            guard let self else { return }
            self.ghostMode.isOn = state.isOn(at: Date())
            self.refresh()
        }.store(in: &observations)
        // The contacts, and who may see this iPhone. Published before it is set, so a turn later.
        app.yapper.$snapshot.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.identityChanged() }
            .store(in: &observations)
        // A dictation elsewhere takes the microphone, and what comes from the speaker goes into it.
        app.$isDictating.filter { $0 }.sink { [weak self] _ in self?.player.stop() }.store(in: &observations)
    }

    private static func makeTransport() -> YapMeshTransport {
        #if DEBUG && targetEnvironment(simulator)
        if YapChatSamples.isAsked { return YapMeshLoopbackTransport(room: YapChatSamples.room) }
        #endif
        return YapMeshNetworkTransport()
    }

    // MARK: - The tab

    private func identityChanged() {
        let yapper = app.yapper
        guard !yapper.isLocked, yapper.hasLoaded, yapper.problem == nil else { return }
        let hasIdentity = yapper.snapshot.card != nil
        tab.learn(hasIdentity: hasIdentity)
        if self.hasIdentity != tab.isShown { self.hasIdentity = tab.isShown }
        refresh()
    }

    /// Somebody who had a Yapper ID before there were Chats, or who left Nearby on.
    func appBecameActive() {
        if !isLockedNow, tab.isUnknown || (hasIdentity && isNearbyOn && !app.yapper.hasLoaded) { app.yapper.reload() }
        #if DEBUG && targetEnvironment(simulator)
        YapChatSamples.addIfAsked(to: app, self)
        #endif
        if hasIdentity, isNearbyOn { wake() }
        if isAwake { engine.resume() }
    }

    /// iOS does not keep a link of an app that is put away, except while it is recording.
    func appEnteredBackground(isRecording: Bool) {
        kept.values.forEach { $0.recorder.stopForPreview() }
        if !isRecording { player.stop() }
        guard isAwake, !isRecording else { return }
        engine.suspend()
    }

    // MARK: - What it is held to

    private var isLockedNow: Bool { lock.isLocked }

    /// When this returns with the lock on, nothing is seen, heard, open or in memory.
    override func setLocked(_ locked: Bool) {
        // Everybody who calls it is on the main thread, where the class it comes from is held to as well.
        MainActor.assumeIsolated { lyla.setLocked(locked) }
        if locked || MainActor.assumeIsolated({ isAwake }) { super.setLocked(locked) }
    }

    /// The tab is in front.
    func opened() {
        wake()
        lyla.chat.open()
    }

    /// The tab was opened, or Nearby is on.
    func wake() {
        guard !isAwake else { return }
        isAwake = true
        if !isLockedNow { super.setLocked(false) }
    }

    override func letGo() {
        super.letGo()
        MainActor.assumeIsolated { letGoOfWhatIsHere() }
    }

    private func letGoOfWhatIsHere() {
        voice.cancel()
        player.stop()
        media?.letGo()
        kept = [:]
        sharing = nil
        if !app.chatsNavigation.path.isEmpty { app.chatsNavigation.path = [] }
    }

    private func refresh() {
        let isGhost = ghostMode.isOn || app.yapper.snapshot.visibility.mode(at: Date()) == .ghost
        if self.isGhost != isGhost { self.isGhost = isGhost }
        if isAwake, !isLocked { engine.refresh() }
    }

    func setNearby(_ isOn: Bool) {
        UserDefaults.standard.set(isOn, forKey: Self.nearbyKey)
        isNearbyOn = isOn
        answerNearby()
        refresh()
    }

    func answerNearby() {
        guard !hasAnsweredNearby else { return }
        UserDefaults.standard.set(true, forKey: Self.answeredKey)
        hasAnsweredNearby = true
    }

    /// Whichever of the two it is.
    func turnOffGhost() {
        if app.ghost.state.isOn(at: Date()) { app.ghost.set(false) }
        if app.yapper.snapshot.visibility.mode(at: Date()) == .ghost { app.yapper.attempt { try $0.setVisibility(.contactsOnly) } }
    }

    // MARK: - Threads

    func contact(_ id: String) -> YapperContact? { app.yapper.snapshot.book.contact(id) }

    /// Their card as the contacts have it now, or as it was when they last wrote.
    func card(_ id: String) -> YapperCard? { id == YapLyla.id ? YapLyla.card : contact(id)?.card ?? conversation(id)?.card }

    /// The same one as long as it is on the screen, or under another page of the same chat.
    func thread(_ card: YapperCard) -> YapChatThreadModel {
        if let known = kept[card.yapperID] { return known }
        let made = YapChatThreadModel(contact: card, chats: self, app: app, lyla: card.yapperID == YapLyla.id ? lyla.chat : nil)
        kept[card.yapperID] = made
        return made
    }

    func leave(_ id: String) {
        guard !app.chatsNavigation.path.contains(.thread(id)) else { return }
        kept[id]?.recorder.cancel()
        kept[id] = nil
    }

    func show(_ id: String) {
        app.selectedTab = .chats
        guard !isLockedNow else { return }
        wake()
        app.chatsNavigation.show(.thread(id))
    }

    /// Her chat, from anywhere: with a question it is asked, and with a draft it waits in the field.
    func showLyla(asking question: String, draft: String) {
        guard !isLockedNow else { return }
        opened()
        show(YapLyla.id)
        if !question.isEmpty { lyla.chat.ask(question) } else if !draft.isEmpty { thread(YapLyla.card).draft = draft }
    }

    /// Under the lock the tab opens on its locked page, and says no more.
    private func open(notice thread: String) {
        app.selectedTab = .chats
        guard !isLockedNow else { return }
        wake()
        Task { @MainActor [weak self] in
            guard let list = try? await self?.engine.conversations(), let self, !self.isLocked else { return }
            guard let chat = list.first(where: { YapMeshNotices.thread($0.id) == thread }) else { return }
            self.app.chatsNavigation.show(.thread(chat.peer))
        }
    }

    /// The first message was sent: from now on somebody may answer.
    func askToNotify() { Task { await YapLocalNotifier.shared.requestPermission() } }

    /// The chats of an earlier Yapper ID.
    func eraseAll() {
        do { try engine.erase() } catch { problem = "They couldn’t be deleted. Try again." }
    }

    // MARK: - Sending from another tab

    func share(_ make: @escaping (YapChatMediaService) async -> YapChatDraft?) {
        guard hasIdentity, !isLockedNow, let media else { return }
        wake()
        Task { @MainActor [weak self] in
            let draft = await make(media)
            // The lock may have come on while it was being made.
            guard let self, !self.isLockedNow, !self.isLocked, let draft else { return }
            self.sharing = draft
        }
    }
}
