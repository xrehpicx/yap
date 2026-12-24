import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// The chats as the screen has them, on the main thread. Empty under Privacy Lock, from the same turn on in
/// which it goes on.
///
/// Sendable only so that the engine can hold it weakly and come back to the main thread with what it has.
open class YapMeshChats: ObservableObject, @unchecked Sendable {
    @Published public private(set) var isLocked = true
    @Published public private(set) var status = YapMeshStatus()
    @Published public private(set) var conversations: [YapMeshConversation] = []
    /// Whether they have been read since the lock went off.
    @Published public private(set) var hasLoaded = false
    /// Goes up with every change in a chat.
    @Published public private(set) var revision = 0
    @Published public var problem: String?

    /// Chats, not messages, and none that is muted.
    @Published public private(set) var unreadChats = 0

    public let engine: YapMeshEngine
    /// Set once by whoever shows them.
    public var notices: YapMeshNotices?
    /// Another one with every lock: what was asked for before it is not shown after it.
    private(set) var turn = 0
    private var isReloading = false
    private var isStale = false
    private let threads = NSHashTable<YapMeshThread>.weakObjects()

    public init(engine: YapMeshEngine) {
        self.engine = engine
        engine.observe(
            changed: { [weak self] in DispatchQueue.main.async { self?.changed() } },
            status: { [weak self] status in DispatchQueue.main.async { self?.take(status) } },
            arrived: { [weak self] arrivals in DispatchQueue.main.async { self?.take(arrivals) } })
    }

    // MARK: Privacy Lock

    /// With the lock on, when this returns: no name, no word and no count is here, and nothing is seen, heard,
    /// open or in memory behind it.
    open func setLocked(_ locked: Bool) {
        if locked {
            engine.shutGate()
            letGo()
            if !isLocked { isLocked = true }
            engine.lock()
        } else {
            if isLocked { isLocked = false }
            engine.unlock()
            reload()
        }
    }

    /// What goes besides what is in here: a recording, a photo that is being looked at.
    open func letGo() {
        turn += 1
        conversations = []
        status = YapMeshStatus()
        hasLoaded = false
        unreadChats = 0
        problem = nil
        threads.allObjects.forEach { $0.letGo() }
        notices?.lock()
    }

    // MARK: What the engine says

    private func changed() {
        guard !isLocked else { return }
        revision += 1
        reload()
        threads.allObjects.forEach { $0.reload() }
    }

    private func take(_ status: YapMeshStatus) { if !isLocked, status != self.status { self.status = status } }
    private func take(_ arrivals: [YapMeshArrival]) { if !isLocked { notices?.take(arrivals) } }

    /// One at a time, and once more when something changed meanwhile.
    public func reload() {
        guard !isLocked else { return }
        guard !isReloading else {
            isStale = true
            return
        }
        isReloading = true
        let turn = turn
        Task { @MainActor [weak self, engine] in
            let read = try? await engine.conversations()
            guard let self else { return }
            self.isReloading = false
            if self.turn == turn, !self.isLocked, let read {
                if self.conversations != read { self.conversations = read }
                self.unreadChats = read.filter { $0.unreadCount > 0 && !$0.isMuted }.count
                self.hasLoaded = true
            }
            if self.isStale {
                self.isStale = false
                self.reload()
            }
        }
    }

    func add(_ thread: YapMeshThread) { threads.add(thread) }

    // MARK: Doing something

    /// Runs a change and says so when it could not be made.
    public func attempt(_ body: @escaping (YapMeshEngine) async throws -> Void) {
        guard !isLocked else { return }
        let turn = turn
        problem = nil
        Task { @MainActor [weak self, engine] in
            do { try await body(engine) } catch {
                guard let self, self.turn == turn, !self.isLocked else { return }
                self.problem = YapMeshWords.problem(error)
            }
        }
    }

    public func conversation(_ peer: String) -> YapMeshConversation? { conversations.first { $0.peer == peer } }
}

/// One chat as it is on the screen.
open class YapMeshThread: ObservableObject, @unchecked Sendable {
    public static let page = 60

