import PhotosUI
import SwiftUI
import YapCore
import YapSearch
import YapSemantics

/// What a link asked of the Ambient tab: a photo to open, a moment an answer of Ask the Tape comes
/// from, and how many times the tab was asked for from its top (`YapTabNavigation.rootResetToken`).
private struct AmbientLinkRequest: Equatable {
    var destination: YapWidgetLink.Destination?
    var reset: Int
    var tape: YapTapeCitation?
}

/// The Ambient tab: what is being heard right now, one day of what was heard, and the keys.
/// Meetings is the first tab, and the one Yap opens on.
///
///   Console      what is going on and the newest of it, on the housing chosen in Settings
///                (`YapAmbientDeckView`)
///   Notes        why the microphone could not be taken, and the Mac the audio goes to
///   Journal      the day, as a page:
///     Crown      the day's cover washed faintly behind its date
///     Date       which day it is, what is in it, and its cover. A tap opens the month
///     Week       a swipe looks at other weeks, a tap picks a day (`AmbientWeekStrip`)
///     A paired Mac's session, only while one is running, and which filter is on, if one is
///     Ribbon     a long day from left to right (`AmbientDayScrubber`)
///     Cards      moments, photos taken together, meetings and what was shared. A silence is the
///                space between them, and a line when it was an hour or there is a reason for it
///   Search       from the navigation bar: the field and what to look in, pinned at the top, and
///                under them what was found on every day, in place of the console and the journal
///   Dock         pinned over the tab bar: Mark, Camera, Listen, Catch-Up, Meeting
///                (`YapAmbientDockView`)
///
/// A meeting is recorded on the Meetings tab. Here it is one row that leads to it.
struct AmbientTabView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    /// Photos taken in Yap. They sit between the moments.
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @ObservedObject private var photoImport = YapLibraryImporter.shared
    @ObservedObject private var search = YapAppModel.shared.search
    /// What is typed in the search field, and what was found on every day.
    @ObservedObject private var timelineSearch = YapAppModel.shared.search.timeline

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var filter: YapAmbientFilter = .all
    @State private var expanded: Set<String> = []
    @State private var isSearching = false
    @FocusState private var searchFocused: Bool
    @State private var isConfirmingClear = false
    #if DEBUG
    @State private var isConfirmingSample = false
    #endif
    /// The photo the Visual Notes widget was tapped on, or one tapped in the day.
    @State private var openedPhoto: OpenedPhoto?
    /// A link, a text, a picture or a PDF that was shared into Yap.
    @State private var openedSaved: OpenedSaved?
    @State private var isPickingPhotos = false
    /// Every photo there is, on a page of its own.
    @State private var isShowingAllPhotos = false
    @State private var isShowingMonth = false
    /// The day whose sheet is open.
    @State private var sheetDay: SheetDay?
    @StateObject private var chords = YapDayChordModel()
    @StateObject private var selection = YapMomentSelection()
    @State private var toast: String?
    /// The line a search led to, while it is marked.
    @State private var foundTurn: UUID?
    @State private var revealing: Task<Void, Never>?
    /// How far down its day that line is.
    @State private var foundTurnY: CGFloat?
    /// The day a search or a link led to, which can be scrolled to its date however short it is.
    @State private var landedDay: String?
    @State private var dockHeight: CGFloat = 0
    /// Between the bars, and without the keyboard: read as the page is scrolled, not as a result is tapped.
    @State private var pageHeight: CGFloat = 0
    /// Without its lip. It changes with what is on the console, not as the page scrolls.
    @State private var deckHeight: CGFloat = 0

    /// The day the viewer goes through is settled as it opens: the photo it was opened on may be
    /// deleted in it, and the day is still there.
    private struct OpenedPhoto: Identifiable {
        let id: UUID
        /// Which thumbnail it grows out of.
        let group: String
        let day: String

        @MainActor init(id: UUID, group: String = "ambient") {
            self.id = id
            self.group = group
            day = YapVibesDates.dayKey(
                for: YapVisualCaptureService.shared.moment(id)?.capturedAt ?? Date(), calendar: .current
            )
        }
    }

    private struct SheetDay: Identifiable {
        let id: String
    }

    private struct OpenedSaved: Identifiable {
        let id: UUID
    }

    private var hasTimeline: Bool {
        !model.turns.isEmpty || !model.bookmarks.isEmpty || !visual.moments.isEmpty || !library.savedCards.isEmpty
    }

    /// Either says that it is on: the app's settings, or the saved ones, which count as locked when
    /// they cannot be read or do not agree. The photos and their text go by it, as what was shared
    /// does.
    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled || visual.isPrivacyLocked
    }

    /// The search has its own say: it is locked as well when the saved settings cannot be read.
    private var isSearchLocked: Bool { isPrivacyLocked || search.isLocked }
    private var isSearchShown: Bool { isSearching && !isSearchLocked }

    private var todayKey: String {
        YapVibesDates.dayKey(for: Date(), calendar: .current)
    }

    /// The day that is shown. None picked is today, so the tab moves on by itself at midnight.
    /// The timeline keeps the pick, and lets go of it the moment it no longer has that day:
    /// Privacy Lock takes away the days that had only gaps, for good, drawn in between or not.
    private var dayKey: String {
        library.ambient.selectedDay ?? todayKey
    }

    private var query: Binding<String> {
        Binding(get: { timelineSearch.query }, set: { search.searchTimeline(for: $0) })
    }

    var body: some View {
        // The pages are on the model's `ambientNavigation`, so a link to this tab can take them
        // off again (`YapAppModel.showAmbientTab`).
        NavigationStack(path: $model.ambientNavigation.path) {
            ScrollViewReader { scroller in
                timelinePage(scroller: scroller)
                    // `yap://ambient?section=visuals`, and `&id=` for one photo. Asked for
                    // again when this tab is first drawn: a link that launched Yap got here
                    // before the tab did. One handler for the link and for the tab being
                    // asked for from its top, so which comes first is never left to chance.
                    .onChange(of: AmbientLinkRequest(
                        destination: model.widgetDestination, reset: model.ambientNavigation.rootResetToken, tape: model.tapeDestination
                    ), initial: true) { before, request in
                        if let citation = request.tape, citation.kind == .moment {
                            model.tapeDestination = nil
                            openedPhoto = nil
                            openedSaved = nil
                            guard !isPrivacyLocked else { return }
                            // The day it is a row of, which for words said after midnight is the one before.
                            let day = library.ambient.dayKey(ofItem: citation.documentID)
                                ?? YapVibesDates.dayKey(for: citation.at, calendar: .current)
                            show(YapAmbientReveal(day: day, itemID: citation.documentID, turnID: citation.turnID), scroller: scroller)
                            return
                        }
                        guard case .visualNotes(let id) = request.destination else {
                            // `yap://ambient`: the timeline, not a photo opened earlier.
                            if request.reset != before.reset {
                                openedPhoto = nil
                                openedSaved = nil
                                isShowingAllPhotos = false
                            }
                            return
                        }
                        model.widgetDestination = nil
                        open(photo: id, scroller: scroller)
                    }
                    // `yap://moment/<uuid>`, for something that was heard. As with a photo, it may
                    // have been asked for before this tab was drawn.
                    .task(id: model.linkedMoment) {
                        guard let moment = model.linkedMoment else { return }
                        model.linkedMoment = nil
                        if !model.isPrivacyLockOnOrUnknown { show(day: moment.day, itemID: moment.itemID, scroller: scroller) }
                    }
            }
            // A link that leads to another tab is not left behind the photo one opened.
            .onChange(of: model.selectedTab) { _, tab in
                if tab != .ambient {
                    openedPhoto = nil
                    openedSaved = nil
                    selection.end()
                }
            }
            .yapMediaViewer(photoRequest, model: model)
            .navigationDestination(isPresented: $isShowingAllPhotos) {
                YapMomentGalleryView()
            }
            .sheet(item: $openedSaved) { saved in
                YapSavedMomentDetailView(itemID: saved.id)
                    .environmentObject(model)
                    .environmentObject(library)
            }
            .navigationDestination(for: VibeRoute.self) { route in
                switch route {
                case .day(let date):
                    VibeDayDetailView(vibes: model.vibes, date: date)
                case .meeting(let id):
                    MeetingDetailView(meetingID: id)
                case .allDays:
                    VibeAllDaysView(vibes: model.vibes)
                case .allMeetings:
                    VibeAllMeetingsView(vibes: model.vibes)
                case .pairMac:
                    MacSyncView()
                case .rhythm:
                    VibeRhythmDetailView(vibes: model.vibes)
                }
            }
        }
    }

    /// The viewer goes through the day of the photo it was opened on.
    private var photoRequest: Binding<YapMediaViewerRequest?> {
        Binding(
            get: {
                openedPhoto.map { YapMediaViewerRequest(id: $0.id, scope: .day($0.day), sourceGroup: $0.group) }
            },
            set: { if $0 == nil { openedPhoto = nil } }
        )
    }

    /// Shows the photo a widget's link named, with the page under it on the group it is in. One that has
    /// been deleted since the widget was drawn, or none, brings the timeline to its newest photo.
    private func open(photo id: UUID?, scroller: ScrollViewProxy) {
        // Read again from the saved settings: a link may come before a lock saved elsewhere is seen here.
        // Not asked of the search, which opens a moment after Yap does and would lose a widget's link.
        guard !visual.isLockedNow() else {
            openedPhoto = nil
            return visual.refreshPrivacyLock()
        }
        if let moment = visual.moment(id) {
            openedPhoto = OpenedPhoto(id: moment.id)
            land(on: moment, isUnderViewer: true, scroller: scroller)
            return
        }
        openedPhoto = nil
        if let newest = visual.moments.first {
            land(on: newest, isUnderViewer: false, scroller: scroller)
        }
    }

    /// The day a photo was taken on, with nothing filtered away from it, at the block the photo is in.
    private func land(on moment: YapVisualMoment, isUnderViewer: Bool, scroller: ScrollViewProxy) {
        guard !visual.isLockedNow() else { return visual.refreshPrivacyLock() }
        endSearch()
        filter = .all
        let day = YapVibesDates.dayKey(for: moment.capturedAt, calendar: .current)
        select(day: day)
        landedDay = day
        revealing = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, !visual.isLockedNow() else { return }
            let place = block(of: YapAmbientTimelineItem.visual(moment).id, on: day)
            withAnimation(isUnderViewer ? nil : .default) { scroller.scrollTo(place, anchor: .top) }
        }
    }

    /// Where the page is scrolled to for an item. A photo in a group is no row of its own, and a page sent
    /// to one stays where it is, without a word.
    private func block(of item: String, on day: String) -> String {
        library.ambient.blockID(ofItem: item, on: day) ?? item
    }

    private func select(day key: String) {
        library.selectAmbientDay(key == todayKey ? nil : key)
    }

    // MARK: - Page

    /// Where the timeline begins, under the console.
    private static let timelineAnchor = "ambient-timeline"
    /// The first of what was found.
    private static let searchAnchor = "ambient-search"
    private static let deckAnchor = "ambient-deck"

    private func timelinePage(scroller: ScrollViewProxy) -> some View {
        let dayKey = self.dayKey
        let day = library.ambient.day(dayKey)
        let vibesDay = model.vibes.snapshot.days.first { $0.date == dayKey }
        let deck = model.deck
        return GeometryReader { viewport in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if isSearchShown {
                    searchPage
                        .id(Self.searchAnchor)
                } else {
                    // Edge to edge, and only as tall as what it says: the day begins under it.
                    YapAmbientDeckView(
                        onOpenVisual: { openedPhoto = OpenedPhoto(id: $0.id, group: "deck") },
                        onToast: show,
                        onHeight: { deckHeight = $0 }
                    )
                    .yapDeckPullDown(deck)
                    .padding(.horizontal, -YapEditorialPalette.margin)
                    .padding(.top, -4)
                    // Over the page it stands on, so its shadow falls on what comes next.
                    .zIndex(1)
                    .id(Self.deckAnchor)

                    captureNotes

                    LazyVStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 12) {
                            AmbientDayHeader(
                                dayKey: dayKey,
                                todayKey: todayKey,
                                day: day,
                                vibesDay: isPrivacyLocked ? nil : vibesDay,
                                isPrivacyLocked: isPrivacyLocked,
                                earlier: library.ambient.day(before: dayKey, today: todayKey),
                                later: library.ambient.day(after: dayKey, today: todayKey),
                                onSelect: turn(to:),
                                onOpenMonth: openMonth,
                                onOpenVibes: isPrivacyLocked || vibesDay == nil ? nil : { openVibes(dayKey) }
                            )
                            AmbientWeekStrip(
                                timeline: library.ambient, selected: dayKey, today: todayKey, vibesDays: model.vibes.snapshot.days,
                                isPrivacyLocked: isPrivacyLocked, onSelect: turn(to:)
                            )
                            // Seven of them are as wide as the cards under them, with the numbers in line.
                            .padding(.horizontal, -4)
                            if chords.day == dayKey, filter == .all, !isPrivacyLocked {
                                AmbientDayChordRow(chord: chords.chord) { openSheet(dayKey) }
                                    .padding(.top, -4)
                            }
                        }
                        .padding(.top, 12)
                        // The day's cover, washed faintly behind the date and the week. It rises out of
                        // the canvas under the deck, and has no edge of its own against it.
                        .background(alignment: .top) {
                            YapCoverCrownBackdrop(
                                seed: dayKey,
                                reference: isPrivacyLocked ? nil : vibesDay?.artwork,
                                palette: isPrivacyLocked ? nil : vibesDay?.displayPalette,
                                localCoverFilename: isPrivacyLocked ? nil : vibesDay?.localCoverFilename,
                                height: 220,
                                risesFromCanvas: true,
                                strength: scheme == .dark ? 0.22 : 0.18
                            )
                            .padding(.horizontal, -YapEditorialPalette.margin - 8)
                            .allowsHitTesting(false)
                        }
                        .id(Self.timelineAnchor)

                        // Not for the Mac that is on the deck already. A tap puts it there.
                        if let remote = model.remoteMacSession, remote.macID != model.ambientDeckDevice.macID {
                            YapRemoteMacSessionCard(session: remote).compact()
                                .contentShape(Rectangle())
                                .onTapGesture { showOnDeck(remote.macID, scroller: scroller) }
                                .accessibilityAction { showOnDeck(remote.macID, scroller: scroller) }
                                .accessibilityHint("Shows it on the deck")
                                .padding(.top, 12)
                        }

                        if filter != .all, !isPrivacyLocked {
                            filterLine(day)
                        }

                        // A few things are a glance down the page: it takes more for a map of them to help.
                        let hasRibbon = !isPrivacyLocked && filter == .all
                            && day.items.lazy.filter({ !$0.isQuiet }).count >= AmbientDayScrubber.worthwhile
                        if hasRibbon {
                            AmbientDayScrubber(
                                dayKey: dayKey,
                                items: day.items,
                                isLive: dayKey == todayKey && model.isAmbientListening && !model.isAmbientPaused,
                                accent: scrubberAccent(vibesDay)
                            ) { id in
                                withAnimation(.snappy(duration: 0.28)) {
                                    scroller.scrollTo(block(of: id, on: dayKey), anchor: .top)
                                }
                            }
                            .padding(.top, 6)
                        }

                        if isPrivacyLocked {
                            lockPanel
                                .padding(.top, 16)
                        }

                        let isWall = filter == .visuals && !isPrivacyLocked
                        let wall = isWall ? visual.moments(onDay: dayKey, calendar: .current) : []
                        if !wall.isEmpty {
                            visualsHeader
                            YapMomentDayGrid(moments: wall, selection: selection) { openedPhoto = OpenedPhoto(id: $0.id) }
                                .yapFollowsViewer { scroller.scrollTo("grid-\($0)", anchor: .top) }
                        }
                        // Nothing private gets as far as a row under the lock, and a row would refuse it.
                        // The pictures shared into Yap follow the ones taken in it.
                        let blocks = isPrivacyLocked
                            ? library.ambient.blocks(on: dayKey).filter(\.isShownUnderPrivacyLock)
                            : library.ambient.blocks(on: dayKey, filter: filter).filter { !isWall || !$0.isTakenInYap }
                        // A day with nothing but gaps is still an empty one. They say why, under it.
                        if !isPrivacyLocked, wall.isEmpty, blocks.allSatisfy(\.isAside), filter != .activity || blocks.isEmpty {
                            emptyState(day)
                        }
                        if !blocks.isEmpty {
                            journal(blocks, on: dayKey, palette: vibesDay?.displayPalette)
                                .padding(.top, hasRibbon || (filter != .all && !isPrivacyLocked) ? 4 : 16)
                                .yapFollowsViewer { id in
                                    if let moment = visual.moment(id) {
                                        scroller.scrollTo(block(of: YapAmbientTimelineItem.visual(moment).id, on: dayKey), anchor: .top)
                                    }
                                }
                        }
                        if isWall, !visual.moments.isEmpty {
                            YapAllPhotosRow(count: visual.moments.count) { isShowingAllPhotos = true }
                                .padding(.top, 6)
                        }
                    }
                    // A day that is shorter than the page could not be scrolled to its date: a cut-off
                    // piece of the console would stay over it.
                    .frame(minHeight: landedDay == dayKey ? max(0, viewport.size.height - dockHeight - 20) : nil, alignment: .top)
                    .coordinateSpace(.named(YapFoundTurnPlaceKey.day))
                    .onPreferenceChange(YapFoundTurnPlaceKey.self) { foundTurnY = $0 }
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 4)
        }
        .yapFloatingBarClearance()
        .scrollDismissesKeyboard(.interactively)
        // Here whatever is scrolled under it: what is looked for, where, and the ways out.
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSearchShown { searchBar(scroller: scroller) }
        }
        // Another search starts at its first result.
        .onChange(of: [timelineSearch.words, timelineSearch.scope.rawValue]) { _, _ in
            if isSearchShown { scroller.scrollTo(Self.searchAnchor, anchor: .top) }
        }
        // Before the bars: the housing goes on from the dock under the tab bar.
        .safeAreaInset(edge: .bottom, spacing: 0) { dock }
        // The navigation bar is the housing's only while the housing is under it. The tab
        // bar always has the dock over it.
        .yapDeckScrollBars(deck, holdsTop: isSearchShown, viewport: viewport.size.height, deckHeight: deckHeight, holdsTabBar: true)
        // What was found, here or in the search of everything.
        .task(id: model.ambientReveal) {
            guard let reveal = model.ambientReveal else { return }
            model.ambientReveal = nil
            show(reveal, scroller: scroller)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        }
        .background {
            YapEditorialPalette.canvas.ignoresSafeArea()
        }
        .navigationTitle("Ambient")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The one magnifying glass. While it is searching, the field has it.
            if !isSearching, !isSearchLocked {
                ToolbarItem(placement: .topBarTrailing) { searchButton(scroller: scroller) }
            }
            if !isPrivacyLocked, !isSearching {
                ToolbarItem(placement: .topBarTrailing) {
                    AmbientViewMenu(
                        filter: $filter,
                        bookmarked: day.bookmarkedCount,
                        visuals: day.visualCount,
                        // Only when Trace has something to show, and so never under Privacy Lock.
                        activity: showsActivity ? library.ambient.activityCount(on: dayKey) : nil,
                        offersSubtitles: hasTimeline && !isSearchLocked && YapAppleOfflineTranslator.isSupported
                    )
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu
            }
        }
        .yapLibraryPicker(isPresented: $isPickingPhotos, onPicked: bringIn)
        // What the lock hides is not searched either.
        .onChange(of: isSearchLocked) { _, locked in
            if locked { endSearch() }
            if locked { selection.end() }
            if locked { filter = .all }
            if locked { isShowingMonth = false }
            if locked { sheetDay = nil }
        }
        .onChange(of: filter) { _, _ in selection.end() }
        .onChange(of: dayKey) { _, _ in selection.end() }
        // Its tab goes with the last of it, as it does with the lock.
        .onChange(of: showsActivity) { _, shows in
            if !shows, filter == .activity { filter = .all }
        }
        .sheet(isPresented: $isShowingMonth) {
            AmbientMonthSheet(timeline: library.ambient, selected: dayKey, today: todayKey, onSelect: turn(to:))
        }
        .sheet(item: $sheetDay) { YapDaySheetView(day: $0.id, app: model) }
        .onAppear { chords.follow(model) }
        .sheet(isPresented: $model.isShowingCatchUpSheet) {
            QuickCatchUpSheetView()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
        }
    }

    private func turn(to day: String) {
        // A lock that was saved elsewhere takes the private days away before one of them is picked.
        if visual.isLockedNow() { visual.refreshPrivacyLock() }
        // One day fades into the other. Nothing slides.
        withAnimation(.easeInOut(duration: 0.2)) {
            select(day: day)
            landedDay = nil
            expanded = []
        }
    }

    /// Read again from the saved settings: the lock may have come on since the date was drawn.
    private func openMonth() {
        guard !visual.isLockedNow() else { return visual.refreshPrivacyLock() }
        isShowingMonth = true
    }

    /// Everything on it is private: asked of the saved settings again.
    private func openSheet(_ day: String) {
        guard !visual.isLockedNow() else { return visual.refreshPrivacyLock() }
        YapHaptics.light()
        sheetDay = SheetDay(id: day)
    }

    /// What Vibes has of the day is private too.
    private func openVibes(_ day: String) {
        guard !visual.isLockedNow() else { return visual.refreshPrivacyLock() }
        model.ambientNavigation.path.append(.day(day))
    }

    /// The moments on the ribbon are the day's own accent when the day has a cover, and
    /// the caret orange when it has none.
    private func scrubberAccent(_ day: YapVibesDay?) -> Color {
        day?.coverAccent ?? YapEditorialPalette.accent
    }

    /// Turns the deck to a paired Mac and brings it back into view.
    private func showOnDeck(_ macID: UUID, scroller: ScrollViewProxy) {
        guard model.pairedMacStatuses.contains(where: { $0.macID == macID }) else { return }
        YapHaptics.light()
        withAnimation(.snappy(duration: 0.35)) {
            model.showOnAmbientDeck(.pairedMac(macID))
            scroller.scrollTo(Self.deckAnchor, anchor: .top)
        }
    }

    private func show(_ message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if toast == message { toast = nil }
        }
    }

    // MARK: - Dock

    /// The keys, and just over them what one of them did. While something is typed into the
    /// search field the keyboard is where they were, and they are not stacked on top of it.
    private var dock: some View {
        VStack(spacing: 0) {
            if !searchFocused {
                YapAmbientDockView(onToast: show)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
        .overlay(alignment: .top) {
            // No height of its own at the dock's top edge, so it stands on it.
            VStack(spacing: 0) {
                if selection.isActive {
                    YapMomentSelectionBar(selection: selection)
                        .fixedSize()
                        .padding(.bottom, 10)
                        .transition(.opacity)
                }
                if let toast = toast ?? selection.toast {
                    YapEditorialToast(message: toast)
                        .fixedSize()
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
            }
            .frame(height: 0, alignment: .bottom)
        }
        .animation(.snappy(duration: 0.2), value: toast)
        .animation(.snappy(duration: 0.2), value: selection.toast)
        .animation(.snappy(duration: 0.2), value: selection.isActive)
    }

    // MARK: - Status

    /// What Yap is doing, which decides what the bar says and offers.
    private enum CaptureState: Equatable {
        case idle
        case ambient
        case meeting
    }

    private var captureState: CaptureState {
        if model.activeMeeting != nil { return .meeting }
        return model.isAmbientListening ? .ambient : .idle
    }

    /// Directly under the console, where they are seen without scrolling: why the microphone
    /// could not be taken, and that the audio goes to a paired Mac, when it does.
    @ViewBuilder
    private var captureNotes: some View {
        YapGhostPill(ghost: model.ghost)
        if model.ambientStatusMessage != nil || streamingLine != nil || model.isGhostPaused {
            VStack(alignment: .leading, spacing: 8) {
                if model.isGhostPaused {
                    YapGhostPausedBanner(isMeeting: model.activeMeeting != nil)
                }
                if let message = model.ambientStatusMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(YapJournalType.notice)
                        .foregroundStyle(YapTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ambient_status_message")
                }
                if let streamingLine {
                    Text(streamingLine)
                        .font(YapJournalType.notice)
                        .foregroundStyle(YapEditorialPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 14)
        }
    }

    /// Where the audio goes, when it leaves this iPhone. While it stays here there is
    /// nothing to say.
    ///
    /// It says what is true of the connection: straight to the paired Mac, over the user's
    /// own network. Yap Sync is plain HTTP with a pairing token on the local network (it is
    /// only encrypted where Tailscale carries it), so this does not call it encrypted.
    private var streamingLine: String? {
        model.ambientStreamingMacName.map { mac in
            "Streaming live audio straight to \(mac) over your own network. Falls back to this iPhone if it goes offline."
        }
    }

    // MARK: - Search

    private func searchButton(scroller: ScrollViewProxy) -> some View {
        Button {
            YapHaptics.light()
            beginSearch(scroller: scroller)
        } label: {
            Image(systemName: "magnifyingglass")
        }
        .accessibilityLabel("Search Every Day")
        .accessibilityIdentifier("ambient_search_button")
    }

    /// What is looked for and where, pinned over what was found.
    private func searchBar(scroller: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            YapEditorialSearchField(
                prompt: "Search every day",
                text: query,
                isFocused: $searchFocused,
                onCancel: {
                    endSearch()
                    scroller.scrollTo(Self.deckAnchor, anchor: .top)
                }
            )
            .accessibilityIdentifier("ambient_search_field")
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 12)
            YapSearchScopeStrip(scopes: YapSearchScope.timeline, board: timelineSearch)
        }
        .background(YapEditorialPalette.canvas)
        .overlay(alignment: .bottom) { YapHairline() }
    }

    private func beginSearch(scroller: ScrollViewProxy) {
        // Read again here: the settings may say so before the app does.
        guard search.mayShow else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        stopRevealing()
        landedDay = nil
        isSearching = true
        search.prepare()
        Task { @MainActor in
            // The field has to be there to be typed into.
            try? await Task.sleep(for: .milliseconds(50))
            guard isSearchShown else { return }
            scroller.scrollTo(Self.searchAnchor, anchor: .top)
            searchFocused = true
        }
    }

    private func endSearch() {
        stopRevealing()
        search.searchTimeline(for: "")
        timelineSearch.clear()
        searchFocused = false
        isSearching = false
    }

    private func stopRevealing() {
        revealing?.cancel()
        revealing = nil
        foundTurn = nil
    }

    // MARK: - Filter

    private var showsActivity: Bool { library.ambient.hasTrace }

    /// `Bookmarked · 3`, and the way out of it. Without this a filtered day looks like an empty one.
    private func filterLine(_ day: YapAmbientDay) -> some View {
        let count = switch filter {
        case .all: 0
        case .bookmarked: day.bookmarkedCount
        case .visuals: day.visualCount
        case .activity: library.ambient.activityCount(on: day.key)
        }
        return HStack(spacing: 12) {
            Text(count > 0 ? "\(filter.rawValue) · \(count)" : filter.rawValue)
                .foregroundStyle(YapEditorialPalette.ink)
                .accessibilityIdentifier("ambient_filter_line")
            Spacer(minLength: 0)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { filter = .all }
            } label: {
                Text("Show All")
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ambient_filter_show_all")
        }
        .font(.yap(15, .medium, relativeTo: .subheadline, limit: 2).monospacedDigit())
        .frame(minHeight: 44)
        .padding(.top, 6)
    }

    /// How many are selected, and the way in and out of selecting.
    private var visualsHeader: some View {
        HStack {
            Text(selection.isActive ? (selection.ids.isEmpty ? "Select Items" : "\(selection.ids.count) Selected") : "")
                .font(.yap(14, .semibold, relativeTo: .subheadline))
                .foregroundStyle(YapEditorialPalette.ink)
            Spacer(minLength: 0)
            Button {
                selection.isActive ? selection.end() : selection.begin()
            } label: {
                Text(selection.isActive ? "Cancel" : "Select")
                    .font(.yap(14, .medium, relativeTo: .subheadline))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ambient_visual_select")
        }
    }

    // MARK: - Privacy Lock

    /// All there is of a day under the lock, but for its meetings: that it is locked, and the way out. It
    /// is the same on a day with nothing in it, and says nothing of how much there is or when it was.
    private var lockPanel: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.yap(22, .semibold, relativeTo: .title2, limit: 1.5))
                .foregroundStyle(YapEditorialPalette.ink2)
                .accessibilityHidden(true)
            Text("Hidden by Privacy Lock")
                .font(YapJournalType.headline)
                .foregroundStyle(YapEditorialPalette.ink)
                .multilineTextAlignment(.center)
            YapAmbientUnlockMenu {
                HStack(spacing: 5) {
                    Text("Unlock")
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
                .font(.yap(15, .medium, relativeTo: .subheadline, limit: 2))
                .foregroundStyle(YapEditorialPalette.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(YapEditorialPalette.control, in: Capsule())
                .contentShape(Capsule())
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 28)
        .ambientJournalCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_lock_banner")
    }

    // MARK: - Journal

    private func journal(_ blocks: [YapAmbientJournalBlock], on day: String, palette: YapVibesPalette?) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(blocks) { block in
                // One view a block whichever kind it is, so the lazy stack can count them without
                // building them.
                VStack(alignment: .leading, spacing: 0) {
                    row(block, context: block.item.flatMap { library.ambient.context(of: $0.id, on: day) }, palette: palette)
                }
                .id(block.id)
            }
        }
        .environment(\.yapFoundTurn, foundTurn)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_rail")
    }

    private func row(_ block: YapAmbientJournalBlock, context: String?, palette: YapVibesPalette?) -> some View {
        AmbientRailRow(
            block: block,
            isExpanded: expanded.contains(block.id),
            isPrivacyLocked: isPrivacyLocked,
            wash: palette?.dominant.color,
            context: context,
            onToggle: {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.28)) {
                    if expanded.contains(block.id) {
                        expanded.remove(block.id)
                    } else {
                        expanded.insert(block.id)
                    }
                }
            },
            onOpenPhoto: { openedPhoto = OpenedPhoto(id: $0.id) },
            onOpenSaved: { openedSaved = OpenedSaved(id: $0.id) },
            onOpenMeeting: { meeting in
                if meeting.isRecording {
                    model.showMeetingsTab(.meetings, route: .live)
                } else {
                    model.ambientNavigation.path.append(.meeting(meeting.id))
                }
            },
            onToast: show
        )
    }

    private var searchPage: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if !isPrivacyLocked, !timelineSearch.words.isEmpty {
                YapAskTheTapeRow(question: timelineSearch.words)
                    .padding(.bottom, 8)
            }
            if !timelineSearch.isAsking {
                YapSearchNote(
                    title: "Find Any Moment",
                    detail: "Everything Ambient heard, your meetings and photos, on every day this iPhone keeps.")
            } else {
                searchResults()
            }
        }
    }

    /// Every line said, photo and meeting that has the words, on every day, newest first.
    @ViewBuilder
    private func searchResults() -> some View {
        let related = isPrivacyLocked || ![.all, .ambient, .thisDay].contains(timelineSearch.scope) ? [] : search.relatedMoments
        if timelineSearch.isUnavailable {
            YapSearchNote(title: "Search Isn’t Ready", detail: "Yap is still putting its index together. Try again in a moment.")
        } else if let results = timelineSearch.results {
            if results.isEmpty, related.isEmpty {
                if timelineSearch.isAnswered {
                    YapSearchNote(
                        title: timelineSearch.words.isEmpty ? "Nothing Yet" : "No Matches",
                        detail: timelineSearch.words.isEmpty ? YapSearchNote.nothingWhileLocked : timelineSearch.scope == .thisDay
                            ? "Nothing on this day matches “\(timelineSearch.words)”."
                            : "Nothing heard or photographed matches “\(timelineSearch.words)”.")
                        .accessibilityIdentifier("ambient_search_empty")
                }
            } else {
                ForEach(results.days) { day in
                    YapSearchHeader(title: YapMeetingLibrary.dayLabel(day.day))
                    ForEach(day.hits) { hit in
                        YapSearchHitRow(hit: hit) {
                            YapHaptics.light()
                            searchFocused = false
                            model.jumpToSearchHit(hit)
                        }
                    }
                }
                if results.isCut {
                    Text("These are the newest \(results.hits.count). Type more to find older ones.")
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .padding(.top, 14)
                        .accessibilityIdentifier("ambient_search_cut")
                }
                if !related.isEmpty {
                    YapRelatedHeader()
                    ForEach(related) { moment in
                        YapRelatedMomentRow(moment: moment) {
                            model.ambientReveal = YapAmbientReveal(
                                day: moment.day, itemID: moment.itemID, turnID: moment.turnID.flatMap(UUID.init(uuidString:)))
                        }
                    }
                }
            }
        }
    }

    /// Read again from the saved settings each time: Privacy Lock may have come on since the tap.
    private var canShowFound: Bool { search.mayShow && !model.isPrivacyLockOnOrUnknown }

    /// Shows what a Spotlight moment link led to: its day, with the moment expanded and scrolled into view.
    private func show(day: String, itemID: String, scroller: ScrollViewProxy) {
        endSearch()
        guard canShowFound else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        filter = .all
        select(day: day)
        landedDay = day
        expanded.insert(itemID)
        revealing = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, canShowFound else { return }
            withAnimation { scroller.scrollTo(block(of: itemID, on: day), anchor: .top) }
        }
    }

    /// Shows what a search led to: its day, with the moment it is in open at that very line.
    private func show(_ reveal: YapAmbientReveal, scroller: ScrollViewProxy) {
        endSearch()
        guard canShowFound else { return YapVisualCaptureService.shared.refreshPrivacyLock() }
        filter = .all
        select(day: reveal.day)
        landedDay = reveal.day
        if let item = reveal.itemID, reveal.turnID != nil { expanded.insert(item) }
        foundTurn = reveal.turnID
        revealing = Task { @MainActor in
            // The day has to be laid out before it can be scrolled, and the moment opened.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, canShowFound else { return }
            // A line that is said early in its day is shown from the date down. SwiftUI goes back to where
            // it was sent last when the page changes, so it is not sent to the moment on the way there.
            let isLine = reveal.turnID != nil
            let place = reveal.itemID.map { block(of: $0, on: reveal.day) }
            scroller.scrollTo(isLine ? Self.timelineAnchor : place ?? Self.timelineAnchor, anchor: .top)
            switch reveal.opening {
            case .photo(let id)?: openedPhoto = OpenedPhoto(id: id)
            case .saved(let id)?: openedSaved = OpenedSaved(id: id)
            case nil: break
            }
            guard let turn = reveal.turnID else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, canShowFound else { return }
            // In the middle, but only from below it: from above, the console would come down with it.
            if foundTurnY.map({ $0 > (pageHeight - dockHeight) / 2 }) ?? true {
                // Far down the day its moment is not laid out yet, and the line is not there to go to.
                if foundTurnY == nil, let place {
                    scroller.scrollTo(place, anchor: .top)
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, canShowFound else { return }
                }
                withAnimation(.snappy(duration: 0.3)) { scroller.scrollTo(turn, anchor: .center) }
            }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.6)) { foundTurn = nil }
        }
    }

    // MARK: - Empty

    private var isCapturing: Bool {
        model.isAmbientListening || model.activeMeeting != nil
    }

    /// Whoever or whatever paused it: somebody's Ghost Mode, the Pause button, a call.
    private var isCapturePaused: Bool {
        isCapturing && (model.isAmbientPaused || (model.activeMeeting != nil && model.isMeetingPaused))
    }

    @ViewBuilder
    private func emptyState(_ day: YapAmbientDay) -> some View {
        VStack(spacing: 8) {
            if filter == .activity {
                Text("No Activity")
                    .font(YapJournalType.headline)
                Text("Nothing was noted on this day.")
                    .font(YapJournalType.excerpt)
                    .foregroundStyle(YapEditorialPalette.ink2)
            } else if !day.isEmpty {
                // The day has something; the filter shows none of it.
                Text(filter == .bookmarked ? "No Bookmarks" : "No Photos")
                    .font(YapJournalType.headline)
                Text(filter == .bookmarked
                    ? "Tap Mark while Yap is listening, or Bookmark on a moment."
                    : "Snap a whiteboard or a slide and it sits here in the day.")
                    .font(YapJournalType.excerpt)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .multilineTextAlignment(.center)
            } else if dayKey == todayKey {
                Text(isCapturePaused ? "Paused" : isCapturing ? "Listening" : "Nothing Saved Yet Today")
                    .font(YapJournalType.headline)
                Text(isCapturePaused ? "Nothing is recorded while paused." : isCapturing
                    ? "What's said shows up here, a moment at a time."
                    : "Tap Listen and leave the iPhone out. Yap keeps what is said as moments you can come back to.")
                    .font(YapJournalType.excerpt)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                #if DEBUG
                if !hasTimeline {
                    Button("Load Sample Day") {
                        model.seedSampleConversation()
                    }
                    .buttonStyle(YapMatteButtonStyle())
                    .padding(.top, 8)
                    .accessibilityIdentifier("ambient_empty_load_sample")
                }
                #endif
            } else {
                Text("Nothing Saved")
                    .font(YapJournalType.headline)
                Text("Nothing was heard or photographed on this day.")
                    .font(YapJournalType.excerpt)
                    .foregroundStyle(YapEditorialPalette.ink2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 40)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_empty_state")
    }

    // MARK: - Photos From the Library

    private var importButton: some View {
        Button {
            isPickingPhotos = true
        } label: {
            Label("Import Photos", systemImage: "photo.badge.plus")
        }
        .disabled(photoImport.isImporting)
        .accessibilityHint("Adds photos from your library to Ambient")
        .accessibilityIdentifier("ambient_import_photos")
    }

    /// Up to five photos, each in the timeline as soon as it has been read. They are filed under
    /// now, when they were added: iOS does not say when they were taken.
    private func bringIn(_ picked: [PhotosPickerItem]) {
        Task { @MainActor in
            let outcome = await photoImport.bringIn(picked).outcome
            if outcome.isComplete { YapHaptics.success() } else { YapHaptics.warning() }
            show(outcome.message)
            AccessibilityNotification.Announcement(outcome.message).post()
        }
    }

    // MARK: - More

    private var moreMenu: some View {
        Menu {
            Section { importButton }
            if captureState != .meeting {
                // Ambient Listening, if on, carries on underneath: nothing is interrupted.
                Button {
                    YapHaptics.medium()
                    if model.startMeeting(titled: "") {
                        model.showMeetingsTab(.meetings, route: .live)
                    }
                } label: {
                    Label(captureState == .ambient ? "Promote to Meeting" : "Record Meeting", systemImage: "record.circle")
                }
                .accessibilityIdentifier("meeting_toggle_button")
            }
            if dayKey != todayKey {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { library.selectAmbientDay(nil) }
                } label: {
                    Label("Go to Today", systemImage: "calendar")
                }
            }
            if !isPrivacyLocked, library.ambient.cardSource(on: dayKey)?.isEmpty == false {
                Button {
                    openSheet(dayKey)
                } label: {
                    Label("Day Sheet", systemImage: "rectangle.grid.2x2")
                }
                .accessibilityIdentifier("ambient_day_sheet")
            }
            if hasTimeline, !isPrivacyLocked, YapAskTheTapeRow.isOffered {
                Button {
                    YapAskTheTapeService.shared.present()
                } label: {
                    Label("Ask the Tape", systemImage: "text.magnifyingglass")
                }
                .accessibilityIdentifier("ambient_ask_the_tape")
            }
            Section {
                Toggle(isOn: Binding(
                    get: { isPrivacyLocked },
                    set: { model.setPrivacyLockEnabled($0) }
                )) {
                    Label("Privacy Lock", systemImage: "lock")
                }
                // The menu's own check mark. The app's switch style is no use in a menu.
                .toggleStyle(.automatic)
                .accessibilityIdentifier("ambient_privacy_lock_toggle")
                Button {
                    model.openSettings(.ambient)
                } label: {
                    Label("Ambient Settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("ambient_open_settings")
            }
            #if DEBUG
            // Debug builds only. It replaces the timeline, so it asks first when there is one.
            Button {
                if hasTimeline {
                    isConfirmingSample = true
                } else {
                    model.seedSampleConversation()
                }
            } label: {
                Label("Load Sample Moments & Meetings", systemImage: "text.bubble")
            }
            // Debug builds only: the card a paired Mac's session shows, to look at.
            Button {
                model.setSampleRemoteMacSession(model.remoteMacSession == nil ? .debugSample : nil)
            } label: {
                Label(
                    model.remoteMacSession == nil ? "Show Sample Mac Session" : "Hide Sample Mac Session",
                    systemImage: "desktopcomputer"
                )
            }
            #endif
            if hasTimeline || library.ambient.hasGaps {
                // On its own, away from what is tapped every day.
                Section {
                    Button(role: .destructive) {
                        isConfirmingClear = true
                    } label: {
                        Label("Clear Timeline", systemImage: "trash")
                    }
                }
            }
        } label: {
            // The toolbar draws its own circle around the item.
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("ambient_more_menu")
        .confirmationDialog(
            "Clear Timeline?",
            isPresented: $isConfirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear Timeline", role: .destructive) {
                model.clearAmbientTurns()
                visual.clearTimelinePhotos()
            }
        } message: {
            Text(visual.moments.isEmpty && library.savedCards.isEmpty
                ? "Every turn and marked moment is removed from this iPhone, meeting transcripts and audio included. This can't be undone."
                : "Every turn, marked moment, photo and shared item is removed from this iPhone, meeting transcripts and audio included. This can't be undone.")
        }
        #if DEBUG
        .confirmationDialog(
            "Replace Timeline with Sample?",
            isPresented: $isConfirmingSample,
            titleVisibility: .visible
        ) {
            Button("Replace Timeline", role: .destructive) {
                model.seedSampleConversation()
            }
        } message: {
            Text("The turns captured so far are overwritten by three scripted days. Debug builds only.")
        }
        #endif
    }
}

// MARK: - Day Header

/// **Monday** Dec 21, what is in the day, and its cover at the end. A tap on the date opens the month.
/// To VoiceOver it is one heading, and swiping up or down on it goes to the day after or before.
private struct AmbientDayHeader: View {
    let dayKey: String
    let todayKey: String
    let day: YapAmbientDay
    let vibesDay: YapVibesDay?
    let isPrivacyLocked: Bool
    let earlier: String?
    let later: String?
    let onSelect: (String) -> Void
    let onOpenMonth: () -> Void
    /// The day's page in Vibes, when Vibes has the day. Never under Privacy Lock.
    let onOpenVibes: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onOpenMonth) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        title
                            .tracking(-0.5)
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            .minimumScaleFactor(0.75)
                        if !isPrivacyLocked {
                            Image(systemName: "chevron.down")
                                .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.4))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    summary
                        .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not disabled under the lock: that would gray the date out.
            .allowsHitTesting(!isPrivacyLocked)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(strong) \(light). \(spokenSummary)")
            .accessibilityHint(isPrivacyLocked ? "" : "Shows the month")
            .accessibilityAddTraits(.isHeader)
            .accessibilityAction { if !isPrivacyLocked { onOpenMonth() } }
            .accessibilityAdjustableAction { direction in
                if let next = direction == .increment ? later : earlier { onSelect(next) }
            }
            .accessibilityIdentifier("ambient_day_header")

            // With nowhere to go it is a picture, and no button to VoiceOver either.
            if let onOpenVibes {
                Button(action: onOpenVibes) { cover.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show Day in Vibes")
                    .accessibilityIdentifier("ambient_day_vibes")
            } else {
                cover.accessibilityHidden(true)
            }
        }
    }

    private var cover: some View {
        YapEditorialCoverSleeve(
            seed: dayKey,
            reference: vibesDay?.artwork,
            palette: vibesDay?.displayPalette,
            localCoverFilename: vibesDay?.localCoverFilename,
            style: .ambientSmall,
            glyph: vibesDay?.glyph ?? "waveform",
            isLocked: vibesDay?.hidesCover == true || isPrivacyLocked
        )
    }

    private var title: Text {
        Text("\(Text(strong).font(YapJournalType.dayStrong)) \(Text(light))").font(YapJournalType.dayLight)
    }

    private var date: Date { YapVibesDates.date(fromDayKey: dayKey, calendar: .current) ?? Date() }

    /// **Today**, **Yesterday** or the weekday.
    private var strong: String {
        let label = YapMeetingLibrary.dayLabel(dayKey)
        return label == "Today" || label == "Yesterday" ? label : date.formatted(.dateTime.weekday(.wide))
    }

    /// `Dec 21`, with the year when it is another one.
    private var light: String {
        dayKey.prefix(4) == todayKey.prefix(4)
            ? date.formatted(.dateTime.month(.abbreviated).day()) : date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private var summary: Text {
        let parts = isPrivacyLocked ? [] : day.journalSummary
        guard !parts.isEmpty else {
            return Text(spokenSummary).font(YapJournalType.summary).foregroundStyle(YapEditorialPalette.ink2)
        }
        return parts.reduce(Text(verbatim: "")) { line, part in
            Text("\(line)\(Text(verbatim: part.text).font(part.isStrong ? YapJournalType.summaryStrong : YapJournalType.summary).foregroundStyle(part.isStrong ? YapEditorialPalette.ink : YapEditorialPalette.ink2))")
        }
    }

    private var spokenSummary: String {
        if isPrivacyLocked { return "Hidden by Privacy Lock" }
        let line = day.journalSummaryText
        if !line.isEmpty { return line }
        return dayKey == todayKey ? "Nothing saved yet" : "Nothing saved"
    }
}

