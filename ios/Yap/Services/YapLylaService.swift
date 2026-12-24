import Foundation
import YapCore
import YapMesh
import YapSearch
import YapSemantics
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Lyla on this iPhone: a chat among the others, answered from what Yap heard, wrote down and photographed.
///
/// What fits a question is found here, by who, when and what (`YapLylaSearch`). A paired Mac or server writes the
/// answer from those lines when one is in reach, and Apple's on-device model when none is; without either the
/// lines are the answer. The chat is kept on this iPhone alone (`YapLylaStore`), and Privacy Lock empties it.
@MainActor
final class YapLylaService {
    let chat: YapLylaChat
    private unowned let app: YapAppModel
    private let lock: YapYapperLock
    /// A command of hers goes to one Mac, once.
    private lazy var remote: YapRemoteLylaClient = {
        let lock = lock
        return YapRemoteLylaClient(api: parity, privacy: { YapMacParityPrivacy(isLocked: lock.isLocked) })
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
        chat = YapLylaChat(
            store: YapLylaStore(
                folder: YapMeshFolder(directory: folder), secrets: YapperKeychain(service: YapLylaStore.keychainService), gate: gate),
            gate: gate)
        chat.means = YapLylaMeans(
            known: { [weak self] in self?.known ?? [] }, gather: { [weak self] in await self?.gather($0) },
            writers: [
                .init(room: .computer, by: { [weak self] in self?.computer }) { [weak self] in await self?.askComputer($0) },
                .init(room: .device) { [weak self] in await self?.askThisPhone($0) },
            ],
            act: { [weak self] in await self?.act($0) }, confirm: { [weak self] in await self?.confirm($0) ?? .init("Nothing was done.") })
        chat.setLocked(lock.isLocked)
    }

    func setLocked(_ locked: Bool) {
        chat.setLocked(locked)
        guard locked else { return }
        asking = nil
        Task { [remote] in await remote.cancel() }
    }

    // MARK: - What there is

