import AppKit
import SwiftUI

// MARK: - Ambient Timeline (single unified day stream)

/// Invalidating on tab exit also rejects a late response to an earlier prompt
/// when the user has since requested the very same moment again.
struct AmbientUnlockRequest {
    let sessionID: String
    let id = UUID()
    let epoch = PlaybackHandoff.epoch

    /// Not once a meeting was picked up from another device since: the moment stays locked.
    func accepts(_ response: UUID, tab: AppStore.Tab) -> Bool {
        id == response && tab == .ambient && epoch == PlaybackHandoff.epoch
    }
}

/// One calm, chronological page for everything Ambient heard: spoken moments, room cues, formal
/// meeting markers and collapsed quiet stretches on a single rail. The centered header carries
/// the day, the live status and the day scrubber; `Saved` swaps the day for a cross-day shelf.
struct AmbientTimelineView: View {
    enum Filter: Equatable {
        case all
        case saved
    }

    @ObservedObject var store: AppStore
    @ObservedObject private var navigation: AppStore.AmbientNavigationModel
    /// Files dropped on this Mac, camera snaps and screen grabs.
    @ObservedObject private var attachmentsModel: LocalAttachmentsModel
    /// How long Ambient has been listening, for the deck's clock.
    @ObservedObject private var deckSession: AmbientDeckSessionClock
    @ObservedObject private var trace: AmbientTraceModel
    var isActiveTab: Bool = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var playback: AmbientPlayback
    private let vaultBackend: AmbientVaultKeyBackend
    @State private var activity = TabActivityState()
    @State private var docsReloadNonce = 0
    @State private var selectedDay: Date = Calendar.current.startOfDay(for: Date())
    @State private var expandedId: String?
    @State private var filter: Filter
    @State private var query: String
    @State private var searchOpen: Bool
    /// What was said, seen and saved on any day with the words looked for.
    @StateObject private var finder: YapAmbientSearchModel
    @FocusState private var searchFocused: Bool
    @State private var docs: [String: MeetingTranscriptDocument]
    @State private var missingDocs: Set<String> = []
    /// Session IDs verified off-main-thread to have playable audio on disk (`audio.m4a`/`.wav`/`mic/*.wav`).
    @State private var sessionsWithAudio: Set<String> = []
    /// Bumped on every transcript reload, so an open drawer recomputes what it derives from them.
    @State private var docsGeneration = 0
    @State private var savedItems: [AmbientSavedItem]
    @State private var quotesBySession: [String: [MeetingMoment]] = [:]
    @State private var playRequest: AmbientPlayRequest?
    @State private var confirmForget: AmbientTimelineMoment?
    /// The moment open in the focused conversation reader, which replaces the stream.
    @State private var focus: AmbientConversationFocus?
    /// The `store.pendingAmbientJump` already applied (by `init` for the first frame).
    @State private var consumedJumpId: UUID?
    /// At most ONE Secure Enclave–encrypted Ambient moment unlocked in memory for a single access.
    @State private var unlockedSession: UnlockedAmbientSession?
    @State private var unlockRequest: AmbientUnlockRequest?
    private var unlockingId: String? { unlockRequest?.sessionID }
    @State private var unlockErrorId: String?
    @State private var unlockErrorMessage: String?
    /// The synced photo open in the media viewer.
    @State private var lightboxPhoto: AmbientSyncedPhoto?
    /// Adaptive 3-stop palette extracted from the selected day's `512×512` cover art.
    @State private var activeDayCoverDayKey: String? = nil
    @State private var activeDayPalette: CoverColorPalette? = nil
    @State private var activeDayCoverImage: NSImage? = nil
    @State private var activeDayCoverPath: String? = nil
    @State private var activeDayCaptionLine: String = ""
    @State private var dayCoverManifest: AmbientDayCoverManifest? = nil
    @State private var dayCoverRevision = 0
    @State private var dayCoverGenerationToken = 0
    @State private var manualDayCoverTask: Task<Void, Never>? = nil
    @State private var sealingMomentIds: Set<String> = []
    @State private var isGeneratingDayCover = false
    @State private var showDayCoverPopover = false
    @State private var lastObservedSpeechEndedAt: Date = .distantPast
    /// The hardware look chosen in Settings: every open window follows a change at once.
    @AppStorage(HardwareDeckStyle.storageKey) private var deckStyleRaw = HardwareDeckStyle.default.rawValue
    /// The deck folded down to a rail by hand.
    @AppStorage("yap.hardwareDeck.folded") private var deckFolded = false
    /// The microphone's level, sampled only while its meters are on screen and Ambient is listening.
    /// Held, not observed: ten times a second only the meters redraw, never the page around them.
    @State private var levelFeed = DeckLevelFeed()
    /// The contact-sheet timeline, or the classic deck.
    @AppStorage(AmbientLayoutMode.storageKey) private var layoutRaw = AmbientLayoutMode.timeline.rawValue
    /// The timeline's rail of days folded away by hand.
    @AppStorage("yap.ambient.railFolded") private var railFolded = false
    /// The rail opened over the page, while the window is too narrow to keep it there.
    @State private var railShown = false
    /// What the timeline shows of the day. `filter` holds Saved, which spans every day.
    @State private var ledgerKind: AmbientLedgerKind = .all
    /// The picture or meeting open in the inspector (`AmbientLedgerCard.id`). A picture of an open
    /// moment is the one at the top of it.
    @State private var ledgerPick: String?
    @State private var timelineDropTargeted = false
    /// A row the deck's jog dial asked the stream to scroll to.
    @State private var deckScrollTarget: String?

    private static let timeWidth: CGFloat = 66
    /// The node column between the time and the content. The hairline and every marker are
    /// centred inside this one column, so they share an exact centre (`railCenterX`).
    private static let railColumnWidth: CGFloat = 20.5
    private static let railHairlineWidth: CGFloat = 0.5
    /// Markers are `n + 0.5` pt wide: with the half-point hairline that keeps an equal number
    /// of pixels on both sides of the rail (a 7 pt dot would sit 1 px left of it at 2x).
    private static let momentDotSize: CGFloat = 7.5
    private static let meetingBarWidth: CGFloat = 3.5
    private static let cueGlyphSize: CGFloat = 13.5
    /// Exact x of the rail's centre line, from the row's leading edge.
    static let railCenterX: CGFloat = timeWidth + railColumnWidth / 2
    /// Leading edge of the content column.
    private static let railX: CGFloat = timeWidth + railColumnWidth

    /// Tests bring a `playback` and a `finder` they can watch, and a `vaultBackend` that asks for no Touch ID.
    init(
        store: AppStore, isActiveTab: Bool = true, playback: AmbientPlayback? = nil,
        vaultBackend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared, finder: YapAmbientSearchModel? = nil
    ) {
        _playback = StateObject(wrappedValue: playback ?? AmbientPlayback())
        self.vaultBackend = vaultBackend
        _finder = StateObject(wrappedValue: finder ?? YapAmbientSearchModel(index: store.searchIndex))
        _store = ObservedObject(wrappedValue: store)
        _navigation = ObservedObject(wrappedValue: store.ambientNavigation)
        _attachmentsModel = ObservedObject(wrappedValue: store.attachments)
        _deckSession = ObservedObject(wrappedValue: store.ambientDeckSession)
        _trace = ObservedObject(wrappedValue: store.trace)
        self.isActiveTab = isActiveTab
        let state = TabActivityState()
        state.isActive = isActiveTab
        _activity = State(initialValue: state)
        let preview = store.ambientPreview
        _expandedId = State(initialValue: preview?.expandedId)
        _filter = State(initialValue: preview?.showsSaved == true ? .saved : .all)
        _docs = State(initialValue: preview?.docs ?? [:])
        _savedItems = State(initialValue: preview?.savedItems ?? [])
        _query = State(initialValue: preview?.searchQuery ?? "")
        _searchOpen = State(initialValue: preview?.searchQuery != nil)
        _ledgerKind = State(initialValue: preview?.ledgerKind ?? .all)
        _ledgerPick = State(initialValue: preview?.ledgerPick)
        // An Open Loop jump that switched tabs lands on its moment from the very first frame.
        if let jump = store.pendingAmbientJump,
           let rec = store.meetingSessions.first(where: { $0.id == jump.sessionId && $0.isAmbient && !$0.isEncrypted })
        {
            _selectedDay = State(initialValue: Calendar.current.startOfDay(for: AmbientTimelineStore.span(of: rec).lowerBound))
            _expandedId = State(initialValue: rec.id)
            _filter = State(initialValue: .all)
            _query = State(initialValue: "")
            _searchOpen = State(initialValue: false)
            _consumedJumpId = State(initialValue: rec.isEncrypted ? nil : jump.id)
            if jump.openFocusedView && !rec.isEncrypted {
                _focus = State(initialValue: AmbientConversationFocus(
                    sessionId: rec.id, timestampSeconds: jump.timestampSeconds, autoplay: jump.autoplay,
                    segmentId: jump.segmentId))
            }
        }
    }

    // MARK: Derived data

    private var calendar: Calendar { .current }
    private var snap: AmbientRecordingController.Snapshot { store.ambientSnapshot }
    private var player: MeetingAudioPlayer { playback.player }

    typealias DayGroup = (day: Date, items: [AmbientTimelineItem])
    private struct TimelinePage {
        var day = Date.distantPast
        var moments: [AmbientTimelineMoment] = []
        var days: [Date] = []
        var items: [AmbientTimelineItem] = []
        var search: [DayGroup] = []
        /// About what is searched for, without the words, and the line of each that is. Only
        /// for the gate's `relatedGeneration`: read them with `relatedGroups` and `relatedLines`.
        var related: [DayGroup] = []
        var relatedLines: [String: String] = [:]
        var relatedGeneration = -1

        mutating func dropRelated() {
            related = []
            relatedLines = [:]
            relatedGeneration = -1
        }
        var query = ""
        var stats = AmbientDayStats()
        var dayMoments: [AmbientTimelineMoment] = []
        var savedCount = 0
        var revision = ""
        /// Synced photos by the moment that holds them. Never those of a locked moment.
        var photos = AmbientPhotoIndex()
        /// What was attached on this Mac, by the moment that holds it. Never a locked moment's.
        var attachments = AmbientAttachmentIndex()
        /// Today's moments, newest first, whichever day is in view: what the deck reads.
        var todayMoments: [AmbientTimelineMoment] = []
        /// How much was kept each day, for the timeline's rail.
        var dayCounts: [Date: Int] = [:]
        /// Every picture and file that may be shown, oldest first.
        var visuals: [DeckVisual] = []
    }

    struct RowInfo {
        let speakers: [AmbientSpeakerInfo]
        let mood: MeetingEmotion?
        let glyphs: [(symbol: String, label: String)]
        let muted: String?
    }

    @State private var page = TimelinePage()
    @State private var loadedRevision: String?
    @State private var fallbackBrief: CoverArtBrief?
    @State private var rowInfo: [String: RowInfo] = [:]
    private var allMoments: [AmbientTimelineMoment] { page.moments }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { searchOpen && !trimmedQuery.isEmpty }
    /// Search asks the index, turn by turn. A preview has none, and until every day has been read once
    /// the moments themselves are looked through, as they always were.
    private var searchesIndex: Bool {
        (store.ambientPreview == nil || store.searchIndex !== YapGlobalSearchIndex.shared) && store.searchIndex.isComplete
    }

    private var findKey: String {
        guard isSearching else { return "" }
        return "\(trimmedQuery)|\(store.timelineRevision)|\(store.relatedGate.generation)|\(trace.snapshot.events.count)|\(finder.revision)"
    }

    private func find() async {
        guard isSearching, activity.isActive, searchesIndex else { return finder.clear() }
        let text = trimmedQuery
        // `redaction at the office`: what was said about it while there, and the words as they are.
        await finder.find(
            text, during: AmbientTraceCoalescer.search(text, in: trace.snapshot.events), calendar: calendar,
            generation: store.relatedGate.generation)
    }

    private func openHit(_ hit: YapSearchHit) {
        guard !store.searchIndex.readable([hit]).isEmpty else { return }
        if hit.kind != .visual, let m = hit.sessionID.flatMap(lookup), !m.record.isEncrypted {
            return openFocus(
                m, at: hit.kind == .sessionMeta ? nil : hit.offset, segmentId: hit.kind.isTurn ? hit.itemID : nil,
                autoplay: false)
        }
        store.jump(to: hit)
    }

    /// Photos from a paired iPhone: a preview's own, else what the store read from `SyncedMedia`.
    private var syncedPhotos: [AmbientSyncedPhoto] {
        store.ambientPreview?.syncedPhotos ?? store.ambientSyncedMedia
    }

    /// The photos shown inside `m`, oldest first. A moment that is sealed and not unlocked
    /// shows none: not in its strip, not in its count, not in its drawer.
    private func photos(in m: AmbientTimelineMoment) -> [AmbientSyncedPhoto] {
        if m.record.isEncrypted, unlockedSession?.sessionId != m.id { return [] }
        return page.photos.byMoment[m.id] ?? []
    }

    private func previewImage(for photo: AmbientSyncedPhoto) -> NSImage? {
        store.ambientPreview?.photoImages[photo.id]
    }

    /// What was attached on this Mac inside `m`, oldest first. A moment that is sealed and not
    /// unlocked shows none: not a name, not a thumbnail, not a count.
    private func attachments(in m: AmbientTimelineMoment) -> [AmbientLocalAttachment] {
        if m.record.isEncrypted, unlockedSession?.sessionId != m.id { return [] }
        return page.attachments.byMoment[m.id] ?? []
    }

    private var days: [Date] {
        guard showsActivity else { return page.days }
        return Set(page.days).union(trace.days(calendar: calendar)).sorted(by: >)
    }
    private var dayItems: [AmbientTimelineItem] { selectedDay == page.day ? page.items : [] }

    /// Saved entries across all days: each Saved moment and each saved quote counts once.
    private var savedCount: Int { page.savedCount }

    /// Search runs across every day, grouped by day, without quiet notes or meeting markers.
    private var searchGroups: [DayGroup] { page.search }
    /// Nothing from before the last time a session was sealed, forgotten, deleted or edited.
    private var showsRelated: Bool { page.relatedGeneration == store.relatedGate.generation }
    private var relatedGroups: [DayGroup] { showsRelated ? page.related : [] }
    private var relatedLines: [String: String] { showsRelated ? page.relatedLines : [:] }

    /// `photos` and `cues` hold only what may be shown: a locked moment's photos, open loops,
    /// cues and transcript preview are never searched while sealed.
    nonisolated static func search(_ q: String, moments: [AmbientTimelineMoment],
                                   cues: [AmbientTimelineCue], photos: AmbientPhotoIndex = AmbientPhotoIndex(),
                                   calendar: Calendar, unlockedSessionId: String? = nil,
                                   trace: [AmbientTraceEvent] = []) -> [DayGroup] {
        guard !q.isEmpty else { return [] }
        // `redaction at the office`: what was said about it while there. The words as they are
        // are looked for as well.
        let during = AmbientTraceCoalescer.search(q, in: trace)
        let lower = q.lowercased()
        let visibleCues = AmbientTimelineStore.visibleCues(cues, moments: moments, unlockedSessionId: unlockedSessionId)
        var items: [AmbientTimelineItem] = []
        for m in moments {
            if Task.isCancelled { return [] }
            if m.record.isEncrypted && m.id != unlockedSessionId { continue }
            let span = m.start.timeIntervalSince1970...max(m.start, m.end).timeIntervalSince1970
            if let during, during.spans.contains(where: { $0.overlaps(span) }),
               during.rest.isEmpty || during.rest.split(separator: " ").allSatisfy({
                   MeetingStore.searchMatch(query: String($0), in: m.record) != nil
               })
            {
                items.append(.moment(m))
                continue
            }
            if MeetingStore.searchMatch(query: q, in: m.record) != nil
                || m.openLoops.contains(where: { $0.text.lowercased().contains(lower) })
                || (photos.byMoment[m.id]?.contains(where: { $0.matches(lower) }) ?? false) {
                items.append(.moment(m))
            }
        }
        for c in visibleCues where c.title.lowercased().contains(lower) || c.detail.lowercased().contains(lower) {
            items.append(.cue(c))
        }
        for p in photos.standalone where p.matches(lower) {
            items.append(.photo(p))
        }
        let grouped = Dictionary(grouping: items) { calendar.startOfDay(for: $0.start) }
        return grouped.keys.sorted(by: >).map { day in
            (day, grouped[day]!.sorted { $0.start > $1.start })
        }
    }

    /// The moments `found` names, day by day. Never one that is sealed, unlocked or not.
    nonisolated static func relatedGroups(
        _ found: [MeetingSemanticSearch.Related], moments: [AmbientTimelineMoment], calendar: Calendar
    ) -> [DayGroup] {
        let ids = Set(found.map(\.record.id))
        let grouped = Dictionary(grouping: moments.filter { ids.contains($0.id) && !$0.record.isEncrypted }) {
            calendar.startOfDay(for: $0.start)
        }
        return grouped.keys.sorted(by: >).map { day in
            (day, grouped[day]!.sorted { $0.start > $1.start }.map { .moment($0) })
        }
    }

    private var savedGroups: [(day: Date, items: [AmbientSavedItem])] {
        let grouped = Dictionary(grouping: savedItems) { calendar.startOfDay(for: $0.start) }
        return grouped.keys.sorted(by: >).map { day in
            (day, grouped[day]!.sorted { $0.start > $1.start })
        }
    }

    /// Search renders every match (including open-loop-only hits), but only preloads
    /// the first 40 documents. An expanded result must always be loaded.
    nonisolated static func searchDocuments(_ matches: [AmbientTimelineMoment], expandedID: String?) -> [AmbientTimelineMoment] {
        var documents = Array(matches.prefix(40))
        if let expandedID, !documents.contains(where: { $0.id == expandedID }),
           let expanded = matches.first(where: { $0.id == expandedID }) {
            documents.append(expanded)
        }
        return documents
    }

    private var docsLoadKey: String {
        "\(selectedDay.timeIntervalSince1970)|\(store.timelineRevision)|\(store.meetingsRevision)|\(isSearching ? "\(store.relatedGate.generation) \(trimmedQuery)" : "")|\(filter == .saved)|\(docsReloadNonce)|\(attachmentsModel.revision)|\(isSearching ? trace.snapshot.events.count : 0)"
    }

    private func lookup(_ id: String) -> AmbientTimelineMoment? {
        guard let record = store.meetingSessions.first(where: { $0.id == id && $0.isAmbient }) else { return nil }
        if let existing = allMoments.first(where: { $0.id == id }), existing.record.isEncrypted == record.isEncrypted {
            return existing
        }
        return AmbientTimelineStore.moments(from: [record], loops: store.openLoops).first
    }

    private var expandedMoment: AmbientTimelineMoment? {
        expandedId.flatMap { id in allMoments.first { $0.id == id } }
    }