    @Published public private(set) var messages: [YapMeshMessage] = []
    @Published public private(set) var hasLoaded = false
    /// Above which "New" stands: the first that was not read when the chat was opened.
    @Published public private(set) var firstNew: Data?
    @Published public var draft = "" { didSet { if draft != oldValue { draftChanged() } } }
    @Published public var answering: YapMeshMessage?
    /// The words of this one are in the field, and Send changes it.
    @Published public private(set) var editing: YapMeshMessage?
    @Published public var problem: String?
    @Published public private(set) var devices: [YapMeshDevice] = []

    public let contact: YapperCard
    public private(set) weak var chats: YapMeshChats?
    /// This is the chat with Lyla: what is said in it stays with her on this device, and the engine never
    /// hears of it.
    public let lyla: YapLylaChat?
    private var lylaChanges: AnyCancellable?
    public var hasMore: Bool { lyla == nil && messages.count >= limit }
    public var lastLink: Date? { devices.compactMap(\.lastLink).max() }
    public var waitsOnOwnDevice: Bool { messages.last { $0.isMine }?.state == .waiting(on: .ownDevice) }

    /// The chat is in front of somebody: what comes is read.
    public private(set) var isSeen = false
    private var limit = YapMeshThread.page
    private var turn = 0
    private var isReloading = false
    private var isStale = false
    /// The draft in the field is the one that was read, and not one that was typed.
    private var isFilling = false
    private var hasDraft = false
    private var saving: DispatchWorkItem?
    private var beforeEditing = ""

