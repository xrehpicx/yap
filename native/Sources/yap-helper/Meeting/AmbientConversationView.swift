import AppKit
import SwiftUI

// MARK: - Focused conversation reader

/// What the focused reader opens on: one ambient moment, and optionally the time inside it that
/// was clicked (an open loop, the playhead). A new value means a new jump, even to the same time.
struct AmbientConversationFocus: Equatable {
    let sessionId: String
    let timestampSeconds: Double?
    /// Whether it plays from that time. When not, the playhead goes there and waits.
    var autoplay = true
    /// The turn to mark, when it is known. Otherwise the one nearest to the time.
    var segmentId: String? = nil
    var nonce = UUID()
    var epoch = PlaybackHandoff.epoch

    /// Not once a meeting was picked up from another device since: it opens paused after all.
    var plays: Bool { autoplay && epoch == PlaybackHandoff.epoch }
}

/// One ambient moment read on its own, inside the Ambient tab: a calm editorial page instead of
/// the multitrack meeting view. A long episode with several conversations in it opens scoped to
/// the one that was clicked, with a pill per conversation (and `All`) to switch in one click.
/// Playback is the hardware deck beside it, or a single slim strip in a window too small for the
/// deck, and never runs past the conversation being read.
struct AmbientConversationView: View {
    let moment: AmbientTimelineMoment
    let doc: MeetingTranscriptDocument?
    /// True once loading finished without a transcript.
    let isMissing: Bool
    /// Bumped by the timeline every time transcripts and saved quotes are reloaded.
    let revision: Int
    let quotes: [MeetingMoment]
    /// Room cues heard inside this moment.
    let cues: [AmbientTimelineCue]
    /// Every cue, for de-duplicating sound events against live room cues.
    let allCues: [AmbientTimelineCue]
    let profiles: [SpeakerVoiceprintStore.Entry]
    let store: AppStore
    @ObservedObject var player: MeetingAudioPlayer
    @ObservedObject var playhead: MeetingAudioPlayer.PlayheadClock
    let focus: AmbientConversationFocus
    let previewPlayback: AmbientTimelinePreview.Playback?
    let unlockedSession: UnlockedAmbientSession?
    var dayPalette: CoverColorPalette? = nil
    /// Photos a paired iPhone took during this moment, set into the transcript where they were
    /// taken. A photo taken after the last committed turn of a conversation that is still going
    /// comes last.
    var photos: [AmbientSyncedPhoto] = []
    /// Opens one of those photos large.
    var onOpenPhoto: (AmbientSyncedPhoto) -> Void = { _ in }
    /// Files dropped on this Mac, camera snaps and screen grabs attached during this moment.
    var attachments: [AmbientLocalAttachment] = []
    var attachmentPrivacy: AmbientLocalAttachmentPrivacy = .open
    var onDeleteAttachment: (AmbientLocalAttachment) -> Void = { _ in }
    let onBack: () -> Void
    let onForget: () -> Void

    @Environment(\.colorScheme) private var scheme
    /// The conversation being read; nil reads the whole episode.
    @State private var chapterIndex: Int?
    @State private var appliedFocus: UUID?
    @State private var highlightedId: String?
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    @State private var hoveringTitle = false
    @State private var copied = false
    @State private var pendingAudioTime: Double?
    /// Whether it plays from `pendingAudioTime` once the audio is there.
    @State private var pendingAutoplay = true
    @State private var triedLoading = false
    @State private var cache: Derived?
    @State private var searchResult: (key: SearchKey, rows: [Row])?
    /// The hardware look chosen in Settings, for the playback platter beside the transcript.
    @AppStorage(HardwareDeckStyle.storageKey) private var deckStyleRaw = HardwareDeckStyle.default.rawValue
    /// A turn the platter asked the transcript to scroll to.
    @State private var platterScrollTarget: String?

    /// Seconds of air kept around a conversation when it is scoped.
    nonisolated static let scopePad: Double = 1
    static let skipSeconds: Double = 10
    static let horizontalPadding: CGFloat = 26

    struct Derived {
        let key: String
        let clock: AmbientMomentClock
        let lines: [AmbientTranscriptLine]
        let chapters: [AmbientConversationChapter]
        let speakerList: [AmbientSpeakerInfo]
        let speakers: [String: AmbientSpeakerInfo]
        var colors: [String: Color]
        let bookmarkedIds: Set<String>
        let bookmarkedStarts: [Double]
        let stripKey: String
        var index = MeetingTimelineIndex([])
        var pages: [Int: Page] = [:]
        var focusSegment: MeetingSegment?
        /// Who spoke when, for the playback platter: worked out once per load, not per frame.
        var deckArcs: [PlaybackSpeakerArc] = []
        /// Marks, photos and attached files at their times round the platter's rim.
        var deckPins: [PlaybackPin] = []
    }

    /// Scoped rows and speaker durations live only for this reader's current document.
    struct Page {
        var rows: [Row] = []
        var speakers: [(AmbientSpeakerInfo, Double)] = []
        var runs: [MeetingSoundRun] = []
        var strip = AmbientSeekStrip.Summary([])
    }

    private struct SearchKey: Equatable {
        let revision: String
        let chapter: Int
        let query: String
    }

    /// The part of the moment on screen: transcript-time bounds and the clock the strip and
    /// labels read (chapter-relative when scoped). Audio is always mapped through `Derived.clock`.
    private struct Scope {
        let lo: Double
        let hi: Double
        let viewClock: AmbientMomentClock
        let chapter: AmbientConversationChapter?

        func contains(_ t: Double) -> Bool { t >= lo - 0.01 && t <= hi + 0.01 }
    }

    /// One row of the reader.
    enum Row: Identifiable {
        case line(AmbientTranscriptLine)
        /// The start of a conversation when reading the whole episode, after `quiet` seconds of
        /// silence (nil for the first one).
        case chapterBreak(AmbientConversationChapter, quiet: Double?)