    private var focusedMoment: AmbientTimelineMoment? {
        guard let focus else { return nil }
        guard let m = lookup(focus.sessionId),
              !m.record.isEncrypted || unlockedSession?.sessionId == m.id else { return nil }
        return m
    }

    // MARK: Body

    private var rootContent: some View {
        Group {
            if let focus, let m = focusedMoment {
                conversation(m, focus: focus)
                    .id(focus.nonce)
                    .transition(.opacity)
            } else if layoutMode == .timeline {
                ledger
                    .transition(.opacity)
            } else {
                timelineWithDeck
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.clear)
        .background { TabVisibilityReader { active, _ in if active { shortcuts } } }
        .background {
            // The level is sampled only while this tab is in front, the window is on screen and
            // Ambient is listening: an idle or hidden deck asks for nothing.
            TabVisibilityReader { active, onScreen in
                Color.clear
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                    .onChange(of: "\(active)|\(onScreen)|\(snap.isActivelyListening)|\(focus == nil)", initial: true) { _, _ in
                        syncLevelFeed(visible: active && onScreen)
                    }
            }
        }
        .background {
            TabActivityObserver(
                onAppearActive: {
                    activity.isActive = true
                },
                onChange: { active in
                    activity.isActive = active
                    if active {
                        consumeJump()
                        consumeDayJump()
                        pushWindowBackdrop()
                        if isSearching { finder.returned() }
                        if activity.isDirty {
                            activity.isDirty = false
                            docsReloadNonce &+= 1
                        }
                    } else {
                        searchFocused = false
                        showDayCoverPopover = false
                        railShown = false
                        lightboxPhoto = nil
                        unlockRequest = nil
                        AttachmentQuickLook.shared.close()
                        player.stop()
                        trace.relock()
                        if unlockedSession != nil {
                            expandedId = nil
                            focus = nil
                            lockActiveUnlockedSession()
                        }
                    }
                }
            )
        }
        .task(id: findKey) { await find() }
        .onReceive(finder.left) { closeSearch() }
        .task(id: docsLoadKey) {
            if !showsRelated, page.relatedGeneration >= 0 { page.dropRelated() }
            if activity.isActive {
                activity.isDirty = false
                await loadDocs()
            } else {
                activity.isDirty = true
            }
        }
        .task(id: "\(focus?.sessionId ?? expandedId ?? "")|\(store.timelineRevision)|\(store.meetingsRevision)|\(docsReloadNonce)") {
            // Search caps previews at 40. An explicit selection always gets its own priority read.
            guard activity.isActive, store.ambientPreview == nil, let id = focus?.sessionId ?? expandedId,
                  docs[id] == nil, let m = lookup(id), !m.record.isEncrypted else { return }
            let doc = await PageLoading.run {
                MeetingStore.loadTranscript(in: URL(fileURLWithPath: m.record.directoryPath, isDirectory: true))
            }
            guard !Task.isCancelled, docs[id] == nil, lookup(id)?.record.isEncrypted == false else { return }
            if let doc { docs[id] = doc } else { missingDocs.insert(id) }
        }
    }

    private var observedRootContent: some View {
        rootContent
            .onChange(of: expandedId) { old, new in
            // A closed drawer has no pause button, so its audio never keeps playing unseen.
            if let old, old != new, player.sessionId == old { player.stop() }
            if old != new, player.activeClipId != nil || player.loadingClipId != nil {
                player.stopClip()
            }
            // Single-access auto-relock: collapsing or switching away from an unlocked moment
            // immediately wipes its decrypted transcript, audio buffer, and DEK from memory.
            if let unlocked = unlockedSession, new != unlocked.sessionId, focus?.sessionId != unlocked.sessionId {
                lockActiveUnlockedSession()
            }
        }
        .onChange(of: focus) { old, new in
            pushWindowBackdrop()
            if new != nil { player.stopClip() }
            if let unlocked = unlockedSession, old?.sessionId == unlocked.sessionId, new == nil,
               expandedId != unlocked.sessionId
            {
                lockActiveUnlockedSession()
            }
        }
        .onChange(of: selectedDay) { _, newDay in
            player.stopClip()
            let nextDayKey = LocalImageGenerator.dayKey(for: newDay, calendar: calendar)
            if store.ambientPreview?.coverImageURL == nil, activeDayCoverDayKey != nextDayKey {
                activeDayCoverDayKey = nil
                activeDayCoverImage = nil
                activeDayCoverPath = nil
                activeDayPalette = nil
                activeDayCaptionLine = ""
                fallbackBrief = nil
                dayCoverManifest = nil
                showDayCoverPopover = false
                pushWindowBackdrop()
            }
        }
        .onChange(of: filter) { _, _ in
            player.stopClip()
        }
        .onAppear {
            consumeJump()
            consumeDayJump()
        }
        .onChange(of: store.meetingsRevision) { _, _ in consumeJump() }
    }

    var body: some View {
        observedRootContent
        // A voice sample in a speaker popover never plays over the moment.
        .onReceive(NotificationCenter.default.publisher(for: .yapVoiceSampleWillPlay)) { _ in
            if player.isPlaying { player.togglePlayPause() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .yapHandoffWillOpen)) { _ in
            playRequest = nil
            unlockRequest = nil
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
            unlockRequest = nil
            trace.relock()
            if unlockedSession != nil {
                expandedId = nil
                focus = nil
                lockActiveUnlockedSession()
            }
        }
        .onChange(of: navigation.pendingAmbientJump) { _, _ in consumeJump() }
        .onChange(of: navigation.pendingDayJump) { _, _ in consumeDayJump() }
        .onDisappear {
            unlockRequest = nil
            levelFeed.stop()
            store.ambientCoverBackdrop = nil
            if store.ambientPreview == nil {
                docs = [:]
                rowInfo = [:]
                missingDocs = []
            }
            player.stop()
            trace.relock()
            if unlockedSession != nil {
                expandedId = nil
                focus = nil
                lockActiveUnlockedSession()
            }
        }
        .confirmationDialog(
            "Forget this moment?",
            isPresented: Binding(get: { confirmForget != nil }, set: { if !$0 { confirmForget = nil } }),
            presenting: confirmForget
        ) { moment in
            Button("Forget Permanently", role: .destructive) { forget(moment) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Deletes its audio, transcript, photos, open loops and room cues from this Mac. This can’t be undone.")
        }
        .mediaViewer(
            $lightboxPhoto, store: store, previews: store.ambientPreview?.photoImages ?? [:], unlocked: unlockedSession,
            selected: { selectedVisual })
        .onChange(of: store.ambientSyncedMedia) { _, photos in
            // A photo that was forgotten, or belongs to a moment locked again, closes if open.
            if let open = lightboxPhoto, store.ambientPreview == nil, !photos.contains(where: { $0.id == open.id }) {
                lightboxPhoto = nil
            }
        }
    }

    /// The focused conversation reader for one moment, in place of the stream.
    private func conversation(_ m: AmbientTimelineMoment, focus: AmbientConversationFocus) -> some View {
        AmbientConversationView(
            moment: m,
            doc: docs[m.id],
            isMissing: docs[m.id] == nil && missingDocs.contains(m.id),
            revision: docsGeneration,
            quotes: quotesBySession[m.id] ?? [],
            cues: AmbientTimelineStore.cues(inside: m, from: store.ambientCues),
            allCues: store.ambientCues,
            profiles: store.speakerProfiles,
            store: store,
            player: player,
            playhead: player.clock,
            focus: focus,
            previewPlayback: store.ambientPreview?.playback,
            unlockedSession: unlockedSession?.sessionId == m.id ? unlockedSession : nil,
            dayPalette: store.config.ambientAlbumArtEnabled ? store.ambientCoverBackdrop?.palette : nil,
            photos: photos(in: m),
            onOpenPhoto: { lightboxPhoto = $0 },
            attachments: attachments(in: m),
            attachmentPrivacy: attachmentsModel.privacy,
            onDeleteAttachment: { attachmentsModel.remove($0) },
            onBack: { closeFocus() },
            onForget: { confirmForget = m }
        )
        .task(id: store.config.ambientAlbumArtEnabled) {
            await showConversationCover(for: m, request: focus.nonce)
        }
    }

    private func openFocus(
        _ m: AmbientTimelineMoment, at transcriptTime: Double?, segmentId: String? = nil, autoplay: Bool = true
    ) {
        if m.record.isEncrypted, unlockedSession?.sessionId != m.id {
            unlockMoment(m, openFocusedAt: transcriptTime ?? 0)
            return
        }
        withAnimation(.easeOut(duration: 0.18)) {
            expandedId = m.id
            focus = AmbientConversationFocus(
                sessionId: m.id, timestampSeconds: transcriptTime, autoplay: autoplay, segmentId: segmentId)
        }
    }

    private func closeFocus() {
        withAnimation(.easeOut(duration: 0.18)) { focus = nil }
    }

    /// Applies an Open Loop (or other) jump: the moment's day, the full stream, the moment open,
    /// and the focused reader when asked for. Never routes through MEETINGS.
    private func consumeJump() {
        guard activity.isActive, let jump = store.pendingAmbientJump else { return }
        if jump.id == consumedJumpId {
            store.pendingAmbientJump = nil
            return
        }
        guard let m = lookup(jump.sessionId)
            ?? savedItems.first(where: { $0.id == jump.sessionId }).map(moment(for:))
        else { return }
        store.pendingAmbientJump = nil
        consumedJumpId = jump.id
        query = ""
        searchFocused = false
        searchOpen = false
        filter = .all
        ledgerKind = .all
        ledgerPick = nil
        selectedDay = calendar.startOfDay(for: m.start)
        if m.record.isEncrypted, unlockedSession?.sessionId != m.id {
            unlockMoment(
                m, openFocusedAt: jump.openFocusedView ? (jump.timestampSeconds ?? 0) : nil, autoplay: jump.autoplay)
        } else {
            expandedId = m.id
            focus = jump.openFocusedView
                ? AmbientConversationFocus(
                    sessionId: m.id, timestampSeconds: jump.timestampSeconds, autoplay: jump.autoplay,
                    segmentId: jump.segmentId)
                : nil
        }
    }

    /// Goes to a day, and to a picture on it, found with ⌘K. A picture that may not be shown is not
    /// among the ones here, and then it is only the day.
    private func consumeDayJump() {
        guard activity.isActive, let jump = navigation.pendingDayJump else { return }
        navigation.pendingDayJump = nil
        closeSearch()
        filter = .all
        ledgerKind = .all
        focus = nil
        selectedDay = calendar.startOfDay(for: jump.date)
        expandedId = jump.sessionID.flatMap(lookup).flatMap { $0.record.isEncrypted ? nil : $0.id }
        ledgerPick = jump.visualID
        if let photo = syncedPhotos.first(where: { DeckVisual.photo($0).id == jump.visualID }) { lightboxPhoto = photo }
    }

    private var timeline: some View {
        let items = dayItems
        let showsScrubber = filter == .all && !isSearching
        let dayAccent = activeDayPalette?.accentColor(for: scheme) ?? Palette.accent
        let daySecondaryAccent = activeDayPalette?.secondaryAccentColor(for: scheme)
        let nowTextColor = activeDayPalette?.playGlyphColor(for: scheme) ?? .white
        let dayMoments = page.day == selectedDay ? page.dayMoments : []

        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                keepingDayCover(items: items, dayMoments: dayMoments) {
                    VStack(alignment: .leading, spacing: 0) {
                        header(items: items, dayMoments: dayMoments)
                            .padding(.horizontal, 22)
                            .padding(.top, 10)
                            .padding(.bottom, showsScrubber ? 6 : 12)

                        if showsScrubber {
                            AmbientDayScrubber(
                                day: selectedDay,
                                items: items,
                                isLive: snap.isEnabled && calendar.isDateInToday(selectedDay),
                                scheme: scheme,
                                accentColor: dayAccent,
                                secondaryAccentColor: daySecondaryAccent,
                                nowPillTextColor: nowTextColor,
                                onSelectMoment: { id in
                                    if let m = allMoments.first(where: { $0.id == id }), m.record.isEncrypted, unlockedSession?.sessionId != id {
                                        unlockMoment(m)
                                    } else {
                                        withAnimation(.snappy(duration: 0.22)) { expandedId = id }
                                    }
                                    withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo("m-\(id)", anchor: .center) }
                                },
                                onSelectMeeting: { id in
                                    withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo("mtg-\(id)", anchor: .center) }
                                }
                            )
                            .frame(height: 40)
                            .padding(.horizontal, 22)
                            .padding(.bottom, 8)
                        }
                    }
                }

                AmbientHeaderHairline(
                    isFinalizing: snap.pendingSlicesCount > 0, scheme: scheme, animate: !reduceMotion)

                stream(items: items, proxy: proxy)
                    .overlay {
                        if timelineDropTargeted || deckPreview?.isDropTargeted == true {
                            DeckDropHighlight(label: "Drop to attach at \(AmbientFormat.time.string(from: deckPreview?.now ?? Date()))")
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                    }

                if deckStyle == .alabaster, !deckHidden {
                    AlabasterCaptureTray(
                        deck: DeckTheme.resolve(.alabaster, scheme: scheme), actions: deckActions,
                        dropTargeted: timelineDropTargeted, withheld: attachmentsModel.withheld)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .padding(.top, 4)
                }
            }
            // Files dropped anywhere on the timeline are attached at the time they land.
            .onDrop(of: AttachmentDrop.types, isTargeted: $timelineDropTargeted) { providers in
                AttachmentDrop.handle(providers) { urls in store.attachToLive(urls: urls) }
            }
            .onChange(of: deckScrollTarget) { _, target in
                guard let target else { return }
                deckScrollTarget = nil
                withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(target, anchor: .center) }
            }
            .animation(.easeOut(duration: 0.15), value: timelineDropTargeted)
        }
    }

    /// The day's cover follows the day whichever layout shows it: loaded, evolved while today goes
    /// on, and handed to the window as the faint wash behind it.
    private func keepingDayCover<Content: View>(
        items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment], @ViewBuilder content: () -> Content
    ) -> some View {
        let watchKey = dayCoverWatchKey(dayMoments: dayMoments)
        return content()
            .onChange(of: snap.isCapturing) { wasCapturing, isNowCapturing in
                if wasCapturing && !isNowCapturing {
                    lastObservedSpeechEndedAt = Date()
                }
            }
            .task(id: "\(watchKey)|\(page.day.timeIntervalSince1970)|\(docsReloadNonce)") {
                guard activity.isActive, page.day == selectedDay else {
                    if !activity.isActive { activity.isDirty = true }
                    return
                }
                await syncAndEvolveDayCover(items: items, dayMoments: dayMoments)
            }
            .task(id: "\(watchKey)|\(docsGeneration)|\(docsReloadNonce)") {
                guard activity.isActive, shouldShowDaySleeve(dayMoments: dayMoments) else { return }
                let safeMoments = Self.dayMomentsPermittedForCover(dayMoments, sealing: sealingMomentIds)
                guard !safeMoments.isEmpty,
                      !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) else {
                    fallbackBrief = nil
                    return
                }
                let day = selectedDay, calendar = calendar, info = rowInfo
                let fallback = await PageLoading.run {
                    CoverArtDirector.fallbackBrief(for: Self.dayArtInput(
                        selectedDay: day, calendar: calendar, rowInfo: info,
                        dayMoments: safeMoments, previousBrief: nil))
                }
                if !Task.isCancelled { fallbackBrief = fallback }
            }
            .onChange(of: filter) { _, _ in pushWindowBackdrop() }
            .onChange(of: isSearching) { _, _ in pushWindowBackdrop() }
            .onChange(of: store.config.ambientAlbumArtEnabled) { _, _ in pushWindowBackdrop() }
            .onAppear { pushWindowBackdrop() }
    }

    // MARK: Timeline layout (ledger with a contact sheet)

    /// An off-screen render says which layout it draws; the app keeps the user's.
    private var layoutMode: AmbientLayoutMode {
        store.ambientPreview?.layout ?? AmbientLayoutMode.resolve(layoutRaw)
    }

    private var layoutBinding: Binding<AmbientLayoutMode> {
        Binding(get: { layoutMode }, set: { layoutRaw = $0.rawValue })
    }

    /// Sealed, and not the one unlocked right now: nothing of what was said or seen in it is shown.
    private func isLocked(_ m: AmbientTimelineMoment) -> Bool {
        m.record.isEncrypted && unlockedSession?.sessionId != m.id
    }

    /// The pictures and files of a moment, oldest first. None of a locked one.
    private func visuals(in m: AmbientTimelineMoment) -> [DeckVisual] {
        DeckVisual.merged(photos: photos(in: m), attachments: attachments(in: m))
    }

    private var shownKind: AmbientLedgerKind { filter == .saved ? .saved : ledgerKind }

    private var ledger: some View {
        let items = dayItems
        let dayMoments = page.day == selectedDay ? page.dayMoments : []
        return ScrollViewReader { proxy in
            AmbientLedgerTimelineView(railFolded: railFolded && store.ambientPreview == nil) {
                ledgerRail
            } canvas: { metrics in
                VStack(alignment: .leading, spacing: 0) {
                    keepingDayCover(items: items, dayMoments: dayMoments) {
                        VStack(alignment: .leading, spacing: 8) {
                            ledgerHeader(items: items, dayMoments: dayMoments, metrics: metrics)
                            if filter == .all, !isSearching {
                                ledgerScrubber(items: items, dayMoments: dayMoments, proxy: proxy)
                            }
                        }
                        .padding(.horizontal, metrics.margin)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                    }
                    AmbientHeaderHairline(isFinalizing: snap.pendingSlicesCount > 0, scheme: scheme, animate: !reduceMotion)
                    if shownKind == .all, !isSearching, page.day == selectedDay {
                        dayChord(items: items, metrics: metrics)
                    }
                    ledgerSheet(items: items, metrics: metrics)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .overlay {
                            if ledgerDropTargeted {
                                DeckDropHighlight(label: "Drop to attach at \(AmbientFormat.time.string(from: deckPreview?.now ?? Date()))")
                                    .padding(10)
                            }
                        }
                }
            } inspector: {
                ledgerInspector
            }
            .onChange(of: deckScrollTarget) { _, target in
                guard let target else { return }
                deckScrollTarget = nil
                scrollLedger(to: target, items: items, proxy: proxy)
            }
        }
        // Files dropped anywhere on the page are attached at the time they land.
        .onDrop(of: AttachmentDrop.types, isTargeted: $timelineDropTargeted) { providers in
            AttachmentDrop.handle(providers) { urls in store.attachToLive(urls: urls) }
        }
        .animation(.easeOut(duration: 0.15), value: timelineDropTargeted)
        .overlay(alignment: .bottomTrailing) { MeetingAttachmentNotice(attachments: attachmentsModel) }
    }

    /// The colours and the rhythm of the day, and the way to its Day Sheet.
    @ViewBuilder
    private func dayChord(items: [AmbientTimelineItem], metrics: AmbientLedgerMetrics) -> some View {
        let source = DayCardSource(
            day: selectedDay, items: items, photos: page.photos.byMoment, attachments: page.attachments.byMoment,
            quotes: quotesBySession, docs: docs, sealing: sealingMomentIds)
        if !source.isEmpty {
            let previews = cardPreviews
            DayChordLine(
                source: source, previews: previews, isLocked: snap.isPrivacyMuted || attachmentsModel.privacy.ambientVaultLocked
            ) { DayCardDesk.shared.open(.day(source), previews: previews, store: store) }
                .padding(.horizontal, metrics.margin)
                .padding(.top, 10)
        }
    }

    /// A preview's own pictures, so that an off-screen render never reads a file.
    private var cardPreviews: [String: YapCardImage] {
        guard let preview = store.ambientPreview else { return [:] }
        return preview.photoImages.merging(attachmentsModel.previewImages) { first, _ in first }
            .compactMapValues { $0.cgImage(forProposedRect: nil, context: nil, hints: nil).map(YapCardImage.init(image:)) }
    }

    private var ledgerDropTargeted: Bool { timelineDropTargeted || deckPreview?.isDropTargeted == true }

    private var ledgerRail: some View {
        let stats = page.day == selectedDay ? page.stats : AmbientDayStats()
        let deck = deckContent
        let synced = store.phoneSync.snapshot.devices.compactMap(\.lastSyncedAt).max().map(Date.init(timeIntervalSince1970:))
        let seen = [deck.phoneTimes.max(), store.ambientPreview == nil ? synced : nil].compactMap { $0 }.max()
        return AmbientLedgerRail(
            content: AmbientLedgerRailContent(
                selectedDay: selectedDay, days: days, counts: page.dayCounts, kind: shownKind,
                kindCounts: [
                    .all: AmbientLedgerDays.total(stats), .visuals: stats.photos + stats.attachments,
                    .meetings: stats.meetings, .activity: traceCount, .saved: savedCount,
                ],
                deck: deck, phoneLastSeen: seen, listeners: store.nearbyAmbientListeners,
                mutedPeers: effectiveMutedPeerSummaries, showsActivity: showsActivity),
            feed: levelFeed,
            onSelectDay: { day in
                railShown = false
                showLedger(shownKind == .saved ? .all : ledgerKind)
                closeSearch()
                if day != selectedDay {
                    ledgerPick = nil
                    stepDay(to: day)
                }
            },
            onSelectKind: { kind in
                railShown = false
                closeSearch()
                showLedger(kind)
            },
            onMute: { store.requestMuteSelfFromAmbient(peerIds: [$0.peerId], scope: $1) },
            onUnmute: { store.onUnmuteSelfFromAmbient?($0.peerId) },
            onErase: { store.onEraseLastAmbientMinutes?($0.peerId, 5) })
    }

    private func showLedger(_ kind: AmbientLedgerKind) {
        guard kind != shownKind else { return }
        ledgerPick = nil
        setFilter(kind == .saved ? .saved : .all)
        if kind != .saved { ledgerKind = kind }
    }

    private func ledgerHeader(
        items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment], metrics: AmbientLedgerMetrics
    ) -> some View {
        let saved = filter == .saved
        let stats = page.day == selectedDay ? page.stats : AmbientDayStats()
        let relative = calendar.isDateInToday(selectedDay) || calendar.isDateInYesterday(selectedDay)
        let monthDay = AmbientFormat.monthDay.string(from: selectedDay)
        let sameYear = calendar.isDate(selectedDay, equalTo: Date(), toGranularity: .year)
        let title = relative ? dayKicker(selectedDay) : AmbientFormat.weekday.string(from: selectedDay)
        let date = relative
            ? AmbientFormat.shortDay.string(from: selectedDay)
            : sameYear ? monthDay : "\(monthDay), \(AmbientFormat.year.string(from: selectedDay))"
        var summaries: [String]
        if isSearching {
            let found = finder.shown(at: store.relatedGate.generation)?.total ?? searchGroups.reduce(0) { $0 + $1.items.count }
            let related = relatedGroups.reduce(0) { $0 + $1.items.count }
            summaries = [(found == 1 ? "1 result" : "\(found) results") + (related == 0 ? "" : ", \(related) related")]
        } else if saved {
            summaries = [savedStatsLine]
        } else {
            summaries = [3, 2, 1].map { AmbientLedgerDays.summary(stats, parts: $0) }
        }
        var actions = AmbientLedgerHeaderActions()
        actions.toggleRail = {
            if metrics.railForcedAway { railShown.toggle() } else {
                withAnimation(.easeOut(duration: 0.18)) { railFolded.toggle() }
            }
        }
        if !saved, !isSearching {
            actions.earlierDay = previousDay.map { day in { stepLedgerDay(to: day) } }
            actions.laterDay = nextDay.map { day in { stepLedgerDay(to: day) } }
        }
        actions.openSearch = { openSearch() }
        actions.catchUp = { QuickRecapController.open($0, through: store.onToggleQuickRecap) }
        actions.forget = { store.onForgetAmbient?($0) }
        let showsSleeve = shouldShowDaySleeve(dayMoments: dayMoments) && metrics.canvasWidth >= 420
        return AmbientLedgerHeader(
            title: saved ? "Saved" : title, date: saved ? "" : date,
            shortTitle: saved ? "Saved" : relative ? title : monthDay, summaries: summaries,
            railVisible: metrics.showsRail, showsDayArrows: !metrics.showsRail && !saved, isSearching: searchOpen,
            actions: actions, mode: layoutBinding
        ) {
            if showsSleeve { daySleeve(items: items, dayMoments: dayMoments, size: 30, radius: 6) }
        } search: {
            searchField(maxWidth: 360)
        }
        .popover(isPresented: $railShown, arrowEdge: .bottom) {
            ledgerRail.frame(width: 214, height: 500)
        }
    }

    private func stepLedgerDay(to day: Date) {
        ledgerPick = nil
        stepDay(to: day)
    }

    private func ledgerScrubber(
        items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment], proxy: ScrollViewProxy
    ) -> some View {
        let standalone = items.compactMap { item -> DeckVisual? in
            switch item {
            case .photo(let photo): return .photo(photo)
            case .attachment(let attachment): return .attachment(attachment)
            default: return nil
            }
        }
        // A locked moment is a span on the rail and nothing more: no mark for what was promised in it.
        let marked = items.map { item -> AmbientTimelineItem in
            guard case .moment(let m) = item, isLocked(m) else { return item }
            return .moment(AmbientTimelineMoment(record: m.record, start: m.start, end: m.end, openLoops: []))
        }
        var owners: [String: AmbientTimelineMoment] = [:]
        for m in dayMoments { for visual in visuals(in: m) { owners[visual.id] = m } }
        return AmbientDayScrubber(
            day: selectedDay, items: marked, isLive: snap.isEnabled && calendar.isDateInToday(selectedDay), scheme: scheme,
            pins: (standalone + dayMoments.flatMap(visuals(in:))).sorted { $0.capturedAt < $1.capturedAt },
            onSelectPin: { visual in
                let owner = owners[visual.id]
                openLedger(.visual(visual, owner: owner?.id), toggles: false)
                scrollLedger(to: ledgerKind == .visuals ? visual.id : owner.map { "m-\($0.id)" } ?? visual.id, items: items, proxy: proxy)
            },
            onSelectMoment: { id in
                guard let m = dayMoments.first(where: { $0.id == id }) else { return }
                openLedger(.moment(m), toggles: false)
                scrollLedger(to: "m-\(id)", items: items, proxy: proxy)
            },
            onSelectMeeting: { id in
                guard let record = store.meetingSessions.first(where: { $0.id == id }) else { return }
                openLedger(.meeting(record), toggles: false)
                scrollLedger(to: "mtg-\(id)", items: items, proxy: proxy)
            })
        .frame(height: 40)
    }

    /// The sheet is lazy, so its section is brought in first and then the card inside it.
    private func scrollLedger(to card: String, items: [AmbientTimelineItem], proxy: ScrollViewProxy) {
        if let section = ledgerSections(items).first(where: { $0.cards.contains { $0.id == card } }) {
            proxy.scrollTo(section.id, anchor: .top)
        }
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(card, anchor: .center) }
        }
    }

    private func ledgerSections(_ items: [AmbientTimelineItem], kind: AmbientLedgerKind? = nil) -> [AmbientLedgerSection] {
        // A knock heard during a conversation is in its transcript, not on a card of its own.
        let folded = Set(items.compactMap { item -> String? in
            guard case .cue(let cue) = item, AmbientCueClip.matchingMoment(for: cue, in: page.moments) != nil else { return nil }
            return cue.id
        })
        let quiet = items.compactMap { item -> AmbientQuietGap? in
            if case .quiet(let gap) = item { return gap }
            return nil
        }
        let kind = kind ?? ledgerKind
        return AmbientLedgerSections.sections(
            AmbientLedgerSections.cards(items: items, kind: kind, foldedCues: folded, trace: traceHours) { visuals(in: $0) },
            quiet: kind == .all ? quiet : [], calendar: calendar)
    }

    @ViewBuilder
    private func ledgerSheet(items: [AmbientTimelineItem], metrics: AmbientLedgerMetrics) -> some View {
        if isSearching, searchesIndex {
            foundSheet(margin: metrics.margin) {
                AmbientLedgerSheet(sections: relatedSections, cardHeight: metrics.cardHeight, context: ledgerContext)
                    .padding(.top, 12)
            }
        } else if page.day != selectedDay || (isSearching && page.query != trimmedQuery) {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let sections = isSearching ? searchSections : filter == .saved ? savedSections : ledgerSections(items)
            if shownKind == .activity, !isSearching {
                traceSheet(metrics: metrics)
            } else if sections.isEmpty {
                emptyNote(ledgerEmptyText)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        AmbientLedgerSheet(sections: sections, cardHeight: metrics.cardHeight, context: ledgerContext)
                    }
                    .padding(.horizontal, metrics.margin)
                    .padding(.top, 12)
                }
            }
        }
    }

    /// Every turn, picture and saved line with the words, day by day, and under them the moments that are
    /// about the same thing.
    @ViewBuilder
    private func foundSheet<Related: View>(margin: CGFloat, @ViewBuilder related: () -> Related) -> some View {
        let days = finder.shown(at: store.relatedGate.generation)?.days ?? []
        let hasRelated = !relatedGroups.isEmpty
        if days.isEmpty, !hasRelated {
            // Before the first answer there is nothing to say yet.
            if finder.found?.query == trimmedQuery { emptyNote("No moments match “\(trimmedQuery)”.") } else { Color.clear }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(days) { day in
                        Text(dayHeadingText(day.day))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.top, 14)
                            .padding(.bottom, 3)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(day.hits) { hit in
                            YapSearchHitRow(hit: hit, showsDay: false) { openHit(hit) }
                        }
                    }
                    if hasRelated { related() }
                }
                .padding(.horizontal, margin)
                .padding(.bottom, 12)
            }
        }
    }

    private var searchSections: [AmbientLedgerSection] {
        searchGroups.map { group in
            AmbientLedgerSection(
                id: "day-\(Int(group.day.timeIntervalSince1970))", label: dayHeadingText(group.day),
                cards: AmbientLedgerSections.cards(items: group.items, kind: .all) { visuals(in: $0) }.reversed())
        } + relatedSections
    }

    private var relatedSections: [AmbientLedgerSection] {
        relatedGroups.map { group in
            AmbientLedgerSection(
                id: "related-\(Int(group.day.timeIntervalSince1970))", label: "Related · \(dayHeadingText(group.day))",
                cards: AmbientLedgerSections.cards(items: group.items, kind: .all) { visuals(in: $0) }.reversed())
        }
    }

    /// Every saved moment with its saved lines after it, day by day.
    private var savedSections: [AmbientLedgerSection] {
        savedGroups.map { group in
            AmbientLedgerSection(
                id: "day-\(Int(group.day.timeIntervalSince1970))", label: dayHeadingText(group.day),
                cards: group.items.flatMap { item -> [AmbientLedgerCard] in
                    let m = moment(for: item)
                    return [.moment(m)] + (isLocked(m) ? [] : item.moments.map { .quote($0, in: m) })
                })
        }
    }

    private var ledgerEmptyText: String {
        if isSearching { return "No moments match “\(trimmedQuery)”." }
        switch shownKind {
        case .saved:
            return savedCount > 0
                ? "Loading saved moments…"
                : "Nothing saved yet.\nSave a moment, or bookmark a line inside one, and it stays here with its audio."
        case .visuals: return "No pictures or files this day.\nSnap one, grab a region, or drop a file here."
        case .meetings: return "No meetings this day."
        case .activity:
            return store.config.traceEnabled
                ? "No activity this day." : "Trace is off.\nTurn it on in Settings → Ambient to see what you were working on."
        case .all:
            guard calendar.isDateInToday(selectedDay) else { return "Nothing heard this day." }
            return snap.isEnabled
                ? "Nothing heard yet today. Moments appear here once someone speaks."
                : "Nothing heard today. Turn Ambient on to keep a private timeline."
        }
    }

    private var ledgerPictures: AmbientLedgerPictures {
        AmbientLedgerPictures(
            photos: store.ambientPreview?.photoImages ?? [:], attachments: attachmentsModel.previewImages,
            privacy: attachmentsModel.privacy)
    }

    private var ledgerContext: AmbientLedgerSheetContext {
        AmbientLedgerSheetContext(
            pictures: ledgerPictures,
            openCard: expandedMoment.flatMap { isLocked($0) ? nil : "m-\($0.id)" } ?? ledgerPick,
            openVisual: ledgerPick, unlockingId: unlockingId,
            unlockError: unlockErrorId.map { ($0, unlockErrorMessage ?? "Touch ID unlock failed") },
            face: { face(of: $0) }, visuals: { visuals(in: $0) },
            opensCue: { AmbientCueClip.matchingMoment(for: $0, in: page.moments) != nil }, trace: { traceContext($0) },
            open: { openLedger($0) },
            delete: { attachmentsModel.remove($0) })
    }

    private func momentTitle(_ m: AmbientTimelineMoment) -> String {
        docs[m.id].map { $0.title.hasPrefix("Ambient — ") || $0.title.isEmpty ? "Conversation" : $0.title }
            ?? displayTitle(m.record)
    }

    private func momentPeople(_ m: AmbientTimelineMoment) -> String {
        let speakers = rowInfo[m.id]?.speakers ?? []
        if docs[m.id] != nil, !speakers.isEmpty { return AmbientLedgerPeople.line(speakers.map(\.name)) }
        return AmbientLedgerPeople.line(m.record.speakerNames.filter { !VibeAnalytics.isUnlabeledSpeakerName($0) })
    }

    private func face(of m: AmbientTimelineMoment) -> AmbientLedgerMomentFace {
        guard !isLocked(m) else { return .locked(m) }
        let quotes = quotesBySession[m.id] ?? []
        return AmbientLedgerMomentFace(
            time: AmbientFormat.time.string(from: m.start), duration: AmbientFormat.duration(m.durationSeconds),
            isLive: snap.activeEpisodeId == m.id && snap.isActivelyListening, isSaved: m.record.isPinned,
            title: momentTitle(m), snippet: previewText(m, doc: docs[m.id], quotes: quotes), people: momentPeople(m),
            quotes: max(quotes.count, m.record.momentCount), openLoops: m.openLoops.count, mood: rowInfo[m.id]?.mood)
    }

    /// Opens a card in the inspector. The sheet stays where it is. Opening what is already open
    /// closes it, unless it was asked for from the scrubber (`toggles` is false).
    private func openLedger(_ card: AmbientLedgerCard, toggles: Bool = true) {
        switch card {
        case .moment(let m):
            if isLocked(m) {
                ledgerPick = nil
                unlockMoment(m)
            } else if expandedId == m.id, ledgerPick == nil, toggles {
                expandedId = nil
            } else {
                ledgerPick = nil
                expandedId = m.id
            }
        case .visual(let visual, let owner):
            let isOpen = ledgerPick == visual.id
            if let owner {
                guard let m = lookup(owner), !isLocked(m) else { return }
                expandedId = owner
            } else {
                expandedId = nil
            }
            ledgerPick = isOpen && toggles ? nil : visual.id
        case .meeting:
            expandedId = nil
            ledgerPick = ledgerPick == card.id && toggles ? nil : card.id
        case .quote(let quote, let m):
            guard !isLocked(m) else { return unlockMoment(m) }
            ledgerPick = nil
            playRequest = AmbientPlayRequest(
                sessionId: m.id, transcriptTime: quote.timestampSeconds, segmentId: quote.segmentId)
            expandedId = m.id
        case .cue(let cue):
            if let m = AmbientCueClip.matchingMoment(for: cue, in: page.moments) { openCueConversation(cue, in: m) }
        case .trace: showLedger(.activity)
        }
    }

    // MARK: Ambient Trace

    /// The pill is there while Trace is on, and after that for as long as there is something in it.
    private var showsActivity: Bool {
        store.config.traceEnabled || !trace.snapshot.events.isEmpty || !trace.snapshot.locked.isEmpty
    }

    private var traceCount: Int {
        trace.events(on: selectedDay).lazy.filter { $0.kind != .place }.count + trace.lockedCount(on: selectedDay)
    }

    private var traceHours: [AmbientTraceHour] {
        guard store.config.traceShowInAll, store.config.traceEnabled else { return [] }
        return AmbientTraceLedger.hours(trace.events(on: selectedDay), calendar: calendar)
    }

    @ViewBuilder
    private func traceSheet(metrics: AmbientLedgerMetrics) -> some View {
        let sections = AmbientTraceCoalescer.sections(trace.events(on: selectedDay))
        let locked = trace.lockedCount(on: selectedDay)
        if sections.isEmpty, locked == 0 {
            emptyNote(ledgerEmptyText)
        } else {
            ScrollView {
                AmbientTraceList(
                    sections: sections, lockedCount: locked, isUnlocking: trace.isUnlocking, message: trace.message,
                    openID: pickedTrace?.id,
                    onOpen: { event in
                        expandedId = nil
                        ledgerPick = ledgerPick == "t-\(event.id)" ? nil : "t-\(event.id)"
                    },
                    onUnlock: { trace.unlock(selectedDay) })
                    .padding(.horizontal, metrics.margin)
                    .padding(.top, 12)
            }
        }
    }

    private var pickedTrace: AmbientTraceEvent? {
        guard shownKind == .activity, let ledgerPick, ledgerPick.hasPrefix("t-") else { return nil }
        return trace.snapshot.events.first { "t-\($0.id)" == ledgerPick }
    }

    /// Nothing for a moment that is locked: where it was is part of it.
    private func traceContext(_ card: AmbientLedgerCard) -> String? {
        guard !trace.snapshot.events.isEmpty else { return nil }
        switch card {
        case .moment(let m): return isLocked(m) ? nil : trace.context(from: m.start, to: m.end)
        case .meeting(let record):
            let span = AmbientTimelineStore.meetingSpan(of: record)
            return trace.context(from: span.lowerBound, to: span.upperBound)
        case .visual(let visual, _): return trace.context(from: visual.capturedAt, to: visual.capturedAt)
        case .cue, .quote, .trace: return nil
        }
    }

    private func traceDetail(_ event: AmbientTraceEvent) -> some View {
        let start = Date(timeIntervalSince1970: event.start), end = Date(timeIntervalSince1970: event.end ?? event.start)
        let place = AmbientTraceCoalescer.stays(trace.events(on: selectedDay)).last {
            $0.start <= event.start && ($0.end ?? .infinity) >= event.start && $0.precision != .desk
        }
        let said = page.moments.filter { $0.start <= end && $0.end >= start && !isLocked($0) }.prefix(4)
        return AmbientTraceDetail(
            event: event, place: place?.label,
            moments: said.map { ($0.id, momentTitle($0), AmbientFormat.time.string(from: $0.start)) },
            onOpenMoment: { id in
                showLedger(.all)
                expandedId = id
            },
            model: trace, onClose: { closeLedgerDetail() })
    }

    private func closeLedgerDetail() {
        expandedId = nil
        ledgerPick = nil
    }

    private func quickLook(_ visual: DeckVisual) {
        switch visual {
        case .photo(let photo): lightboxPhoto = photo
        case .attachment(let attachment): AmbientAttachmentActions.quickLook(attachment, privacy: attachmentsModel.privacy)
        }
    }

    /// The live controls, and under them whatever is open.
    private var ledgerInspector: some View {
        let content = deckContent
        return VStack(spacing: 0) {
            AmbientLedgerLiveCard(
                content: content, actions: deckActions, note: ledgerNote(content), error: snap.lastFinalizeError, feed: levelFeed)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            ScrollViewReader { proxy in
                ScrollView {
                    ledgerDetail(content: content, proxy: proxy)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .id("ledger-detail")
                }
                // A picture picked from the transcript shows at the top, so the top comes into view.
                .onChange(of: ledgerPick) { _, pick in
                    if pick != nil { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("ledger-detail", anchor: .top) } }
                }
                .id(expandedId ?? ledgerPick ?? "idle")
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// What Ambient is doing, in a few words that hold nothing of what was said.
    private func ledgerNote(_ content: AmbientDeckContent) -> String? {
        let pending = snap.pendingSlicesCount
        if pending > 0 { return "Transcribing \(pending) clip\(pending == 1 ? "" : "s")" }
        switch snap.phase {
        case .privacyMuted(let until): return until.map { "Until \(AmbientFormat.time.string(from: $0))" } ?? "Mic closed"
        case .pausedForManualMeeting: return "Recording a meeting"
        case .pausedClamshell: return "Lid closed"
        case .pausedGhostNearby: return "Ghost Mode nearby"
        case .sleeping, .finalizing, .off: return "Mic closed"
        case .idleListening, .capturingEpisode:
            return content.stats ?? AmbientFormat.compactRoute(snap.routeReason)
        }
    }

    @ViewBuilder
    private func ledgerDetail(content: AmbientDeckContent, proxy: ScrollViewProxy) -> some View {
        if let m = expandedMoment, !isLocked(m) {
            AmbientLedgerMomentDetail(
                moment: m, title: momentTitle(m), people: momentPeople(m), trace: traceContext(.moment(m)),
                visuals: visuals(in: m), picked: ledgerPick,
                pictures: ledgerPictures, onPick: { ledgerPick = $0.id }, onQuickLook: { quickLook($0) },
                onOpenLoop: { openFocus(m, at: $0.timestampSeconds) }, onClose: { closeLedgerDetail() }
            ) {
                momentDrawer(m, stacked: true) { id in
                    withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        } else if let visual = pickedVisual {
            AmbientLedgerVisualDetail(
                visual: visual, trace: traceContext(.visual(visual, owner: nil)), pictures: ledgerPictures,
                onQuickLook: { quickLook(visual) },
                onDelete: { attachmentsModel.remove($0) }, onClose: { closeLedgerDetail() })
        } else if let record = pickedMeeting {
            AmbientLedgerMeetingDetail(
                record: record, trace: traceContext(.meeting(record)), onOpen: { store.openMeetingDetail(id: record.id) },
                onClose: { closeLedgerDetail() })
        } else if let event = pickedTrace {
            traceDetail(event)
        } else {
            AmbientLedgerIdlePane(
                content: content, recent: Array(page.visuals.suffix(6).reversed()), withheld: attachmentsModel.withheld,
                pictures: ledgerPictures, dropTargeted: ledgerDropTargeted,
                trace: store.config.traceEnabled ? trace : nil,
                onOpen: { visual in
                    openLedger(.visual(visual, owner: owner(of: visual)?.id))
                },
                onChooseFiles: { store.chooseFilesToAttach() })
        }
    }

    private func owner(of visual: DeckVisual) -> AmbientTimelineMoment? {
        let photos = page.photos.byMoment, attachments = page.attachments.byMoment
        return page.moments.first { m in
            (photos[m.id]?.contains { DeckVisual.photo($0).id == visual.id } ?? false)
                || (attachments[m.id]?.contains { DeckVisual.attachment($0).id == visual.id } ?? false)
        }
    }

    /// The picture picked with no moment open. Gone the instant the vault stops showing it.
    private var pickedVisual: DeckVisual? {
        guard let ledgerPick else { return nil }
        return page.visuals.first { $0.id == ledgerPick && owner(of: $0) == nil }
    }

    /// What Space opens: the picture picked in the inspector, or the one at the top of the open moment.
    private var selectedVisual: DeckVisual? {
        guard activity.isActive, focus == nil else { return nil }
        guard let m = expandedMoment else { return pickedVisual }
        let shown = isLocked(m) ? [] : visuals(in: m)
        return shown.first { $0.id == ledgerPick } ?? shown.first
    }

    private var pickedMeeting: MeetingSessionRecord? {
        guard shownKind == .all || shownKind == .meetings,
              let ledgerPick, ledgerPick.hasPrefix("mtg-") else { return nil }
        return store.meetingSessions.first { "mtg-\($0.id)" == ledgerPick && !$0.isAmbient }
    }

    // MARK: Hardware deck

    private var deckPreview: AmbientDeckPreview? { store.ambientPreview?.deck }
    private var deckStyle: HardwareDeckStyle { deckPreview?.style ?? HardwareDeckStyle.resolve(deckStyleRaw) }
    /// An off-screen render of the timeline alone, as it was before there was a deck.
    private var deckHidden: Bool { store.ambientPreview != nil && deckPreview == nil }

    /// The deck beside the stream: at a scale that fits, or folded to a rail in a small window.
    private var timelineWithDeck: some View {
        GeometryReader { geo in
            let style = deckStyle
            let layout = DeckLayout.resolve(
                design: style.ambientDesignSize, available: geo.size, collapsed: deckFolded && deckPreview == nil)
            HStack(spacing: 0) {
                if !deckHidden {
                    AmbientHardwareDeckColumn(
                        content: deckContent, actions: deckActions, layout: layout, style: style, feed: levelFeed,
                        forceDropTargeted: deckPreview?.isDropTargeted == true,
                        onCollapse: { withAnimation(.easeOut(duration: 0.18)) { deckFolded = true } },
                        onExpand: {
                            withAnimation(.easeOut(duration: 0.18)) { deckFolded = false }
                            DeckWindow.grow(toFit: style.ambientDesignSize)
                        })
                    DeckSeam(deck: DeckTheme.resolve(style, scheme: scheme), vertical: true)
                }
                timeline
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .overlay(alignment: .bottomTrailing) { MeetingAttachmentNotice(attachments: attachmentsModel) }
    }

    private func syncLevelFeed(visible: Bool) {
        if let preview = deckPreview {
            levelFeed.applyPreview(preview.levels)
            return
        }
        guard visible, focus == nil, snap.isActivelyListening, store.ambientPreview == nil,
              let provider = store.ambientMicLevelProvider
        else {
            levelFeed.stop()
            return
        }
        levelFeed.start(provider)
    }

    /// The conversation the deck's screen follows: the open episode, else the newest of today.
    private var liveMoment: AmbientTimelineMoment? {
        if let id = snap.activeEpisodeId, let match = page.todayMoments.first(where: { $0.id == id }) { return match }
        return page.todayMoments.first
    }

    /// What the deck draws. With the Ambient Vault withholding the conversation in front, it
    /// carries no word, no voice count and no word count of it.
    private var deckContent: AmbientDeckContent {
        let preview = deckPreview
        let now = preview?.now ?? Date()
        var content = AmbientDeckContent()
        content.status = AmbientDeckContent.status(for: snap)
        content.listeningSince = preview?.listeningSince ?? deckSession.listeningSince
        content.previewNow = preview?.now
        content.isRecordingMeeting = store.isRecordingMeeting
        content.meetingShortcut = store.meetingHotkeyDisplay
        content.catchUpShortcut = store.recapHotkeyDisplay
        content.micSpans = page.todayMoments.map { $0.start...$0.end }
        content.marksToday = page.todayMoments.reduce(0) { $0 + ($1.record.isPinned ? 1 : 0) + $1.record.momentCount }
        // The paired iPhone: its name, and when it last sent something today.
        let phone = store.phoneSync.snapshot.devices.max { ($0.lastSyncedAt ?? 0) < ($1.lastSyncedAt ?? 0) }
        content.phoneName = preview?.phoneName ?? phone?.deviceName
        var phoneTimes = preview?.phoneTimes ?? syncedPhotos
            .filter { calendar.isDate($0.capturedAt, inSameDayAs: now) }.map(\.capturedAt)
        if preview == nil, let synced = phone?.lastSyncedAt {
            let at = Date(timeIntervalSince1970: synced)
            if calendar.isDate(at, inSameDayAs: now) { phoneTimes.append(at) }
        }
        content.phoneTimes = phoneTimes

        let vaultOn = attachmentsModel.privacy.ambientVaultLocked
        if let live = liveMoment {
            let locked = live.record.isEncrypted && unlockedSession?.sessionId != live.id
            // Only what was said in the last few minutes is live; an older moment is history.
            let recent = snap.activeEpisodeId == live.id || now.timeIntervalSince(live.end) < 10 * 60
            content.vaultLocked = locked || (vaultOn && unlockedSession == nil)
            if !content.vaultLocked, recent, let doc = docs[live.id] {
                let spoken = doc.segments.filter {
                    !$0.isPeerMuted && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                content.voices = Set(spoken.map(\.speakerId)).count
                content.words = spoken.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
                content.lines = spoken.suffix(3).map { seg in
                    let name = doc.resolvedLabel(for: seg.speakerId)
                    let isYou = seg.speakerId == "YOU"
                    return DeckTranscriptLine(
                        id: seg.id, name: isYou ? "You" : name,
                        color: MeetingSpeakerPalette.color(
                            forLabel: name, fallbackIndex: 1, isYou: isYou, profiles: store.speakerProfiles),
                        text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        } else {
            content.vaultLocked = vaultOn
        }
        return content
    }

    private var deckActions: AmbientDeckActions {
        var actions = AmbientDeckActions()
        actions.snap = { store.onToggleQuickCapture?() }
        actions.grabScreen = { store.grabScreenRegion() }
        actions.chooseFiles = { store.chooseFilesToAttach() }
        actions.attach = { urls in store.attachToLive(urls: urls) }
        actions.mark = { store.onPinAmbientNow?() }
        actions.meeting = {
            if store.isRecordingMeeting {
                store.selectedTab = .home
                store.selectMeeting(id: nil)
                store.viewingLiveMeeting = true
            } else {
                store.onStartMeeting?(nil)
            }
        }
        actions.catchUp = { store.onToggleQuickRecap?() }
        actions.toggleMute = { store.onSetAmbientPrivacyMute?(!snap.isPrivacyMuted, nil) }
        if filter == .all, !isSearching {
            actions.earlierDay = previousDay.map { day in { stepDay(to: day) } }
            actions.laterDay = nextDay.map { day in { stepDay(to: day) } }
        }
        actions.stepMoment = { delta in stepMoment(by: delta) }
        actions.mics = store.ambientMicPicker
        return actions
    }

    private func stepDay(to day: Date) {
        withAnimation(.easeOut(duration: 0.16)) {
            selectedDay = day
            expandedId = nil
        }
    }

    /// Opens the moment one newer (`-1`) or one older (`+1`) than the one that is open, in the
    /// day in view. With none open, it opens the newest.
    private func stepMoment(by delta: Int) {
        guard filter == .all, !isSearching else { return }
        let moments = page.day == selectedDay ? page.dayMoments : []
        guard !moments.isEmpty else { return }
        let current = expandedId.flatMap { id in moments.firstIndex { $0.id == id } }
        let next = current.map { min(moments.count - 1, max(0, $0 + delta)) } ?? 0
        let target = moments[next]
        if target.record.isEncrypted, unlockedSession?.sessionId != target.id {
            unlockMoment(target)
        } else {
            withAnimation(.snappy(duration: 0.22)) { expandedId = target.id }
        }
        deckScrollTarget = "m-\(target.id)"
    }

    /// ⌘F opens search, ⌘D saves the open moment. No visible buttons.
    private var shortcuts: some View {
        ZStack {
            Button("Search moments") { openSearch() }
                .keyboardShortcut("f", modifiers: .command)
            Button("Save moment") {
                if let m = expandedMoment { store.onToggleAmbientSaved?(m.id, !m.record.isPinned) }
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(expandedMoment == nil)
            QuickCaptureShortcutButton(store: store)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Header ("Sleeve with the date" — Approved Layout)

    /// Centered date stack (with frameless 48×48 sleeve beside Today / Dec 10),
    /// live status + filter on the left, and actions on the right. `AmbientHeaderLayout` puts the
    /// status and filter on a row of their own when the pane is too narrow for all of it.
    private func header(items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment]) -> some View {
        let showsSleeve = shouldShowDaySleeve(dayMoments: dayMoments)
        let peers = effectiveMutedPeerSummaries
        return AmbientHeaderLayout(sideTop: showsSleeve ? 13 : 15, dateSpacing: showsSleeve ? 4 : 2) {
            dateStack(items: items, dayMoments: dayMoments, showsSleeve: showsSleeve)
                .layoutValue(key: AmbientHeaderLayout.Part.self, value: .date)
            Text(filter == .saved ? savedStatsLine : statsLine(page.day == selectedDay ? page.stats : AmbientDayStats()))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutValue(key: AmbientHeaderLayout.Part.self, value: .stats)
            liveStatus
                .lineLimit(1)
                .frame(height: 20)
                .layoutValue(key: AmbientHeaderLayout.Part.self, value: .status)
            HStack(spacing: 14) {
                AmbientFilterToggle(title: "All", count: nil, selected: filter == .all) { setFilter(.all) }
                AmbientFilterToggle(title: "Saved", count: savedCount, selected: filter == .saved) { setFilter(.saved) }
                if !deckHidden { AmbientLayoutToggle(mode: layoutBinding).frame(height: 17) }
            }
            .layoutValue(key: AmbientHeaderLayout.Part.self, value: .filter)
            headerActions
                .frame(height: 20)
                .layoutValue(key: AmbientHeaderLayout.Part.self, value: .actions)
            if !peers.isEmpty {
                AmbientMutedPeersHeaderChip(peers: peers)
                    .frame(height: 17)
                    .layoutValue(key: AmbientHeaderLayout.Part.self, value: .chip)
            }
        }
    }

    private func shouldShowDaySleeve(dayMoments: [AmbientTimelineMoment]) -> Bool {
        guard filter == .all, !isSearching, store.config.ambientAlbumArtEnabled else { return false }
        guard !dayMoments.isEmpty else { return false }
        if store.ambientPreview?.coverImageURL != nil { return true }
        guard !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) else { return false }
        return activeDayCoverImage != nil || store.imageModelAvailable
    }

    private func dateStack(
        items: [AmbientTimelineItem],
        dayMoments: [AmbientTimelineMoment],
        showsSleeve: Bool
    ) -> some View {
        let showsSaved = filter == .saved
        let dayLabel = AmbientFormat.monthDay.string(from: selectedDay)

        return Group {
            if showsSleeve && !showsSaved {
                HStack(spacing: 6) {
                    dayStepButton(symbol: "chevron.left", target: previousDay, help: "Earlier day")

                    daySleeve(items: items, dayMoments: dayMoments, size: 44, radius: 7)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(dayKicker(selectedDay))
                            .onOneLine()
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(calendar.isDateInToday(selectedDay) ? Palette.accent : Color.secondary)
                        Text(dayLabel)
                            .font(.system(size: 17, weight: .semibold))
                            .tracking(-0.17)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .padding(.leading, 4)

                    dayStepButton(symbol: "chevron.right", target: nextDay, help: "Later day")
                }
            } else {
                VStack(spacing: 2) {
                    Text(showsSaved ? "Saved" : dayKicker(selectedDay))
                        .onOneLine()
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(showsSaved || calendar.isDateInToday(selectedDay) ? Palette.accent : Color.secondary)
                    HStack(spacing: 4) {
                        if !showsSaved {
                            dayStepButton(symbol: "chevron.left", target: previousDay, help: "Earlier day")
                        }
                        Text(showsSaved ? "\(savedCount) saved" : dayLabel)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize()
                        if !showsSaved {
                            dayStepButton(symbol: "chevron.right", target: nextDay, help: "Later day")
                        }
                    }
                    .frame(height: 24)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// The day's cover as a small sleeve. Clicking it opens the cover and its earlier versions.
    private func daySleeve(
        items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment], size: CGFloat, radius: CGFloat
    ) -> some View {
        let fallbackGradient = fallbackBrief.map { CoverFallbackGradient.colors(forBrief: $0) }
            ?? CoverFallbackGradient.colors(forMeetingTitle: "Ambient", id: LocalImageGenerator.dayKey(for: selectedDay))
        let dayAccent = activeDayPalette?.accentColor(for: scheme) ?? Palette.accent
        let dayLabel = AmbientFormat.monthDay.string(from: selectedDay)
        let dayID = LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar)
        return Button {
            showDayCoverPopover.toggle()
        } label: {
            FramelessAlbumSleeve(
                image: activeDayCoverImage,
                palette: activeDayPalette,
                fallbackColors: fallbackGradient,
                size: size,
                cornerRadius: radius,
                glowStyle: .ambientSmall,
                isGenerating: isGeneratingDayCover,
                imageRevision: dayCoverRevision
            )
            // Aspect-fill crops the landscape art visually, but its hit area
            // otherwise extends across the adjacent Earlier day button.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open \(dayLabel) cover")
        .accessibilityLabel("Open \(dayLabel) cover")
        .popover(isPresented: $showDayCoverPopover, arrowEdge: .bottom) {
            CoverArtPopover(
                image: activeDayCoverImage,
                fallbackColors: fallbackGradient,
                captionLine: activeDayCaptionLine.isEmpty
                    ? (fallbackBrief?.line ?? dayLabel)
                    : activeDayCaptionLine,
                accentColor: dayAccent,
                suggestedSaveName: "yap-day-\(dayID).png",
                versions: dayCoverManifest?.versions ?? [],
                activeVersion: dayCoverManifest?.activeVersion,
                versionDirectory: LocalImageGenerator.ambientCoversDirectory,
                isRegenerating: isGeneratingDayCover,
                canRegenerate: store.imageModelAvailable && store.ambientPreview == nil,
                isLandscape: true,
                onSelectVersion: { entry in
                    selectDayCoverVersion(entry, dayKey: dayID)
                },
                onRegenerate: {
                    regenerateDayCoverManually(items: items, dayMoments: dayMoments)
                }
            )
        }
    }

    private func dayStepButton(symbol: String, target: Date?, help: String) -> some View {
        Button {
            if let target {
                withAnimation(.easeOut(duration: 0.16)) {
                    selectedDay = target
                    expandedId = nil
                }
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(target == nil ? Color.secondary.opacity(0.3) : Color.secondary)
        .disabled(target == nil)
        .help(help)
        .accessibilityLabel(help)
    }

    private var previousDay: Date? { days.first { $0 < selectedDay } }
    private var nextDay: Date? { days.last { $0 > selectedDay } }

    // MARK: - Ambient Day Cover Evolution (Today Only, Debounced, Max 4 Versions, Midnight Freeze)

    private func dayCoverWatchKey(dayMoments: [AmbientTimelineMoment]) -> String {
        let dayID = LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar)
        let latestId = dayMoments.first?.id ?? "none"
        let lockedCount = dayMoments.reduce(0) { $0 + ($1.record.isEncrypted ? 1 : 0) }
        return "\(dayID)|\(dayMoments.count)|\(lockedCount)|\(sealingMomentIds.count)|\(dayCoverGenerationToken)|\(latestId)|\(snap.isCapturing)|\(snap.pendingSlicesCount)|\(store.config.ambientAlbumArtEnabled)"
    }

    nonisolated static func dayMomentsPermittedForCover(
        _ dayMoments: [AmbientTimelineMoment], sealing: Set<String> = []
    ) -> [AmbientTimelineMoment] {
        dayMoments.filter { !$0.record.isEncrypted && !sealing.contains($0.id) }
    }

    nonisolated static func dayHasLockedOrSealingMoment(
        _ dayMoments: [AmbientTimelineMoment], sealing: Set<String> = []
    ) -> Bool {
        dayMoments.contains { $0.record.isEncrypted || sealing.contains($0.id) }
    }

    nonisolated static func dayArtInput(
        selectedDay: Date, calendar: Calendar, rowInfo: [String: RowInfo],
        dayMoments: [AmbientTimelineMoment],
        previousBrief: CoverArtBrief?
    ) -> CoverArtInput {
        let safeMoments = dayMoments.filter { !$0.record.isEncrypted }
        let dayID = LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar)
        let topics: [String] = safeMoments.prefix(5).compactMap { m in
            let t = m.record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && !t.hasPrefix("Ambient — ") { return t }
            let preview = m.record.previewText.trimmingCharacters(in: .whitespacesAndNewlines)
            return preview.isEmpty ? nil : String(preview.prefix(48))
        }
        let totalDuration = safeMoments.reduce(0.0) { $0 + $1.durationSeconds }
        let totalWords = safeMoments.reduce(0) { $0 + $1.record.wordCount }
        let speakerSet = Set(safeMoments.flatMap(\.record.speakerNames))
        var moodCounts: [String: Double] = [:]
        for m in safeMoments {
            if let dom = rowInfo[m.id]?.mood {
                moodCounts[dom.label.lowercased(), default: 0] += 1
            }
        }
        if moodCounts.isEmpty {
            moodCounts = safeMoments.count >= 6 ? ["social": 0.6, "warm": 0.4] : ["calm": 1.0]
        } else {
            let sum = max(1.0, moodCounts.values.reduce(0, +))
            for k in moodCounts.keys { moodCounts[k] = (moodCounts[k] ?? 0) / sum }
        }
        let refTime = safeMoments.first?.start ?? Date()
        return CoverArtInput(
            kind: .day,
            id: "day-\(dayID)",
            title: AmbientFormat.monthDay.string(from: selectedDay),
            localTime: CoverArtInput.localTimeString(from: refTime, calendar: calendar),
            durationSeconds: totalDuration,
            speakers: max(1, speakerSet.count),
            words: totalWords,
            mood: moodCounts,
            topics: topics.isEmpty ? [AmbientFormat.monthDay.string(from: selectedDay)] : topics,
            recent: RecentCoverHistory.shared.recent(),
            previousBrief: previousBrief
        )
    }

    private static func ambientBackdrop(path: String?, palette: CoverColorPalette?, revision: Int) -> WindowCoverBackdrop? {
        guard path != nil || palette != nil else { return nil }
        return WindowCoverBackdrop(
            imagePath: path, palette: palette, height: 196, opacity: 0.56,
            revision: revision, maskOpaqueStop: 0.42, scrimStyle: .standard, blurStyle: .progressiveCrown
        )
    }

    private var dayBackdrop: WindowCoverBackdrop? {
        Self.ambientBackdrop(path: activeDayCoverPath, palette: activeDayPalette, revision: dayCoverRevision)
    }

    @MainActor
    private func pushWindowBackdrop() {
        guard focusedMoment == nil else { return }
        let next = filter == .all && !isSearching && store.config.ambientAlbumArtEnabled ? dayBackdrop : nil
        if store.ambientCoverBackdrop != next { store.ambientCoverBackdrop = next }
    }

    /// Saved, search and Home jumps may open a different day without ever mounting its timeline.
    /// Only read existing artwork here. Generation belongs to the timeline.
    @MainActor
    private func showConversationCover(for moment: AmbientTimelineMoment, request: UUID) async {
        guard focus?.nonce == request, !Task.isCancelled else { return }
        guard store.config.ambientAlbumArtEnabled else {
            store.ambientCoverBackdrop = nil
            return
        }
        let day = LocalImageGenerator.dayKey(for: moment.start, calendar: calendar)
        if activeDayCoverDayKey == day && activeDayCoverPath != nil {
            if store.ambientCoverBackdrop != dayBackdrop { store.ambientCoverBackdrop = dayBackdrop }
            return
        }
        store.ambientCoverBackdrop = nil
        let today = LocalImageGenerator.dayKey(for: Date(), calendar: calendar)
        let previewURL = store.ambientPreview?.coverImageURL
        if store.ambientPreview != nil && previewURL == nil { return }
        let cover = await PageLoading.run { () -> (String, CoverColorPalette?)? in
            let url: URL
            if let previewURL {
                url = previewURL
            } else {
                let manifest = AmbientDayCoverEvolution.loadManifest(dayKey: day, todayKey: today)
                guard let entry = manifest.currentEntry else { return nil }
                url = LocalImageGenerator.ambientCoversDirectory.appendingPathComponent(entry.fileName)
            }
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (url.standardizedFileURL.path, CoverColorPalette.loadOrExtract(forImageAt: url))
        }
        guard !Task.isCancelled, focus?.nonce == request, store.config.ambientAlbumArtEnabled, let cover else { return }
        store.ambientCoverBackdrop = Self.ambientBackdrop(path: cover.0, palette: cover.1, revision: 0)
    }

    @MainActor
    private func clearDayCoverState() {
        activeDayCoverDayKey = nil
        activeDayCoverImage = nil
        activeDayCoverPath = nil
        activeDayPalette = nil
        activeDayCaptionLine = ""
        dayCoverManifest = nil
        fallbackBrief = nil
        showDayCoverPopover = false
        pushWindowBackdrop()
    }

    @MainActor
    private func applyDayCover(dayKey: String?, url: URL, caption: String, manifest: AmbientDayCoverManifest?) async {
        let expectedToken = dayCoverGenerationToken
        let dur = reduceMotion ? 0.2 : 0.6
        let asset = await PageLoading.run { CoverAsset.load(url) }
        guard !Task.isCancelled,
              dayCoverGenerationToken == expectedToken,
              dayKey == LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar) else { return }
        let loadedImage = asset?.image
        let loadedPalette = asset?.palette
        withAnimation(.easeInOut(duration: dur)) {
            activeDayCoverDayKey = dayKey
            activeDayCoverImage = loadedImage
            activeDayCoverPath = loadedImage != nil ? url.standardizedFileURL.path : nil
            activeDayPalette = loadedPalette
            activeDayCaptionLine = caption
            dayCoverManifest = manifest
            dayCoverRevision &+= 1
        }
        pushWindowBackdrop()
    }

    @MainActor
    private func selectDayCoverVersion(_ entry: CoverVersionEntry, dayKey: String) {
        guard var manifest = dayCoverManifest, manifest.dayKey == dayKey else { return }
        manifest.activeVersion = entry.version
        dayCoverManifest = manifest
        let updated = manifest
        Task {
            await PageLoading.run { AmbientDayCoverEvolution.saveManifest(updated) }
            guard dayCoverManifest?.activeVersion == entry.version else { return }
            let url = LocalImageGenerator.ambientCoversDirectory.appendingPathComponent(entry.fileName)
            await applyDayCover(dayKey: dayKey, url: url, caption: entry.line, manifest: updated)
        }
    }

    @MainActor
    private func syncAndEvolveDayCover(items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment]) async {
        // Preview mode uses injected deterministic artwork without touching disk or MLX.
        if let previewURL = store.ambientPreview?.coverImageURL {
            if activeDayCoverPath == previewURL.standardizedFileURL.path, activeDayCoverImage != nil {
                pushWindowBackdrop()
                return
            }
            await applyDayCover(
                dayKey: LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar),
                url: previewURL,
                caption: store.ambientPreview?.coverCaptionLine ?? "Cosplay pricing, regional accents and a plan for Indiranagar. Loud, warm, social.",
                manifest: nil
            )
            return
        }

        guard store.config.ambientAlbumArtEnabled else {
            clearDayCoverState()
            return
        }

        // Reject any existing day-cover manifest or evolution if any moment on this day is locked
        // or currently sealing so pre-lock plaintext cannot be retained or reapplied.
        if Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) {
            clearDayCoverState()
            return
        }

        let safeMoments = Self.dayMomentsPermittedForCover(dayMoments, sealing: sealingMomentIds)
        let dayID = LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar)
        let todayID = LocalImageGenerator.dayKey(for: Date(), calendar: calendar)
        var manifest = await PageLoading.run { AmbientDayCoverEvolution.loadManifest(dayKey: dayID, todayKey: todayID) }
        guard !Task.isCancelled, !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) else { return }

        let currentURL = manifest.currentEntry.map { LocalImageGenerator.ambientCoversDirectory.appendingPathComponent($0.fileName) }
        let exists = await PageLoading.run { currentURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
        guard !Task.isCancelled else { return }
        if let current = manifest.currentEntry, let url = currentURL, exists
        {
            if activeDayCoverDayKey != dayID || activeDayCoverPath != url.standardizedFileURL.path {
                await applyDayCover(dayKey: dayID, url: url, caption: current.line, manifest: manifest)
            } else {
                dayCoverManifest = manifest
            }
        } else {
            let dur = reduceMotion ? 0.2 : 0.4
            withAnimation(.easeInOut(duration: dur)) {
                activeDayCoverDayKey = dayID
                activeDayCoverImage = nil
                activeDayCoverPath = nil
                activeDayPalette = nil
                activeDayCaptionLine = ""
                dayCoverManifest = manifest
            }
            pushWindowBackdrop()
        }

        guard !Task.isCancelled, !safeMoments.isEmpty, await PageLoading.run({ LocalImageGenerator.isCached }), !Task.isCancelled else { return }
        let isToday = calendar.isDateInToday(selectedDay)

        // Past days freeze at local midnight (only show existing frozen cover, never auto-evolve).
        guard isToday && !manifest.isFrozen else { return }

        // Debounce loop: waits cleanly for quiet speech (90s), hotkey cooldown (10s),
        // pendingSlicesCount == 0, and 10 min run cooldown; never preempts dictation.
        while !Task.isCancelled {
            guard !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) else {
                clearDayCoverState()
                return
            }
            let now = Date()
            let latestMomentEnd = safeMoments.map(\.end).max() ?? .distantPast
            let speechRef = max(lastObservedSpeechEndedAt, max(snap.lastSealedAt ?? .distantPast, latestMomentEnd))
            let ctx = AmbientDayCoverEvolution.DebounceContext(
                now: now,
                isToday: calendar.isDateInToday(selectedDay),
                momentCount: safeMoments.count,
                latestMomentId: safeMoments.first?.id,
                secondsSinceLastSpeech: max(0, now.timeIntervalSince(speechRef)),
                isCurrentlySpeaking: snap.isCapturing,
                secondsSinceLastDictationHotkey: LocalImageGenerator.secondsSinceLastDictationHotkey(now: now),
                isDictationHotkeyHeld: LocalImageGenerator.isDictationHotkeyCurrentlyHeld,
                isRecordingOrDictating: LocalImageGenerator.isRecordingOrDictating(),
                pendingSlicesCount: snap.pendingSlicesCount
            )
            let decision = AmbientDayCoverEvolution.evaluateDebounce(manifest: manifest, context: ctx)
            switch decision {
            case .eligible:
                await runDayEvolutionStep(
                    manifest: manifest,
                    items: items,
                    dayMoments: dayMoments,
                    forceRegenerate: false
                )
                return
            case .deferredSpeechQuietWindow(let rem),
                 .deferredDictationCooldown(let rem),
                 .deferredRunCooldown(let rem):
                let sleepSecs = max(1.0, min(rem + 1.0, 60.0))
                try? await Task.sleep(for: .seconds(sleepSecs))
                // Reload manifest in case another trigger updated it while waiting.
                guard !Task.isCancelled else { return }
                let today = LocalImageGenerator.dayKey(for: Date(), calendar: calendar)
                manifest = await PageLoading.run { AmbientDayCoverEvolution.loadManifest(dayKey: dayID, todayKey: today) }
            case .deferredSpeechActive, .deferredDictationActive, .deferredPendingSlices:
                // Will re-trigger automatically when snap.isCapturing / pendingSlicesCount changes.
                try? await Task.sleep(for: .seconds(15))
            case .frozenPastDay, .noMoments, .notStale:
                return
            }
        }
    }

    @MainActor
    private func regenerateDayCoverManually(items: [AmbientTimelineItem], dayMoments: [AmbientTimelineMoment]) {
        guard !isGeneratingDayCover, store.imageModelAvailable else { return }
        guard !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) else {
            clearDayCoverState()
            return
        }
        let dayID = LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar)
        let todayID = LocalImageGenerator.dayKey(for: Date(), calendar: calendar)
        let expectedToken = dayCoverGenerationToken
        manualDayCoverTask?.cancel()
        manualDayCoverTask = Task {
            let manifest = await PageLoading.run { AmbientDayCoverEvolution.loadManifest(dayKey: dayID, todayKey: todayID) }
            guard !Task.isCancelled,
                  dayCoverGenerationToken == expectedToken,
                  !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds),
                  LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar) == dayID else { return }
            await runDayEvolutionStep(
                manifest: manifest,
                items: items,
                dayMoments: dayMoments,
                forceRegenerate: true
            )
        }
    }

    @MainActor
    private func runDayEvolutionStep(
        manifest initialManifest: AmbientDayCoverManifest,
        items: [AmbientTimelineItem],
        dayMoments: [AmbientTimelineMoment],
        forceRegenerate: Bool
    ) async {
        guard !isGeneratingDayCover else { return }
        guard !Self.dayHasLockedOrSealingMoment(dayMoments, sealing: sealingMomentIds) else {
            clearDayCoverState()
            return
        }
        let expectedToken = dayCoverGenerationToken
        let safeMoments = Self.dayMomentsPermittedForCover(dayMoments, sealing: sealingMomentIds)
        guard !safeMoments.isEmpty else { return }
        isGeneratingDayCover = true
        defer { isGeneratingDayCover = false }

        var manifest = initialManifest
        let dayID = manifest.dayKey
        let day = selectedDay, calendar = calendar, info = rowInfo
        let previous = forceRegenerate ? nil : manifest.lastBrief
        let input = await PageLoading.run {
            Self.dayArtInput(selectedDay: day, calendar: calendar, rowInfo: info,
                             dayMoments: safeMoments, previousBrief: previous)
        }
        guard !Task.isCancelled, dayCoverGenerationToken == expectedToken else { return }
        let brief = await CoverArtDirector.direct(input: input)
        guard !Task.isCancelled, dayCoverGenerationToken == expectedToken else { return }

        // Cheap LLM keep decision: skip the 12s image render if the day hasn't shifted.
        if !forceRegenerate && brief.change == .keep && !manifest.versions.isEmpty {
            AmbientDayCoverEvolution.recordKeepDecision(
                momentCount: dayMoments.count,
                latestMomentId: dayMoments.first?.id,
                now: Date(),
                in: &manifest
            )
            let updated = manifest
            await PageLoading.run { AmbientDayCoverEvolution.saveManifest(updated) }
            if LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar) == dayID {
                dayCoverManifest = manifest
            }
            return
        }

        let nextVersion = (manifest.versions.map(\.version).max() ?? 0) + 1
        let destURL = AmbientDayCoverEvolution.versionImageURL(dayKey: dayID, version: nextVersion)
        let seed = forceRegenerate
            ? UInt64.random(in: 1...UInt64(UInt32.max))
            : Flux2PromptSanitizer.stableSeed(from: ["ambient-day", LocalImageGenerator.landscapeCoverCacheVersion, dayID, "v\(nextVersion)"])

        do {
            _ = try await LocalImageGenerator.shared.generateCoverWithQA(
                brief: brief,
                destinationURL: destURL,
                seed: seed,
                width: LocalImageGenerator.landscapeCoverWidth,
                height: LocalImageGenerator.landscapeCoverHeight,
                forceRegenerate: true,
                backgroundCover: !forceRegenerate,
                version: nextVersion,
                recordHistory: true
            )
            if Task.isCancelled || dayCoverGenerationToken != expectedToken { return }
            let now = Date()
            let palette = await PageLoading.run { CoverColorPalette.loadOrExtract(forImageAt: destURL) }
            if Task.isCancelled || dayCoverGenerationToken != expectedToken { return }
            let entry = CoverVersionEntry(
                version: nextVersion,
                fileName: destURL.lastPathComponent,
                line: brief.line,
                motifKey: brief.motifKey,
                dominantHue: palette?.dominantHueDegrees ?? brief.dominantHue,
                momentCount: dayMoments.count,
                updatedAt: now
            )
            let pruned = AmbientDayCoverEvolution.recordVersion(
                entry,
                brief: brief,
                momentCount: dayMoments.count,
                latestMomentId: dayMoments.first?.id,
                now: now,
                in: &manifest
            )
            let updated = manifest
            await PageLoading.run {
                AmbientDayCoverEvolution.saveManifest(updated)
                for oldName in pruned {
                    let oldURL = LocalImageGenerator.ambientCoversDirectory.appendingPathComponent(oldName)
                    try? FileManager.default.removeItem(at: oldURL)
                    try? FileManager.default.removeItem(at: CoverColorPalette.sidecarURL(for: oldURL))
                    try? FileManager.default.removeItem(at: CoverImageMetadata.sidecarURL(for: oldURL))
                }
            }
            guard LocalImageGenerator.dayKey(for: selectedDay, calendar: calendar) == dayID else { return }
            await applyDayCover(dayKey: dayID, url: destURL, caption: brief.line, manifest: manifest)
        } catch {
            // Keep the old cover calmly on deferral/error; will retry on the next quiet tick.
        }
    }

    // MARK: Header · live status

    /// The status in full where it fits, else without its detail. Never cut short: the tooltip
    /// keeps what was left out.
    private var liveStatus: some View {
        ViewThatFits(in: .horizontal) {
            liveStatus(detailed: true).fixedSize()
            liveStatus(detailed: false).fixedSize()
        }
    }

    @ViewBuilder
    private func liveStatus(detailed: Bool) -> some View {
        let pending = snap.pendingSlicesCount
        switch snap.phase {
        case .capturingEpisode:
            HStack(spacing: 7) {
                AmbientCaret(animate: !reduceMotion)
                AmbientLiveCapturingTitle(capturingStartedAt: snap.capturingStartedAt)
                if pending > 0, detailed { statusDetail("transcribing \(pending)") }
            }
            .help(pending > 0 ? "Transcribing \(pending) clip\(pending == 1 ? "" : "s")" : "")
        case .pausedForManualMeeting:
            Button {
                store.selectedTab = .home
                store.selectMeeting(id: nil)
                store.viewingLiveMeeting = true
            } label: {
                HStack(spacing: 7) {
                    statusDot(store.isMeetingPaused ? Color.secondary.opacity(0.6) : Palette.accent.opacity(0.75))
                    statusTitle(detailed ? pausedMeetingTitle : "Paused · Recording")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Ambient is paused while you record \(store.meetingActiveTitle.isEmpty ? "a meeting" : "“\(store.meetingActiveTitle)”"). Click to open it.")
        case .privacyMuted(let until):
            HStack(spacing: 7) {
                statusRing
                statusTitle(until.map { "Muted until \(AmbientFormat.pillTime.string(from: $0))" } ?? "Muted")
            }
        case .pausedGhostNearby:
            HStack(spacing: 7) {
                statusRing
                statusTitle("Paused")
                if detailed { statusDetail("Ghost Mode active nearby") }
            }
            .help(snap.phase.label)
        case .pausedClamshell:
            HStack(spacing: 7) {
                statusRing
                statusTitle("Paused")
                if detailed { statusDetail("lid closed") }
            }
            .help(snap.routeReason)
        case .sleeping:
            HStack(spacing: 7) {
                statusRing
                statusTitle("Sleeping")
                if detailed { statusDetail("mic closed") }
            }
            .help("The mic is closed")
        case .finalizing(let remaining):
            HStack(spacing: 7) {
                statusDot(Palette.accent.opacity(0.75))
                statusTitle(finalizingTitle(max(remaining, pending)), monospacedDigits: true)
                if detailed { statusDetail("mic closed") }
            }
            .help("The mic is closed")
        case .idleListening:
            let route = AmbientFormat.compactRoute(snap.routeReason)
            HStack(spacing: 7) {
                statusDot(Color.green.opacity(0.85))
                statusTitle(pending > 0 ? finalizingTitle(pending) : "Listening", monospacedDigits: true)
                if detailed, !route.isEmpty, route != "Listening quietly" { statusDetail(route) }
                finalizeErrorMark
            }
            .help(snap.routeReason)
        case .off:
            HStack(spacing: 7) {
                statusRing
                if pending > 0 {
                    statusTitle(finalizingTitle(pending), monospacedDigits: true)
                } else {
                    statusTitle("Mic closed")
                }
                if detailed { statusDetail("Ambient is off") }
            }
            .help("Ambient is off")
        }
    }

    private func statusDot(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 6, height: 6)
    }

    /// A hollow dot: the mic is closed.
    private var statusRing: some View {
        Circle().strokeBorder(Color.secondary.opacity(0.7), lineWidth: 1).frame(width: 6, height: 6)
    }

    private func statusTitle(_ text: String, monospacedDigits: Bool = false) -> some View {
        Text(text)
            .font(monospacedDigits ? .system(size: 11.5, weight: .medium).monospacedDigit() : .system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
    }

    private func statusDetail(_ text: String) -> some View {
        Text("· \(text)")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
    }

    @ViewBuilder
    private var finalizeErrorMark: some View {
        if let err = snap.lastFinalizeError {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .help("Last clip not transcribed: \(err)")
                .accessibilityLabel("Last clip not transcribed: \(err)")
        }
    }

    private func finalizingTitle(_ n: Int) -> String {
        "Finalizing \(n) clip\(n == 1 ? "" : "s")…"
    }

    private var pausedMeetingTitle: String {
        let title = store.meetingActiveTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Paused · Recording a meeting" : "Paused · Recording “\(title)”"
    }

    private func setFilter(_ next: Filter) {
        guard filter != next else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            filter = next
            expandedId = nil
            ledgerPick = nil
        }
    }

    // MARK: Header · actions or search, and who muted themselves

    private var effectiveMutedPeerSummaries: [AmbientMutedPeerSummary] {
        if !store.activeAmbientMutedPeerSummaries.isEmpty {
            return store.activeAmbientMutedPeerSummaries
        }
        if !snap.activeMutedPeers.isEmpty {
            return snap.activeMutedPeers
        }
        let names = !store.activeAmbientMutedPeers.isEmpty ? store.activeAmbientMutedPeers : snap.activeMutedPeerNames
        return names.map { name in
            AmbientMutedPeerSummary(id: name.lowercased(), displayName: name, since: Date(), scope: .session)
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        if searchOpen {
            searchField()
        } else {
            ViewThatFits(in: .horizontal) {
                actions(compact: false)
                actions(compact: true)
            }
        }
    }

    private func actions(compact: Bool) -> some View {
        HStack(spacing: compact ? 11 : 13) {
            if snap.isEnabled && !snap.isPrivacyMuted {
                Button {
                    store.onPinAmbientNow?()
                } label: {
                    actionLabel("Save 2m", symbol: "bookmark", compact: compact)
                }
                .buttonStyle(TimelineActionStyle())
                .help(snap.isCapturing
                    ? "Save what’s being captured now: it lands on the timeline and its audio is kept"
                    : "Save the clip from the last 2 minutes and keep its audio")
                .accessibilityLabel("Save last 2 minutes")
            }
            if snap.isEnabled {
                Button {
                    store.onSetAmbientPrivacyMute?(!snap.isPrivacyMuted, nil)
                } label: {
                    actionLabel(
                        snap.isPrivacyMuted ? "Resume" : "Mute",
                        symbol: snap.isPrivacyMuted ? "mic" : "mic.slash",
                        compact: compact && !snap.isPrivacyMuted)
                }
                .buttonStyle(TimelineActionStyle(emphasized: snap.isPrivacyMuted))
                .help(snap.isPrivacyMuted ? "Open the mic again" : "Close the mic until you resume")
                .accessibilityLabel(snap.isPrivacyMuted ? "Resume listening" : "Mute")
            }
            Menu {
                Button("Last 15 minutes") { store.onForgetAmbient?(.last15Minutes) }
                Button("Last hour") { store.onForgetAmbient?(.lastHour) }
                Button("Current episode") { store.onForgetAmbient?(.currentEpisode) }
            } label: {
                Text("Forget")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .tint(.secondary)
            .fixedSize()
            .help("Permanently delete recent ambient audio, transcripts, cues and open loops")

            Button {
                openSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TimelineActionStyle())
            .help("Search moments (⌘F)")
            .accessibilityLabel("Search moments")
        }
        .fixedSize()
    }

    @ViewBuilder
    private func actionLabel(_ title: String, symbol: String, compact: Bool) -> some View {
        if compact {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        } else {
            Label(title, systemImage: symbol)
        }
    }

    /// Only in the view tree while search is open, so opening the tab never focuses a text field.
    private func searchField(maxWidth: CGFloat = 230) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            StablePlaceholderTextField(placeholder: "Search moments", text: $query, font: .system(size: 11.5))
                .focused($searchFocused)
                .onExitCommand { closeSearch() }
            Button {
                closeSearch()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close search")
            .accessibilityLabel("Close search")
        }
        .frame(minWidth: 120, maxWidth: maxWidth)
        .padding(.bottom, 3)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(searchFocused ? Palette.accent.opacity(0.8) : Surface.hairline(scheme))
                .frame(height: searchFocused ? 1 : 0.5)
        }
        .onAppear {
            DispatchQueue.main.async { if store.selectedTab == .ambient { searchFocused = true } }
        }
    }

    private func openSearch() {
        if searchOpen {
            searchFocused = true
        } else {
            searchOpen = true
        }
    }

    private func closeSearch() {
        query = ""
        searchFocused = false
        searchOpen = false
    }

    // MARK: Stream

    @ViewBuilder
    private func stream(items: [AmbientTimelineItem], proxy: ScrollViewProxy) -> some View {
        if isSearching, searchesIndex {
            foundSheet(margin: 22) { relatedRows(proxy: proxy) }
        } else if page.day != selectedDay || (isSearching && page.query != trimmedQuery) {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isSearching {
            let groups = searchGroups, related = relatedGroups
            if groups.isEmpty && related.isEmpty {
                emptyNote("No moments match “\(trimmedQuery)”.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups, id: \.day) { group in
                            dayHeading(group.day)
                            ForEach(group.items) { row($0, foldedCues: [], proxy: proxy) }
                        }
                        relatedRows(proxy: proxy)
                    }
                    .padding(.vertical, 8)
                    .padding(.trailing, 22)
                }
            }
        } else if filter == .saved {
            savedShelf(proxy: proxy)
        } else if items.isEmpty {
            emptyNote(calendar.isDateInToday(selectedDay)
                ? (snap.isEnabled ? "Nothing heard yet today. Moments appear here once someone speaks." : "Nothing heard today. Turn Ambient on to keep a private timeline.")
                : "Nothing heard this day.")
        } else {
            // Cues heard inside the open moment are shown in its drawer, not twice.
            let folded = Set(expandedMoment.map {
                AmbientTimelineStore.cues(inside: $0, from: store.ambientCues).map(\.id)
            } ?? [])
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { row($0, foldedCues: folded, proxy: proxy) }
                }
                .padding(.vertical, 10)
                .padding(.trailing, 22)
            }
        }
    }

    private func relatedRows(proxy: ScrollViewProxy) -> some View {
        ForEach(relatedGroups, id: \.day) { group in
            dayHeading(group.day, prefix: "Related · ")
                .help("About the same thing, in other words")
            ForEach(group.items) { item in
                if case .moment(let m) = item, let line = relatedLines[m.id] {
                    Text("“\(line)”")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.leading, Self.railX + 18)
                        .padding(.top, 6)
                }
                row(item, foldedCues: [], proxy: proxy)
            }
        }
    }

    private func dayHeading(_ day: Date, prefix: String = "") -> some View {
        Text(prefix + dayHeadingText(day))
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.leading, Self.railX + 18)
            .padding(.top, 14)
            .padding(.bottom, 2)
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
    }

    @ViewBuilder
    private func row(_ item: AmbientTimelineItem, foldedCues: Set<String>, proxy: ScrollViewProxy) -> some View {
        switch item {
        case .moment(let m):
            momentRow(m, proxy: proxy).id(item.id)
        case .cue(let c):
            if !foldedCues.contains(c.id) {
                cueRow(c).id(item.id)
            }
        case .quiet(let q):
            quietRow(q).id(item.id)
        case .meeting(let rec):
            meetingRow(rec).id(item.id)
        case .photo(let photo):
            photoRow(photo).id(item.id)
        case .attachment(let attachment):
            attachmentRow(attachment).id(item.id)
        }
    }

    /// Time column + rail + content. The rail is drawn behind each row so rows join seamlessly.
    private func railRow<Marker: View, Content: View>(
        time: String,
        timeColor: Color = .secondary,
        topPadding: CGFloat,
        alignment: VerticalAlignment = .top,
        @ViewBuilder marker: () -> Marker,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: alignment, spacing: 0) {
            Text(time)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(timeColor)
                .frame(width: Self.timeWidth, alignment: .trailing)
                .padding(.top, alignment == .top ? 1 : 0)
            marker()
                .frame(width: Self.railColumnWidth, height: 14)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, topPadding)
        .padding(.bottom, 6)
        .background(alignment: .topLeading) {
            // Centred in the same column as the marker, never offset by hand.
            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: Self.railHairlineWidth)
                .frame(width: Self.railColumnWidth)
                .frame(maxHeight: .infinity)
                .offset(x: Self.timeWidth)
        }
    }

    // MARK: Moment row

    private func toggle(_ m: AmbientTimelineMoment) {
        if m.record.isEncrypted {
            if expandedId == m.id {
                withAnimation(.snappy(duration: 0.22)) { expandedId = nil }
                lockActiveUnlockedSession()
            } else if unlockedSession?.sessionId == m.id {
                withAnimation(.snappy(duration: 0.22)) { expandedId = m.id }
            } else {
                unlockMoment(m)
            }
            return
        }
        withAnimation(.snappy(duration: 0.22)) { expandedId = expandedId == m.id ? nil : m.id }
    }

    /// Wipes the single unlocked session's decrypted transcript, audio buffer, and DEK from memory.
    private func lockActiveUnlockedSession() {
        guard let unlocked = unlockedSession else { return }
        BilingualSubtitles.engine.setSession(unlocked.sessionId, locked: true)
        if player.sessionId == unlocked.sessionId { player.reset() }
        docs[unlocked.sessionId] = nil
        rowInfo[unlocked.sessionId] = nil
        // Its photos go with it, this instant: out of the page, out of the lightbox, out of the
        // decoded-picture cache, and out of the store before anything is read from disk again.
        let shown = page.photos.byMoment.removeValue(forKey: unlocked.sessionId) ?? []
        if let open = lightboxPhoto, open.sessionId == unlocked.sessionId || shown.contains(where: { $0.id == open.id }) {
            lightboxPhoto = nil
        }
        AmbientPhotoImageCache.evict(shown)
        // What was attached on this Mac during it leaves the same way: no name, no thumbnail.
        let shownFiles = page.attachments.byMoment.removeValue(forKey: unlocked.sessionId) ?? []
        AmbientAttachmentThumbnailCache.evict(shownFiles)
        dropVisuals(photos: shown, attachments: shownFiles)
        AttachmentQuickLook.shared.close()
        unlockedSession = nil
        store.lockAmbientSyncedMedia()
        docsGeneration &+= 1
        // The page is worked out again with nothing unlocked.
        docsReloadNonce &+= 1
    }

    /// Takes a moment's pictures and files out of the recent captures this instant, before the page
    /// is worked out again: with no moment to hold them they must not stand by themselves.
    private func dropVisuals(photos: [AmbientSyncedPhoto], attachments: [AmbientLocalAttachment]) {
        let gone = Set(DeckVisual.merged(photos: photos, attachments: attachments).map(\.id))
        page.visuals.removeAll { gone.contains($0.id) }
        if let pick = ledgerPick, gone.contains(pick) { ledgerPick = nil }
    }

    /// Prompts Touch ID via the Mac's Secure Enclave to decrypt ONE Ambient moment for this single view.
    private func unlockMoment(_ m: AmbientTimelineMoment, openFocusedAt: Double? = nil, autoplay: Bool = true) {
        guard unlockingId == nil else { return }
        lockActiveUnlockedSession()
        let request = AmbientUnlockRequest(sessionID: m.id)
        unlockRequest = request
        unlockErrorId = nil
        unlockErrorMessage = nil
        let dir = URL(fileURLWithPath: m.record.directoryPath, isDirectory: true)
        let cues = store.ambientCues
        let backend = vaultBackend
        let reason = "Unlock Ambient moment (\(AmbientFormat.time.string(from: m.start)))"
        Task.detached(priority: .userInitiated) {
            do {
                let session = try AmbientVault.unlockSession(in: dir, reason: reason, backend: backend)
                let info = Self.info(session.doc, start: m.start, cues: cues)
                await MainActor.run {
                    guard unlockRequest?.accepts(request.id, tab: store.selectedTab) == true else { return }
                    unlockRequest = nil
                    unlockedSession = session
                    BilingualSubtitles.engine.setSession(session.sessionId, locked: false)
                    docs[m.id] = session.doc
                    rowInfo[m.id] = info
                    docsGeneration &+= 1
                    // Its photos are read for this one unlocked moment, and for no other.
                    store.reloadAmbientSyncedMedia(unlockedSessionId: m.id)
                    docsReloadNonce &+= 1
                    withAnimation(.snappy(duration: 0.22)) {
                        expandedId = m.id
                        if let t = openFocusedAt {
                            focus = AmbientConversationFocus(
                                sessionId: m.id, timestampSeconds: t, autoplay: autoplay)
                        }
                    }
                }
            } catch let err as AmbientVaultError where err == .authenticationCanceled {
                await MainActor.run {
                    guard unlockRequest?.accepts(request.id, tab: store.selectedTab) == true else { return }
                    unlockRequest = nil
                }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run {
                    guard unlockRequest?.accepts(request.id, tab: store.selectedTab) == true else { return }
                    unlockRequest = nil
                    unlockErrorId = m.id
                    unlockErrorMessage = msg
                }
            }
        }
    }

    /// Encrypts a single plaintext Ambient moment in-place using the Secure Enclave public key (no prompt).
    private func lockPlaintextMoment(_ m: AmbientTimelineMoment) {
        let dir = URL(fileURLWithPath: m.record.directoryPath, isDirectory: true)
        // Still being recorded: the recorder has no key to a seal it did not make, so the rest of
        // the conversation could not be saved. It can be locked once it ends.
        guard !MeetingStore.isSessionLocked(dir) else { return NSSound.beep() }
        let existingDoc = docs[m.id]
        if player.sessionId == m.id { player.reset() }
        if expandedId == m.id { expandedId = nil }
        if focus?.sessionId == m.id { focus = nil }
        docs[m.id] = nil
        rowInfo[m.id] = nil
        page.dropRelated()
        // Its photos leave the page with its words, before the seal is even written.
        let hidden = page.photos.byMoment.removeValue(forKey: m.id) ?? []
        if let open = lightboxPhoto, hidden.contains(where: { $0.id == open.id }) { lightboxPhoto = nil }
        AmbientPhotoImageCache.evict(hidden)
        let hiddenFiles = page.attachments.byMoment.removeValue(forKey: m.id) ?? []
        AmbientAttachmentThumbnailCache.evict(hiddenFiles)
        dropVisuals(photos: hidden, attachments: hiddenFiles)
        AttachmentQuickLook.shared.close()
        // So does a day cover made from one of them: cancel any cover task, clear active cover
        // immediately, and keep it withheld while sealing.
        let sealing: Set<String> = [m.id]
        sealingMomentIds.formUnion(sealing)
        manualDayCoverTask?.cancel()
        manualDayCoverTask = nil
        dayCoverGenerationToken &+= 1
        clearDayCoverState()
        store.ambientMomentsWillSeal(sealing)
        Task.detached(priority: .userInitiated) {
            do {
                _ = try AmbientVault.sealSession(in: dir, doc: existingDoc)
            } catch {
                Log.info("vault: could not seal an Ambient moment (code=\(AmbientVault.failureCode(error)))")
            }
            await MainActor.run {
                sealingMomentIds.subtract(sealing)
                store.meetingsRevision &+= 1
                store.reloadMeetings()
                // Sealed now: the photos kept with it are no longer read.
                store.reloadAmbientSyncedMedia()
                store.ambientMomentsDidSeal(sealing)
            }
        }
    }

    private func momentRow(_ m: AmbientTimelineMoment, proxy: ScrollViewProxy) -> some View {
        let isLocked = m.record.isEncrypted && unlockedSession?.sessionId != m.id
        let expanded = expandedId == m.id && !isLocked
        let doc = isLocked ? nil : docs[m.id]
        let quotes = isLocked ? [] : (quotesBySession[m.id] ?? [])
        let mood = isLocked ? nil : rowInfo[m.id]?.mood
        let momentPhotos = isLocked ? [] : photos(in: m)
        let momentAttachments = isLocked ? [] : attachments(in: m)
        return railRow(time: AmbientFormat.time.string(from: m.start), timeColor: .primary.opacity(0.7), topPadding: 8) {
            if m.record.isEncrypted {
                Image(systemName: isLocked ? "lock.fill" : "lock.open.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(isLocked ? Palette.accent : .secondary)
                    .padding(.top, 2.5)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                Circle()
                    .fill(activeDayPalette?.accentColor(for: scheme) ?? Palette.accent)
                    .frame(width: Self.momentDotSize, height: Self.momentDotSize)
                    .padding(.top, 3.25)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    // A narrow pane drops the names, which the open moment has too, before it
                    // cuts into the title.
                    ViewThatFits(in: .horizontal) {
                        momentHeadline(m, doc: doc, quotes: quotes, mood: mood, photoCount: momentPhotos.count,
                                       isLocked: isLocked, expanded: expanded, brief: false)
                        momentHeadline(m, doc: doc, quotes: quotes, mood: mood, photoCount: momentPhotos.count,
                                       isLocked: isLocked, expanded: expanded, brief: true)
                    }
                    Button { toggle(m) } label: {
                        if isLocked {
                            HStack(spacing: 5) {
                                Text(unlockingId == m.id
                                    ? "Waiting for Touch ID…"
                                    : (unlockErrorId == m.id ? (unlockErrorMessage ?? "Touch ID unlock failed") : "Unlock with Touch ID"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(unlockErrorId == m.id ? Color.red.opacity(0.85) : .secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        } else {
                            Text(previewText(m, doc: doc, quotes: quotes))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(expanded ? 1 : 2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .onTapGesture { toggle(m) }

                // Collapsed: the pictures taken during it, at a glance. Open, they sit in the
                // transcript where they were taken.
                if !expanded, !(momentPhotos.isEmpty && momentAttachments.isEmpty) {
                    // The iPhone's photos, then what was attached on this Mac, in one row.
                    HStack(spacing: 5) {
                        if !momentPhotos.isEmpty {
                            AmbientPhotoStrip(
                                photos: momentPhotos, previewImages: store.ambientPreview?.photoImages ?? [:]
                            ) { lightboxPhoto = $0 }
                        }
                        if !momentAttachments.isEmpty {
                            AmbientAttachmentStrip(
                                attachments: momentAttachments, privacy: attachmentsModel.privacy,
                                previewImages: attachmentsModel.previewImages
                            ) { attachmentsModel.remove($0) }
                        }
                    }
                    .padding(.top, 1)
                }

                if !isLocked, let loop = m.openLoops.first {
                    Button { openFocus(m, at: loop.timestampSeconds) } label: {
                    HStack(spacing: 5) {
                        // An open ring: a loop that is still open.
                        Circle()
                            .strokeBorder(VibePalette.mood(.surprised, scheme), lineWidth: 1.2)
                            .frame(width: 6, height: 6)
                        Text(loop.text)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.primary.opacity(0.75))
                            .lineLimit(1)
                        if m.openLoops.count > 1 {
                            Text("+\(m.openLoops.count - 1)")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open loop from this moment · click to read the conversation around it")
                }

                if expanded {
                    momentDrawer(m) { id in
                        withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            .padding(expanded && activeDayPalette != nil ? 10 : 0)
            .background(
                Group {
                    if expanded, let palette = activeDayPalette {
                        CoverPaletteBackdropWash(palette: palette, cornerRadius: 10, intensity: 0.7)
                    }
                }
            )
            .overlay(
                Group {
                    if expanded, let palette = activeDayPalette {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.hairlineColor(for: scheme), lineWidth: 0.75)
                    }
                }
            )
            .padding(.bottom, 6)
        }
    }

    /// The player and the transcript of an open moment: under its row, or in the inspector (`stacked`).
    @ViewBuilder
    private func momentDrawer(
        _ m: AmbientTimelineMoment, stacked: Bool = false, scrollTo: @escaping (String) -> Void
    ) -> some View {
        if docs[m.id] == nil && missingDocs.contains(m.id) {
            Text("This moment’s transcript isn’t on this Mac any more.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.vertical, 6)
        } else {
            AmbientMomentDrawer(
                moment: m,
                doc: docs[m.id],
                revision: docsGeneration,
                quotes: quotesBySession[m.id] ?? [],
                cues: AmbientTimelineStore.cues(inside: m, from: store.ambientCues),
                allCues: store.ambientCues,
                profiles: store.speakerProfiles,
                store: store,
                player: player,
                playhead: player.clock,
                playRequest: $playRequest,
                previewPlayback: store.ambientPreview?.playback,
                unlockedSession: unlockedSession?.sessionId == m.id ? unlockedSession : nil,
                hasAudioOnDisk: unlockedSession?.sessionId == m.id || store.ambientPreview != nil || sessionsWithAudio.contains(m.id),
                photos: photos(in: m),
                onOpenPhoto: { lightboxPhoto = $0 },
                attachments: attachments(in: m),
                attachmentPrivacy: attachmentsModel.privacy,
                onDeleteAttachment: { attachmentsModel.remove($0) },
                onLockNow: {
                    withAnimation(.snappy(duration: 0.22)) {
                        expandedId = nil
                        focus = nil
                    }
                    lockActiveUnlockedSession()
                },
                onLockWithTouchID: { lockPlaintextMoment(m) },
                onForget: { confirmForget = m },
                onFocus: { t in openFocus(m, at: t) },
                scrollTo: scrollTo,
                stacked: stacked,
                onSelectVisual: { ledgerPick = $0.id }
            )
            .id("drawer-\(m.id)")
            .transition(.opacity)
        }
    }

    /// What a title keeps for itself before the line about it is shortened.
    private static let titleRoom: CGFloat = 96

    private func momentHeadline(
        _ m: AmbientTimelineMoment, doc: MeetingTranscriptDocument?, quotes: [MeetingMoment], mood: MeetingEmotion?,
        photoCount: Int, isLocked: Bool, expanded: Bool, brief: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button { toggle(m) } label: {
                HStack(spacing: 6) {
                    if let mood {
                        Circle()
                            .fill(VibePalette.mood(mood, scheme))
                            .frame(width: 5.5, height: 5.5)
                            .help("Mostly \(mood.label.lowercased())")
                            .accessibilityLabel("Mostly \(mood.label.lowercased())")
                    }
                    Text(doc.map { $0.title.hasPrefix("Ambient — ") || $0.title.isEmpty ? "Conversation" : $0.title } ?? displayTitle(m.record))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(idealWidth: Self.titleRoom, alignment: .leading)
                    if m.record.isPinned {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                            .help("Saved")
                            .accessibilityLabel("Saved")
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isLocked ? "Unlocks this moment with Touch ID" : (expanded ? "Collapses this moment" : "Expands this moment"))

            if isLocked {
                HStack(spacing: 6) {
                    if m.durationSeconds > 0 {
                        Text(AmbientFormat.duration(m.durationSeconds))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if unlockingId == m.id {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    } else {
                        Image(systemName: "touchid")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Palette.accent)
                    }
                }
            } else {
                metaLine(m, doc: doc, quotes: quotes, photoCount: photoCount, brief: brief)
            }
        }
    }

    /// `4m · Pooja, Speaker 3, You · 2 quotes` plus up to three quiet sound glyphs
    /// (`4 speakers · Raj, Bishal +2` past three). Unnamed speakers and unsure `Mayank ?`
    /// guesses are dotted-underlined and open the naming popover. `brief` leaves the names out.
    private func metaLine(
        _ m: AmbientTimelineMoment, doc: MeetingTranscriptDocument?, quotes: [MeetingMoment], photoCount: Int = 0, brief: Bool = false
    ) -> some View {
        let font = Font.system(size: 10).monospacedDigit()
        let speakers = doc == nil ? [] : (rowInfo[m.id]?.speakers ?? [])
        let summary = AmbientSpeakerSummary.plan(speakers)
        let shown = summary.shown
        let fallbackNames = doc == nil ? m.record.speakerNames.filter { !VibeAnalytics.isUnlabeledSpeakerName($0) } : []
        let quoteCount = max(quotes.count, m.record.momentCount)
        let glyphs = doc == nil ? [] : (rowInfo[m.id]?.glyphs ?? [])
        let directory = URL(fileURLWithPath: m.record.directoryPath, isDirectory: true)
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(AmbientFormat.duration(m.durationSeconds))
            if brief {
                EmptyView()
            } else if !shown.isEmpty {
                Text(" · ")
                if summary.overflow > 0, let countLabel = summary.countLabel { Text(countLabel + " · ") }
                ForEach(Array(shown.enumerated()), id: \.element.id) { idx, speaker in
                    if idx > 0 { Text(", ") }
                    AmbientSpeakerToken(
                        speaker: speaker,
                        sessionId: m.id,
                        directory: directory,
                        store: store,
                        font: font,
                        color: Color.secondary.opacity(0.75),
                        interactive: speaker.isUnnamed || speaker.isUnsure,
                        unlockedDoc: doc,
                        unlockedSession: unlockedSession?.sessionId == m.id ? unlockedSession : nil,
                        onRequestUnlock: m.record.isEncrypted ? { unlockMoment(m) } : nil
                    )
                }
                if summary.overflow > 0 { Text(" +\(summary.overflow)") }
            } else if !fallbackNames.isEmpty {
                Text(" · " + fallbackNames.prefix(2).joined(separator: ", ")
                    + (fallbackNames.count > 2 ? " +\(fallbackNames.count - 2)" : ""))
            } else if doc == nil, m.record.speakerCount > 1 {
                Text(" · \(m.record.speakerCount) voices")
            }
            if quoteCount > 0 {
                Text(" · \(quoteCount) quote\(quoteCount == 1 ? "" : "s")")
            } else {
                Text(" · \(m.record.wordCount) words")
            }
            if photoCount > 0 {
                Text(" · \(photoCount) photo\(photoCount == 1 ? "" : "s")")
            }
            if !brief, doc != nil, let mutedSuffix = rowInfo[m.id]?.muted {
                Text(" · \(mutedSuffix)")
            }
            if !glyphs.isEmpty {
                HStack(spacing: 5) {
                    ForEach(glyphs, id: \.symbol) { glyph in
                        Image(systemName: glyph.symbol)
                            .font(.system(size: 9.5))
                            .help(glyph.label)
                            .accessibilityLabel(glyph.label)
                    }
                }
                .padding(.leading, 8)
            }
        }
        .font(font)
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .fixedSize()
    }

    /// Quiet meta-line suffix when one or more nearby peers self-muted during this moment.
    nonisolated private static func mutedPeersMetaSuffix(for doc: MeetingTranscriptDocument?) -> String? {
        guard let doc else { return nil }
        var seen = Set<String>()
        var names: [String] = []
        for seg in doc.segments where seg.isPeerMuted {
            let trimmed = seg.speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? doc.resolvedLabel(for: seg.speakerId) : trimmed
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        guard !names.isEmpty else { return nil }
        return names.count == 1 ? "\(names[0]) muted" : "\(names.count) muted"
    }

    /// Up to three distinct sounds heard in the moment, longest-running first.
    nonisolated private static func soundGlyphs(for doc: MeetingTranscriptDocument, start: Date, cues: [AmbientTimelineCue]) -> [(symbol: String, label: String)] {
        guard !doc.soundEvents.isEmpty else { return [] }
        let runs = AmbientTimelineStore.soundRuns(for: doc, sessionStart: start, cues: cues)
        var weight: [String: Double] = [:]
        var label: [String: String] = [:]
        for run in runs {
            let symbol = AmbientFormat.soundSymbol(run.symbolName)
            weight[symbol, default: 0] += max(1, run.end - run.start)
            if label[symbol] == nil { label[symbol] = run.label }
        }
        return weight
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(3)
            .map { ($0.key, label[$0.key] ?? "") }
    }

    // MARK: Cue, quiet and meeting rows

    private func cueRow(_ c: AmbientTimelineCue) -> some View {
        let moment = AmbientCueClip.matchingMoment(for: c, in: allMoments)
        let isLocked = moment.map { $0.record.isEncrypted && unlockedSession?.sessionId != $0.id } ?? false
        let hasAudio = cueCanPlayAudio(c, moment: moment, isLocked: isLocked)
        let disabledTooltip: String = {
            if isLocked { return "Unlock this moment with Touch ID to play audio" }
            if moment == nil { return "No recorded audio for this event" }
            return "No audio kept for this event"
        }()

        return railRow(time: AmbientFormat.time.string(from: c.at), timeColor: .secondary.opacity(0.7), topPadding: 3, alignment: .center) {
            Image(systemName: c.symbol)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(VibePalette.mood(.neutral, scheme))
                .frame(width: Self.cueGlyphSize, height: Self.cueGlyphSize)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor).opacity(0.001)))
        } content: {
            HStack(alignment: .center, spacing: 8) {
                cueRowLabel(c, moment: moment)
                    .frame(maxWidth: .infinity, alignment: .leading)

                AmbientCuePlayButton(
                    clipId: c.id,
                    title: c.isNameCall ? c.title : "\(c.title) detected",
                    isEnabled: hasAudio,
                    disabledTooltip: disabledTooltip,
                    player: player
                ) {
                    toggleCueClip(c, moment: moment)
                }
            }
        }
    }

    @ViewBuilder
    private func cueRowLabel(_ c: AmbientTimelineCue, moment: AmbientTimelineMoment?) -> some View {
        let textRow = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(c.isNameCall ? c.title : "\(c.title) detected")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if let conf = c.confidence {
                Text("\(Int((conf * 100).rounded()))%")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            } else if c.isNameCall {
                Text(c.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .contentShape(Rectangle())

        if let moment {
            Button { openCueConversation(c, in: moment) } label: { textRow }
                .buttonStyle(.plain)
                .help("Open conversation at this moment")
        } else {
            textRow
        }
    }

    private func cueCanPlayAudio(_ c: AmbientTimelineCue, moment: AmbientTimelineMoment?, isLocked: Bool) -> Bool {
        guard let moment, !isLocked else { return false }
        let audioExists: Bool
        if let unlocked = unlockedSession, unlocked.sessionId == moment.id {
            audioExists = true
        } else if let preview = store.ambientPreview {
            audioExists = preview.docs[moment.id] != nil || preview.playback?.sessionId == moment.id
        } else {
            audioExists = sessionsWithAudio.contains(moment.id)
        }
        guard audioExists else { return false }
        if let doc = docs[moment.id] {
            let audioDuration = max(
                0,
                max(moment.durationSeconds, doc.metrics.durationSeconds) - (doc.audioStartOffsetSeconds ?? 0)
            )
            let target = AmbientCueClip.resolveTarget(
                for: c,
                sessionStart: moment.start,
                doc: doc,
                sessionDuration: audioDuration
            )
            return target.audioRange != nil
        }
        return AmbientCueClip.resolveTarget(
            for: c,
            sessionStart: moment.start,
            doc: nil,
            sessionDuration: moment.durationSeconds
        ).audioRange != nil
    }

    private func openCueConversation(_ c: AmbientTimelineCue, in m: AmbientTimelineMoment) {
        player.stopClip()
        let doc = docs[m.id]
        let audioDuration = max(
            0,
            max(m.durationSeconds, doc?.metrics.durationSeconds ?? 0) - (doc?.audioStartOffsetSeconds ?? 0)
        )
        let target = AmbientCueClip.resolveTarget(
            for: c,
            sessionStart: m.start,
            doc: doc,
            sessionDuration: audioDuration
        )
        if m.record.isEncrypted, unlockedSession?.sessionId != m.id {
            unlockMoment(m, openFocusedAt: target.transcriptTimestamp)
        } else {
            openFocus(m, at: target.transcriptTimestamp)
        }
    }

    private func toggleCueClip(_ c: AmbientTimelineCue, moment: AmbientTimelineMoment?) {
        if player.activeClipId == c.id || player.loadingClipId == c.id {
            player.stopClip()
            return
        }
        guard let moment else { return }
        if moment.record.isEncrypted, unlockedSession?.sessionId != moment.id {
            return
        }
        let doc = docs[moment.id]
        let dir = URL(fileURLWithPath: moment.record.directoryPath, isDirectory: true)
        let resolveRange: (Double) -> ClosedRange<Double>? = { actualAudioDuration in
            AmbientCueClip.resolveTarget(
                for: c,
                sessionStart: moment.start,
                doc: doc,
                sessionDuration: actualAudioDuration
            ).audioRange
        }
        if let unlocked = unlockedSession, unlocked.sessionId == moment.id {
            player.playClipDecrypted(
                id: c.id,
                sessionId: moment.id,
                audioData: { unlocked.decryptAudioData() },
                waveform: unlocked.waveform,
                fallbackDuration: moment.durationSeconds,
                revision: moment.record.endedAt ?? "",
                resolveRange: resolveRange
            )
        } else {
            player.playClip(
                id: c.id,
                sessionId: moment.id,
                directory: dir,
                fallbackDuration: moment.durationSeconds,
                revision: moment.record.endedAt ?? "",
                resolveRange: resolveRange
            )
        }
    }

    /// A photo no moment holds, on the rail at the time it was taken: a quiet camera mark, the
    /// picture, what kind it is and a line about it. Click to open it large.
    private func photoRow(_ photo: AmbientSyncedPhoto) -> some View {
        railRow(
            time: AmbientFormat.time.string(from: photo.capturedAt), timeColor: .secondary.opacity(0.7),
            topPadding: 4, alignment: .center
        ) {
            Image(systemName: "camera.fill")
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(VibePalette.mood(.neutral, scheme))
                .frame(width: Self.cueGlyphSize, height: Self.cueGlyphSize)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor).opacity(0.001)))
        } content: {
            AmbientRailPhotoLabel(photo: photo, previewImage: previewImage(for: photo)) { lightboxPhoto = photo }
        }
    }

    /// A file dropped on this Mac, a camera snap or a screen grab that no moment holds, on the
    /// rail at the time it was attached. Click to Quick Look it.
    private func attachmentRow(_ attachment: AmbientLocalAttachment) -> some View {
        railRow(
            time: AmbientFormat.time.string(from: attachment.capturedAt), timeColor: .secondary.opacity(0.7),
            topPadding: 4, alignment: .center
        ) {
            Image(systemName: "paperclip")
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(VibePalette.mood(.neutral, scheme))
                .frame(width: Self.cueGlyphSize, height: Self.cueGlyphSize)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor).opacity(0.001)))
        } content: {
            AmbientRailAttachmentLabel(
                attachment: attachment, privacy: attachmentsModel.privacy,
                previewImage: attachmentsModel.previewImages[attachment.id]
            ) { attachmentsModel.remove(attachment) }
        }
    }

    private func quietRow(_ q: AmbientQuietGap) -> some View {
        railRow(time: "", topPadding: 2) {
            EmptyView()
        } content: {
            Text("· · ·   \(AmbientFormat.duration(q.durationSeconds)) quiet")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .padding(.vertical, 1)
        }
    }

    /// A formal meeting recorded that day: one restrained line that points at MEETINGS. The ink
    /// bar on the rail matches its span on the day scrubber.
    private func meetingRow(_ rec: MeetingSessionRecord) -> some View {
        let span = AmbientTimelineStore.meetingSpan(of: rec)
        let named = rec.speakerNames.filter { !VibeAnalytics.isUnlabeledSpeakerName($0) }
        var meta = [AmbientFormat.duration(span.upperBound.timeIntervalSince(span.lowerBound))]
        if !named.isEmpty {
            meta.append(named.prefix(2).joined(separator: ", ") + (named.count > 2 ? " +\(named.count - 2)" : ""))
        }
        let title = rec.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return railRow(time: AmbientFormat.time.string(from: span.lowerBound), timeColor: .secondary.opacity(0.7), topPadding: 4) {
            RoundedRectangle(cornerRadius: 1.75, style: .continuous)
                .fill(Palette.ink(scheme).opacity(scheme == .dark ? 0.50 : 0.42))
                .frame(width: Self.meetingBarWidth, height: 12)
                .padding(.top, 1)
                .frame(maxHeight: .infinity, alignment: .top)
        } content: {
            ViewThatFits(in: .horizontal) {
                meetingLine(rec, title: title, meta: meta.joined(separator: " · "), saysRecorded: true)
                meetingLine(rec, title: title, meta: meta.joined(separator: " · "), saysRecorded: false)
                meetingLine(rec, title: title, meta: meta[0], saysRecorded: false)
            }
        }
    }

    private func meetingLine(_ rec: MeetingSessionRecord, title: String, meta: String, saysRecorded: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if saysRecorded {
                Text("Recorded in meeting")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Text("“\(title.isEmpty ? "Untitled meeting" : title)”")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.8))
                .truncationMode(.tail)
                .frame(idealWidth: 130, alignment: .leading)
                .help(saysRecorded ? "" : "Recorded in meeting")
            Spacer(minLength: 8)
            Text(meta)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
                .fixedSize()
            Button("Open →") { store.openMeetingDetail(id: rec.id) }
                .buttonStyle(TimelineActionStyle())
                .padding(.leading, 4)
                .help("Open this meeting")
                .accessibilityLabel("Open meeting \(title)")
        }
        .lineLimit(1)
    }

    // MARK: Saved shelf

    @ViewBuilder
    private func savedShelf(proxy: ScrollViewProxy) -> some View {
        let groups = savedGroups
        if groups.isEmpty {
            emptyNote(savedCount > 0
                ? "Loading saved moments…"
                : "Nothing saved yet.\nSave a moment, or bookmark a line inside one, and it stays here with its audio.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.day) { group in
                        dayHeading(group.day)
                        ForEach(group.items) { item in
                            let m = moment(for: item)
                            momentRow(m, proxy: proxy).id("m-\(item.id)")
                            if expandedId != item.id {
                                ForEach(item.moments) { quote in
                                    quoteRow(quote, in: m)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.trailing, 22)
            }
        }
    }

    private func moment(for item: AmbientSavedItem) -> AmbientTimelineMoment {
        if let existing = allMoments.first(where: { $0.id == item.id }) { return existing }
        let span = AmbientTimelineStore.span(of: item.record)
        return AmbientTimelineMoment(record: item.record, start: span.lowerBound, end: span.upperBound, openLoops: [])
    }

    /// One saved quote under its moment: where it sits in the moment (`0:33`), the line behind a
    /// serif opening quote, who said it, and a single click to open the moment and play from there.
    private func quoteRow(_ quote: MeetingMoment, in m: AmbientTimelineMoment) -> some View {
        let speaker = quote.speakerNames.first ?? ""
        let clock = docs[m.id].map { AmbientMomentClock(doc: $0, fallbackDuration: m.durationSeconds) }
        let offset = clock?.display(quote.timestampSeconds) ?? quote.timestampSeconds
        return railRow(time: AmbientFormat.clock(offset), timeColor: .secondary.opacity(0.6), topPadding: 1) {
            Color.clear
        } content: {
            Button {
                playRequest = AmbientPlayRequest(
                    sessionId: m.id, transcriptTime: quote.timestampSeconds, segmentId: quote.segmentId)
                withAnimation(.snappy(duration: 0.22)) { expandedId = m.id }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("“")
                        .font(.system(size: 17, weight: .semibold, design: .serif))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 9, alignment: .leading)
                        .baselineOffset(-4)
                    Text(quote.displayNote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    if !speaker.isEmpty {
                        Text(speaker)
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Image(systemName: "play.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open this moment and play from here")
            .accessibilityLabel("Saved quote\(speaker.isEmpty ? "" : " from \(speaker)"): \(quote.displayNote)")
            .accessibilityHint("Opens the moment and plays from this line")
        }
    }

    // MARK: Actions

    private func forget(_ m: AmbientTimelineMoment) {
        if unlockedSession?.sessionId == m.id { lockActiveUnlockedSession() }
        if player.sessionId == m.id { player.reset() }
        if expandedId == m.id { expandedId = nil }
        if focus?.sessionId == m.id { focus = nil }
        docs[m.id] = nil
        rowInfo[m.id] = nil
        page.dropRelated()
        savedItems.removeAll { $0.id == m.id }
        quotesBySession[m.id] = nil
        let gone = page.photos.byMoment.removeValue(forKey: m.id) ?? []
        if let open = lightboxPhoto, gone.contains(where: { $0.id == open.id }) { lightboxPhoto = nil }
        AmbientPhotoImageCache.evict(gone)
        let goneFiles = page.attachments.byMoment.removeValue(forKey: m.id) ?? []
        AmbientAttachmentThumbnailCache.evict(goneFiles)
        dropVisuals(photos: gone, attachments: goneFiles)
        AttachmentQuickLook.shared.close()
        loadedRevision = nil
        store.onForgetAmbientMoment?(m.id)
    }

    /// Derived once per document so timeline redraws never scan turns for each visible row.
    nonisolated private static func info(_ doc: MeetingTranscriptDocument, start: Date, cues: [AmbientTimelineCue]) -> RowInfo {
        RowInfo(speakers: AmbientSpeakerInfo.list(for: doc),
                mood: AmbientTimelineStore.dominantExpressiveMood(in: doc.segments),
                glyphs: soundGlyphs(for: doc, start: start, cues: cues), muted: mutedPeersMetaSuffix(for: doc))
    }

    private func loadDocs() async {
        let sessions = store.meetingSessions, loops = store.openLoops, cues = store.ambientCues
        let synced = syncedPhotos, unlockedId = unlockedSession?.sessionId
        let attached = attachmentsModel.ambient
        let day = selectedDay, calendar = calendar, query = isSearching ? trimmedQuery : ""
        let saved = filter == .saved
        let revision = "\(store.timelineRevision)|\(store.meetingsRevision)"
        let previous = page.revision == revision ? page : nil
        // Taken with the sessions: one that is sealed or forgotten after this is not found.
        let generation = store.relatedGate.generation
        let relatedSearch = query.isEmpty ? nil : store.relatedSearch()
        // The index answers the words by itself (`find`). What is left to do here are the related ones.
        let searchesIndex = searchesIndex, searchIndex = store.searchIndex
        let traced = query.isEmpty || searchesIndex ? [] : trace.snapshot.events
        let next = await PageLoading.run {
            // Only what is typed changed: the page behind it is as it was.
            if searchesIndex, !query.isEmpty, var same = previous, same.day == day {
                same.search = []
                same.dropRelated()
                same.query = query
                return same
            }
            let moments = previous?.moments ?? AmbientTimelineStore.moments(from: sessions, loops: loops)
            // A sealed moment that is not unlocked shows none of its photos, attachments, or cues.
            let photos = AmbientTimelineStore.visiblePhotos(synced, moments: moments, unlockedSessionId: unlockedId)
            let photoIndex = AmbientTimelineStore.photoIndex(photos: photos, moments: moments)
            let visibleCues = AmbientTimelineStore.visibleCues(cues, moments: moments, unlockedSessionId: unlockedId)
            // What was attached on this Mac follows the same rule: a locked moment shows none.
            let attachments = AmbientTimelineStore.visibleAttachments(
                attached, moments: moments, unlockedSessionId: unlockedId)
            let attachmentIndex = AmbientTimelineStore.attachmentIndex(attachments: attachments, moments: moments)
            var days = Set(AmbientTimelineStore.activeDays(
                moments: moments, cues: visibleCues, photos: photos, attachments: attachments, calendar: calendar))
            let today = calendar.startOfDay(for: Date())
            days.insert(today)
            days.insert(day)
            let items = AmbientTimelineStore.dayItems(
                for: day, moments: moments, cues: visibleCues, meetings: sessions, photos: photos,
                attachments: attachments, calendar: calendar)
            let todayMoments = moments.filter { calendar.isDate($0.start, inSameDayAs: today) }
                .sorted { $0.start > $1.start }
            let dayMoments = items.compactMap { item -> AmbientTimelineMoment? in
                if case .moment(let m) = item { return m }
                return nil
            }
            let count = previous?.savedCount ?? moments.reduce(0) {
                $0 + ($1.record.isPinned ? 1 : 0) + $1.record.momentCount
            }
            return TimelinePage(day: day, moments: moments, days: days.sorted(by: >), items: items,
                                search: searchesIndex ? [] : Self.search(query, moments: moments, cues: visibleCues, photos: photoIndex,
                                                    calendar: calendar, unlockedSessionId: unlockedId, trace: traced),
                                query: query,
                                stats: AmbientTimelineStore.stats(
                                    for: items, photosByMoment: photoIndex.byMoment,
                                    attachmentsByMoment: attachmentIndex.byMoment,
                                    unlockedSessionId: unlockedId),
                                dayMoments: dayMoments, savedCount: count, revision: revision, photos: photoIndex,
                                attachments: attachmentIndex, todayMoments: todayMoments,
                                dayCounts: AmbientLedgerDays.counts(
                                    moments: moments, meetings: sessions, photos: photos, attachments: attachments, calendar: calendar),
                                visuals: DeckVisual.merged(photos: photos, attachments: attachments))
        }
        guard !Task.isCancelled else { return }
        page = next
        // The same search on another day, and nothing was taken away since.
        if let previous, previous.query == query, previous.relatedGeneration == store.relatedGate.generation {
            page.related = previous.related
            page.relatedLines = previous.relatedLines
            page.relatedGeneration = previous.relatedGeneration
        }
        if let relatedSearch {
            // The moments with the words are on screen. These wait for the typing to stop.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await PageLoading.run {
                let exact = searchesIndex
                    ? searchIndex.sessionIDs(matching: query, limit: 1_000)
                    : next.search.flatMap(\.items).compactMap { item -> String? in
                        if case .moment(let m) = item { return m.id }
                        return nil
                    }
                return relatedSearch.find(query, in: next.moments.map(\.record), besides: Set(exact))
            }
            // Held to the sessions there are now, not to the ones this began with. When something
            // was taken away meanwhile this page is loaded again, and nothing of it is kept.
            let gate = store.relatedGate
            guard !Task.isCancelled,
                  let admitted = relatedSearch.admit(found, gate: gate, sessions: store.meetingSessions)
            else { return }
            let shown = admitted.shown(gate)
            page.related = Self.relatedGroups(shown, moments: next.moments, calendar: calendar)
            page.relatedLines = Dictionary(shown.map { ($0.record.id, $0.line) }, uniquingKeysWith: { first, _ in first })
            page.relatedGeneration = gate.generation
        }
        let related = relatedGroups.flatMap(\.items)
        let selectedID = focus?.sessionId ?? expandedId
        let previewDocs = store.ambientPreview?.docs
        let previewSaved = store.ambientPreview?.savedItems ?? (loadedRevision == revision ? savedItems : nil)
        let loaded = await PageLoading.run {
            let items = query.isEmpty ? next.items : next.search.flatMap(\.items) + related
            var wanted = items.compactMap { item -> AmbientTimelineMoment? in
                if case .moment(let m) = item { return m }
                return nil
            }
            if !query.isEmpty { wanted = Self.searchDocuments(wanted, expandedID: selectedID) }
            else if saved { wanted = next.moments.filter(\.record.isAudioProtected) }
            for case .cue(let cue) in items {
                if let m = AmbientCueClip.matchingMoment(for: cue, in: next.moments) { wanted.append(m) }
            }
            // The deck's screen follows the newest conversation of today, whichever day is in view.
            if let newest = next.todayMoments.first { wanted.append(newest) }
            var docs = previewDocs ?? [:]
            var info: [String: RowInfo] = [:]
            var missing = Set<String>(), audio = Set(docs.keys), seen = Set<String>()
            for m in wanted where !m.record.isEncrypted && seen.insert(m.id).inserted {
                if Task.isCancelled { break }
                if previewDocs == nil {
                    let dir = URL(fileURLWithPath: m.record.directoryPath, isDirectory: true)
                    docs[m.id] = MeetingStore.loadTranscript(in: dir)
                    if AmbientCueClip.hasPlayableAudio(in: dir) { audio.insert(m.id) }
                }
                if let doc = docs[m.id] { info[m.id] = Self.info(doc, start: m.start, cues: cues) }
                else { missing.insert(m.id) }
            }
            let shelf = previewSaved ?? (Task.isCancelled ? [] : AmbientTimelineStore.savedItems(from: sessions))
            let quotes = Dictionary(shelf.map { ($0.id, $0.moments) }, uniquingKeysWith: { a, _ in a })
            return (docs, info, missing, audio, shelf, quotes)
        }
        guard !Task.isCancelled else { return }
        // A session sealed or forgotten while these were read may be among them. A page that is
        // searching is loaded again for it.
        guard query.isEmpty || store.relatedGate.generation == generation else { return }
        // Replace the previous day's documents. Retain only a live unlock or explicit off-page jump.
        var (nextDocs, info, _, _, _, _) = loaded
        if let id = unlockedSession?.sessionId {
            nextDocs[id] = docs[id]
            info[id] = rowInfo[id]
        }
        if let id = focus?.sessionId ?? expandedId, nextDocs[id] == nil, !loaded.2.contains(id),
           next.moments.contains(where: { $0.id == id && !$0.record.isEncrypted }) {
            nextDocs[id] = docs[id]
        }
        docs = nextDocs
        rowInfo = info
        missingDocs = loaded.2
        sessionsWithAudio = loaded.3
        loadedRevision = revision
        savedItems = loaded.4
        quotesBySession = loaded.5
        docsGeneration &+= 1
    }

    // MARK: Formatting

    /// `Today`, `Yesterday`, or the weekday (with the year once it is not this year).
    private func dayKicker(_ day: Date) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let weekday = AmbientFormat.weekday.string(from: day)
        if calendar.component(.year, from: day) != calendar.component(.year, from: Date()) {
            return "\(weekday) · \(AmbientFormat.year.string(from: day))"
        }
        return weekday
    }

    private func dayHeadingText(_ day: Date) -> String {
        let base = AmbientFormat.monthDay.string(from: day)
        if calendar.isDateInToday(day) { return "Today, \(base)" }
        if calendar.isDateInYesterday(day) { return "Yesterday, \(base)" }
        return "\(AmbientFormat.weekday.string(from: day)), \(base)"
    }

    private func statsLine(_ s: AmbientDayStats) -> String {
        var parts = ["\(s.moments) moment\(s.moments == 1 ? "" : "s")"]
        if s.speechSeconds > 0 { parts.append("\(AmbientFormat.duration(s.speechSeconds)) speech") }
        if s.cues > 0 { parts.append("\(s.cues) cue\(s.cues == 1 ? "" : "s")") }
        if s.photos > 0 { parts.append("\(s.photos) photo\(s.photos == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private var savedStatsLine: String {
        let moments = store.meetingSessions.filter { $0.isAmbient && $0.status != .recording && $0.isPinned }.count
        let quotes = savedCount - moments
        var parts: [String] = []
        if moments > 0 { parts.append("\(moments) moment\(moments == 1 ? "" : "s")") }
        if quotes > 0 { parts.append("\(quotes) quote\(quotes == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private func displayTitle(_ rec: MeetingSessionRecord) -> String {
        let t = rec.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Auto titles read "Ambient — Dec 9, 9:46 AM"; the rail already shows the time.
        if t.hasPrefix("Ambient — ") || t.isEmpty { return "Conversation" }
        return t
    }

    /// A quote-only save leads with its first saved line. Everything else leads with the opening turns.
    private func previewText(_ m: AmbientTimelineMoment, doc: MeetingTranscriptDocument?, quotes: [MeetingMoment]) -> String {
        if !m.record.isPinned, let quote = quotes.first {
            let line = MeetingStore.oneLine(quote.sourceQuote ?? "")
            if !line.isEmpty { return "“\(line)”" }
        }
        if let doc {
            let joined = doc.segments.prefix(4).map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }
        return m.record.previewText
    }

    private func elapsed(since start: Date?, now: Date) -> String {
        guard let start else { return "0:00" }
        return AmbientFormat.clock(now.timeIntervalSince(start))
    }
}

private struct AmbientLiveCapturingTitle: View {
    let capturingStartedAt: Date?

    var body: some View {
        TabVisibilityReader { isActiveTab, windowOnScreen in
            if isActiveTab && windowOnScreen {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let clock = capturingStartedAt.map { AmbientFormat.clock(ctx.date.timeIntervalSince($0)) } ?? "0:00"
                    Text("Capturing · \(clock)")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .layoutPriority(1)
                }
            } else {
                Text("Capturing")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
            }
        }
    }
}
