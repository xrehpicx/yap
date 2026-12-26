import Foundation
import YapCore
import YapMesh
import YapSearch
import YapSemantics

/// Makima on this iPhone: a chat among the others, answered from what Yap heard, wrote down and photographed.
///
/// What fits a question is found here, by who, when and what (`YapMakimaSearch`), and on a paired Mac. Who writes the
/// answer from those lines, and who when that one cannot, is `YapMakimaPriority`; without anybody the lines are the
/// answer. The chat is kept on this iPhone alone (`YapMakimaStore`), and Privacy Lock empties it.
@MainActor
final class YapMakimaService {
    let chat: YapMakimaChat
    private unowned let app: YapAppModel
    private let lock: YapYapperLock
    /// A command of hers goes to one Mac, once.
    private lazy var remote: YapRemoteMakimaClient = {
        let lock = lock
        return YapRemoteMakimaClient(api: parity, privacy: { YapMacParityPrivacy(isLocked: lock.isLocked) })
    }()
    private let parity = YapMacParityAPI(transport: YapPhoneSyncE2EETransport.standard, versions: .standard)
    /// The Mac that asked for a yes.
    private var asking: YapPairedMac?

    init(app: YapAppModel) {
        self.app = app
        let lock = app.yapperLock, gate = YapMeshGate { lock.isLocked }
        self.lock = lock
        // The app's own container: no extension can read it.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapLyla", isDirectory: true)
        chat = YapMakimaChat(
            store: YapMakimaStore(
                folder: YapMeshFolder(directory: folder), secrets: YapperKeychain(service: YapMakimaStore.keychainService), gate: gate),
            gate: gate)
        chat.means = YapMakimaMeans(
            known: { [weak self] in self?.known ?? [] }, gather: { [weak self] in await self?.gather($0) },
            writers: [
                .init(.mac, room: .computer, isReady: { [weak self] in self?.computer != nil }, by: { [weak self] in self?.computer }) { [weak self] in
                    await self?.askComputer($0, show: $1)
                },
                .init(.cloud, room: .cloud, isReady: { [weak self] in self?.mayAskApple(.cloud) == true }) { [weak self] in await self?.askApple(.cloud, $0, show: $1) },
                .init(.device, room: .device, isReady: { [weak self] in self?.mayAskApple(.device) == true }) { [weak self] in await self?.askApple(.device, $0, show: $1) },
            ],
            act: { [weak self] in await self?.act($0) }, confirm: { [weak self] in await self?.confirm($0) ?? .init("Nothing was done.") })
        chat.means?.priority = { YapMakimaPriority.saved() }
        chat.means?.mac = { [weak self] in self?.commanded?.macName }
        chat.means?.archive = { [weak self] in await self?.archive($0) ?? [] }
        chat.means?.journalEngine = { [weak self] in
            guard let self else { return nil }
            let lock = self.lock
            return YapJournalEngine(
                isLocked: { lock.isLocked || YapSharedStore.shared.loadPrivacyLockEnabled() },
                snapshot: { [weak self] in await self?.buildJournalSnapshot() }
            )
        }
        chat.setLocked(lock.isLocked)
    }

    func setLocked(_ locked: Bool) {
        chat.setLocked(locked)
        guard locked else { return }
        (asking, restsUntil) = (nil, [:])
        Task { [remote] in await remote.cancel() }
    }

    // MARK: - What there is

    /// Speakers and voices as they are called, and contacts.
    private var known: [String] {
        guard !lock.isLocked else { return [] }
        let ambientSpeakers: [String] = app.library.ambient.days.flatMap { $0.episodes.flatMap(\.speakers) }
        let entrySpeakers: [String] = app.library.entries.flatMap(\.speakers)
        let spoken = ambientSpeakers + entrySpeakers
        let people = app.people.contents.people.map(\.name) + app.yapper.snapshot.book.contacts.map(\.name)
        return Array(Set(spoken).union(people))
    }

