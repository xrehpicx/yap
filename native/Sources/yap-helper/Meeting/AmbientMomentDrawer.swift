import AppKit
import SwiftUI

// MARK: - Expanded moment drawer

/// Everything inside an opened ambient moment: one action row, the unified mood + sound + seek
/// strip, and the transcript with sounds and room cues interleaved as quiet margin notes.
/// The only view on the timeline that observes the audio player's clock, so everything derived
/// from the transcript is computed once per load (`Derived`) rather than on every 30 Hz tick.
struct AmbientMomentDrawer: View {
    let moment: AmbientTimelineMoment
    let doc: MeetingTranscriptDocument?
    /// Bumped by the timeline every time transcripts and saved quotes are reloaded.
    let revision: Int
    /// Bookmarked turns (saved quotes) of this moment.
    let quotes: [MeetingMoment]
    /// Room cues heard inside this moment (folded in here instead of the outer stream).
    let cues: [AmbientTimelineCue]
    /// Every cue, for de-duplicating sound events against live room cues.
    let allCues: [AmbientTimelineCue]
    let profiles: [SpeakerVoiceprintStore.Entry]
    let store: AppStore
    @ObservedObject var player: MeetingAudioPlayer
    @ObservedObject var playhead: MeetingAudioPlayer.PlayheadClock
    @Binding var playRequest: AmbientPlayRequest?
    let previewPlayback: AmbientTimelinePreview.Playback?
    /// Present when this moment was unlocked for a single access via Touch ID / Secure Enclave.
    let unlockedSession: UnlockedAmbientSession?
    /// Pre-checked audio-on-disk status from the parent timeline (nil = assume available until load fails).
    var hasAudioOnDisk: Bool? = nil
    /// Photos a paired iPhone took during this moment, set into the transcript where they were
    /// taken. Empty for a moment that is locked.
    var photos: [AmbientSyncedPhoto] = []
    /// Opens one of those photos large.
    var onOpenPhoto: (AmbientSyncedPhoto) -> Void = { _ in }
    /// Files dropped on this Mac, camera snaps and screen grabs attached during this moment.
    /// Empty for a moment that is locked.
    var attachments: [AmbientLocalAttachment] = []
    var attachmentPrivacy: AmbientLocalAttachmentPrivacy = .open
    var onDeleteAttachment: (AmbientLocalAttachment) -> Void = { _ in }
    let onLockNow: (() -> Void)?
    let onLockWithTouchID: (() -> Void)?
    let onForget: () -> Void
    /// Opens the focused conversation reader, at the playhead when this moment is playing.
    let onFocus: (_ transcriptTime: Double?) -> Void
    let scrollTo: (String) -> Void
    /// Set for the timeline's narrow inspector: names above their words, glyphs for the actions,
    /// and each picture as one line that opens it at the top of the inspector.
    var stacked = false
    var onSelectVisual: (DeckVisual) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme
    @State private var showAllTurns = false
    @State private var copied = false
    /// Audio time to start from once the player has finished loading.
    @State private var pendingAudioTime: Double?
    @State private var triedLoading = false

    @State private var cache: Derived?

    private static let turnLimit = 60

    /// Transcript-derived data for one load of the moment.
    private struct Derived {
        let key: String
        let clock: AmbientMomentClock
        let runs: [MeetingSoundRun]
        let lines: [AmbientTranscriptLine]
        let turnCount: Int
        let speakers: [String: AmbientSpeakerInfo]
        var colors: [String: Color]
        let bookmarkedIds: Set<String>
        let bookmarkedStarts: [Double]
        let stripKey: String
        var index = MeetingTimelineIndex([])
        var strip = AmbientSeekStrip.Summary([])
    }

    private var isThis: Bool { player.sessionId == moment.id }
    private var directory: URL { URL(fileURLWithPath: moment.record.directoryPath, isDirectory: true) }

    private var derivedKey: String {
        "\(moment.id)|\(revision)|\(doc == nil ? 0 : 1)|\(cues.count)|\(allCues.count)|\(quotes.count)|\(profiles.count)|\(scheme == .dark ? "d" : "l")|\(Self.photoKey(photos))|\(Self.attachmentKey(attachments))"
    }

