import SwiftUI
import YapCore

/// What a link asked of the Ambient tab: a photo to open, and how many times the tab was
/// asked for from its top (`YapTabNavigation.rootResetToken`).
private struct AmbientLinkRequest: Equatable {
    var destination: YapWidgetLink.Destination?
    var reset: Int
}

/// The Ambient tab, where Yap opens: one day of what was heard, as a timeline.
///
///   Crown        the day's cover washed across the top, behind the navigation bar
///   Day          the sleeve with the date, a step to the day before and after, the day's count
///   Status       the caret and the clock while listening; Listen, Mark, Catch-Up, Snap
///   A paired Mac's session, only while one is running
///   Filter       All · Bookmarked · Visuals
///   Scrubber     the day from left to right: moments, meetings, and now
///   Rail         moments, photos and meetings down a hairline, quiet stretches between them
///
/// A meeting is recorded on the Meetings tab. Here it is one row that leads to it.
struct AmbientTabView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    /// Photos taken in Yap. They sit on the rail between the moments.
    @ObservedObject private var visual = YapVisualCaptureService.shared

    /// `yyyy-MM-dd`. `nil` is today, so the tab moves on by itself at midnight.
    @State private var selectedDay: String?
    @State private var filter: YapAmbientFilter = .all
    @State private var expanded: Set<String> = []
    @State private var query = ""
    @State private var isSearching = false
    @FocusState private var searchFocused: Bool
    @State private var isConfirmingClear = false
    #if DEBUG
    @State private var isConfirmingSample = false
    #endif
    /// The photo the Visual Notes widget was tapped on, or one tapped on the rail.
    @State private var openedPhoto: OpenedPhoto?
    @State private var toast: String?

    private struct OpenedPhoto: Identifiable {
        let id: UUID
    }

    /// Every day gone through for the words searched for. Kept until the days or the words
    /// are others: the page is drawn again for much else.
    private struct Search: Equatable {
        var days: [YapAmbientDay]
        var query: String
    }
    @State private var searchMemo = YapMemo<Search, [YapAmbientDay]>()

    private var hasTimeline: Bool {
        !model.turns.isEmpty || !model.bookmarks.isEmpty || !visual.moments.isEmpty
    }

    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled
    }

    private var todayKey: String {
        YapVibesDates.dayKey(for: Date(), calendar: .current)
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
                        destination: model.widgetDestination, reset: model.ambientNavigation.rootResetToken
                    ), initial: true) { before, request in
                        guard case .visualNotes(let id) = request.destination else {
                            // `yap://ambient`: the timeline, not a photo opened earlier.
                            if request.reset != before.reset {
                                openedPhoto = nil
                            }
                            return
                        }
                        model.widgetDestination = nil
                        open(photo: id, scroller: scroller)
                    }
            }
            // A link that leads to another tab is not left behind the photo one opened.
            .onChange(of: model.selectedTab) { _, tab in
                if tab != .ambient {
                    openedPhoto = nil
                }
            }
            // The same sheet a photo's row opens.
            .sheet(item: $openedPhoto) { photo in
                YapVisualMomentDetailView(momentID: photo.id)
                    .environmentObject(model)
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
                }
            }
        }
    }

    /// Shows the photo a widget's link named. One that has been deleted since the widget
    /// was drawn, or none, brings the timeline to its newest photo.
    private func open(photo id: UUID?, scroller: ScrollViewProxy) {
        if let moment = visual.moment(id) {
            openedPhoto = OpenedPhoto(id: moment.id)
            return
        }
        openedPhoto = nil
        if let newest = visual.moments.first {
            // The day it was taken on, with nothing filtered away from it.
            query = ""
            filter = .all
            select(day: YapVibesDates.dayKey(for: newest.capturedAt, calendar: .current))
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                withAnimation {
                    scroller.scrollTo(YapAmbientTimelineItem.visual(newest).id, anchor: .top)
                }
            }
        }
    }

    private func select(day key: String) {
        selectedDay = key == todayKey ? nil : key
    }

    // MARK: - Page

    private func timelinePage(scroller: ScrollViewProxy) -> some View {
        let todayKey = todayKey
        let dayKey = selectedDay ?? todayKey
        let steps = YapAmbientDaySteps(shown: dayKey, today: todayKey, days: library.ambientDays)
        let day = library.ambientDay(dayKey) ?? YapAmbientDay(key: dayKey, items: [])
        let vibesDay = model.vibes.snapshot.days.first { $0.date == dayKey }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                AmbientDayHeader(
                    dayKey: dayKey,
                    todayKey: todayKey,
                    day: day,
                    vibesDay: vibesDay,
                    isPrivacyLocked: isPrivacyLocked,
                    earlier: steps.earlier,
                    later: steps.later,
                    onSelect: { key in
                        withAnimation(.snappy(duration: 0.22)) {
                            select(day: key)
                            expanded = []
                        }
                    },
                    onOpenVibes: vibesDay == nil ? nil : { model.ambientNavigation.path.append(.day(dayKey)) }
                )

                statusBar
                    .padding(.top, 16)

                if let remote = model.remoteMacSession {
                    YapRemoteMacSessionCard(session: remote)
                        .padding(.top, 14)
                }

                filterBar(day)
                    .padding(.top, 18)

                if isSearching, !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    searchResults(scroller: scroller)
                } else {
                    if !day.isEmpty || dayKey == todayKey && model.isAmbientListening {
                        let isLive = dayKey == todayKey && model.isAmbientListening
                        let shown = AmbientDayScrubber.Shown(
                            day: day, isLive: isLive, accent: scrubberAccent(vibesDay)
                        )
                        YapStable(shown) {
                            AmbientDayScrubber(
                                dayKey: dayKey, items: day.items, isLive: isLive, accent: shown.accent
                            ) { id in
                                withAnimation(.snappy(duration: 0.3)) {
                                    filter = .all
                                    scroller.scrollTo(id, anchor: .top)
                                }
                            }
                        }
                        .frame(height: 46)
                        .padding(.top, 14)
                    }

                    let shown = YapAmbientTimeline.filtered(day.items, by: filter)
                    if shown.isEmpty {
                        emptyState(day, isToday: dayKey == todayKey)
                    } else {
                        rail(shown, palette: vibesDay?.displayPalette)
                            .padding(.top, 12)
                    }
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                YapEditorialPalette.canvas
                YapCoverCrownBackdrop(
                    seed: dayKey,
                    reference: vibesDay?.artwork,
                    palette: vibesDay?.displayPalette,
                    localCoverFilename: vibesDay?.localCoverFilename,
                    height: 300
                )
            }
            .ignoresSafeArea()
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationTitle("Ambient")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu
            }
        }
        .overlay(alignment: .top) {
            if let toast {
                YapEditorialToast(message: toast)
                    .padding(.top, 6)
            }
        }
        .animation(.snappy(duration: 0.2), value: toast)
        .sheet(isPresented: $model.isShowingCatchUpSheet) {
            QuickCatchUpSheetView()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
        }
    }

    /// The moments on the scrubber are the day's own accent when the day has a cover, and
    /// the caret orange when it has none.
    private func scrubberAccent(_ day: YapVibesDay?) -> Color {
        guard let day, day.artwork != nil || day.localCoverFilename != nil, let palette = day.palette else {
            return YapEditorialPalette.accent
        }
        return palette.accent.color
    }

    private func show(_ message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if toast == message { toast = nil }
        }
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

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                statusLine
                Spacer(minLength: 6)
                primaryControl
            }

            HStack(spacing: 16) {
                if model.canMarkMoment {
                    Button {
                        model.markMoment()
                        show("Moment Marked")
                    } label: {
                        Label("Mark", systemImage: "bookmark")
                    }
                    .accessibilityLabel("Mark Moment")
                    .accessibilityIdentifier("ambient_mark_moment_button")
                }
                Button {
                    model.refreshCatchUp()
                    model.isShowingCatchUpSheet = true
                } label: {
                    Label("Catch Up", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityHint("Summarizes the last few minutes")
                .accessibilityIdentifier("ambient_open_catchup_button")
                Button {
                    visual.openCamera(from: .ambientTab)
                } label: {
                    Label("Snap", systemImage: "camera.viewfinder")
                }
                .accessibilityLabel("Snap Whiteboard")
                .accessibilityIdentifier("ambient_snap_button")
                Spacer(minLength: 0)
                if hasTimeline, !isSearching, !isPrivacyLocked {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { isSearching = true }
                        searchFocused = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .frame(width: 36, alignment: .trailing)
                    }
                    .accessibilityLabel("Search Timeline")
                    .accessibilityIdentifier("ambient_search_button")
                }
            }
            .buttonStyle(YapQuietActionStyle(emphasized: true))

            if isSearching {
                YapEditorialSearchField(
                    prompt: "Search what was heard",
                    text: $query,
                    isFocused: $searchFocused,
                    onCancel: {
                        query = ""
                        searchFocused = false
                        withAnimation(.snappy(duration: 0.2)) { isSearching = false }
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityIdentifier("ambient_search_field")
            }

            if let message = model.ambientStatusMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(YapTheme.danger)
                    .accessibilityIdentifier("ambient_status_message")
            }
            Text(privacyLine)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .animation(.snappy(duration: 0.2), value: captureState)
    }

    /// The caret and the clock while Yap is listening; a quiet line while it is not.
    @ViewBuilder
    private var statusLine: some View {
        switch captureState {
        case .idle:
            VStack(alignment: .leading, spacing: 1) {
                Text("Not Listening")
                    .font(.yap(15, .semibold, relativeTo: .subheadline))
                Text(routeCaption)
                    .font(.yap(12, relativeTo: .caption1))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .ambient:
            HStack(spacing: 8) {
                YapAmbientCaret(animate: !model.speechService.isAmbientCapturePaused)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(model.speechService.isAmbientCapturePaused ? "Paused" : "Listening")
                            .font(.yap(15, .semibold, relativeTo: .subheadline))
                        if let since = model.ambientListeningSince, !model.speechService.isAmbientCapturePaused {
                            YapTicker(anchor: since) { now in
                                Text(YapElapsedFormat.clock(now.timeIntervalSince(since)))
                                    .font(.yap(14, mono: true, relativeTo: .subheadline, limit: 1.2))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(model.speechService.isAmbientCapturePaused ? "The microphone is in use elsewhere" : routeCaption)
                        .font(.yap(12, relativeTo: .caption1))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(model.speechService.isAmbientCapturePaused ? "Ambient Listening paused" : "Ambient Listening")
        case .meeting:
            HStack(spacing: 8) {
                YapPulsingDot(isActive: !model.isMeetingPaused)
                VStack(alignment: .leading, spacing: 1) {
                    YapTicker(anchor: model.meetingClockAnchor, isRunning: model.isMeetingClockRunning) { now in
                        Text("\(model.isMeetingPaused ? "Meeting Paused" : "Recording Meeting") \(YapElapsedFormat.clock(model.meetingElapsed(at: now) ?? 0))")
                            .font(.yap(15, .semibold, relativeTo: .subheadline).monospacedDigit())
                    }
                    Text(model.activeMeeting?.title ?? "")
                        .font(.yap(12, relativeTo: .caption1))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// One thing to do first: start listening, stop, or go to the meeting.
    @ViewBuilder
    private var primaryControl: some View {
        switch captureState {
        case .idle:
            Button {
                YapHaptics.light()
                model.toggleAmbientListening()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(YapEditorialPalette.accentInk)
                        .frame(width: 7, height: 7)
                    Text("Listen")
                }
            }
            .buttonStyle(YapRecordButtonStyle())
            .accessibilityLabel("Start Ambient Listening")
            .accessibilityIdentifier("ambient_toggle_button")
        case .ambient:
            Button {
                YapHaptics.light()
                model.toggleAmbientListening()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(YapMatteButtonStyle())
            .accessibilityLabel("Stop Ambient Listening")
            .accessibilityIdentifier("ambient_toggle_button")
        case .meeting:
            Button {
                model.showMeetingsTab(.meetings, route: .live)
            } label: {
                HStack(spacing: 4) {
                    Text("Open")
                    Image(systemName: "arrow.right").imageScale(.small)
                }
            }
            .buttonStyle(YapMatteButtonStyle())
            .accessibilityLabel("Open Live Meeting")
            .accessibilityIdentifier("ambient_open_meeting_button")
        }
    }

    /// "On device · Parakeet", or the Mac the audio is streamed to.
    private var routeCaption: String {
        if let mac = model.ambientStreamingMacName {
            return "Streaming · \(mac)"
        }
        switch model.effectiveSpeechEngine {
        case .parakeetLocal: return "On device · Parakeet"
        case .appleOnDevice: return "On device · Apple Speech"
        }
    }

    /// Where the audio really goes right now.
    ///
    /// It says what is true of the connection: straight to the paired Mac, over the user's
    /// own network. Yap Sync is plain HTTP with a pairing token on the local network (it is
    /// only encrypted where Tailscale carries it), so this does not call it encrypted.
    private var privacyLine: String {
        if let mac = model.ambientStreamingMacName {
            return "Streaming live audio straight to \(mac) over your own network. Falls back to this iPhone if it goes offline."
        }
        return "Audio is processed on this iPhone and is never uploaded."
    }

    // MARK: - Filter

    /// "All   Bookmarked 3   Visuals 2" over a rule the chosen word sits on.
    private func filterBar(_ day: YapAmbientDay) -> some View {
        HStack(spacing: 20) {
            YapTextFilterTab(title: "All", selected: filter == .all) {
                withAnimation(.snappy(duration: 0.2)) { filter = .all }
            }
            .accessibilityIdentifier("ambient_filter_all")
            YapTextFilterTab(title: "Bookmarked", count: day.bookmarkedCount, selected: filter == .bookmarked) {
                withAnimation(.snappy(duration: 0.2)) { filter = .bookmarked }
            }
            .accessibilityIdentifier("ambient_filter_bookmarked")
            YapTextFilterTab(title: "Visuals", count: day.visualCount, selected: filter == .visuals) {
                withAnimation(.snappy(duration: 0.2)) { filter = .visuals }
            }
            .accessibilityIdentifier("ambient_filter_visuals")
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) { YapHairline() }
    }

    // MARK: - Rail

    private func rail(_ items: [YapAmbientTimelineItem], palette: YapVibesPalette?) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                let shown = AmbientRailRow.Shown(
                    item: item,
                    isExpanded: expanded.contains(item.id),
                    isPrivacyLocked: isPrivacyLocked,
                    wash: palette?.dominant.color,
                    isReadingText: item.visualID.map(visual.readingIDs.contains) ?? false,
                    showsPhotoCovers: model.settings.useRealPhotoDayCovers
                )
                YapStable(shown) {
                    AmbientRailRow(
                        shown: shown,
                        model: model,
                        onToggle: {
                            withAnimation(.snappy(duration: 0.24)) {
                                if expanded.contains(item.id) {
                                    expanded.remove(item.id)
                                } else {
                                    expanded.insert(item.id)
                                }
                            }
                        },
                        onOpenPhoto: { openedPhoto = OpenedPhoto(id: $0.id) },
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
                .id(item.id)
            }
        }
        // The rail itself: one hairline down the whole day, behind every row's mark.
        .background(alignment: .topLeading) {
            Rectangle()
                .fill(YapEditorialPalette.hairline)
                .frame(width: 0.5)
                .padding(.leading, AmbientRailMetrics.railX)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_rail")
    }

    /// Every day's moments, meetings and photos that have the words searched for.
    @ViewBuilder
    private func searchResults(scroller: ScrollViewProxy) -> some View {
        let search = Search(days: library.ambientDays, query: query)
        let found = searchMemo.value(for: search) {
            search.days.compactMap { day -> YapAmbientDay? in
                let items = YapAmbientTimeline.search(day.items.filter { !$0.isQuiet }, for: search.query)
                return items.isEmpty ? nil : YapAmbientDay(key: day.key, items: items)
            }
        }
        if found.isEmpty {
            VStack(spacing: 6) {
                Text("No Matches")
                    .font(.yap(16, .semibold, relativeTo: .headline))
                Text("Nothing heard or photographed matches “\(query)”.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 44)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("ambient_search_empty")
        } else {
            ForEach(found) { day in
                Text(YapMeetingLibrary.dayLabel(day.key))
                    .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(.secondary)
                    .padding(.top, 18)
                    .padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                rail(day.items, palette: nil)
            }
        }
    }

    // MARK: - Empty

    private var isCapturing: Bool {
        model.isAmbientListening || model.activeMeeting != nil
    }

    @ViewBuilder
    private func emptyState(_ day: YapAmbientDay, isToday: Bool) -> some View {
        VStack(spacing: 8) {
            if !day.isEmpty {
                // The day has something; the filter shows none of it.
                Text(filter == .bookmarked ? "No Bookmarks" : "No Photos")
                    .font(.yap(16, .semibold, relativeTo: .headline))
                Text(filter == .bookmarked
                    ? "Tap Mark while Yap is listening, or Bookmark on a moment."
                    : "Snap a whiteboard or a slide and it sits here in the day.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if isToday {
                Text(isCapturing ? "Listening" : "Nothing Saved Yet Today")
                    .font(.yap(17, .semibold, relativeTo: .headline))
                Text(isCapturing
                    ? "What's said shows up here, a moment at a time."
                    : "Tap Listen and leave the iPhone out. Yap keeps what is said as moments you can come back to.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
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
                    .font(.yap(17, .semibold, relativeTo: .headline))
                Text("Nothing was heard or photographed on this day.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 48)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_empty_state")
    }

    // MARK: - More

    private var moreMenu: some View {
        Menu {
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
            if selectedDay != nil {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { selectedDay = nil }
                } label: {
                    Label("Go to Today", systemImage: "calendar")
                }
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
            if hasTimeline {
                Button(role: .destructive) {
                    isConfirmingClear = true
                } label: {
                    Label("Clear Timeline", systemImage: "trash")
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
            Text(visual.moments.isEmpty
                ? "Every turn and marked moment is removed from this iPhone, meeting transcripts included. This can't be undone."
                : "Every turn, marked moment and photo is removed from this iPhone, meeting transcripts included. This can't be undone.")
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

/// The sleeve with the date: the day's cover, which day it is, what is in it, and a step
/// to the day before and the day after.
private struct AmbientDayHeader: View {
    let dayKey: String
    let todayKey: String
    let day: YapAmbientDay
    let vibesDay: YapVibesDay?
    let isPrivacyLocked: Bool
    let earlier: String?
    let later: String?
    let onSelect: (String) -> Void
    /// The day's page in Vibes, when Vibes has the day.
    let onOpenVibes: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            step("chevron.left", to: earlier, label: "Previous Day")

            Button {
                onOpenVibes?()
            } label: {
                HStack(spacing: 12) {
                    YapEditorialCoverSleeve(
                        seed: dayKey,
                        reference: vibesDay?.artwork,
                        palette: vibesDay?.displayPalette,
                        localCoverFilename: vibesDay?.localCoverFilename,
                        style: .ambientSmall,
                        glyph: vibesDay?.glyph ?? "waveform"
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.yap(20, .bold, relativeTo: .title3, limit: 1.3))
                            .tracking(-0.4)
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text(stats)
                            .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onOpenVibes == nil)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title). \(stats)")
            .accessibilityHint(onOpenVibes == nil ? "" : "Shows this day in Vibes")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("ambient_day_header")

            step("chevron.right", to: later, label: "Next Day")
        }
        .padding(.horizontal, -8)
        .padding(.top, 6)
    }

    /// "Today · Dec 20".
    private var title: String {
        let label = YapMeetingLibrary.dayLabel(dayKey)
        guard label == "Today" || label == "Yesterday",
              let date = YapVibesDates.date(fromDayKey: dayKey, calendar: .current) else { return label }
        return "\(label) · \(date.formatted(.dateTime.month(.abbreviated).day()))"
    }

    private var stats: String {
        if isPrivacyLocked, !day.isEmpty { return "Hidden by Privacy Lock" }
        let line = day.statsLine
        if !line.isEmpty { return line }
        return dayKey == todayKey ? "Nothing saved yet" : "Nothing saved"
    }

    private func step(_ symbol: String, to key: String?, label: String) -> some View {
        Button {
            if let key {
                YapHaptics.light()
                onSelect(key)
            }
        } label: {
            Image(systemName: symbol)
                .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.2))
                .foregroundStyle(key == nil ? Color.secondary.opacity(0.3) : Color.secondary)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(key == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(symbol == "chevron.left" ? "ambient_day_previous" : "ambient_day_next")
    }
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