        var id: String {
            switch self {
            case .line(let line): return line.id
            case .chapterBreak(let chapter, _): return "break-\(chapter.id)"
            }
        }
    }

    private var isThis: Bool { player.sessionId == moment.id }
    private var directory: URL { URL(fileURLWithPath: moment.record.directoryPath, isDirectory: true) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Derived data

    private var derivedKey: String {
        "\(moment.id)|\(revision)|\(doc == nil ? 0 : 1)|\(cues.count)|\(allCues.count)|\(quotes.count)|\(profiles.count)|\(scheme == .dark ? "d" : "l")|\(AmbientMomentDrawer.photoKey(photos))|\(AmbientMomentDrawer.attachmentKey(attachments))"
    }

    private var derived: Derived {
        if let cache, cache.key == derivedKey { return cache }
        return Derived(
            key: "", clock: AmbientMomentClock(total: moment.durationSeconds), lines: [],
            chapters: [], speakerList: [], speakers: [:], colors: [:], bookmarkedIds: [], bookmarkedStarts: [],
            stripKey: moment.id)
    }

    private func prepare() async {
        guard let doc else { cache = nil; return }
        let key = derivedKey
        let moment = moment, cues = cues, allCues = allCues, quotes = quotes, revision = revision
        let timestamp = focus.timestampSeconds, segmentId = focus.segmentId
        let photos = photos, attachments = attachments
        let result = await PageLoading.run {
            var prepared = Self.makeDerived(doc: doc, key: key, moment: moment, cues: cues, allCues: allCues,
                             quotes: quotes, revision: revision, photos: photos, attachments: attachments)
            prepared.focusSegment = segmentId.flatMap { id in doc.segments.first { $0.id == id } }
            if prepared.focusSegment == nil, let timestamp,
               let id = AmbientTimelineStore.segmentId(nearest: timestamp, in: doc.segments) {
                prepared.focusSegment = doc.segments.first { $0.id == id }
            }
            return prepared
        }
        guard !Task.isCancelled else { return }
        var ready = result
        for speaker in ready.speakers.values {
            ready.colors[speaker.id] = MeetingSpeakerPalette.textColor(
                MeetingSpeakerPalette.color(
                    forLabel: speaker.name, fallbackIndex: speaker.index, isYou: speaker.isYou, profiles: profiles),
                isYou: speaker.isYou, scheme: scheme)
        }
        // The platter: every turn in its speaker's colour, and everything pinned to the moment.
        let clock = ready.clock
        ready.deckArcs = PlaybackDeckContent.arcs(
            segments: doc.segments, origin: clock.base, duration: clock.total
        ) { ready.colors[$0.speakerId] ?? Color.white.opacity(0.6) }
        var pins: [PlaybackPin] = quotes.map {
            PlaybackPin(id: "mark-\($0.id)", time: clock.display($0.timestampSeconds), content: .mark)
        }
        pins += photos.map {
            PlaybackPin(
                id: "photo-\($0.id)",
                time: clock.display(AmbientTimelineStore.photoTime(for: $0, sessionStart: moment.start, clock: clock)),
                content: .photo($0))
        }
        pins += attachments.map {
            PlaybackPin(
                id: "file-\($0.id)",
                time: clock.display(AmbientTimelineStore.attachmentTime(for: $0, sessionStart: moment.start, clock: clock)),
                content: .attachment($0))
        }
        ready.deckPins = pins
        cache = ready
    }

    nonisolated static func makeDerived(
        doc: MeetingTranscriptDocument, key: String, moment: AmbientTimelineMoment,
        cues: [AmbientTimelineCue], allCues: [AmbientTimelineCue], quotes: [MeetingMoment], revision: Int,
        photos: [AmbientSyncedPhoto] = [], attachments: [AmbientLocalAttachment] = []
    ) -> Derived {
        let clock = AmbientMomentClock(doc: doc, fallbackDuration: moment.durationSeconds)
        let runs = AmbientTimelineStore.soundRuns(for: doc, sessionStart: moment.start, cues: allCues)
        let lines = AmbientTimelineStore.transcriptLines(
            doc: doc, runs: runs, cues: cues, sessionStart: moment.start, clock: clock, photos: photos,
            attachments: attachments)
        let speakerList = AmbientSpeakerInfo.list(for: doc)
        let tagged = doc.segments.reduce(0) { $0 + ($1.moodEmotion == nil ? 0 : 1) }
        var result = Derived(
            key: key,
            clock: clock,
            lines: lines,
            chapters: AmbientTimelineStore.chapters(for: doc, sessionStart: moment.start),
            speakerList: speakerList,
            speakers: Dictionary(speakerList.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            colors: [:],
            bookmarkedIds: Set(quotes.compactMap(\.segmentId)),
            bookmarkedStarts: quotes.filter { $0.segmentId == nil }.map(\.timestampSeconds),
            stripKey: "\(moment.id)|\(revision)|\(doc.segments.count)|\(tagged)", index: MeetingTimelineIndex(doc.segments))
        let all = Self.scope(result, chapterIndex: nil)
        result.pages[-1] = Page(rows: wholeEpisodeRows(derived: result, scope: all),
                                speakers: speakerList.map { ($0, $0.seconds) }, runs: runs.filter { all.contains($0.start) },
                                strip: .init(doc.segments))
        if result.chapters.count >= 2 {
            // A photo taken in the quiet between two conversations is in neither one's span. It
            // goes with the nearer one, so every photo can be found from some conversation.
            let scopes = result.chapters.map { Self.scope(result, chapterIndex: $0.index) }
            var strays: [Int: [AmbientTranscriptLine]] = [:]
            for line in lines where line.isVisual && !scopes.contains(where: { $0.contains(line.time) }) {
                let nearest = scopes.indices.min { a, b in
                    Self.distance(from: line.time, to: scopes[a]) < Self.distance(from: line.time, to: scopes[b])
                }
                if let nearest { strays[result.chapters[nearest].index, default: []].append(line) }
            }
            // Lines are sorted. Walk the episode once, preserving one second of padding per chapter.
            var cursor = 0
            for chapter in result.chapters {
                if Task.isCancelled { break }
                let scope = Self.scope(result, chapterIndex: chapter.index)
                while cursor < lines.count, lines[cursor].time < scope.lo - 0.01 { cursor += 1 }
                let start = cursor
                while cursor < lines.count, lines[cursor].time <= scope.hi + 0.01 { cursor += 1 }
                var seconds: [String: Double] = [:]
                for seg in chapter.segments { seconds[seg.speakerId, default: 0] += max(0, seg.end - seg.start) }
                let speakers = speakerList.compactMap { speaker in seconds[speaker.id].map { (speaker, $0) } }
                    .sorted { $0.1 > $1.1 }
                let slice = lines[start..<cursor]
                // Strays sit wholly before or wholly after the span, in the order they were taken.
                let stray = strays[chapter.index] ?? []
                let before = stray.filter { $0.time < scope.lo }
                let after = stray.filter { $0.time >= scope.lo }
                result.pages[chapter.index] = Page(rows: (before + slice + after).map(Row.line), speakers: speakers,
                    runs: slice.compactMap { if case .sound(let run) = $0 { return run }; return nil },
                    strip: .init(chapter.segments))
            }
        }
        return result
    }

    /// How far `time` is outside a scope: zero inside it.
    nonisolated private static func distance(from time: Double, to scope: Scope) -> Double {
        time < scope.lo ? scope.lo - time : (time > scope.hi ? time - scope.hi : 0)
    }

    private func scope(_ derived: Derived) -> Scope {
        Self.scope(derived, chapterIndex: chapterIndex)
    }

    nonisolated private static func scope(_ derived: Derived, chapterIndex: Int?) -> Scope {
        let clock = derived.clock
        guard derived.chapters.count >= 2, let i = chapterIndex, derived.chapters.indices.contains(i) else {
            return Scope(lo: clock.base, hi: clock.base + clock.total, viewClock: clock, chapter: nil)
        }
        let chapter = derived.chapters[i]
        let lo = max(clock.base, chapter.startSeconds - Self.scopePad)
        let hi = max(lo + 1, chapter.endSeconds + Self.scopePad)
        let firstAudio = clock.base + clock.audioOffset
        let viewClock = AmbientMomentClock(
            base: lo, audioOffset: min(hi - lo, max(0, firstAudio - lo)), total: hi - lo)
        return Scope(lo: lo, hi: hi, viewClock: viewClock, chapter: chapter)
    }

    // MARK: Body

    var body: some View {
        let derived = self.derived
        let scope = self.scope(derived)
        let clock = derived.clock
        let playhead: Double? = isThis && player.isAvailable && (player.isPlaying || player.currentTime > 0)
            ? clock.transcriptTime(forAudio: player.currentTime) : nil

        return GeometryReader { geo in
        let deckLayout: DeckLayout = derived.key.isEmpty
            ? .rail
            : DeckLayout.resolve(design: deckStyle.playbackDesignSize, available: geo.size, reserve: 420)
        HStack(spacing: 0) {
        PlaybackDeckColumn(
            layout: deckLayout,
            style: deckStyle,
            content: deckContent(derived: derived),
            actions: deckActions(derived: derived, playhead: playhead),
            player: player,
            platterTime: { audio in
                guard isThis, player.isAvailable, player.isPlaying || audio > 0 else { return nil }
                return clock.display(clock.transcriptTime(forAudio: audio))
            },
            isThis: isThis,
            privacy: attachmentPrivacy,
            photoPreviewImages: store.ambientPreview?.photoImages ?? [:],
            attachmentPreviewImages: store.attachments.previewImages)
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    topBar(scope: scope, derived: derived)
                        .padding(.horizontal, Self.horizontalPadding - 4)
                        .padding(.top, 14)
                        .padding(.bottom, 12)

                    VStack(alignment: .leading, spacing: 12) {
                        titleRow
                        if derived.chapters.count >= 2 {
                            chapterBar(derived: derived)
                        }
                        // The deck is the player. The bar stands in for it in a window too small for one.
                        if !derived.key.isEmpty, deckLayout == .rail {
                            audioBar(derived: derived, scope: scope, playhead: playhead)
                        }
                        if !derived.key.isEmpty {
                            speakerAndSearchRow(derived: derived, scope: scope)
                        }
                    }
                    .padding(.horizontal, Self.horizontalPadding)
                    .padding(.bottom, 10)
                }
                .animation(.easeInOut(duration: 0.35), value: dayPalette)

                Rectangle()
                    .fill(dayPalette?.hairlineColor(for: scheme) ?? Surface.faintHairline(scheme))
                    .frame(height: dayPalette != nil ? 0.75 : 0.5)

                content(derived: derived, scope: scope, playhead: playhead)
            }
            .onChange(of: "\(focus.nonce)|\(derived.key)", initial: true) { _, _ in
                applyFocus(proxy: proxy)
            }
            .onChange(of: platterScrollTarget) { _, target in
                guard let target else { return }
                platterScrollTarget = nil
                withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(target, anchor: .center) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if let previewPlayback, previewPlayback.sessionId == moment.id {
                player.applyPreviewState(
                    sessionId: moment.id, duration: previewPlayback.duration,
                    currentTime: previewPlayback.currentTime, micBins: previewPlayback.bins, sysBins: [])
            }
        }
        .task(id: derivedKey) { await prepare() }
        .task(id: searchKey(derived, scope)) {
            let key = searchKey(derived, scope)
            guard !key.revision.isEmpty, !key.query.isEmpty, let doc else { searchResult = nil; return }
            let rows = await PageLoading.run {
                (derived.pages[key.chapter]?.rows ?? []).filter { row in
                    guard !Task.isCancelled else { return false }
                    // A photo is found by its caption, by what was read in it, or by its kind.
                    if case .line(.photo(let photo, _)) = row { return photo.matches(key.query) }
                    // Something attached on this Mac is found by its name or its kind.
                    if case .line(.attachment(let attachment, _)) = row { return attachment.matches(key.query) }
                    guard case .line(.turn(let seg)) = row else { return false }
                    let name = derived.speakers[seg.speakerId]?.name ?? doc.resolvedLabel(for: seg.speakerId)
                    return seg.text.lowercased().contains(key.query) || name.lowercased().contains(key.query)
                }
            }
            if !Task.isCancelled { searchResult = (key, rows) }
        }
        .onChange(of: player.isAvailable) { _, available in
            if available, isThis, let start = pendingAudioTime {
                pendingAudioTime = nil
                player.go(to: start, autoplay: pendingAutoplay)
            }
        }
        .onChange(of: player.isLoading) { _, isLoading in
            if !isLoading, isThis, !player.isAvailable { pendingAudioTime = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .yapHandoffWillOpen)) { _ in pendingAutoplay = false }
        .onChange(of: self.playhead.currentTime) { _, _ in stopAtScopeEnd() }
    }

    // MARK: Playback platter

    private var deckStyle: HardwareDeckStyle {
        store.playbackDeckPreviewStyle ?? HardwareDeckStyle.resolve(deckStyleRaw)
    }

    /// What the platter draws: the whole moment, whichever conversation is in view.
    private func deckContent(derived: Derived) -> PlaybackDeckContent {
        let noAudio = isThis && triedLoading && !player.isLoading && !player.isAvailable && pendingAudioTime == nil
        var content = PlaybackDeckContent()
        content.duration = derived.clock.total
        content.arcs = derived.deckArcs
        content.pins = derived.deckPins
        content.hasAudio = !noAudio
        content.marks = quotes.count
        return content
    }

    private func deckActions(derived: Derived, playhead: Double?) -> PlaybackDeckActions {
        let clock = derived.clock
        let whole = Self.scope(derived, chapterIndex: nil)
        // The platter is the whole moment: a seek outside the conversation in view shows it all.
        func transcriptTime(_ platter: Double) -> Double {
            clock.base + min(clock.total, max(0, platter))
        }
        func seek(_ platter: Double, commit: Bool) {
            let t = max(transcriptTime(platter), clock.base + clock.audioOffset)
            if !self.scope(derived).contains(t) { chapterIndex = nil }
            if isThis, player.isAvailable, let audio = clock.audioTime(for: t) {
                player.seek(to: audio)
            } else if commit {
                play(fromTranscript: t, clock: clock)
            }
            guard commit, let doc, let id = AmbientTimelineStore.segmentId(nearest: t, in: doc.segments) else { return }
            highlightedId = id
            platterScrollTarget = Self.turnAnchor(id)
        }
        let head = playhead.map { clock.display($0) } ?? 0
        var actions = PlaybackDeckActions()
        actions.togglePlay = { togglePlay(scope: self.scope(derived).chapter == nil ? whole : self.scope(derived), clock: clock) }
        actions.seek = { time, commit in seek(time, commit: commit) }
        actions.skip = { delta in seek(head + delta, commit: true) }
        actions.mark = {
            guard let doc else { return }
            let t = transcriptTime(head)
            guard let id = derived.index.activeSegmentID(at: t)
                ?? AmbientTimelineStore.segmentId(nearest: t, in: doc.segments),
                let segment = doc.segments.first(where: { $0.id == id })
            else { return }
            store.toggleAmbientTurnBookmark(
                sessionId: moment.id, segment: segment,
                speakerName: derived.speakers[segment.speakerId]?.name ?? doc.resolvedLabel(for: segment.speakerId))
        }
        // A file dropped here lands at the playhead: at the wall-clock time that part was heard.
        let target = AmbientLocalAttachment.Target.ambient(sessionId: moment.id)
        let landsAt = moment.start.addingTimeInterval(head)
        actions.chooseFiles = { store.chooseFilesToAttach(target: target, capturedAt: landsAt) }
        actions.attach = { urls in store.attachments.attach(urls: urls, target: target, capturedAt: landsAt) }
        actions.cycleRate = { player.cyclePlaybackRate() }
        actions.openPhoto = onOpenPhoto
        actions.deleteAttachment = onDeleteAttachment
        return actions
    }

    // MARK: Top bar

    private func topBar(scope: Scope, derived: Derived) -> some View {
        let saved = moment.record.isPinned
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button(action: onBack) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("Ambient")
                }
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(TimelineActionStyle())
            .keyboardShortcut("[", modifiers: .command)
            .help("Back to the Ambient timeline (⌘[)")
            .accessibilityLabel("Back to Ambient")

            // Whole parts are dropped in a narrow window, never cut to a stub.
            let details = subtitle(scope: scope, derived: derived)
            ViewThatFits(in: .horizontal) {
                Text(details.joined(separator: " · "))
                Text(details.prefix(2).joined(separator: " · "))
                Text(details[0])
                Color.clear.frame(width: 0, height: 0)
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)

            Spacer(minLength: 10)

            HStack(spacing: 14) {
                if AppleOfflineTranslator.isSupported { BilingualSubtitleToggle(store: store) }

                Button {
                    store.onToggleAmbientSaved?(moment.id, !saved)
                } label: {
                    Label(saved ? "Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark")
                }
                .buttonStyle(TimelineActionStyle())
                .help(saved ? "Saved: its audio is kept. Click to unsave" : "Keep this moment and its audio")

                Button(copied ? "Copied" : "Copy") { copy(scope: scope) }
                    .buttonStyle(TimelineActionStyle())
                    .help(scope.chapter == nil ? "Copy the transcript" : "Copy this conversation")

                Button("Forget", action: onForget)
                    .buttonStyle(TimelineActionStyle(destructive: true))
                    .help("Permanently delete this moment")
            }
            .fixedSize()
        }
        .lineLimit(1)
    }