    /// Changes when something is attached or removed.
    static func attachmentKey(_ attachments: [AmbientLocalAttachment]) -> String {
        var hasher = Hasher()
        for attachment in attachments { hasher.combine(attachment.id) }
        return "\(attachments.count).\(hasher.finalize())"
    }

    /// Changes when a photo arrives, leaves or is edited (an edit arrives under a new id).
    static func photoKey(_ photos: [AmbientSyncedPhoto]) -> String {
        var hasher = Hasher()
        for photo in photos { hasher.combine(photo.id) }
        return "\(photos.count).\(hasher.finalize())"
    }

    private var derived: Derived {
        if let cache, cache.key == derivedKey { return cache }
        return Derived(
            key: "", clock: AmbientMomentClock(total: moment.durationSeconds), runs: [], lines: [],
            turnCount: 0, speakers: [:], colors: [:], bookmarkedIds: [], bookmarkedStarts: [],
            stripKey: moment.id)
    }

    private var clock: AmbientMomentClock { derived.clock }

    private func prepare() async {
        guard let doc else { cache = nil; return }
        let key = derivedKey
        let moment = moment, cues = cues, allCues = allCues, quotes = quotes, revision = revision
        let photos = photos, attachments = attachments
        let result = await PageLoading.run {
            Self.makeDerived(doc: doc, key: key, moment: moment, cues: cues, allCues: allCues,
                             quotes: quotes, revision: revision, photos: photos, attachments: attachments)
        }
        guard !Task.isCancelled else { return }
        var ready = result
        for speaker in ready.speakers.values {
            ready.colors[speaker.id] = MeetingSpeakerPalette.textColor(
                MeetingSpeakerPalette.color(
                    forLabel: speaker.name, fallbackIndex: speaker.index, isYou: speaker.isYou, profiles: profiles),
                isYou: speaker.isYou, scheme: scheme)
        }
        cache = ready
    }

