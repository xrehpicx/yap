import Combine
import Foundation
import UIKit
import YapCore
import YapMesh

/// A page of the Chats tab, pushed on `YapAppModel.chatsNavigation`. By Yapper ID, or by `YapMeshGroup.key`.
enum YapChatsRoute: Hashable {
    case thread(String)
    case info(String)
    case codes(String)
    /// Spaces nearby and those that are kept.
    case spaces
    /// One of them, by its id.
    case space(String)
    /// The table: begin one, sit down at one, or the one that is going on.
    case table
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
    /// Ghost Mode is about to go on: before the links go, and before anybody is told.
    var willTurnGhost: () -> Void = {}
    /// Something from another tab, waiting for whom it is to go to.
    @Published var sharing: YapChatDraft?
    /// Something of one's own that is being made ready to go, and how far that is.
    @Published private(set) var preparing: Double?
    /// All of a meeting, waiting for whom it is to go to.
    @Published var sharingMeeting: YapMeetingLibraryEntry?
    /// A file of a chat, opened to be looked at. Removed when that is over.
    let opened = YapChatOpenedFiles()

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
            people: { YapMeshPeople(keys: try vault.meshKeys(), contacts: try vault.snapshot().book.contacts) },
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
            let isOn = state.isOn(at: Date())
            // Off is for `refresh` to say: this person may be a ghost in My Yapper ID as well.
            if isOn, !self.ghostMode.isOn { self.willTurnGhost() }
            self.ghostMode.isOn = isOn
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
    /// For a sheet that sends: the lock as it is saved, and as it was told.
    var isLockedForSending: Bool { lock.isLocked || (isAwake && isLocked) }
    var myID: String? { app.yapper.snapshot.card?.yapperID }

    /// When this returns with the lock on, nothing is seen, heard, open or in memory.
    override func setLocked(_ locked: Bool) {
        // Everybody who calls it is on the main thread, where the class it comes from is held to as well.
        MainActor.assumeIsolated { lyla.setLocked(locked) }
        if locked || MainActor.assumeIsolated({ isAwake }) { super.setLocked(locked) }
    }

    /// The tab is in front.
    func tabOpened() {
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

    /// Another one with every lock.
    private var turnNow = 0

    private func letGoOfWhatIsHere() {
        turnNow += 1
        voice.cancel()
        player.stop()
        media?.letGo()
        opened.removeAll()
        preparing = nil
        kept = [:]
        sharing = nil
        sharingMeeting = nil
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

    // MARK: - Who can find this iPhone

    /// What the one setting shows. Nobody while the person has not said that this iPhone may be looked for.
    func reach(at now: Date = Date()) -> YapperReach { YapperReach.shown(app.yapper.snapshot.visibility, hasConsent: isNearbyOn, now: now) }

    /// A tap on one of the three. The two that can be found are what says that the radio may be used: nothing
    /// else does. Hiding leaves that as it was.
    func choose(_ reach: YapperReach) {
        guard !isLockedNow, app.yapper.attempt({ try $0.setVisibility(reach.mode) }) != nil else { return }
        guard reach.givesConsent else {
            answerNearby()
            return refresh()
        }
        setNearby(true)
        if hasIdentity { wake() }
    }

    /// "Start Chatting", on the card that asks: this iPhone may be looked for, by whoever the setting says.
    func startChatting() {
        guard !isLockedNow else { return }
        // Somebody who picked Nobody before has said who may find them. This is not the place to change it.
        setNearby(true)
        if hasIdentity { wake() }
    }

    /// "Be Visible": Contacts Only, as in the setting, and out of Ghost Mode when that is what hides this iPhone.
    func beVisible() {
        if app.ghost.state.isOn(at: Date()) { app.ghost.set(false) }
        choose(.contactsOnly)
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
    func thread(_ card: YapperCard) -> YapChatThreadModel { thread(.person(card), card, nil) }

    /// Nil when there is no such chat, or its people are no contacts any more.
    func thread(_ id: String) -> YapChatThreadModel? {
        guard let group = group(id) else { return card(id).map { thread($0) } }
        guard let admin = group.member(group.admin)?.card else { return nil }
        return thread(.group(group.id), admin, group)
    }

    private func thread(_ address: YapMeshAddress, _ card: YapperCard, _ group: YapMeshGroup?) -> YapChatThreadModel {
        if let known = kept[address.key] { return known }
        let made = YapChatThreadModel(
            contact: card, group: group, chats: self, app: app, lyla: group == nil && card.yapperID == YapLyla.id ? lyla.chat : nil)
        kept[address.key] = made
        return made
    }

    func group(_ id: String) -> YapMeshGroup? { YapMeshGroup.isKey(id) ? conversation(id)?.group : nil }
    /// By which name somebody goes here: the one in the contacts, before the one they gave themselves in a group.
    func name(_ member: YapMeshMember) -> String { contact(member.id)?.name ?? member.name }
    func isNear(_ member: YapMeshMember) -> Bool { status.linked.contains(member.id) }

    /// Makes a group, and opens it.
    func makeGroup(_ name: String, with members: [YapperCard]) {
        attempt { [weak self] engine in
            let id = try await engine.makeGroup(name, with: members)
            // It is listed before its page is opened, which goes by the list.
            guard let list = try? await engine.conversations(), list.contains(where: { $0.id == id }) else { return }
            await MainActor.run {
                self?.reload()
                self?.openWhenListed(YapMeshGroup.key(id))
            }
        }
    }

    private func openWhenListed(_ id: String) {
        guard group(id) == nil else { return show(id) }
        $conversations.first { $0.contains { $0.peer == id } }.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.show(id) }
            .store(in: &observations)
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
        tabOpened()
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

    // MARK: - Sending

    /// The same to each of them. What was made for it goes from the disk afterwards.
    func send(_ draft: YapChatDraft, to addresses: [YapMeshAddress], replyTo: Data? = nil, failed: @escaping (String) -> Void) {
        guard !isLockedNow, !addresses.isEmpty else { return draft.discard() }
        let engine = engine, turn = turnNow
        if draft.outgoing.url != nil { preparing = 0 }
        Task { @MainActor [weak self] in
            defer { draft.discard() }
            do {
                let progress: @Sendable (Double) -> Void = { part in
                    Task { @MainActor in if let self, self.turnNow == turn, self.preparing != nil { self.preparing = part } }
                }
                if let only = addresses.first, addresses.count == 1 {
                    try await engine.send(draft.outgoing, to: only, replyTo: replyTo, progress: progress)
                } else {
                    let sent = try await engine.send(draft.outgoing, toEach: addresses, progress: progress)
                    if sent.count < addresses.count { failed("It didn’t go to everybody. Some aren’t in your contacts any more.") }
                }
            } catch {
                if let self, self.turnNow == turn, !self.isLocked { failed(YapMeshWords.problem(error)) }
            }
            if let self, self.turnNow == turn { self.preparing = nil }
        }
    }

    // MARK: - Sending from another tab

    func share(_ make: @escaping (YapChatMediaService) async -> YapChatDraft?) {
        guard hasIdentity, !isLockedNow, let media else { return }
        wake()
        Task { @MainActor [weak self] in
            let draft = await make(media)
            // The lock may have come on while it was being made.
            guard let self, !self.isLockedNow, !self.isLocked, let draft else {
                draft?.discard()
                return
            }
            self.sharing = draft
        }
    }
}