    /// The days and the meetings as they are now. The library has them a pass after the app does: right after Yap
    /// is opened, or a Mac has sent its meetings, whatever it does not have yet is asked of the app itself, and never
    /// a list searched that is short of what there is: an empty one, or one with older meetings in it and not the
    /// one that has just come.
    private var record: (days: [YapAmbientDay], entries: [YapMeetingLibraryEntry]) {
        var days = app.library.ambient.days, entries = app.library.entries
        let fromMac = app.vibes.snapshot.meetings + app.sampleMacMeetings
        if YapMakimaSource.lacks(entries, sessions: app.meetings, vibes: fromMac) {
            entries = YapMakimaSource.whole(entries, with: YapMeetingLibrary.entries(
                sessions: app.meetings, vibes: fromMac, turns: app.turns, annotations: app.meetingAnnotations, recordingMeeting: app.activeMeeting?.id,
                privacyLockEnabled: lock.isLocked))
        }
        if days.isEmpty, !app.turns.isEmpty {
            days = YapAmbientTimeline.days(
                turns: app.turns, bookmarks: app.bookmarks, visualMoments: [], savedItems: [], sessions: app.meetings,
                recordingMeeting: app.activeMeeting?.id)
        }
        return (days, entries)
    }

    private func gather(_ question: YapMakimaQuestion) async -> (sources: [YapMakimaSource], meaning: [String: Double])? {
        // Not read before somebody wants them.
        if !lock.isLocked { app.notes.open() }
        let near = question.namesASubject ? await YapSemanticSearchModel.shared.lookUp(question.text) : []
        guard !lock.isLocked else { return nil }
        let (days, entries) = record, notes = app.notes.notes
        let photos = YapVisualCaptureService.shared.moments
        let sources = await Task.detached(priority: .userInitiated) { Self.sources(days, entries, notes, photos) }.value
        guard !lock.isLocked else { return nil }
        return (sources, Dictionary(near.map { ($0.passageID, $0.score) }, uniquingKeysWith: max))
    }

    /// Builds a fail-closed read-only `YapJournalSnapshot` for the shared `YapJournalEngine` tool layer on iOS.
    private func buildJournalSnapshot() async -> YapJournalSnapshot? {
        guard !lock.isLocked, !YapSharedStore.shared.loadPrivacyLockEnabled() else { return nil }
        app.notes.open()
        let (days, entries) = record
        let notes = app.notes.notes
        let photos = YapVisualCaptureService.shared.moments
        let peopleRecords = app.people.contents.people

        var meetings: [YapJournalMeeting] = []
        for entry in entries where !entry.isRecording && !entry.isAmbient {
            if entry.isLocked {
                meetings.append(YapJournalMeeting(
                    id: entry.id, title: entry.title, startedAt: entry.startedAt,
                    durationSeconds: entry.durationSeconds, isAmbient: false, isSealed: true))
                continue
            }
            let turns = entry.turns.map { t in
                YapJournalTurn(
                    id: t.id.uuidString, speaker: t.speaker, text: t.text,
                    at: t.timestamp, offsetSeconds: max(0, t.timestamp.timeIntervalSince(entry.startedAt)))
            }
            let decisions = entry.brief.decisions.map { item in item.speaker.map { "\($0): \(item.text)" } ?? item.text }
            let actions = entry.brief.actions.map { item in item.speaker.map { "\($0): \(item.text)" } ?? item.text }
            meetings.append(YapJournalMeeting(
                id: entry.id, title: entry.title, startedAt: entry.startedAt,
                durationSeconds: entry.durationSeconds, isAmbient: false, isSealed: false,
                speakers: entry.speakers, summary: entry.brief.summary ?? entry.vibes?.summary ?? "",
                decisions: decisions, actions: actions, notes: entry.notes, turns: turns))
        }
        for episode in days.lazy.flatMap(\.episodes) {
            let turns = episode.turns.map { t in
                YapJournalTurn(id: t.id.uuidString, speaker: t.speaker, text: t.text, at: t.timestamp, offsetSeconds: 0)
            }
            if let first = turns.first {
                meetings.append(YapJournalMeeting(
                    id: episode.id, title: episode.headline, startedAt: first.at,
                    durationSeconds: episode.durationSeconds,
                    isAmbient: true, isSealed: false, speakers: episode.speakers, turns: turns))
            }
        }
        let journalNotes = notes.filter { !$0.isBlank }.map { n in
            YapJournalNote(
                id: n.id.uuidString, title: n.title, text: n.text,
                updatedAt: Date(timeIntervalSince1970: Double(n.updatedAtMillis) / 1_000))
        }
        let journalPhotos = photos.filter { !$0.isLocked }.map { p in
            YapJournalPhoto(
                id: p.id.uuidString, sessionId: nil, kind: "photo",
                caption: p.caption ?? "", ocrText: p.ocrText ?? "",
                capturedAt: p.capturedAt, isLocked: false)
        }
        let journalPeople = peopleRecords.map { p in
            YapJournalPerson(id: p.id, name: p.name, role: "", notes: "", conversationCount: 0)
        }
        var journalChats: [YapJournalChatMessage] = []
        if !lock.isLocked, !YapSharedStore.shared.loadPrivacyLockEnabled(), !app.chats.isLocked {
            let engine = app.chats.engine
            if let convos = try? await engine.conversations() {
                for convo in convos where convo.peer != YapMakima.id {
                    guard !lock.isLocked, !YapSharedStore.shared.loadPrivacyLockEnabled() else { return nil }
                    let chatIDHex = convo.id.map { String(format: "%02x", $0) }.joined()
                    guard let msgs = try? await engine.messages(in: convo.address, limit: 60) else { continue }
                    for msg in msgs {
                        guard case .text(let body) = msg.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        let sender = msg.isMine ? "You" : (app.chats.contact(msg.author)?.name ?? convo.title)
                        let at = YapMeshClock.date(msg.time)
                        journalChats.append(YapJournalChatMessage(
                            id: msg.id.base64EncodedString(), chatId: chatIDHex, chatTitle: convo.title,
                            sender: sender, isMine: msg.isMine, text: body, at: at))
                    }
                }
            }
        }
        guard !lock.isLocked, !YapSharedStore.shared.loadPrivacyLockEnabled() else { return nil }
        return YapJournalSnapshot(
            meetings: meetings, notes: journalNotes, photos: journalPhotos,
            dictations: [], people: journalPeople, loops: [], chats: journalChats)
    }

