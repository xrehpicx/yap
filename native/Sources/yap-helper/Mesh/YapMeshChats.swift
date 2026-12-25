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

    @Published public private(set) var messages: [YapMeshMessage] = [] { didSet { makeRows() } }
    @Published public private(set) var hasLoaded = false
    /// Above which "New" stands: the first that was not read when the chat was opened.
    @Published public private(set) var firstNew: Data? { didSet { if firstNew != oldValue { makeRows() } } }
    /// The page, line by line. Made when what is in it changes or another day begins, and not each time it is drawn.
    public private(set) var rows: [YapMeshRow] = []
    /// Another one whenever `rows` are others, or what stands under one of them is: a card of Makima's, or how far she is.
    @Published public private(set) var rowsRevision = 0
    /// The last message, when it came while the chat was open: it is drawn coming in.
    public private(set) var arrived: (id: Data, at: Date)?
    @Published public var draft = "" { didSet { if draft != oldValue { draftChanged() } } }
    @Published public var answering: YapMeshMessage?
    /// The words of this one are in the field, and Send changes it.
    @Published public private(set) var editing: YapMeshMessage?
    @Published public var problem: String?
    @Published public private(set) var devices: [YapMeshDevice] = []

    public let address: YapMeshAddress
    /// Nil for a chat of two.
    @Published public private(set) var group: YapMeshGroup?
    /// Off until the store says otherwise: nothing is shown unprotected while it is asked. Always on in the chat with
    /// Makima: nobody else is in it whose words would need keeping, and one's own are one's own to take a picture of.
    @Published public private(set) var allowsScreenshots = false
    @Published public private(set) var iAllowScreenshots = false
    /// Of a chat of two. Of a group whoever is its admin, or this person until that is known.
    public private(set) var contact: YapperCard
    public private(set) weak var chats: YapMeshChats?
    /// This is the chat with Makima: what is said in it stays with her on this device, and the engine never
    /// hears of it.
    public let makima: YapMakimaChat?
    private var makimaChanges: AnyCancellable?
    private var makimaRevision = 0
    /// The day `rows` were made on: "Today" is another one after midnight.
    private var rowsDay = Date.distantPast
    private var dayChange: NSObjectProtocol?
    public var hasMore: Bool { makima == nil && messages.count >= limit }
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
    /// A chat, a sheet over it and a photo over both may each say that there was one screenshot.
    private var isTellingOfScreenshot = false

    /// - Parameter group: when it is the chat of one. `contact` is its admin then.
    public init(contact: YapperCard, group: YapMeshGroup? = nil, chats: YapMeshChats, makima: YapMakimaChat? = nil) {
        self.contact = contact
        self.group = group
        address = group.map { .group($0.id) } ?? .person(contact)
        self.chats = chats
        self.makima = makima
        allowsScreenshots = makima != nil
        chats.add(self)
        // Told before it is so, and read a turn later.
        makimaChanges = makima?.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.reload() }
        dayChange = NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            self?.makeRows()
        }
    }

    deinit { if let dayChange { NotificationCenter.default.removeObserver(dayChange) } }

    private func makeRows(now: Date = Date()) {
        rowsDay = now
        let made = YapMeshRow.rows(messages, firstNew: firstNew, now: now)
        guard made != rows else { return }
        rows = made
        rowsRevision += 1
    }

    /// Something is said to the other end while it is being typed or recorded. Makima and groups have no single other end.
    public func tell(_ live: YapMeshLive) { if makima == nil, let card = address.card { chats?.engine.tell(live, to: card) } }

    /// Nothing that was read or typed stays in memory. What was typed is in the store by then.
    open func letGo() {
        turn += 1
        saving?.cancel()
        saving = nil
        arrived = nil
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
        allowsScreenshots = makima != nil
        iAllowScreenshots = false
        limit = Self.page
    }

    // MARK: Reading

    public func reload() {
        guard let chats, !chats.isLocked else { return }
        if let makima {
            guard !makima.isLocked else { return }
            if !allowsScreenshots { allowsScreenshots = true }
            problem = makima.problem
            if makima.hasLoaded { show(makima.messages, [], makima.draft) }
            // Her cards and how far she is are not in the messages.
            if makimaRevision != makima.revision {
                makimaRevision = makima.revision
                rowsRevision += 1
            }
            return
        }
        guard !isReloading else {
            isStale = true
            return
        }
        isReloading = true
        let turn = turn, limit = limit, engine = chats.engine, address = address, needsDraft = !hasDraft
        Task { @MainActor [weak self] in
            let read = try? await engine.messages(in: address, limit: limit)
            var devices: [YapMeshDevice]?
            if let card = address.card { devices = try? await engine.devices(of: card) }
            let draft = needsDraft ? try? await engine.draft(for: address) : nil
            let shots = try? await engine.allowsScreenshots(in: address)
            guard let self else { return }
            self.isReloading = false
            if self.turn == turn, self.chats?.isLocked == false, let read {
                if self.allowsScreenshots != shots?.allowed ?? false { self.allowsScreenshots = shots?.allowed ?? false }
                if self.iAllowScreenshots != shots?.mine ?? false { self.iAllowScreenshots = shots?.mine ?? false }
                if case .group(let id) = address, let group = self.chats?.conversations.first(where: { $0.id == id })?.group, group != self.group {
                    self.group = group
                }
                self.show(read, devices ?? [], draft)
            }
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
        // Not the first ones that are read, and not one that is last because the one after it went.
        if hasLoaded, let last = read.last, !messages.contains(where: { $0.id == last.id }) { arrived = (last.id, Date()) }
        if messages != read { messages = read } else if !Calendar.current.isDate(rowsDay, inSameDayAs: Date()) { makeRows() }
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
        makima?.setSeen(seen)
        chats?.notices?.open = seen ? address.key : nil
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
        guard makima == nil, isSeen, let chats, !chats.isLocked, messages.contains(where: \.isUnread) else { return }
        if let id = messages.first?.conversation { chats.notices?.seen(id) }
        let engine = chats.engine, address = address
        Task { try? await engine.markRead(address) }
    }

    // MARK: Writing

    public var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// A key was pressed in a field that keeps its words to itself for a moment: the other end goes on hearing of it.
    public func typed() {
        guard let chats, !chats.isLocked else { return }
        tell(.typing)
    }

    /// The field has settled, or goes: what is in it is kept now, and not a moment later.
    public func keepDraftNow() { if saving != nil { keepDraft(isDone: false) } }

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
        if let makima { return makima.keep(draft: draft) }
        let engine = chats.engine, address = address, text = editing == nil ? draft : beforeEditing
        Task { try? await engine.keepDraft(text, for: address, isDone: isDone) }
    }

    /// The words go out of the field at once, and come back when they could not be kept.
    public func send() {
        guard canSend, let chats, !chats.isLocked else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), answered = answering, changed = editing, address = address, turn = turn
        saving?.cancel()
        isFilling = true
        draft = editing == nil ? "" : beforeEditing
        isFilling = false
        answering = nil
        editing = nil
        beforeEditing = ""
        problem = nil
        keepDraft(isDone: false)
        if let makima {
            _ = makima.ask(text, answering: answered?.id)
            return
        }
        let engine = chats.engine
        tell(.nothing)
        Task { @MainActor [weak self] in
            do {
                if let changed {
                    if case .text(text) = changed.body { return }
                    try await engine.edit(changed.id, text)
                } else { try await engine.send(text, to: address, replyTo: answered?.id) }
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
        guard makima == nil, message.isMine, case .text(let text) = message.body else { return }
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
        guard makima == nil, let chats, !chats.isLocked else { return }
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
        guard makima == nil else { return }
        let isOn = message.reactions.contains { $0.isMine && $0.emoji == emoji }
        attempt { try await $0.react(message.id, isOn ? nil : emoji) }
    }

    public func send(_ outgoing: YapMeshOutgoing) {
        let address = address, answered = answering
        answering = nil
        attempt { try await $0.send(outgoing, to: address, replyTo: answered?.id) }
    }

    public func allowScreenshots(_ isAllowed: Bool) {
        let address = address
        attempt { try await $0.allowScreenshots(isAllowed, in: address) }
    }

    /// Everybody in the chat is told, once for each screenshot. This has nothing to do with `isSeen`: under a photo, a
    /// sheet or Chat Info nothing new is read, and what is shown is of this chat all the same.
    ///
    /// - Parameter isShown: whether something of this chat was on the screen.
    public func screenshotTaken(whileShowingProtectedView isShown: Bool) {
        guard isShown, !allowsScreenshots, !isTellingOfScreenshot, let chats, !chats.isLocked else { return }
        isTellingOfScreenshot = true
        DispatchQueue.main.async { [weak self] in self?.isTellingOfScreenshot = false }
        let engine = chats.engine, address = address
        Task { try? await engine.tellOfScreenshot(in: address) }
    }

    /// Whoever wrote it, by name.
    public func name(of message: YapMeshMessage, _ other: String) -> String { message.authorName.isEmpty ? other : message.authorName }
}