    public init(contact: YapperCard, chats: YapMeshChats, lyla: YapLylaChat? = nil) {
        self.contact = contact
        self.chats = chats
        self.lyla = lyla
        chats.add(self)
        // Told before it is so, and read a turn later.
        lylaChanges = lyla?.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.reload() }
    }

    /// Something is said to the other end while it is being typed or recorded. Lyla has no other end.
    public func tell(_ live: YapMeshLive) { if lyla == nil { chats?.engine.tell(live, to: contact) } }

    /// Nothing that was read or typed stays in memory. What was typed is in the store by then.
    open func letGo() {
        turn += 1
        saving?.cancel()
        saving = nil
        messages = []
        devices = []
        firstNew = nil
        answering = nil
        editing = nil
        beforeEditing = ""
        problem = nil
        isFilling = true
        draft = ""
        isFilling = false
        hasDraft = false
        hasLoaded = false
        limit = Self.page
    }

    // MARK: Reading

    public func reload() {
        guard let chats, !chats.isLocked else { return }
        if let lyla {
            guard !lyla.isLocked else { return }
            problem = lyla.problem
            if lyla.hasLoaded { show(lyla.messages, [], lyla.draft) }
            return
        }
        guard !isReloading else {
            isStale = true
            return
        }
        isReloading = true
        let turn = turn, limit = limit, engine = chats.engine, contact = contact, needsDraft = !hasDraft
        Task { @MainActor [weak self] in
            let read = try? await engine.messages(with: contact, limit: limit)
            let devices = try? await engine.devices(of: contact)
            let draft = needsDraft ? try? await engine.draft(for: contact) : nil
            guard let self else { return }
            self.isReloading = false
            if self.turn == turn, self.chats?.isLocked == false, let read { self.show(read, devices ?? [], draft) }
            if self.isStale {
                self.isStale = false
                self.reload()
            }
        }
    }

    private func show(_ read: [YapMeshMessage], _ devices: [YapMeshDevice], _ draft: String?) {
        if let draft, !hasDraft {
            hasDraft = true
            if self.draft.isEmpty {
                isFilling = true
                self.draft = draft
                isFilling = false
            }
        }
        if !hasLoaded { firstNew = read.first { $0.isUnread }?.id }
        if messages != read { messages = read }
        if self.devices != devices { self.devices = devices }
        // Answering something that is gone by now.
        if let id = answering?.id, let one = read.first(where: { $0.id == id }), case .removed = one.body { answering = nil }
        if let id = editing?.id, let one = read.first(where: { $0.id == id }), case .removed = one.body { stopEditing() }
        hasLoaded = true
        markRead()
    }

    public func loadOlder() {
        guard hasLoaded, hasMore else { return }
        limit += Self.page
        reload()
    }

    /// The chat came to the front of the screen, or went from it.
    public func setSeen(_ seen: Bool) {
        guard seen != isSeen else { return }
        isSeen = seen
        lyla?.setSeen(seen)
        chats?.notices?.open = seen ? contact.yapperID : nil
        if seen {
            reload()
            markRead()
        } else {
            firstNew = nil
            keepDraft(isDone: true)
            tell(.nothing)
        }
    }

    private func markRead() {
        guard lyla == nil, isSeen, let chats, !chats.isLocked, messages.contains(where: \.isUnread) else { return }
        if let id = messages.first?.conversation { chats.notices?.seen(id) }
        let engine = chats.engine, contact = contact
        Task { try? await engine.markRead(contact) }
    }

    // MARK: Writing

    public var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func draftChanged() {
        guard !isFilling, let chats, !chats.isLocked else { return }
        hasDraft = true
        problem = nil
        tell(canSend ? .typing : .nothing)
        guard editing == nil else { return }
        saving?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.keepDraft(isDone: false) }
        saving = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func keepDraft(isDone: Bool) {
        saving?.cancel()
        saving = nil
        guard let chats, !chats.isLocked, hasDraft else { return }
        if let lyla { return lyla.keep(draft: draft) }
        let engine = chats.engine, contact = contact, text = editing == nil ? draft : beforeEditing
        Task { try? await engine.keepDraft(text, for: contact, isDone: isDone) }
    }

    /// The words go out of the field at once, and come back when they could not be kept.
    public func send() {
        guard canSend, let chats, !chats.isLocked else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), answered = answering, changed = editing, contact = contact, turn = turn
        saving?.cancel()
        isFilling = true
        draft = editing == nil ? "" : beforeEditing
        isFilling = false
        answering = nil
        editing = nil
        beforeEditing = ""
        problem = nil
        keepDraft(isDone: false)
        if let lyla { return lyla.ask(text, answering: answered?.id) }
        let engine = chats.engine
        tell(.nothing)
        Task { @MainActor [weak self] in
            do {
                if let changed {
                    if case .text(text) = changed.body { return }
                    try await engine.edit(changed.id, text)
                } else { try await engine.send(text, to: contact, replyTo: answered?.id) }
            } catch {
                guard let self, self.turn == turn, self.chats?.isLocked == false else { return }
                if self.draft.isEmpty {
                    self.draft = text
                    self.answering = answered
                }
                self.problem = YapMeshWords.problem(error)
            }
        }
    }

    public func edit(_ message: YapMeshMessage) {
        guard lyla == nil, message.isMine, case .text(let text) = message.body else { return }
        if editing == nil { beforeEditing = draft }
        editing = message
        answering = nil
        isFilling = true
        draft = text
        isFilling = false
    }

    public func stopEditing() {
        guard editing != nil else { return }
        editing = nil
        isFilling = true
        draft = beforeEditing
        isFilling = false
        beforeEditing = ""
    }

    /// For the up arrow in an empty field.
    public func editLast() {
        guard draft.isEmpty, let last = messages.last(where: { message in
            if case .text = message.body { return message.isMine } else { return false }
        }) else { return }
        edit(last)
    }

    public func attempt(_ body: @escaping (YapMeshEngine) async throws -> Void) {
        guard lyla == nil, let chats, !chats.isLocked else { return }
        let engine = chats.engine, turn = turn
        problem = nil
        Task { @MainActor [weak self] in
            do { try await body(engine) } catch {
                guard let self, self.turn == turn, self.chats?.isLocked == false else { return }
                self.problem = YapMeshWords.problem(error)
            }
        }
    }

    /// The same one once more takes it back.
    public func react(_ message: YapMeshMessage, _ emoji: String) {
        guard lyla == nil else { return }
        let isOn = message.reactions.contains { $0.isMine && $0.emoji == emoji }
        attempt { try await $0.react(message.id, isOn ? nil : emoji) }
    }

    public func send(_ outgoing: YapMeshOutgoing) {
        let contact = contact, answered = answering
        answering = nil
        attempt { try await $0.send(outgoing, to: contact, replyTo: answered?.id) }
    }
}