    /// Only what may be read right now: nothing locked, and no meeting that is still going on.
    nonisolated static func sources(
        _ days: [YapAmbientDay], _ entries: [YapMeetingLibraryEntry], _ notes: [YapNote], _ photos: [YapVisualMoment]
    ) -> [YapMakimaSource] {
        var all: [YapMakimaSource] = []
        for episode in days.lazy.flatMap(\.episodes) {
            all += episode.turns.map {
                YapMakimaSource(kind: .ambient, session: episode.id, item: $0.id.uuidString, speaker: $0.speaker, text: $0.text, at: $0.timestamp)
            }
        }
        // Also one from a Mac that came without a word of what was said: it is there by its title at least.
        for entry in entries where !entry.isLocked && !entry.isRecording && !entry.isAmbient { all += YapMakimaSource.lines(of: entry) }
        all += notes.filter { !$0.isBlank }.map {
            YapMakimaSource(
                kind: .note, item: $0.id.uuidString, title: $0.title, text: $0.text,
                at: Date(timeIntervalSince1970: Double($0.updatedAtMillis) / 1_000))
        }
        for photo in photos where !photo.isLocked {
            let words = [photo.caption, photo.ocrText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". ")
            if !words.isEmpty { all.append(YapMakimaSource(kind: .visual, item: photo.id.uuidString, text: words, at: photo.capturedAt)) }
        }
        return all
    }

    // MARK: - What to ask

    /// The questions there is something to answer from, read from what is here now. None under Privacy Lock.
    func suggestions() async -> YapMakimaSuggestions { await chat.suggestions() }

    // MARK: - What a paired Mac has

    /// A Mac that could not say is left alone for a while: nobody waits for it with every question.
    private var restsUntil: [UUID: Date] = [:]