    nonisolated private static func makeDerived(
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
        return Derived(
            key: key,
            clock: clock,
            runs: runs,
            lines: lines,
            turnCount: lines.reduce(0) { $0 + ($1.isTurn ? 1 : 0) },
            speakers: Dictionary(speakerList.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            colors: [:],
            bookmarkedIds: Set(quotes.compactMap(\.segmentId)),
            bookmarkedStarts: quotes.filter { $0.segmentId == nil }.map(\.timestampSeconds),
            stripKey: "\(moment.id)|\(revision)|\(doc.segments.count)|\(tagged)|\(MeetingMoodTimeline.expressiveCount(doc.segments))",
            index: MeetingTimelineIndex(doc.segments), strip: .init(doc.segments))
    }

    var body: some View {
        let derived = self.derived
        let clock = derived.clock
        let playing = isThis && player.isPlaying
        let loading = isThis && player.isLoading
        let noAudio = isThis && triedLoading && !player.isLoading && !player.isAvailable && pendingAudioTime == nil
        let playhead: Double? = isThis && player.isAvailable && (player.isPlaying || player.currentTime > 0)
            ? clock.transcriptTime(forAudio: player.currentTime) : nil

        return VStack(alignment: .leading, spacing: 6) {
            Group {
                if stacked {
                    stackedActions(clock: clock, playing: playing, loading: loading, noAudio: noAudio)
                } else {
                    actionRow(clock: clock, playing: playing, loading: loading, noAudio: noAudio)
                }
            }
            .disabled(doc != nil && derived.key.isEmpty)

            if let doc, !derived.key.isEmpty {
                AmbientSeekStrip(
                    summary: derived.strip,
                    contentKey: derived.stripKey,
                    segments: doc.segments,
                    runs: derived.runs,
                    clock: clock,
                    playhead: playhead,
                    scheme: scheme,
                    onScrub: { t in
                        if isThis, player.isAvailable, let audio = clock.audioTime(for: t) { player.seek(to: audio) }
                    },
                    onSeek: { t in play(fromTranscript: max(t, clock.base + clock.audioOffset)) }
                )
                transcript(doc: doc, derived: derived, playhead: playhead)
            } else {
                ProgressView().controlSize(.small).padding(.vertical, 6)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
        .onAppear {
            if let previewPlayback, previewPlayback.sessionId == moment.id {
                player.applyPreviewState(
                    sessionId: moment.id, duration: previewPlayback.duration,
                    currentTime: previewPlayback.currentTime, micBins: [], sysBins: [])
            }
            consumePlayRequest()
        }
        .task(id: derivedKey) { await prepare() }
        .onChange(of: playRequest) { _, _ in consumePlayRequest() }
        .onChange(of: derived.key) { _, _ in consumePlayRequest() }
        .onChange(of: player.isAvailable) { _, available in
            if available, isThis, let start = pendingAudioTime {
                pendingAudioTime = nil
                player.play(from: start)
            }
        }
        .onChange(of: player.isLoading) { _, isLoading in
            // Loading ended without audio: nothing to wait for any more.
            if !isLoading, isThis, !player.isAvailable { pendingAudioTime = nil }
        }
        // A meeting was picked up from another device: what was still loading does not play over it.
        .onReceive(NotificationCenter.default.publisher(for: .yapHandoffWillOpen)) { _ in pendingAudioTime = nil }
    }

    // MARK: Action row

    /// Glyphs stand in for the words that have one when the row is too narrow for them all.
    private func actionRow(clock: AmbientMomentClock, playing: Bool, loading: Bool, noAudio: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            actionRow(clock: clock, playing: playing, loading: loading, noAudio: noAudio, compact: false)
            actionRow(clock: clock, playing: playing, loading: loading, noAudio: noAudio, compact: true)
        }
    }

    @ViewBuilder
    private func actionLabel(_ title: String, symbol: String, compact: Bool) -> some View {
        if compact {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: symbol)
        }
    }

    private func actionRow(
        clock: AmbientMomentClock, playing: Bool, loading: Bool, noAudio: Bool, compact: Bool
    ) -> some View {
        let saved = moment.record.isPinned
        return HStack(spacing: compact ? 12 : 14) {
            Button {
                togglePlay(clock: clock)
            } label: {
                HStack(spacing: 5) {
                    if loading {
                        ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 9))
                            .frame(width: 10)
                    }
                    Text(playing ? "Pause" : "Play")
                    Text(positionLabel(clock: clock))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(Color.secondary.opacity(0.8))
                }
            }
            .buttonStyle(TimelineActionStyle(emphasized: true))
            .disabled(noAudio)
            .help(noAudio ? "No audio kept for this moment" : (playing ? "Pause" : "Play this moment"))

            Button {
                toggleSaved()
            } label: {
                actionLabel(saved ? "Saved" : "Save", symbol: saved ? "bookmark.fill" : "bookmark", compact: compact)
            }
            .buttonStyle(TimelineActionStyle())
            .help(saved ? "Saved: its audio is kept. Click to unsave (⌘D)" : "Keep this moment and its audio (⌘D)")

            Button(copied ? "Copied" : "Copy") { copy() }
                .buttonStyle(TimelineActionStyle())
                .help("Copy the transcript")

            Button {
                focus(clock: clock)
            } label: {
                actionLabel("Focus", symbol: "arrow.up.left.and.arrow.down.right", compact: compact)
            }
            .buttonStyle(TimelineActionStyle())
            .help("Focus conversation: read it on its own page")
            .accessibilityLabel("Focus conversation")

            if unlockedSession != nil, let onLockNow {
                Button {
                    onLockNow()
                } label: {
                    actionLabel("Lock", symbol: "lock.fill", compact: compact)
                }
                .buttonStyle(TimelineActionStyle())
                .help("Lock this moment immediately and clear decrypted data from memory")
            } else if AmbientVault.isHardwareAvailable, !moment.record.isEncrypted, let onLockWithTouchID {
                Button {
                    onLockWithTouchID()
                } label: {
                    actionLabel("Lock", symbol: "lock", compact: compact)
                }
                .buttonStyle(TimelineActionStyle())
                .help("Encrypt this moment with Touch ID (Secure Enclave)")
            }

            Spacer(minLength: 6)
            Button("Forget", action: onForget)
                .buttonStyle(TimelineActionStyle(destructive: true))
                .help("Permanently delete this moment")
        }
        .lineLimit(1)
    }

    private func toggleSaved() {
        let saved = moment.record.isPinned
        if let unlockedSession {
            var updated = unlockedSession.doc
            updated.isPinned = !saved
            try? unlockedSession.saveUpdatedTranscript(updated)
            store.meetingsRevision &+= 1
            store.reloadMeetings()
        } else {
            store.onToggleAmbientSaved?(moment.id, !saved)
        }
    }

    private func focus(clock: AmbientMomentClock) {
        let head: Double? = isThis && player.isAvailable && player.currentTime > 0
            ? clock.transcriptTime(forAudio: player.currentTime) : nil
        onFocus(head)
    }

    /// The same actions in the width of the inspector: play with its time, and a glyph for each of
    /// the rest.
    private func stackedActions(clock: AmbientMomentClock, playing: Bool, loading: Bool, noAudio: Bool) -> some View {
        let saved = moment.record.isPinned
        return HStack(spacing: 1) {
            Button { togglePlay(clock: clock) } label: {
                HStack(spacing: 6) {
                    if loading {
                        ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(noAudio ? Color.secondary : Palette.accent)
                            .frame(width: 10)
                    }
                    Text(shortPosition(clock: clock))
                        .onOneLine()
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.control(scheme)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(noAudio)
            .help(noAudio ? "No audio kept for this moment" : (playing ? "Pause" : "Play this moment"))
            .accessibilityLabel(playing ? "Pause" : "Play")
            .accessibilityValue(positionLabel(clock: clock))
            Spacer(minLength: 4)
            AmbientLedgerIconButton(
                symbol: saved ? "bookmark.fill" : "bookmark", label: saved ? "Saved" : "Save",
                help: saved ? "Saved: its audio is kept. Click to unsave (⌘D)" : "Keep this moment and its audio (⌘D)",
                active: saved) { toggleSaved() }
            AmbientLedgerIconButton(symbol: copied ? "checkmark" : "doc.on.doc", label: "Copy the transcript") { copy() }
            AmbientLedgerIconButton(
                symbol: "arrow.up.left.and.arrow.down.right", label: "Focus conversation",
                help: "Focus conversation: read it on its own page") { focus(clock: clock) }
            if unlockedSession != nil, let onLockNow {
                AmbientLedgerIconButton(
                    symbol: "lock.fill", label: "Lock",
                    help: "Lock this moment immediately and clear decrypted data from memory", action: onLockNow)
            } else if AmbientVault.isHardwareAvailable, !moment.record.isEncrypted, let onLockWithTouchID {
                AmbientLedgerIconButton(
                    symbol: "lock", label: "Lock", help: "Encrypt this moment with Touch ID (Secure Enclave)",
                    action: onLockWithTouchID)
            }
            AmbientLedgerIconButton(
                symbol: "trash", label: "Forget", help: "Permanently delete this moment", action: onForget)
        }
    }

    /// Where it is while it plays, else how long it is.
    private func shortPosition(clock: AmbientMomentClock) -> String {
        guard isThis, player.isAvailable, player.isPlaying || player.currentTime > 0 else { return AmbientFormat.clock(clock.total) }
        return AmbientFormat.clock(clock.display(clock.transcriptTime(forAudio: player.currentTime)))
    }

    private func positionLabel(clock: AmbientMomentClock) -> String {
        let total = AmbientFormat.clock(clock.total)
        guard isThis, player.isAvailable else { return total }
        return "\(AmbientFormat.clock(clock.display(clock.transcriptTime(forAudio: player.currentTime)))) / \(total)"
    }

    // MARK: Transcript

    @ViewBuilder
    private func transcript(doc: MeetingTranscriptDocument, derived: Derived, playhead: Double?) -> some View {
        let clock = derived.clock
        let visible = showAllTurns ? derived.lines : Self.prefix(derived.lines, turns: Self.turnLimit)
        let activeId: String? = playhead.flatMap { t in
            player.isPlaying ? derived.index.activeSegmentID(at: t) : nil
        }
        LazyVStack(alignment: .leading, spacing: stacked ? 9 : 4) {
            ForEach(visible) { line in
                switch line {
                case .turn(let seg):
                    let speaker = derived.speakers[seg.speakerId] ?? AmbientSpeakerInfo(
                        id: seg.speakerId, name: doc.resolvedLabel(for: seg.speakerId),
                        isUnnamed: true, isYou: seg.speakerId == "YOU", seconds: 0, index: 0, hasEmbedding: false)
                    AmbientTurnRow(
                        segment: seg,
                        speaker: speaker,
                        speakerColor: derived.colors[seg.speakerId] ?? Color.primary.opacity(0.8),
                        timeLabel: AmbientFormat.clock(clock.display(seg.start)),
                        hasAudio: clock.hasAudio(at: seg.start),
                        isActive: activeId == seg.id,
                        isBookmarked: derived.bookmarkedIds.contains(seg.id)
                            || derived.bookmarkedStarts.contains { abs($0 - max(0, seg.start)) < 0.5 },
                        sessionId: moment.id,
                        directory: directory,
                        store: store,
                        scheme: scheme,
                        onPlay: { play(fromTranscript: seg.start) },
                        onPause: { if isThis, player.isPlaying { player.togglePlayPause() } },
                        unlockedDoc: doc,
                        unlockedSession: unlockedSession,
                        stacked: stacked
                    )
                    .equatable()
                    .id("turn-\(moment.id)-\(seg.id)")
                case .peerMuted(let seg):
                    let trimmed = seg.speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    let peerName = trimmed.isEmpty ? doc.resolvedLabel(for: seg.speakerId) : trimmed
                    AmbientPeerMutedRow(
                        timeLabel: AmbientFormat.clock(clock.display(seg.start)),
                        peerName: peerName,
                        durationSeconds: max(1, seg.end - seg.start),
                        ambientLayout: true
                    )
                    .id("muted-\(moment.id)-\(seg.id)")
                case .sound(let run):
                    let canPlay = (hasAudioOnDisk ?? true) && clock.hasAudio(at: run.start)
                    AmbientMarginNote(
                        timeLabel: AmbientFormat.clock(clock.display(run.start)),
                        symbol: AmbientFormat.soundSymbol(run.symbolName),
                        text: Self.soundText(run),
                        hasAudio: canPlay,
                        onPlay: { play(fromTranscript: run.start) },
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
                case .cue(let cue, _):
                    let audioDur = max(0, clock.total - clock.audioOffset)
                    let resolvedTarget = AmbientCueClip.resolveTarget(
                        for: cue,
                        sessionStart: moment.start,
                        doc: doc,
                        sessionDuration: audioDur
                    )
                    let canPlay = (hasAudioOnDisk ?? true) && resolvedTarget.audioRange != nil
                    AmbientMarginNote(
                        timeLabel: AmbientFormat.clock(clock.display(resolvedTarget.transcriptTimestamp)),
                        symbol: cue.symbol,
                        text: Self.cueText(cue),
                        hasAudio: canPlay,
                        onPlay: { play(fromTranscript: resolvedTarget.transcriptTimestamp) },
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
                case .photo(let photo, let time) where stacked:
                    inlineVisual(.photo(photo), at: clock.display(time))
                case .attachment(let attachment, let time) where stacked:
                    inlineVisual(.attachment(attachment), at: clock.display(time))
                case .photo(let photo, let time):
                    AmbientInlinePhotoRow(
                        photo: photo,
                        timeLabel: AmbientFormat.clock(clock.display(time)),
                        previewImage: store.ambientPreview?.photoImages[photo.id],
                        onOpen: { onOpenPhoto(photo) }
                    )
                    .id("photo-\(moment.id)-\(photo.id)")
                case .attachment(let attachment, let time):
                    AmbientInlineAttachmentRow(
                        attachment: attachment,
                        timeLabel: AmbientFormat.clock(clock.display(time)),
                        privacy: attachmentPrivacy,
                        previewImage: store.attachments.previewImages[attachment.id],
                        onDelete: { onDeleteAttachment(attachment) }
                    )
                    .id("attachment-\(moment.id)-\(attachment.id)")
                }
            }
            if !showAllTurns, derived.turnCount > Self.turnLimit {
                Button("Show \(derived.turnCount - Self.turnLimit) more") {
                    withAnimation(.easeOut(duration: 0.18)) { showAllTurns = true }
                }
                .buttonStyle(TimelineActionStyle())
                .padding(.leading, stacked ? 0 : AmbientTurnRow.textInset)
                .padding(.top, 2)
            }
        }
    }

    private func inlineVisual(_ visual: DeckVisual, at seconds: Double) -> some View {
        AmbientLedgerInlineVisual(
            visual: visual, timeLabel: AmbientFormat.clock(seconds),
            pictures: AmbientLedgerPictures(
                photos: store.ambientPreview?.photoImages ?? [:], attachments: store.attachments.previewImages,
                privacy: attachmentPrivacy)
        ) { onSelectVisual(visual) }
    }

    /// Lines up to and including the `turns`-th spoken turn. A moment with no spoken turn at all
    /// (only a photo, a sound, a cue) shows every line: there is no turn to stop at.
    static func prefix(_ lines: [AmbientTranscriptLine], turns: Int) -> [AmbientTranscriptLine] {
        var seen = 0
        var out: [AmbientTranscriptLine] = []
        for line in lines {
            if line.isTurn {
                if seen == turns { break }
                seen += 1
            }
            out.append(line)
        }
        return out
    }

    private static func soundText(_ run: MeetingSoundRun) -> String {
        let length = run.end - run.start
        if length >= 20 { return "\(run.label) · \(AmbientFormat.duration(length))" }
        return run.count > 1 ? "\(run.label) · ×\(run.count)" : run.label
    }

    private static func cueText(_ cue: AmbientTimelineCue) -> String {
        if cue.isNameCall { return cue.detail.isEmpty ? cue.title : "\(cue.title) · \(cue.detail)" }
        return cue.title
    }

    // MARK: Playback

    private func togglePlay(clock: AmbientMomentClock) {
        if isThis && player.isAvailable {
            player.togglePlayPause()
        } else {
            play(fromTranscript: clock.base + clock.audioOffset)
        }
    }

    /// Plays from a transcript time, loading the moment's audio first when needed.
    private func play(fromTranscript t: Double) {
        guard let audio = clock.audioTime(for: t) else { return }
        if let doc {
            player.updatePeerMutedSpans(segments: doc.segments, transcriptBase: clock.base, audioOffset: clock.audioOffset)
        }
        if isThis && player.isAvailable {
            player.play(from: audio)
            return
        }
        triedLoading = true
        pendingAudioTime = audio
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
        // `load` returns early when this revision is already loaded and available.
        if player.sessionId == moment.id, player.isAvailable, !player.isLoading {
            pendingAudioTime = nil
            player.play(from: audio)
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

    private func consumePlayRequest() {
        guard let request = playRequest, request.sessionId == moment.id, !derived.key.isEmpty else { return }
        playRequest = nil
        if let segmentId = request.segmentId {
            showAllTurns = true
            let target = "turn-\(moment.id)-\(segmentId)"
            DispatchQueue.main.async { scrollTo(target) }
        }
        play(fromTranscript: max(request.transcriptTime, clock.base + clock.audioOffset))
    }

    private func copy() {
        let text: String
        if let doc {
            // Photos sit where they were taken: `[Photo 2:00 PM] …` between the turns.
            text = AmbientTimelineStore.transcriptCopy(
                doc: doc,
                segments: doc.segments.filter {
                    !$0.isPeerMuted && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                },
                photos: photos, sessionStart: moment.start,
                clock: AmbientMomentClock(doc: doc, fallbackDuration: moment.durationSeconds))
        } else {
            text = moment.record.previewText
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }
}

// MARK: - Turn row

/// One spoken turn: click-to-play time, a mood dot on expressive turns only, the speaker in their
/// own colour (click to rename), the text, and copy / bookmark on hover.
struct AmbientTurnRow: View, Equatable {
    /// Rows redraw only when what they show changes, not on every playback tick. The actions
    /// reach live state through the store and the drawer's own state, so skipping is safe.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.segment == rhs.segment && lhs.speaker == rhs.speaker && lhs.speakerColor == rhs.speakerColor
            && lhs.timeLabel == rhs.timeLabel && lhs.hasAudio == rhs.hasAudio && lhs.isActive == rhs.isActive
            && lhs.isBookmarked == rhs.isBookmarked && lhs.sessionId == rhs.sessionId && lhs.scheme == rhs.scheme
            && (lhs.onPause == nil) == (rhs.onPause == nil)
            && (lhs.unlockedSession === rhs.unlockedSession)
    }

    let segment: MeetingSegment
    let speaker: AmbientSpeakerInfo
    let speakerColor: Color
    let timeLabel: String
    let hasAudio: Bool
    let isActive: Bool
    let isBookmarked: Bool
    let sessionId: String
    let directory: URL
    let store: AppStore
    let scheme: ColorScheme
    let onPlay: () -> Void
    /// Pauses playback when this turn is the one playing (the play button turns into pause).
    var onPause: (() -> Void)? = nil
    var unlockedDoc: MeetingTranscriptDocument? = nil
    var unlockedSession: UnlockedAmbientSession? = nil
    /// Name and time on one line and the words under them, for a narrow column.
    var stacked = false

    /// The play / pause button at the very start of the row.
    static let playWidth: CGFloat = 16
    static let timeWidth: CGFloat = 34
    static let gutterWidth: CGFloat = 6
    static let speakerWidth: CGFloat = 72
    /// Leading inset of the turn text, so notes and "Show more" can line up with it.
    static let textInset: CGFloat = playWidth + timeWidth + gutterWidth + speakerWidth + 20

    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        Group {
            if stacked { stackedRow } else { row }
        }
        // Before the content shape, which would take the press for the row.
        .background(ForceClickArea(action: bookmarkIfOpen))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    /// Force Click. Not on a line that is sealed, or while anything is locked.
    private func bookmarkIfOpen() {
        guard !segment.isProvisional, !segment.isPeerMuted, unlockedSession == nil,
              TranscriptGate.shared.refusal(for: directory, isAmbient: true) == nil else { return }
        store.toggleAmbientTurnBookmark(sessionId: sessionId, segment: segment, speakerName: speaker.name)
    }

    /// What the grip drags out: nothing of a session that is only unlocked for looking at.
    private var clip: TranscriptClip? {
        guard unlockedSession == nil else { return nil }
        return TranscriptClip(
            turn: segment, speaker: speaker.name, clock: timeLabel, session: directory, isAmbient: true, hasAudio: hasAudio)
    }

    private var stackedRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                name.lineLimit(1)
                moodDot
                Spacer(minLength: 4)
                lineActions
                AmbientPlayTimeButton(label: timeLabel, hasAudio: hasAudio, isActive: isActive) {
                    if isActive, let onPause { onPause() } else { onPlay() }
                }
                .fixedSize()
            }
            words
        }
    }

    private var name: some View {
        AmbientSpeakerToken(
            speaker: speaker,
            sessionId: sessionId,
            directory: directory,
            store: store,
            font: .system(size: 11, weight: .semibold),
            color: speakerColor,
            turn: segment.isProvisional || segment.isPeerMuted ? nil : (segment.id, timeLabel),
            unlockedDoc: unlockedDoc,
            unlockedSession: unlockedSession
        )
    }

    private var words: some View {
        Text(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
            .font(.system(size: 11.5))
            .foregroundStyle(.primary.opacity(isActive ? 1 : 0.85))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .bilingualSubtitle(for: segment, sessionID: sessionId, isAmbient: true, size: 11)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var row: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            AmbientTurnPlayButton(
                isPlaying: isActive, hasAudio: hasAudio, rowHovered: hovering, timeLabel: timeLabel,
                action: { if isActive, let onPause { onPause() } else { onPlay() } })
                .frame(width: Self.playWidth, alignment: .leading)

            AmbientPlayTimeButton(label: timeLabel, hasAudio: hasAudio, isActive: isActive, action: onPlay)
                .frame(width: Self.timeWidth, alignment: .trailing)

            moodDot
                .frame(width: Self.gutterWidth + 12, alignment: .center)

            name
                .frame(width: Self.speakerWidth, alignment: .leading)
                .padding(.trailing, 8)

            words

            lineActions
                .padding(.leading, 8)
        }
    }

    /// Copy and bookmark, under the pointer.
    private var lineActions: some View {
        HStack(spacing: 7) {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(segment.text.trimmingCharacters(in: .whitespacesAndNewlines), forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9.5))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tertiary)
            .opacity(hovering ? 1 : 0)
            .help("Copy this line")
            .accessibilityLabel("Copy line")

            Button {
                store.toggleAmbientTurnBookmark(sessionId: sessionId, segment: segment, speakerName: speaker.name)
            } label: {
                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 9.5))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(isBookmarked ? Color.primary.opacity(0.7) : Color.secondary.opacity(0.6))
            .opacity(hovering || isBookmarked ? 1 : 0)
            .help(isBookmarked ? "Saved quote. Click to remove" : "Save this line")
            .accessibilityLabel(isBookmarked ? "Remove saved quote" : "Save quote")

            if let clip {
                TranscriptDragHandle(clip: clip, onForceClick: bookmarkIfOpen)
                    .opacity(hovering ? 1 : 0)
            }
        }
    }

    @ViewBuilder
    private var moodDot: some View {
        if let mood = segment.moodEmotion, mood.isExpressive {
            Circle()
                .fill(VibePalette.mood(mood, scheme))
                .frame(width: 4, height: 4)
                .offset(y: -3)
                .help(segment.emotionScore.map { "\(mood.label) · \(Int(($0 * 100).rounded()))%" } ?? mood.label)
                .accessibilityLabel(mood.label)
        } else {
            Color.clear.frame(width: 4, height: 4)
        }
    }
}