    /// Speakers and voices as they are called, and contacts.
    private var known: [String] {
        guard !lock.isLocked else { return [] }
        let spoken = app.library.ambient.days.lazy.flatMap(\.episodes).flatMap(\.speakers) + app.library.entries.lazy.flatMap(\.speakers)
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
        if YapLylaSource.lacks(entries, sessions: app.meetings, vibes: fromMac) {
            entries = YapLylaSource.whole(entries, with: YapMeetingLibrary.entries(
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

    private func gather(_ question: YapLylaQuestion) async -> (sources: [YapLylaSource], meaning: [String: Double])? {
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

    /// Only what may be read right now: nothing locked, and no meeting that is still going on.
    nonisolated static func sources(
        _ days: [YapAmbientDay], _ entries: [YapMeetingLibraryEntry], _ notes: [YapNote], _ photos: [YapVisualMoment]
    ) -> [YapLylaSource] {
        var all: [YapLylaSource] = []
        for episode in days.lazy.flatMap(\.episodes) {
            all += episode.turns.map {
                YapLylaSource(kind: .ambient, session: episode.id, item: $0.id.uuidString, speaker: $0.speaker, text: $0.text, at: $0.timestamp)
            }
        }
        // Also one from a Mac that came without a word of what was said: it is there by its title at least.
        for entry in entries where !entry.isLocked && !entry.isRecording && !entry.isAmbient { all += YapLylaSource.lines(of: entry) }
        all += notes.filter { !$0.isBlank }.map {
            YapLylaSource(
                kind: .note, item: $0.id.uuidString, title: $0.title, text: $0.text,
                at: Date(timeIntervalSince1970: Double($0.updatedAtMillis) / 1_000))
        }
        for photo in photos where !photo.isLocked {
            let words = [photo.caption, photo.ocrText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". ")
            if !words.isEmpty { all.append(YapLylaSource(kind: .visual, item: photo.id.uuidString, text: words, at: photo.capturedAt)) }
        }
        return all
    }

    // MARK: - What to ask

    /// The questions there is something to answer from, read from what is here now. None under Privacy Lock.
    func suggestions() async -> YapLylaSuggestions { await chat.suggestions() }

    // MARK: - Who writes it

    /// The Mac or the server a question would go to now, by name.
    var computer: String? { lock.isLocked ? nil : app.sync.route(for: .lyla).macs.first?.macName }

    /// Somebody can write an answer: a Mac or a server in reach, or Apple Intelligence on this iPhone. Without one the
    /// lines that fit are the answer.
    var hasWriter: Bool { app.sync.route(for: .lyla).usesMac || YapOnDeviceRewriter.availability.isAvailable }

    private func askComputer(_ prompt: YapLylaPrompt) async -> (draft: YapLylaDraft, by: String?)? {
        let sync = app.sync, route = sync.route(for: .lyla), lock = lock
        guard route.usesMac, !lock.isLocked else { return nil }
        guard let answer = await sync.compute.chat(prompt.messages, maxTokens: YapLylaPrompt.answerTokens, route: route, gate: {
            // The lock as it is saved, and as the app was told.
            lock.isLocked ? .closed : YapSharedStore.shared.loadComputeLockGate()
        }) else { return nil }
        return YapLylaDraft(json: answer.text).map { ($0, answer.by) }
    }

    private func askThisPhone(_ prompt: YapLylaPrompt) async -> (draft: YapLylaDraft, by: String?)? {
        guard YapOnDeviceRewriter.availability.isAvailable, !lock.isLocked, app.store.isPrivacyLockConfirmedOff() else { return nil }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await YapModelRace.first(within: 30) {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: prompt.instructions)
                guard let written = try? await session.respond(
                    to: prompt.text, generating: YapLylaWritten.self,
                    options: GenerationOptions(temperature: 0, maximumResponseTokens: YapLylaPrompt.answerTokens)
                ).content else { return nil }
                return YapLylaDraft(sentences: written.isAnswered ? written.sentences.map { .init(text: $0.text, lines: $0.lines) } : [])
            }.map { ($0, nil) }
        }
        #endif
        return nil
    }

    // MARK: - Something to do on a Mac

    private func act(_ command: String) async -> YapLylaMeans.Deed? {
        let route = app.sync.computeRoute, preferred = route.macs.first { $0.kind == .mac } ?? app.sync.pairedMacs.first { !$0.token.isEmpty }
        guard !lock.isLocked else { return nil }
        guard let mac = preferred else { return .init("Pair a Mac and I can do that there. Settings › Mac Sync.") }
        let status = await parity.status(of: mac)
        // Called off while the Mac was looked for, also when the lock is off again by now.
        guard !Task.isCancelled, !lock.isLocked else { return nil }
        let state = await remote.send(command, to: mac, fleet: YapMacParityFleet(route: YapComputeRoute(macs: [mac]), statuses: [status]))
        return deed(state, on: mac)
    }

    private func confirm(_ isYes: Bool) async -> YapLylaMeans.Deed {
        guard let mac = asking else { return .init("That is no longer waiting. Ask again.") }
        asking = nil
        guard isYes else {
            await remote.cancel()
            return .init("Okay, I left it.")
        }
        return deed(await remote.confirm(on: mac), on: mac)
    }

    private func deed(_ state: YapLylaState, on mac: YapPairedMac) -> YapLylaMeans.Deed {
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

#if canImport(FoundationModels)
@available(iOS 26.0, *)
@Generable(description: "The answer, each sentence with the lines it comes from")
private struct YapLylaWritten: Sendable {
    @Generable
    struct Sentence: Sendable {
        @Guide(description: "One short sentence")
        var text: String
        @Guide(description: "Names of the lines it comes from, such as T1", .maximumCount(3))
        var lines: [String]
    }

    /// Before the sentences, as it is written first. Asked only to leave them out, the model writes one to say
    /// that there is no answer, and names a line for it.
    @Guide(description: "Whether the lines say what the question asks for")
    var isAnswered: Bool
    @Guide(description: "The answer. Empty when there is none", .maximumCount(4))
    var sentences: [Sentence]
}
#endif

// MARK: - Getting there

extension YapAppModel {
    /// "Ask Lyla", from Ambient, Meetings or a search: her chat, with the question asked. Without one the field is
    /// there to be written in, with `draft` in it.
    func askLyla(_ question: String = "", draft: String = "") {
        guard !yapperLock.isLocked else { return }
        isShowingGlobalSearch = false
        isShowingCatchUpSheet = false
        chats.showLyla(asking: question.trimmingCharacters(in: .whitespacesAndNewlines), draft: draft)
    }

    /// To the very place a card of hers is from. False when it is not there any more.
    func open(_ source: YapLylaSource) -> Bool {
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
        }
        return true
    }
}