    /// `Today, 12:40 PM · 3m 10s`, for the conversation in view. Who spoke is on the chips below;
    /// until they are ready, the names stand here.
    private func subtitle(scope: Scope, derived: Derived) -> [String] {
        let start = scope.chapter?.wallClockStart ?? moment.start
        let length = scope.chapter?.durationSeconds ?? derived.clock.total
        var parts = [
            "\(AmbientFormat.relativeDay(start)), \(AmbientFormat.time.string(from: start))",
            AmbientFormat.preciseDuration(length),
        ]
        if derived.speakerList.isEmpty {
            let names = moment.record.speakerNames
            if !names.isEmpty {
                parts.append(names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " +\(names.count - 3)" : ""))
            }
        }
        return parts
    }

    // MARK: Title

    private var displayTitle: String {
        let t = moment.record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("Ambient — ") || t.isEmpty { return "Conversation" }
        return t
    }

    @ViewBuilder
    private var titleRow: some View {
        if editingTitle {
            TextField("Title", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .semibold))
                .focused($titleFocused)
                .onSubmit { commitTitle() }
                .onExitCommand { editingTitle = false }
                .onChange(of: titleFocused) { _, focused in
                    if !focused, editingTitle { commitTitle() }
                }
                .padding(.bottom, 2)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Palette.accent.opacity(0.8)).frame(height: 1)
                }
                .onAppear { DispatchQueue.main.async { titleFocused = true } }
        } else {
            Button(action: beginTitleEdit) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(displayTitle)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "pencil")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hoveringTitle ? Palette.accent : Color.secondary.opacity(0.45))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringTitle = $0 }
            .help("Rename")
            .accessibilityLabel("Title, \(displayTitle)")
            .accessibilityHint("Rename this conversation")
        }
    }

    private func beginTitleEdit() {
        titleDraft = displayTitle == "Conversation" ? "" : displayTitle
        editingTitle = true
    }

    private func commitTitle() {
        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard !title.isEmpty, title != moment.record.title else { return }
        store.onRenameMeetingTitle?(moment.id, title)
    }

    // MARK: Chapter pills

    private func chapterBar(derived: Derived) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(derived.chapters) { chapter in
                    AmbientChapterPill(
                        label: "\(AmbientFormat.time.string(from: chapter.wallClockStart)) · \(AmbientFormat.duration(max(1, chapter.durationSeconds)))",
                        selected: chapterIndex == chapter.index,
                        help: [chapter.preview, chapter.overlapSummary].compactMap { $0 }.joined(separator: "\n")
                    ) { select(chapter: chapter.index) }
                }
                AmbientChapterPill(
                    label: "All · \(AmbientFormat.duration(derived.clock.total))",
                    selected: chapterIndex == nil,
                    help: "The whole episode, \(derived.chapters.count) conversations"
                ) { select(chapter: nil) }
            }
            .padding(.vertical, 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversations in this episode")
    }

    private func select(chapter: Int?) {
        guard chapter != chapterIndex else { return }
        pendingAudioTime = nil
        chapterIndex = chapter
        // A scoped strip never plays a different conversation's audio.
        if isThis, player.isPlaying { player.togglePlayPause() }
    }

    // MARK: Audio bar

    private func audioBar(derived: Derived, scope: Scope, playhead: Double?) -> some View {
        let clock = derived.clock
        let viewClock = scope.viewClock
        let playing = isThis && player.isPlaying
        let loading = isThis && player.isLoading
        let noAudio = isThis && triedLoading && !player.isLoading && !player.isAvailable && pendingAudioTime == nil
        let headInScope = playhead.flatMap { scope.contains($0) ? $0 : nil }
        let shownTime = headInScope.map { viewClock.display($0) } ?? 0
        let segments = scope.chapter?.segments ?? (doc?.segments ?? [])
        let page = derived.pages[scope.chapter?.index ?? -1]
        return HStack(spacing: 12) {
            Button { togglePlay(scope: scope, clock: clock) } label: {
                Group {
                    if loading {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 9.5))
                            .offset(x: playing ? 0 : 0.5)
                    }
                }
                .foregroundStyle(Color.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(noAudio ? Color.secondary.opacity(0.4) : Palette.accent))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(noAudio)
            .help(noAudio ? "No audio kept for this moment" : (playing ? "Pause" : (scope.chapter == nil ? "Play" : "Play this conversation")))
            .accessibilityLabel(playing ? "Pause" : "Play")

            HStack(spacing: 10) {
                skipButton(-Self.skipSeconds, symbol: "gobackward.10", scope: scope, clock: clock, playhead: headInScope)
                skipButton(Self.skipSeconds, symbol: "goforward.10", scope: scope, clock: clock, playhead: headInScope)
            }

            Text("\(AmbientFormat.clock(shownTime)) / \(AmbientFormat.clock(viewClock.total))")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()

            AmbientSeekStrip(
                summary: page?.strip ?? .init([]),
                contentKey: "\(derived.stripKey)|\(scope.chapter?.id ?? "all")",
                segments: segments,
                runs: page?.runs ?? [],
                clock: viewClock,
                playhead: headInScope,
                scheme: scheme,
                onScrub: { t in
                    if isThis, player.isAvailable, let audio = clock.audioTime(for: t) { player.seek(to: audio) }
                },
                onSeek: { t in play(fromTranscript: max(t, clock.base + clock.audioOffset), clock: clock) }
            )
            .frame(maxWidth: .infinity)
        }
        .frame(height: 24)
    }

    private func skipButton(
        _ delta: Double, symbol: String, scope: Scope, clock: AmbientMomentClock, playhead: Double?
    ) -> some View {
        let enabled = isThis && player.isAvailable
        return Button {
            let from = playhead ?? scope.lo
            let target = min(scope.hi, max(scope.lo, from + delta))
            if let audio = clock.audioTime(for: target) { player.seek(to: audio) }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .regular))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(TimelineActionStyle())
        .disabled(!enabled)
        .help(delta < 0 ? "Back 10 seconds" : "Forward 10 seconds")
        .accessibilityLabel(delta < 0 ? "Back 10 seconds" : "Forward 10 seconds")
    }

    // MARK: Speakers + search

    private func speakerAndSearchRow(derived: Derived, scope: Scope) -> some View {
        let inScope = derived.pages[scope.chapter?.index ?? -1]?.speakers ?? []
        return HStack(alignment: .center, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                speakerChips(Array(inScope.prefix(5)), derived: derived, overflow: max(0, inScope.count - 5))
                speakerChips(Array(inScope.prefix(3)), derived: derived, overflow: max(0, inScope.count - 3))
                speakerChips(Array(inScope.prefix(1)), derived: derived, overflow: max(0, inScope.count - 1))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            searchField
        }
    }

    private func speakerChips(
        _ speakers: [(AmbientSpeakerInfo, Double)], derived: Derived, overflow: Int
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(speakers, id: \.0.id) { speaker, seconds in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle()
                        .fill(derived.colors[speaker.id] ?? Color.secondary)
                        .frame(width: 6, height: 6)
                        .alignmentGuide(.firstTextBaseline) { d in d[.bottom] - 0.5 }
                    AmbientSpeakerToken(
                        speaker: speaker,
                        sessionId: moment.id,
                        directory: directory,
                        store: store,
                        font: .system(size: 11, weight: .medium),
                        color: Color.primary.opacity(0.85),
                        unlockedDoc: doc,
                        unlockedSession: unlockedSession)
                    Text(AmbientFormat.duration(seconds))
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(Capsule().fill(Surface.wash(scheme)))
                .fixedSize()
            }
            if overflow > 0 {
                Text("+\(overflow)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            StablePlaceholderTextField(placeholder: "Search", text: $query, font: .system(size: 11.5))
                .focused($searchFocused)
                .onExitCommand { query = ""; searchFocused = false }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .frame(width: 190)
        .padding(.bottom, 3)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(searchFocused ? Palette.accent.opacity(0.8) : Surface.hairline(scheme))
                .frame(height: searchFocused ? 1 : 0.5)
        }
    }

    // MARK: Transcript

    @ViewBuilder
    private func content(derived: Derived, scope: Scope, playhead: Double?) -> some View {
        if let doc {
            let key = searchKey(derived, scope)
            let rows = key.query.isEmpty ? derived.pages[key.chapter]?.rows : (searchResult?.key == key ? searchResult?.rows : nil)
            if let rows, !rows.isEmpty {
                let activeId: String? = playhead.flatMap { t in
                    player.isPlaying ? derived.index.activeSegmentID(at: t) : nil
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(rows) { row in
                            rowView(row, doc: doc, derived: derived, activeId: activeId)
                        }
                    }
                    .padding(.leading, Self.horizontalPadding - 12)
                    .padding(.trailing, Self.horizontalPadding)
                    .padding(.vertical, 14)
                }
                .id(key.chapter)
            } else if rows == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                note(trimmedQuery.isEmpty ? "Nothing was said in this stretch." : "No lines match “\(trimmedQuery)”.")
            }
        } else if isMissing {
            note("This moment’s transcript isn’t on this Mac any more.")
        } else {
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
    }

    private func searchKey(_ derived: Derived, _ scope: Scope) -> SearchKey {
        SearchKey(revision: derived.key, chapter: scope.chapter?.index ?? -1, query: trimmedQuery.lowercased())
    }

    nonisolated private static func wholeEpisodeRows(derived: Derived, scope: Scope) -> [Row] {
        // The whole episode holds every photo, also one taken after the last committed turn of
        // a conversation that is still going: its time is past the end of the clock.
        let visible = derived.lines.filter { scope.contains($0.time) || (scope.chapter == nil && $0.isVisual) }
        guard scope.chapter == nil, derived.chapters.count >= 2 else { return visible.map(Row.line) }
        // The whole episode: a heading where each conversation begins, with the quiet before it.
        var out: [Row] = []
        var next = 0
        for line in visible {
            while next < derived.chapters.count,
                  next == 0 || line.time >= derived.chapters[next].startSeconds - Self.scopePad
            {
                let chapter = derived.chapters[next]
                out.append(.chapterBreak(
                    chapter, quiet: next == 0 ? nil : chapter.startSeconds - derived.chapters[next - 1].endSeconds))
                next += 1
            }
            out.append(.line(line))
        }
        return out
    }

    @ViewBuilder
    private func rowView(_ row: Row, doc: MeetingTranscriptDocument, derived: Derived, activeId: String?) -> some View {
        let clock = derived.clock
        switch row {
        case .chapterBreak(let chapter, let quiet):
            AmbientChapterBreak(
                time: AmbientFormat.time.string(from: chapter.wallClockStart),
                quiet: quiet.map { AmbientFormat.duration($0) },
                scheme: scheme
            ) { select(chapter: chapter.index) }
            .id(row.id)
        case .line(let line):
            switch line {
            case .turn(let seg):
                let speaker = derived.speakers[seg.speakerId] ?? AmbientSpeakerInfo(
                    id: seg.speakerId, name: doc.resolvedLabel(for: seg.speakerId),
                    isUnnamed: true, isYou: seg.speakerId == "YOU", seconds: 0, index: 0, hasEmbedding: false)
                let highlighted = highlightedId == seg.id
                AmbientTurnRow(
                    segment: seg,
                    speaker: speaker,
                    speakerColor: derived.colors[seg.speakerId] ?? Color.primary.opacity(0.8),
                    timeLabel: AmbientFormat.clock(timeOffset(seg.start, derived: derived)),
                    hasAudio: clock.hasAudio(at: seg.start),
                    isActive: activeId == seg.id,
                    isBookmarked: derived.bookmarkedIds.contains(seg.id)
                        || derived.bookmarkedStarts.contains { abs($0 - max(0, seg.start)) < 0.5 },
                    sessionId: moment.id,
                    directory: directory,
                    store: store,
                    scheme: scheme,
                    onPlay: { play(fromTranscript: seg.start, clock: clock) },
                    onPause: { if isThis, player.isPlaying { player.togglePlayPause() } },
                    unlockedDoc: doc,
                    unlockedSession: unlockedSession
                )
                .equatable()
                .padding(.vertical, 4)
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .background(alignment: .leading) {
                    if highlighted {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Palette.accent.opacity(scheme == .dark ? 0.12 : 0.08))
                            .overlay(alignment: .leading) {
                                Rectangle().fill(Palette.accent.opacity(0.9)).frame(width: 2)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .id(Self.turnAnchor(seg.id))
            case .peerMuted(let seg):
                let trimmed = seg.speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                let peerName = trimmed.isEmpty ? doc.resolvedLabel(for: seg.speakerId) : trimmed
                AmbientPeerMutedRow(
                    timeLabel: AmbientFormat.clock(timeOffset(seg.start, derived: derived)),
                    peerName: peerName,
                    durationSeconds: max(1, seg.end - seg.start),
                    ambientLayout: true
                )
                .padding(.leading, 10)
            case .sound(let run):
                AmbientMarginNote(
                    timeLabel: AmbientFormat.clock(timeOffset(run.start, derived: derived)),
                    symbol: AmbientFormat.soundSymbol(run.symbolName),
                    text: Self.soundText(run),
                    hasAudio: clock.hasAudio(at: run.start),
                    onPlay: { play(fromTranscript: run.start, clock: clock) },
                    clipId: "sound-\(moment.id)-\(run.id)",
                    player: player,
                    onToggleClip: {
                        toggleClip(id: "sound-\(moment.id)-\(run.id)") { actualDuration in
                            guard let aStart = clock.audioTime(for: run.start) else { return nil }
                            let aEnd = clock.audioTime(for: run.end)
                            let r = AmbientCueClip.clipRange(
                                for: aStart, endSeconds: aEnd, sessionDuration: actualDuration)
                            return r.upperBound > r.lowerBound ? r : nil
                        }
                    }
                )
                .padding(.leading, 10)
            case .cue(let cue, _):
                let audioDur = max(0, clock.total - clock.audioOffset)
                let resolvedTarget = AmbientCueClip.resolveTarget(
                    for: cue,
                    sessionStart: moment.start,
                    doc: doc,
                    sessionDuration: audioDur
                )
                AmbientMarginNote(
                    timeLabel: AmbientFormat.clock(timeOffset(resolvedTarget.transcriptTimestamp, derived: derived)),
                    symbol: cue.symbol,
                    text: cue.isNameCall ? (cue.detail.isEmpty ? cue.title : "\(cue.title) · \(cue.detail)") : cue.title,
                    hasAudio: resolvedTarget.audioRange != nil,
                    onPlay: { play(fromTranscript: resolvedTarget.transcriptTimestamp, clock: clock) },
                    clipId: cue.id,
                    player: player,
                    onToggleClip: {
                        toggleClip(id: cue.id) { actualDuration in
                            AmbientCueClip.resolveTarget(
                                for: cue,
                                sessionStart: moment.start,
                                doc: doc,
                                sessionDuration: actualDuration
                            ).audioRange
                        }
                    }
                )
                .padding(.leading, 10)
            case .photo(let photo, let time):
                AmbientInlinePhotoRow(
                    photo: photo,
                    timeLabel: AmbientFormat.clock(timeOffset(time, derived: derived)),
                    previewImage: store.ambientPreview?.photoImages[photo.id],
                    onOpen: { onOpenPhoto(photo) }
                )
                .padding(.vertical, 2)
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .id("cphoto-\(photo.id)")
            case .attachment(let attachment, let time):
                AmbientInlineAttachmentRow(
                    attachment: attachment,
                    timeLabel: AmbientFormat.clock(timeOffset(time, derived: derived)),
                    privacy: attachmentPrivacy,
                    previewImage: store.attachments.previewImages[attachment.id],
                    onDelete: { onDeleteAttachment(attachment) }
                )
                .padding(.vertical, 2)
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .id("cattachment-\(attachment.id)")
            }
        }
    }

    /// Row clock: from the start of the conversation in view, so a scoped chapter reads `0:00…3:10`.
    private func timeOffset(_ t: Double, derived: Derived) -> Double {
        scope(derived).viewClock.display(t)
    }

    static func turnAnchor(_ segmentId: String) -> String { "cturn-\(segmentId)" }

    private static func soundText(_ run: MeetingSoundRun) -> String {
        let length = run.end - run.start
        if length >= 20 { return "\(run.label) · \(AmbientFormat.duration(length))" }
        return run.count > 1 ? "\(run.label) · ×\(run.count)" : run.label
    }

    // MARK: Focus

    /// Scopes to the conversation holding the clicked time, marks the turn it points at, scrolls
    /// there and starts playing (once per focus). A focus that does not play lands on the very
    /// second instead of the start of the turn, and waits there.
    private func applyFocus(proxy: ScrollViewProxy) {
        guard doc != nil, !derived.key.isEmpty, appliedFocus != focus.nonce else { return }
        appliedFocus = focus.nonce
        let derived = self.derived
        guard let t = focus.timestampSeconds else {
            chapterIndex = nil
            return
        }
        let chapter = derived.chapters.count >= 2
            ? AmbientTimelineStore.chapterIndex(containing: t, in: derived.chapters) : nil
        chapterIndex = chapter
        let segId = derived.focusSegment?.id
        highlightedId = segId
        if let segId {
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(Self.turnAnchor(segId), anchor: .center) }
            }
        }
        // Previews never touch audio on disk.
        guard store.ambientPreview == nil else { return }
        let autoplay = focus.plays
        let start = max(
            autoplay ? derived.focusSegment?.start ?? t : t, derived.clock.base + derived.clock.audioOffset)
        // Waiting in the quiet between two conversations, Play has to go on from there.
        if !autoplay, !Self.scope(derived, chapterIndex: chapter).contains(start) { chapterIndex = nil }
        play(fromTranscript: start, clock: derived.clock, autoplay: autoplay)
    }

    // MARK: Playback

    private func togglePlay(scope: Scope, clock: AmbientMomentClock) {
        if isThis && player.isAvailable {
            let head = clock.transcriptTime(forAudio: player.currentTime)
            if !player.isPlaying, !(scope.lo..<(scope.hi - 0.25)).contains(head) {
                play(fromTranscript: max(scope.lo, clock.base + clock.audioOffset), clock: clock)
            } else {
                player.togglePlayPause()
            }
        } else {
            play(fromTranscript: max(scope.lo, clock.base + clock.audioOffset), clock: clock)
        }
    }

    /// Goes to a transcript time, loading the audio first when needed, and plays from there unless
    /// `autoplay` is off.
    private func play(fromTranscript t: Double, clock: AmbientMomentClock, autoplay: Bool = true) {
        guard let audio = clock.audioTime(for: t) else { return }
        if let doc {
            player.updatePeerMutedSpans(segments: doc.segments, transcriptBase: clock.base, audioOffset: clock.audioOffset)
        }
        if isThis && player.isAvailable {
            player.go(to: audio, autoplay: autoplay)
            return
        }
        triedLoading = true
        pendingAudioTime = audio
        pendingAutoplay = autoplay
        if let unlockedSession {
            player.loadDecrypted(
                sessionId: moment.id,
                audioData: { unlockedSession.decryptAudioData() },
                waveform: unlockedSession.waveform,
                fallbackDuration: moment.durationSeconds,
                revision: moment.record.endedAt ?? ""
            )
        } else {
            player.load(
                sessionId: moment.id,
                directory: directory,
                fallbackDuration: moment.durationSeconds,
                revision: moment.record.endedAt ?? ""
            )
        }
        if let doc {
            player.updatePeerMutedSpans(segments: doc.segments, transcriptBase: clock.base, audioOffset: clock.audioOffset)
        }
        if player.sessionId == moment.id, player.isAvailable, !player.isLoading {
            pendingAudioTime = nil
            player.go(to: audio, autoplay: autoplay)
        }
    }

    private func toggleClip(id clipId: String, resolveRange: @escaping (Double) -> ClosedRange<Double>?) {
        if player.activeClipId == clipId || player.loadingClipId == clipId {
            player.stopClip()
            return
        }
        triedLoading = true
        pendingAudioTime = nil
        if let unlockedSession {
            player.playClipDecrypted(
                id: clipId,
                sessionId: moment.id,
                audioData: { unlockedSession.decryptAudioData() },
                waveform: unlockedSession.waveform,
                fallbackDuration: moment.durationSeconds,
                revision: moment.record.endedAt ?? "",
                resolveRange: resolveRange
            )
        } else {
            player.playClip(
                id: clipId,
                sessionId: moment.id,
                directory: directory,
                fallbackDuration: moment.durationSeconds,
                revision: moment.record.endedAt ?? "",
                resolveRange: resolveRange
            )
        }
    }

    /// Scoped playback ends with the conversation instead of running into the next one.
    private func stopAtScopeEnd() {
        guard isThis, player.isPlaying else { return }
        let derived = self.derived
        let scope = self.scope(derived)
        guard scope.chapter != nil else { return }
        if derived.clock.transcriptTime(forAudio: player.currentTime) >= scope.hi {
            player.togglePlayPause()
        }
    }

    private func copy(scope: Scope) {
        let text: String
        if let doc {
            // The photos on this page, each where it was taken: `[Photo 2:00 PM] …`.
            let shown: [AmbientSyncedPhoto] = (derived.pages[scope.chapter?.index ?? -1]?.rows ?? []).compactMap {
                if case .line(.photo(let photo, _)) = $0 { return photo }
                return nil
            }
            text = AmbientTimelineStore.transcriptCopy(
                doc: doc,
                segments: doc.segments.filter {
                    scope.contains($0.start) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                },
                photos: shown, sessionStart: moment.start, clock: derived.clock)
        } else {
            text = moment.record.previewText
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }
}