/// The play / pause glyph at the start of a turn: quiet at rest, caret orange on hover or while
/// that turn plays. Absent where the audio was not kept.
struct AmbientTurnPlayButton: View {
    let isPlaying: Bool
    let hasAudio: Bool
    let rowHovered: Bool
    let timeLabel: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        if hasAudio {
            Button(action: action) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(color)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(isPlaying ? "Pause" : "Play this line")
            .accessibilityLabel(isPlaying ? "Pause" : "Play from \(timeLabel)")
        } else {
            Color.clear.frame(width: 14, height: 14).accessibilityHidden(true)
        }
    }

    private var color: Color {
        if isPlaying || hovering { return Palette.accent }
        return Color.primary.opacity(rowHovered ? 0.55 : 0.3)
    }
}

/// The left timestamp of a turn or note: click to play from there. Greyed out where the audio
/// was not kept.
struct AmbientPlayTimeButton: View {
    let label: String
    let hasAudio: Bool
    var isActive = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(color)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasAudio)
        .onHover { hovering = $0 }
        .help(hasAudio ? "Play from \(label)" : "Audio not kept")
        .accessibilityLabel(hasAudio ? "Play from \(label)" : "\(label), audio not kept")
    }

    private var color: Color {
        if !hasAudio { return Color.secondary.opacity(0.35) }
        if isActive || hovering { return Palette.accent }
        return Color.secondary.opacity(0.7)
    }
}