    /// The lines a paired Mac has for a question. None when it is out of reach, locked itself, or from before it could
    /// say: what is here is enough to answer from.
    private func archive(_ question: YapMakimaQuestion) async -> [YapMakimaSource] {
        guard !lock.isLocked, let mac = app.sync.computeRoute.macs.first(where: { $0.kind == .mac && !$0.token.isEmpty }),
              restsUntil[mac.id].map({ $0 < Date() }) ?? true, let body = try? JSONEncoder().encode(YapMakimaArchiveRequest(question)) else { return [] }
        let lock = lock
        do {
            let found = try await app.sync.remoteAPI.searchForMakima(body, on: mac, isPrivacyLocked: { lock.isLocked || YapSharedStore.shared.loadPrivacyLockEnabled() })
            guard !Task.isCancelled, !lock.isLocked, let answer = try? JSONDecoder().decode(YapMakimaArchiveAnswer.self, from: found) else { return [] }
            return answer.lines(from: mac.macName)
        } catch {
            // Privacy Lock says nothing about the Mac.
            let failure = error as? YapComputeFailure
            if !Task.isCancelled, failure != .privacyLocked { restsUntil[mac.id] = Date().addingTimeInterval(failure == .unsupported ? 900 : 45) }
            return []
        }
    }

    // MARK: - Who writes it

    /// The Mac or the server a question would go to now, by name.
    var computer: String? { lock.isLocked ? nil : app.sync.route(for: .makima).macs.first?.macName }

    /// Where the next answer is written, going by what is known now. Nil under the lock, and when nobody could.
    func next(_ priority: YapMakimaPriority) -> YapMakimaPlace? {
        guard !lock.isLocked else { return nil }
        return priority.order.lazy.compactMap { one in
            switch one {
            case .mac: return self.computer.map { YapMakimaPlace(.mac, name: $0) }
            case .cloud, .device: return self.obstacle(one) == nil ? YapMakimaPlace(one) : nil
            }
        }.first
    }

    /// Why one of them cannot be asked now, for Settings. Nil when it can.
    func obstacle(_ backend: YapMakimaBackend) -> String? {
        switch backend {
        case .cloud: return YapMakimaAppleEngine.obstacle(.cloud)
        case .device: return YapMakimaAppleEngine.obstacle(.device)
        case .mac:
            guard computer == nil else { return nil }
            let sync = app.sync
            if sync.pairedMacs.isEmpty, sync.computeServers.isEmpty { return "No Mac is paired." }
            return sync.computePreference.mode == .thisDeviceOnly ? "This iPhone Only is on, so your Mac isn’t asked." : "Your Mac has no language model yet."
        }
    }

    /// Somebody can write an answer. Without anybody the lines that fit are the answer.
    var hasWriter: Bool { next(.saved()) != nil }

    private func askComputer(_ toolbox: YapMakimaToolbox, show: @escaping YapMakimaChatModel.Show) async -> YapMakimaMeans.Written? {
        let sync = app.sync, route = sync.route(for: .makima), lock = lock
        guard route.usesMac, !lock.isLocked else { return nil }
        var by: String?
        let text = await YapMakimaChatModel.answer(toolbox, show: show) { messages, show in
            let answer = await sync.compute.chat(messages, maxTokens: YapMakimaPrompt.answerTokens, route: route, gate: {
                // The lock as it is saved, and as the app was told.
                lock.isLocked ? .closed : YapSharedStore.shared.loadComputeLockGate()
            }, onText: { await show($0) })
            by = answer?.by
            return answer?.text
        }
        return text.map { .init($0, by: by) }
    }

    /// Asked of what is saved, right before anything is given to a model.
    private func mayAskApple(_ model: YapMakimaAppleEngine.Model) -> Bool {
        !lock.isLocked && app.store.isPrivacyLockConfirmedOff() && YapMakimaAppleEngine.obstacle(model) == nil
    }

    private func askApple(
        _ model: YapMakimaAppleEngine.Model, _ toolbox: YapMakimaToolbox, show: @escaping YapMakimaChatModel.Show
    ) async -> YapMakimaMeans.Written? {
        guard mayAskApple(model) else { return nil }
        return await YapMakimaAppleEngine.answer(model, toolbox, show: show).map { .init($0) }
    }

    // MARK: - Something to do on a Mac