// MARK: - Pieces

/// One conversation in the chapter bar: `12:40 PM · 3m`. The one being read is ink on a quiet
/// wash with a caret-orange edge; the rest stay secondary.
struct AmbientChapterPill: View {
    let label: String
    let selected: Bool
    var help: String = ""
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var fill: Color {
        if scheme == .dark { return Color(white: selected ? 0.235 : (hovering ? 0.215 : 0.185)) }
        return Color(white: selected || hovering ? 1.0 : 0.985)
    }

    private var border: Color {
        if selected { return Palette.accent.opacity(0.8) }
        return scheme == .dark ? Color(white: 0.275) : Color(white: 0.885)
    }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10.5, weight: selected ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(selected ? Color.primary : (hovering ? Color.primary.opacity(0.8) : Color.secondary))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(height: 22)
                // The edge is a filled ring behind an opaque fill, not a stroke: a stroked capsule
                // this round renders unevenly (see `OpenLoopPill`).
                .background(Capsule().inset(by: 1).fill(fill))
                .background(Capsule().fill(border))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Where a later conversation begins when the whole episode is in view: its start time and the
/// silence before it, on a hairline. Click to read just that conversation.
private struct AmbientChapterBreak: View {
    let time: String
    let quiet: String?
    let scheme: ColorScheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(time)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(hovering ? Palette.accent : Color.primary.opacity(0.7))
                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                if let quiet {
                    Text("after \(quiet) quiet")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.leading, 10)
            .padding(.top, quiet == nil ? 2 : 12)
            .padding(.bottom, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Read just this conversation")
    }
}