// MARK: - View Menu

/// What of the day is shown, and whether its words have subtitles. A view of its own, so that the
/// translations do not have the page drawn again.
private struct AmbientViewMenu: View {
    @Binding var filter: YapAmbientFilter
    let bookmarked: Int
    let visuals: Int
    /// `nil` when Trace has nothing on any day.
    let activity: Int?
    let offersSubtitles: Bool

    @ObservedObject private var translation = YapOfflineTranslationService.shared

    var body: some View {
        Menu {
            Picker("Show", selection: $filter) {
                Text("All").tag(YapAmbientFilter.all)
                Text(title("Bookmarked", bookmarked)).tag(YapAmbientFilter.bookmarked)
                Text(title("Visuals", visuals)).tag(YapAmbientFilter.visuals)
                if let activity { Text(title("Activity", activity)).tag(YapAmbientFilter.activity) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if offersSubtitles {
                Section {
                    Toggle(isOn: $translation.subtitles.isEnabled) {
                        Label("Subtitles", systemImage: "captions.bubble")
                    }
                    // The menu's own check mark. The app's switch style is no use in a menu.
                    .toggleStyle(.automatic)
                    .accessibilityIdentifier("subtitles_toggle")
                    Picker("Subtitles In", selection: $translation.subtitles.target) {
                        YapTranslationLanguageChoices()
                    }
                    .pickerStyle(.menu)
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
        }
        .accessibilityLabel("View")
        .accessibilityValue(filter.rawValue)
        .accessibilityIdentifier("ambient_view_menu")
    }

    private func title(_ name: String, _ count: Int) -> String { count > 0 ? "\(name), \(count)" : name }
}

#if DEBUG
extension YapRemoteMacSession {
    /// A session to look at the card with. Debug builds only.
    static var debugSample: YapRemoteMacSession {
        YapRemoteMacSession(
            macID: UUID(),
            macName: "Mac Studio",
            status: YapRemoteMacStatus(
                macName: "Mac Studio",
                mode: .meeting,
                startedAt: Date().addingTimeInterval(-862).timeIntervalSince1970,
                markCount: 2,
                recentLine: "Let's lock the scope for Friday and ship the keyboard first.",
                updatedAt: Date().timeIntervalSince1970
            )
        )
    }
}
#endif