/// A sound or room cue set into the transcript flow as a quiet, clickable margin note,
/// with an optional trailing Play / Stop button for bounded section-only clip playback.
struct AmbientMarginNote: View {
    let timeLabel: String
    let symbol: String
    let text: String
    let hasAudio: Bool
    let onPlay: () -> Void
    var clipId: String? = nil
    var player: MeetingAudioPlayer? = nil
    var onToggleClip: (() -> Void)? = nil
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Button(action: onPlay) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Color.clear.frame(width: AmbientTurnRow.playWidth, height: 1)
                    Text(timeLabel)
                        .font(.system(size: 9.5).monospacedDigit())
                        .frame(width: AmbientTurnRow.timeWidth, alignment: .trailing)
                        .opacity(hasAudio ? 1 : 0.6)
                    Image(systemName: symbol)
                        .font(.system(size: 9))
                        .frame(width: AmbientTurnRow.gutterWidth + 12, alignment: .center)
                    Text(text)
                        .font(.system(size: 10.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(hovering && hasAudio ? Color.secondary : Color.secondary.opacity(0.62))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasAudio)
            .onHover { hovering = $0 }
            .help(hasAudio ? "Play from \(timeLabel)" : "Audio not kept")

            if let clipId, let player, let onToggleClip {
                AmbientCuePlayButton(
                    clipId: clipId,
                    title: text,
                    isEnabled: hasAudio,
                    disabledTooltip: "Audio not kept",
                    player: player,
                    onToggle: onToggleClip
                )
            }
        }
    }
}