    /// The Mac a command goes to.
    private var commanded: YapPairedMac? {
        guard !lock.isLocked else { return nil }
        return app.sync.computeRoute.macs.first { $0.kind == .mac } ?? app.sync.pairedMacs.first { !$0.token.isEmpty }
    }

    private func act(_ command: String) async -> YapMakimaMeans.Deed? {
        guard !lock.isLocked else { return nil }
        guard let mac = commanded else { return .init("Pair a Mac and I can do that there. Settings › Mac Sync.") }
        let status = await parity.status(of: mac)
        // Called off while the Mac was looked for, also when the lock is off again by now.
        guard !Task.isCancelled, !lock.isLocked else { return nil }
        let state = await remote.send(command, to: mac, fleet: YapMacParityFleet(route: YapComputeRoute(macs: [mac]), statuses: [status]))
        return deed(state, on: mac)
    }

    private func confirm(_ isYes: Bool) async -> YapMakimaMeans.Deed {
        guard let mac = asking else { return .init("That is no longer waiting. Ask again.") }
        asking = nil
        guard isYes else {
            await remote.cancel()
            return .init("Okay, I left it.")
        }
        return deed(await remote.confirm(on: mac), on: mac)
    }

    private func deed(_ state: YapMakimaState, on mac: YapPairedMac) -> YapMakimaMeans.Deed {
        let said = state.message(macName: mac.macName, privacy: YapMacParityPrivacy(isLocked: lock.isLocked)) ?? "Nothing was done."
        if case .needsConfirmation = state {
            asking = mac
            return .init(said, asks: true, by: mac.macName)
        }
        asking = nil
        return .init(said, by: mac.macName)
    }

    // MARK: - Forgetting

    func forget(item id: UUID) { forget(items: [id]) }

    /// Notes and photos that were deleted, covered or locked.
    func forget(items ids: Set<UUID>) {
        let gone = Set(ids.map(\.uuidString))
        chat.forget { gone.contains($0.item) }
    }

    /// Something was deleted by hand. What she said from it goes with it.
    func forget(_ gone: YapSearchForgotten) {
        chat.forget { source in
            gone.isEverything ? source.kind == .ambient || source.kind == .meeting
                : gone.items.contains(source.item) || source.session.map(gone.sessions.contains) == true
        }
    }
}

// MARK: - Getting there

extension YapAppModel {
    /// "Ask Makima", from Ambient, Meetings or a search: her chat, with the question asked. Without one the field is
    /// there to be written in, with `draft` in it.
    func askMakima(_ question: String = "", draft: String = "") {
        guard !yapperLock.isLocked else { return }
        isShowingGlobalSearch = false
        isShowingCatchUpSheet = false
        chats.showMakima(asking: question.trimmingCharacters(in: .whitespacesAndNewlines), draft: draft)
    }

    /// To the very place a card of hers is from. False when it is not there any more.
    func open(_ source: YapMakimaSource) -> Bool {
        guard !yapperLock.isLocked else { return true }
        let id = UUID(uuidString: source.item)
        func jump(_ kind: YapSearchKind) {
            jumpToSearchHit(YapSearchHit(
                related: kind, sessionID: source.session, itemID: source.item, day: YapVibesDates.dayKey(for: source.at, calendar: .current),
                date: source.at, isFromMac: false, speaker: source.speaker, context: source.title, line: source.text))
        }
        switch source.kind {
        case .ambient:
            guard library.ambient.days.contains(where: { $0.episodes.contains { $0.turns.contains { $0.id == id } } }) else { return false }
            jump(.ambientTurn)
        case .meeting:
            guard let meeting = source.session, library.entry(meeting) != nil else { return false }
            // The page puts its playhead on the line, and plays from there when the audio was kept.
            tapeDestination = source
            showMeetingsTab(.meetings, route: .meeting(meeting))
        case .note:
            guard notes.notes.contains(where: { $0.id == id }) else { return false }
            jump(.note)
        case .visual:
            guard YapVisualCaptureService.shared.moments.contains(where: { $0.id == id && !$0.isLocked }) else { return false }
            jump(.visual)
        case .dictation, .person, .chat, .loop:
            jump(.ambientTurn)
        }
        return true
    }
}
