import AppKit
import SwiftUI

// MARK: - 04 Multitrack Timeline (Zoom · Overview · Hover Scrub · Search Hits · Folded Lanes)

/// Native SwiftUI multitrack speaker timeline driven by real audio RMS envelopes (`MeetingAudioPlayer`)
/// and diarized speaker segments (`MeetingTranscriptDocument`).
///
/// Built to stay calm on a 2-minute call and precise on an 80-minute, 20-speaker meeting:
/// - an adaptive time ruler that carries the zoom controls (`− Fit +`, pinch, ⌘/⌥-scroll),
/// - a hover ghost hairline with a live "who said what" card (O(log N) lookup),
/// - an overview minimap with a draggable viewport window and brush-to-zoom,
/// - search-hit ticks + dimming of non-matching clips,
/// - minor speakers folded into one aggregate lane,
/// - sound events merged into calm runs with category chips and a prev/next stepper.
///
/// All zoom, pan and hover state lives here (hover in a non-observed reference object), so
/// pointer moves never re-evaluate `HomeNotetakerView.body`, and heavy `Canvas` layers are
/// `Equatable` so 30 Hz playhead ticks only move the thin playhead overlays.
struct MeetingMultitrackTimeline: View {
    let doc: MeetingTranscriptDocument
    @ObservedObject var audioPlayer: MeetingAudioPlayer
    @ObservedObject var playhead: MeetingAudioPlayer.PlayheadClock
    @ObservedObject var store: AppStore
    @Binding var selectedSpeakerFilter: String?
    /// Bookmarks and timestamped notes, drawn as orange ticks above the lanes.
    var moments: [MeetingMoment] = []
    /// Called when a tick is clicked; defaults to seeking playback there.
    var onSelectMoment: ((MeetingMoment) -> Void)? = nil
    /// Turns matching the transcript search, or nil when not searching.
    var searchMatches: [MeetingSegment]? = nil
    /// Called once when a click or scrub on the ruler/lanes is released, with the time sought.
    var onSeekCommitted: ((Double) -> Void)? = nil
    let colorForSpeaker: (_ speaker: MeetingSpeaker, _ index: Int) -> Color
    let onRenameSpeaker: (_ speakerId: String, _ currentLabel: String) -> Void
    var onTagSpeakerAsMe: ((_ speakerId: String) -> Void)? = nil
    let onOpenSpeakerProfile: (_ profile: SpeakerVoiceprintStore.Entry) -> Void
    /// Optional adaptive palette extracted from the meeting's cover art (`CoverColorPalette`).
    var coverPalette: CoverColorPalette? = nil
    /// Optional adaptive accent color extracted from the meeting's cover art (`CoverColorPalette`).
    var accentOverride: Color? = nil
    /// Optional adaptive hairline border color derived from the meeting's cover art.
    var paletteBorderOverride: Color? = nil
    /// Play, skip, the clock and the speed. False beside the playback deck, which has them.
    var showsTransport = true

    @Environment(\.colorScheme) private var scheme

    private var activeAccent: Color {
        accentOverride ?? coverPalette?.accentColor(for: scheme) ?? Palette.accent
    }

    private var playGlyphColor: Color {
        coverPalette?.playGlyphColor(for: scheme) ?? .white
    }

    /// nil = Fit (whole meeting visible).
    @State private var zoomedViewport: MeetingTimelineViewport? = nil
    @State private var followPlayhead = true
    @State private var showAllSpeakers = false
    @State private var soundCategory: String? = nil
    @State private var minimapDrag: MinimapDrag? = nil
    @State private var brushRange: ClosedRange<Double>? = nil
    @AppStorage("meetingTimelineSoundChipsVisible") private var soundChipsVisible = true
    /// Reference types held in `@State` are *not* observed by this view: only the tiny hover
    /// subviews observe `hover`, and the caches are plain memo tables.
    @State private var hover = TimelineHoverState()
    @State private var cache = TimelineModelCache()
    @State private var snapshot: TimelineSnapshot?
    @State private var scrollMonitor = TimelineScrollMonitor()

    private let rowHeight: CGFloat = 29
    private let aggregateHeight: CGFloat = 22
    private let foldFooterHeight: CGFloat = 19
    private let headerWidth: CGFloat = 148
    private let rulerHeight: CGFloat = 20
    private let momentsHeight: CGFloat = 18
    private let moodHeight: CGFloat = 18
    private let soundLaneHeight: CGFloat = 22
    private let chipsHeight: CGFloat = 28
    private let minimapHeight: CGFloat = 24
    /// Lanes taller than this scroll vertically (5½ rows, so a peeking row hints at more).
    private let maxLanesHeight: CGFloat = 160

    private enum MinimapDrag: Equatable {
        case pan(offset: Double)
        case brush(anchor: Double)
    }

    // MARK: Body

    var body: some View {
        let duration = audioPlayer.duration
        let pinned = selectedSpeakerFilter
        let revision = store.documentRevision
        let key = "\(doc.id)|\(store.documentRevision)|\(duration)|\(pinned ?? "")"
        Group {
            if let snapshot, snapshot.documentID == doc.id, snapshot.revision == store.documentRevision {
                deck(snapshot)
            } else {
                Color.clear.frame(height: 136)
            }
        }
        .onChange(of: doc.id) { _, _ in
            zoomedViewport = nil
            showAllSpeakers = false
            soundCategory = nil
            followPlayhead = true
            hover.clear()
        }
        .onChange(of: selectedSpeakerFilter) { _, filter in
            audioPlayer.updateMixerContext(segments: doc.segments, soloSpeakerId: filter)
        }
        .task(id: key) {
            guard snapshot?.key != key else { return }
            let doc = doc
            let result = await PageLoading.run {
                TimelineModelCache.build(doc: doc, audioDuration: duration, pinned: pinned, key: key, revision: revision)
            }
            if !Task.isCancelled { snapshot = result }
        }
    }

    private func deck(_ snap: TimelineSnapshot) -> some View {
        let search = cache.search(searchMatches)
        let vp = resolvedViewport(snap.duration)
        let colors = speakerColors(snap)
        let rows = laneRows(snap, colors: colors)
        let playbackActive = audioPlayer.isAvailable && (audioPlayer.isPlaying || audioPlayer.currentTime > 0)
        let activeSeg: MeetingSegment? = playbackActive
            ? snap.index.activeIndices(at: audioPlayer.currentTime).first.map { snap.index.segments[$0] }
            : nil
        // At Fit the overview only earns its row on long meetings (brush-to-zoom); short calls stay quiet.
        let showMinimap = vp.isZoomed || snap.duration >= 1_200
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let _ = scrollMonitor.setHandler { event in handleScrollEvent(event) }

        return VStack(spacing: 0) {
            transportBar(snap: snap, vp: vp)

            hairline
            rulerRow(snap: snap, vp: vp, search: search)
                .zIndex(3)

            if snap.hasMood {
                hairline
                moodLane(snap: snap, vp: vp)
            }

            if !moments.isEmpty {
                hairline
                momentsLane(vp: vp)
            }

            if !rows.isEmpty {
                hairline
                lanesBlock(snap: snap, vp: vp, rows: rows, colors: colors, activeSeg: activeSeg, search: search)
            }

            if !doc.soundEvents.isEmpty {
                hairline
                soundsLane(snap: snap, vp: vp)
                if soundChipsVisible {
                    hairline
                    soundChipsRow(snap: snap)
                }
            }

            if showMinimap {
                hairline
                minimapRow(snap: snap, vp: vp, colors: colors, search: search)
            }
        }
        .background(deckBackground(shape: shape))
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                paletteBorderOverride ?? coverPalette?.hairlineColor(for: scheme) ?? Surface.hairline(scheme),
                lineWidth: (paletteBorderOverride != nil || coverPalette != nil) ? 0.75 : 0.5
            )
        )
        .animation(.easeInOut(duration: 0.35), value: coverPalette)
        .onAppear {
            scrollMonitor.install()
            applyPreviewStateIfNeeded(snap: snap)
            audioPlayer.updateMixerContext(segments: doc.segments, soloSpeakerId: selectedSpeakerFilter)
        }
        .onDisappear { scrollMonitor.remove() }
        .onChange(of: playhead.currentTime) { old, new in
            followPlayheadIfNeeded(old: old, new: new)
        }
    }

    @ViewBuilder
    private func deckBackground(shape: RoundedRectangle) -> some View {
        if let coverPalette {
            let isDark = scheme == .dark
            let base = coverPalette.clampedWashRGB(coverPalette.dominant, isDark: isDark).swiftUIColor
            ZStack {
                shape.fill(isDark ? Color.white.opacity(0.035) : Surface.card(scheme))
                shape.fill(
                    LinearGradient(
                        colors: [
                            base.opacity(isDark ? 0.13 : 0.08),
                            base.opacity(isDark ? 0.05 : 0.03),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        } else {
            shape.fill(Surface.card(scheme))
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(Surface.faintHairline(scheme))
            .frame(height: 0.5)
    }

    private var headerCellBackground: Color {
        scheme == .dark ? Color.white.opacity(0.015) : Color.black.opacity(0.015)
    }

    private var columnDivider: some View {
        Rectangle()
            .fill(Surface.hairline(scheme))
            .frame(width: 0.5)
    }

    // MARK: Derived state

    private func resolvedViewport(_ duration: Double) -> MeetingTimelineViewport {
        guard var v = zoomedViewport else { return .fit(duration: duration) }
        v.duration = max(0.5, duration)
        let c = v.clamped()
        return c.isZoomed ? c : .fit(duration: duration)
    }

    private func applyViewport(_ v: MeetingTimelineViewport) {
        zoomedViewport = v.isZoomed ? v : nil
    }

    private func speakerColors(_ snap: TimelineSnapshot) -> [String: Color] {
        var out: [String: Color] = [:]
        out.reserveCapacity(doc.speakers.count)
        for (idx, spk) in doc.speakers.enumerated() {
            out[spk.id] = colorForSpeaker(spk, idx)
        }
        return out
    }

    private func laneRows(_ snap: TimelineSnapshot, colors: [String: Color]) -> [LaneRow] {
        let plan = snap.lanePlan
        var rows: [LaneRow] = plan.primary.map { LaneRow(id: $0.speakerId, kind: .speaker($0), height: rowHeight) }
        guard plan.isFolding else { return rows }
        if showAllSpeakers {
            rows += plan.minor.map { LaneRow(id: $0.speakerId, kind: .speaker($0), height: rowHeight) }
            rows.append(LaneRow(id: "fold-footer", kind: .foldFooter(plan.minor.count), height: foldFooterHeight))
        } else {
            rows.append(LaneRow(id: "minor-aggregate", kind: .minorAggregate(plan.minor), height: aggregateHeight))
        }
        return rows
    }

    private func canvasLanes(_ rows: [LaneRow], colors: [String: Color]) -> [CanvasLane] {
        let muted = audioPlayer.mutedSpeakerIds
        return rows.map { row in
            switch row.kind {
            case .speaker(let entry):
                let isMuted = muted.contains(entry.speakerId)
                let isFilteredOut = selectedSpeakerFilter != nil && selectedSpeakerFilter != entry.speakerId
                return CanvasLane(
                    id: row.id, speakerIds: [entry.speakerId],
                    colors: [colors[entry.speakerId] ?? Palette.accent],
                    height: row.height, style: .full,
                    dimmed: isMuted || isFilteredOut)
            case .minorAggregate(let entries):
                let allMuted = !entries.isEmpty && entries.allSatisfy { muted.contains($0.speakerId) }
                return CanvasLane(
                    id: row.id, speakerIds: entries.map(\.speakerId),
                    colors: entries.map { colors[$0.speakerId] ?? Color.secondary },
                    height: row.height, style: .aggregate,
                    dimmed: selectedSpeakerFilter != nil || allMuted)
            case .foldFooter:
                return CanvasLane(id: row.id, speakerIds: [], colors: [], height: row.height, style: .empty, dimmed: false)
            }
        }
    }

    /// As far as the playback deck and an iPhone go.
    private static let skipSeconds = PlaybackHardwareDeck.skipSeconds

    private var rateLabel: String { Self.rateLabel(audioPlayer.playbackRate) }

    static func rateLabel(_ r: Float) -> String {
        if abs(r - round(r)) < 0.01 { return "\(Int(round(r)))×" }
        // `%.2g` would make 1.25 read 1.2.
        return "\(String(format: "%.2f", r).replacingOccurrences(of: "0+$", with: "", options: .regularExpression))×"
    }

    private static func zoomLabel(_ vp: MeetingTimelineViewport) -> String {
        guard vp.isZoomed else { return "Fit" }
        let z = vp.zoom
        if z < 10 {
            let rounded = (z * 2).rounded() / 2
            return rounded == rounded.rounded() ? "\(Int(rounded))×" : String(format: "%.1f×", rounded)
        }
        return "\(Int(z.rounded()))×"
    }

    // MARK: Transport

    private func transportBar(snap: TimelineSnapshot, vp: MeetingTimelineViewport) -> some View {
        HStack(spacing: 7) {
            if audioPlayer.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 22, height: 22)
                Text("Preparing audio waveforms…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else if audioPlayer.isAvailable {
                if showsTransport {
                Button {
                    audioPlayer.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(activeAccent)
                        Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(playGlyphColor)
                            .offset(x: audioPlayer.isPlaying ? 0 : 0.7)
                    }
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(audioPlayer.isPlaying ? "Pause playback" : "Play meeting audio")
                .accessibilityLabel(audioPlayer.isPlaying ? "Pause" : "Play")

                HStack(spacing: 2) {
                    transportIcon("gobackward.15", help: "Skip back 15 seconds") { audioPlayer.skip(by: -Self.skipSeconds) }
                    transportIcon("goforward.15", help: "Skip forward 15 seconds") { audioPlayer.skip(by: Self.skipSeconds) }
                }

                HStack(spacing: 3) {
                    Text(MeetingFormatting.clock(audioPlayer.currentTime))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(audioPlayer.isPlaying ? .primary : .secondary)
                    Text("/")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Text(MeetingFormatting.clock(snap.duration))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .fixedSize()

                Menu {
                    Picker("Playback Speed", selection: Binding(
                        get: { audioPlayer.playbackRate }, set: { audioPlayer.setPlaybackRate($0) }
                    )) {
                        ForEach(MeetingAudioPlayer.supportedRates, id: \.self) { Text(Self.rateLabel($0)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Text(rateLabel)
                        .onOneLine()
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(audioPlayer.playbackRate == 1.0 ? .secondary : Palette.accent)
                        .padding(.horizontal, 5.5)
                        .frame(height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                        )
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .help("Playback speed (1×, 1.25×, 1.5×, 2×)")
                .accessibilityLabel("Playback Speed")
                .accessibilityValue(rateLabel)
                }

                // On-device Core ML LocalVQE neural voice isolation toggle (strips background music/hum/echo).
                Button {
                    audioPlayer.toggleVoiceIsolation()
                } label: {
                    HStack(spacing: 3.5) {
                        if audioPlayer.isIsolatingVoices {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.65)
                                .frame(width: 10, height: 10)
                            Text("Voices \(Int((audioPlayer.voiceIsolationProgress * 100).rounded()))%")
                                .onOneLine()
                                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        } else {
                            Image(systemName: "waveform.and.person.filled")
                                .font(.system(size: 9, weight: .semibold))
                            // Only the glyph in a narrow pane; its colour says whether it is on.
                            ViewThatFits(in: .horizontal) {
                                Text(audioPlayer.voiceIsolationEnabled ? "Voices Only" : "Isolate Voices")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .fixedSize()
                                Color.clear.frame(width: 0, height: 1)
                            }
                        }
                    }
                    .foregroundStyle(
                        audioPlayer.voiceIsolationEnabled || audioPlayer.isIsolatingVoices
                            ? Palette.accent
                            : .secondary
                    )
                    .padding(.horizontal, 6.5)
                    .frame(height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(
                                audioPlayer.voiceIsolationEnabled
                                    ? Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12)
                                    : Surface.control(scheme)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(
                                audioPlayer.voiceIsolationEnabled
                                    ? Palette.accent.opacity(0.45)
                                    : Surface.hairline(scheme),
                                lineWidth: 0.5
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(audioPlayer.voiceIsolationEnabled ? "Voices Only" : "Isolate Voices")
                .disabled(audioPlayer.isIsolatingVoices)
                .help(
                    audioPlayer.isIsolatingVoices
                        ? (audioPlayer.voiceIsolationStatus ?? "Isolating voices on-device…")
                        : (audioPlayer.voiceIsolationEnabled
                            ? "Playing neural voice-isolated audio (LocalVQE) — click for original mix"
                            : "Isolate speaker voices on-device (strips background music, hum, and room echo)")
                )
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text("Timeline · \(MeetingFormatting.clock(snap.duration))")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if let soloId = selectedSpeakerFilter {
                let soloName = doc.resolvedLabel(for: soloId)
                Button {
                    selectedSpeakerFilter = nil
                } label: {
                    HStack(spacing: 4) {
                        Text("Solo: \(soloName)")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12), in: Capsule())
                    .overlay(Capsule().strokeBorder(Palette.accent.opacity(0.45), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Clear speaker solo filter")
            } else if !audioPlayer.mutedSpeakerIds.isEmpty {
                let n = audioPlayer.mutedSpeakerIds.count
                Button {
                    audioPlayer.clearMutedSpeakers()
                } label: {
                    HStack(spacing: 4) {
                        Text("\(n) muted")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(Color(red: 0.90, green: 0.34, blue: 0.34))
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(Color(red: 0.90, green: 0.34, blue: 0.34).opacity(scheme == .dark ? 0.18 : 0.12), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color(red: 0.90, green: 0.34, blue: 0.34).opacity(0.45), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Unmute all speakers")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 33)
    }

    private func transportIcon(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 19, height: 19)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: Ruler (zoom controls + adaptive ticks + hover card)

    private func rulerRow(snap: TimelineSnapshot, vp: MeetingTimelineViewport, search: TimelineSearchInfo) -> some View {
        HStack(spacing: 0) {
            zoomControls(vp: vp)
                .padding(.horizontal, 6)
                .frame(width: headerWidth, height: rulerHeight, alignment: .leading)
                .background(headerCellBackground)

            columnDivider

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let major = MeetingTimelineRuler.majorStep(span: vp.span, width: Double(width))
                ZStack(alignment: .topLeading) {
                    TimeRulerCanvas(
                        viewStart: vp.start, viewSpan: vp.span, majorStep: major,
                        matchStarts: search.starts, searchKey: search.key, scheme: scheme
                    )
                    .equatable()
                    .frame(width: width, height: rulerHeight)

                    if audioPlayer.isAvailable, vp.contains(audioPlayer.currentTime) {
                        let px = CGFloat(vp.x(for: audioPlayer.currentTime, width: Double(width)))
                        PlayheadFlag(color: activeAccent)
                            .offset(x: px - 3.5, y: rulerHeight - 5)
                            .allowsHitTesting(false)
                    }

                    TimelineHoverGhost(hover: hover, color: Palette.ink(scheme))
                    TimelineHoverCard(hover: hover)
                }
                .frame(width: width, height: rulerHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(scrubGesture(snap: snap, vp: vp, width: width, rows: nil))
                .onContinuousHover(coordinateSpace: .local) { phase in
                    handleHover(phase, snap: snap, vp: vp, width: width, rows: nil)
                }
                .accessibilityElement()
                .accessibilityLabel("Meeting timeline")
                .accessibilityValue("\(MeetingFormatting.clock(audioPlayer.currentTime)) of \(MeetingFormatting.clock(snap.duration))")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: audioPlayer.skip(by: Self.skipSeconds)
                    case .decrement: audioPlayer.skip(by: -Self.skipSeconds)
                    @unknown default: break
                    }
                }
            }
            .frame(height: rulerHeight)
        }
        .frame(height: rulerHeight)
    }

    @ViewBuilder
    private func zoomControls(vp: MeetingTimelineViewport) -> some View {
        let maxZoom = MeetingTimelineViewport.maxZoom(duration: vp.duration)
        if maxZoom >= 2.5 {
            HStack(spacing: 2) {
                zoomIcon("minus", help: "Zoom out", disabled: !vp.isZoomed) {
                    applyViewport(vp.zoomed(by: 0.5, anchor: zoomAnchor(vp)))
                }

                Menu {
                    Button("Fit Whole Meeting") { applyViewport(.fit(duration: vp.duration)) }
                    Divider()
                    ForEach([2.0, 5.0, 15.0, 30.0].filter { $0 <= maxZoom }, id: \.self) { level in
                        Button("\(Int(level))×  ·  \(MeetingFormatting.clock(vp.duration / level)) visible") {
                            applyViewport(vp.zoomed(to: level, anchor: zoomAnchor(vp)))
                        }
                    }
                } label: {
                    Text(Self.zoomLabel(vp))
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(vp.isZoomed ? Palette.accent : .secondary)
                        .frame(width: 32, height: 15)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Zoom level — pinch, or ⌘-scroll over the lanes")

                zoomIcon("plus", help: "Zoom in", disabled: vp.zoom >= maxZoom - 0.01) {
                    applyViewport(vp.zoomed(by: 2, anchor: zoomAnchor(vp)))
                }

                if vp.isZoomed {
                    Button {
                        followPlayhead.toggle()
                        if followPlayhead { applyViewport(vp.centered(on: audioPlayer.currentTime)) }
                    } label: {
                        Image(systemName: "arrow.right.to.line")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(followPlayhead ? Palette.accent : Color.secondary)
                            .frame(width: 17, height: 15)
                            .background(
                                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                    .fill(followPlayhead ? Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(followPlayhead ? "Following the playhead — click to stop" : "Follow the playhead while playing")
                    .accessibilityLabel("Follow playhead")
                    .accessibilityValue(followPlayhead ? "On" : "Off")
                }
            }
        } else {
            Text("Time")
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(.tertiary)
                .padding(.leading, 1)
        }
    }

    private func zoomIcon(_ symbol: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 17, height: 15)
                .background(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .help(help)
        .accessibilityLabel(help)
    }

    private func zoomAnchor(_ vp: MeetingTimelineViewport) -> Double {
        let t = audioPlayer.currentTime
        if audioPlayer.isAvailable && (audioPlayer.isPlaying || t > 0) && vp.contains(t) { return t }
        return vp.start + vp.span / 2
    }

    // MARK: Mood ribbon

    /// SenseVoice mood per turn, binned into a calm heat strip: amber upbeat, emerald excited,
    /// crimson heated, indigo reflective. Hover reads out the turn's mood; click jumps to it.
    private func moodLane(snap: TimelineSnapshot, vp: MeetingTimelineViewport) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                if let coverPalette {
                    Circle()
                        .fill(coverPalette.accentColor(for: scheme))
                        .frame(width: 6, height: 6)
                } else {
                    HStack(spacing: 1.5) {
                        ForEach([MeetingEmotion.happy, .angry, .sad], id: \.self) { mood in
                            Circle()
                                .fill(MeetingMoodPalette.color(mood, scheme: scheme))
                                .frame(width: 3.5, height: 3.5)
                        }
                    }
                }
                Text("Mood")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                if snap.moodExpressiveCount > 0 {
                    Text("\(snap.moodExpressiveCount)")
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(width: headerWidth, height: moodHeight)
            .background(headerCellBackground)
            .help("Mood of each turn, read on this Mac by SenseVoice")
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Mood, \(snap.moodExpressiveCount) expressive turns")

            columnDivider

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .topLeading) {
                    MoodRibbonCanvas(
                        contentKey: snap.key,
                        segments: snap.index.segments,
                        viewStart: vp.start,
                        viewSpan: vp.span,
                        scheme: scheme,
                        coverPalette: coverPalette
                    )
                    .equatable()
                    .frame(width: width, height: moodHeight)

                    TimelineHoverGhost(hover: hover, color: Palette.ink(scheme))
                }
                .frame(width: width, height: moodHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onEnded { value in
                            let clickX = Double(min(width, max(0, value.location.x)))
                            let clickTime = vp.time(forX: clickX, width: Double(width))
                            // Snap to the tagged turn under the cursor (3 px of slack), else seek there.
                            let slack = vp.span / Double(width) * 3
                            let hit = MeetingMoodTimeline.segment(at: clickTime, in: snap.index.segments, tolerance: slack)
                            let target = hit?.start ?? clickTime
                            if audioPlayer.isAvailable {
                                if hit != nil { audioPlayer.play(from: target) } else { audioPlayer.seek(to: target) }
                            }
                            onSeekCommitted?(target)
                        }
                )
                .onContinuousHover(coordinateSpace: .local) { phase in
                    handleHover(phase, snap: snap, vp: vp, width: width, rows: nil)
                }
            }
            .frame(height: moodHeight)
        }
        .frame(height: moodHeight)
    }

    // MARK: Moments lane

    /// Thin strip of orange ticks, one per moment, aligned with the lanes below.
    private func momentsLane(vp: MeetingTimelineViewport) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                Text("Moments")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(moments.count)")
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(width: headerWidth, height: momentsHeight)
            .background(headerCellBackground)

            columnDivider

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    ForEach(moments.filter { vp.contains($0.timestampSeconds) }) { moment in
                        let x = CGFloat(vp.x(for: moment.timestampSeconds, width: Double(width)))
                        Button {
                            if let onSelectMoment {
                                onSelectMoment(moment)
                            } else if audioPlayer.isAvailable {
                                audioPlayer.play(from: moment.timestampSeconds)
                            }
                        } label: {
                            Capsule()
                                .fill(Palette.accent.opacity(moment.isBookmarkOnly ? 0.75 : 1))
                                .frame(width: 2, height: 11)
                                .frame(width: 9, height: momentsHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: x - 4.5)
                        .help("[\(moment.clockLabel)] \(moment.displayNote)")
                        .accessibilityLabel("Moment at \(moment.clockLabel): \(moment.displayNote)")
                    }
                    TimelineHoverGhost(hover: hover, color: Palette.ink(scheme))
                }
                .frame(width: width, height: momentsHeight, alignment: .leading)
            }
            .frame(height: momentsHeight)
        }
        .frame(height: momentsHeight)
    }

    // MARK: Speaker lanes

    private func lanesBlock(
        snap: TimelineSnapshot,
        vp: MeetingTimelineViewport,
        rows: [LaneRow],
        colors: [String: Color],
        activeSeg: MeetingSegment?,
        search: TimelineSearchInfo
    ) -> some View {
        let contentHeight = rows.reduce(CGFloat(0)) { $0 + $1.height }
        let scrolls = contentHeight > maxLanesHeight + 0.5
        hover.lanesScroll = scrolls
        // The fold row ("+13 minor" / "Fold 13 minor") stays pinned below the scrolling lanes so
        // every speaker is always one visible click away.
        let footerRows = rows.filter {
            if case .speaker = $0.kind { return false }
            return true
        }
        let scrollRows = rows.filter {
            if case .speaker = $0.kind { return true }
            return false
        }
        let footerHeight = footerRows.reduce(CGFloat(0)) { $0 + $1.height }
        let scrollHeight = scrollRows.reduce(CGFloat(0)) { $0 + $1.height }
        return Group {
            if scrolls {
                VStack(spacing: 0) {
                    ScrollView(.vertical, showsIndicators: false) {
                        lanesContent(snap: snap, vp: vp, rows: scrollRows, colors: colors, activeSeg: activeSeg, search: search, height: scrollHeight)
                    }
                    .frame(height: maxLanesHeight - footerHeight)
                    if !footerRows.isEmpty {
                        hairline
                        lanesContent(snap: snap, vp: vp, rows: footerRows, colors: colors, activeSeg: activeSeg, search: search, height: footerHeight)
                            .frame(height: footerHeight)
                    }
                }
            } else {
                lanesContent(snap: snap, vp: vp, rows: rows, colors: colors, activeSeg: activeSeg, search: search, height: contentHeight)
                    .frame(height: contentHeight)
            }
        }
    }

    private func lanesContent(
        snap: TimelineSnapshot,
        vp: MeetingTimelineViewport,
        rows: [LaneRow],
        colors: [String: Color],
        activeSeg: MeetingSegment?,
        search: TimelineSearchInfo,
        height: CGFloat
    ) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                    laneHeader(row: row, colors: colors, activeSeg: activeSeg, snap: snap)
                        .frame(width: headerWidth, height: row.height)
                        .overlay(alignment: .bottom) {
                            if idx < rows.count - 1 {
                                Rectangle()
                                    .fill(Surface.faintHairline(scheme))
                                    .frame(height: 0.5)
                            }
                        }
                }
            }

            columnDivider

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let major = MeetingTimelineRuler.majorStep(span: vp.span, width: Double(width))
                ZStack(alignment: .topLeading) {
                    MultitrackWaveformCanvas(
                        contentKey: snap.key,
                        segmentsBySpeaker: snap.segmentsBySpeaker,
                        lanes: canvasLanes(rows, colors: colors),
                        youIds: snap.youIds,
                        captureMode: doc.captureMode,
                        viewStart: vp.start,
                        viewSpan: vp.span,
                        duration: snap.duration,
                        gridStep: major,
                        activeSegId: activeSeg?.id,
                        searchKey: search.key,
                        searchMatchIds: search.ids,
                        micBins: audioPlayer.envelopeBins(for: .mic),
                        sysBins: audioPlayer.envelopeBins(for: .system),
                        mixedBins: audioPlayer.envelopeBins(for: .mixed),
                        momentTimes: moments.map(\.timestampSeconds),
                        scheme: scheme
                    )
                    .equatable()
                    .frame(width: width, height: height)

                    // Lightweight 30 Hz ember playhead (never re-rasterizes clip/waveform paths).
                    if audioPlayer.isAvailable, vp.contains(audioPlayer.currentTime) {
                        let px = CGFloat(vp.x(for: audioPlayer.currentTime, width: Double(width)))
                        Rectangle()
                            .fill(activeAccent)
                            .frame(width: 1.5, height: height)
                            .offset(x: px - 0.75)
                            .allowsHitTesting(false)
                    }

                    TimelineHoverGhost(hover: hover, color: Palette.ink(scheme))
                }
                .frame(width: width, height: height, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(scrubGesture(snap: snap, vp: vp, width: width, rows: rows))
                .onContinuousHover(coordinateSpace: .local) { phase in
                    handleHover(phase, snap: snap, vp: vp, width: width, rows: rows)
                }
                .onAppear { applyPreviewHoverIfNeeded(snap: snap, vp: vp, width: width, rows: rows) }
            }
            .frame(height: height)
        }
    }

    @ViewBuilder
    private func laneHeader(row: LaneRow, colors: [String: Color], activeSeg: MeetingSegment?, snap: TimelineSnapshot) -> some View {
        switch row.kind {
        case .speaker(let entry):
            speakerHeader(entry: entry, color: colors[entry.speakerId] ?? Palette.accent, activeSeg: activeSeg, snap: snap)
        case .minorAggregate(let entries):
            Button {
                withAnimation(.easeOut(duration: 0.18)) { showAllSpeakers = true }
            } label: {
                HStack(spacing: 5) {
                    HStack(spacing: -2.5) {
                        ForEach(entries.prefix(4)) { e in
                            Circle()
                                .fill(colors[e.speakerId] ?? Color.secondary)
                                .frame(width: 6, height: 6)
                                .overlay(Circle().strokeBorder(Surface.card(scheme), lineWidth: 1))
                        }
                    }
                    Text("+\(entries.count) minor")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("<\(Int(MeetingSpeakerLanePlan.minorSeconds))s")
                        .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(headerCellBackground)
            .help("Show all \(doc.speakers.count) speakers — \(entries.count) spoke under \(Int(MeetingSpeakerLanePlan.minorSeconds)) s each")
            .accessibilityLabel("Show \(entries.count) minor speakers")
        case .foldFooter(let count):
            Button {
                withAnimation(.easeOut(duration: 0.18)) { showAllSpeakers = false }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 7.5, weight: .bold))
                    Text("Fold \(count) minor")
                        .font(.system(size: 9.5, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(headerCellBackground)
            .help("Fold speakers who spoke under \(Int(MeetingSpeakerLanePlan.minorSeconds)) s into one lane")
        }
    }

    private func speakerHeader(
        entry: MeetingSpeakerLanePlan.Entry,
        color: Color,
        activeSeg: MeetingSegment?,
        snap: TimelineSnapshot
    ) -> some View {
        let spk = doc.speakers.indices.contains(entry.originalIndex)
            ? doc.speakers[entry.originalIndex]
            : MeetingSpeaker(id: entry.speakerId, displayName: entry.speakerId)
        let label = doc.resolvedLabel(for: spk.id)
        let isUnnamed = !spk.isYou && MeetingSpeaker.isUnnamedLabel(label)
        let isSolo = selectedSpeakerFilter == spk.id
        let isMuted = audioPlayer.mutedSpeakerIds.contains(spk.id)
        let isSpeakingNow = activeSeg?.speakerId == spk.id
        let matchedProfile = store.speakerProfiles.first {
            $0.name.caseInsensitiveCompare(label) == .orderedSame
        }
        // Which track a voice came in on. With one microphone for the room there is nothing to say.
        let channelTag: String? = doc.captureMode == .singleMic ? nil : (spk.isYou ? "Mic" : "System")
        let shareText = "\(Int((entry.share * 100).rounded()))%"
        let tooltip = "\(label) · \(MeetingFormatting.clock(entry.speakingSeconds)) speaking (\(shareText)) · \(entry.turnCount) \(entry.turnCount == 1 ? "turn" : "turns")"

        return HStack(spacing: 5) {
            if isUnnamed {
                Circle()
                    .strokeBorder(color.opacity(0.85), lineWidth: 1.4)
                    .frame(width: 6.5, height: 6.5)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 6.5, height: 6.5)
            }

            Menu {
                if !spk.isYou, let onTagSpeakerAsMe {
                    Button("That’s me (\(store.selfVoiceProfile?.name ?? store.config.resolvedCollabDisplayName))") {
                        onTagSpeakerAsMe(spk.id)
                    }
                    Divider()
                }
                Button(isUnnamed ? "Name \(label)…" : "Rename \(label)…") {
                    onRenameSpeaker(spk.id, isUnnamed ? "" : label)
                }
                if let profile = matchedProfile {
                    Button("Open \(profile.name)’s Profile…") {
                        onOpenSpeakerProfile(profile)
                    }
                }
                Divider()
                Button(isSolo ? "Show All Speakers" : "Solo \(label)") {
                    selectedSpeakerFilter = isSolo ? nil : spk.id
                }
                if audioPlayer.isAvailable {
                    Button(isMuted ? "Unmute \(label)" : "Mute \(label) in Playback") {
                        audioPlayer.toggleMuteSpeaker(spk.id)
                    }
                }
                Divider()
                Text(tooltip)
            } label: {
                if isUnnamed {
                    Text(label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(
                                    color.opacity(0.32),
                                    style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2])
                                )
                        )
                } else {
                    Text(label)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .help(isUnnamed ? "Unnamed speaker — click to assign a name\n\(tooltip)" : "Click to rename or open speaker profile\n\(tooltip)")

            // The track's name gives way to a longer speaker name, which would push the row out of
            // its column.
            ViewThatFits(in: .horizontal) {
                if let channelTag {
                    HStack(spacing: 0) {
                        Text(channelTag)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                        Spacer(minLength: 2)
                    }
                }
                Spacer(minLength: 0)
            }

            if audioPlayer.isAvailable {
                let muteRed = Color(red: 0.88, green: 0.30, blue: 0.30)
                Button {
                    audioPlayer.toggleMuteSpeaker(spk.id)
                } label: {
                    Text("M")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(isMuted ? Color.white : Color.secondary)
                        .frame(width: 17, height: 17)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isMuted ? muteRed : Surface.control(scheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(isMuted ? muteRed : Surface.hairline(scheme), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .help(isMuted ? "Unmute \(label)" : "Mute \(label) during playback")
                .accessibilityLabel(isMuted ? "Unmute \(label)" : "Mute \(label)")
            }

            Button {
                selectedSpeakerFilter = isSolo ? nil : spk.id
            } label: {
                Text("S")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(isSolo ? Color.white : Color.secondary)
                    .frame(width: 17, height: 17)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isSolo ? Palette.accent : Surface.control(scheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(isSolo ? Palette.accent : Surface.hairline(scheme), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .help(isSolo ? "Un-solo \(label)" : "Solo \(label) in transcript & playback")
            .accessibilityLabel(isSolo ? "Un-solo \(label)" : "Solo \(label)")
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            isSpeakingNow
                ? color.opacity(scheme == .dark ? 0.16 : 0.12)
                : headerCellBackground
        )
        // Speaking share: a hairline under the header, as long as this speaker's share of talk time.
        .overlay(alignment: .bottomLeading) {
            GeometryReader { geo in
                Capsule()
                    .fill(color.opacity(scheme == .dark ? 0.55 : 0.5))
                    .frame(width: max(2, geo.size.width * CGFloat(min(1, entry.share))), height: 1.5)
                    .offset(y: geo.size.height - 2.5)
            }
            .padding(.horizontal, 7)
            .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tooltip)
    }

    // MARK: Sounds

    private func soundsLane(snap: TimelineSnapshot, vp: MeetingTimelineViewport) -> some View {
        let runs = snap.soundRuns
        let focused = soundCategory
        let currentTime = audioPlayer.currentTime
        let activeRunId: String? = audioPlayer.isAvailable
            ? runs.last(where: { currentTime >= $0.start - 0.05 && currentTime <= $0.end + 0.05 && (focused == nil || $0.category == focused) })?.id
            : nil

        let soundsMuted = audioPlayer.muteBackgroundSounds
        return HStack(spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { soundChipsVisible.toggle() }
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "waveform.badge.magnifyingglass")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Sounds")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(soundsMuted ? .tertiary : .secondary)
                            .strikethrough(soundsMuted, color: .secondary)
                        Text("\(doc.soundEvents.count)")
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Image(systemName: soundChipsVisible ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(soundChipsVisible ? "Hide sound categories" : "Show sound categories")
                .accessibilityLabel("Sounds, \(doc.soundEvents.count) events")

                Spacer(minLength: 2)

                if audioPlayer.isAvailable {
                    let muteRed = Color(red: 0.88, green: 0.30, blue: 0.30)
                    Button {
                        audioPlayer.toggleMuteBackgroundSounds()
                    } label: {
                        Text("M")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(soundsMuted ? Color.white : Color.secondary)
                            .frame(width: 17, height: 17)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(soundsMuted ? muteRed : Surface.control(scheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(soundsMuted ? muteRed : Surface.hairline(scheme), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(soundsMuted ? "Unmute non-speech sounds & gaps" : "Mute non-speech sounds & music gaps (play voices only)")
                    .accessibilityLabel(soundsMuted ? "Unmute background sounds" : "Mute background sounds")
                }
            }
            .padding(.horizontal, 7)
            .frame(width: headerWidth, height: soundLaneHeight)
            .background(headerCellBackground)

            columnDivider

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .topLeading) {
                    SoundEventsCanvas(
                        contentKey: snap.key,
                        runs: runs,
                        activeRunId: activeRunId,
                        focusCategory: focused,
                        viewStart: vp.start,
                        viewSpan: vp.span,
                        scheme: scheme
                    )
                    .equatable()
                    .frame(width: width, height: soundLaneHeight)

                    if audioPlayer.isAvailable, vp.contains(currentTime) {
                        let px = CGFloat(vp.x(for: currentTime, width: Double(width)))
                        Rectangle()
                            .fill(Palette.accent)
                            .frame(width: 1.5, height: soundLaneHeight)
                            .offset(x: px - 0.75)
                            .allowsHitTesting(false)
                    }

                    TimelineHoverGhost(hover: hover, color: Palette.ink(scheme))
                }
                .frame(width: width, height: soundLaneHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onEnded { value in
                            let clickX = Double(min(width, max(0, value.location.x)))
                            let clickTime = vp.time(forX: clickX, width: Double(width))
                            // Snap to a run under the cursor (honouring the category filter), else seek there.
                            let hit = runs.last { run in
                                guard focused == nil || run.category == focused else { return false }
                                let x0 = vp.x(for: run.start, width: Double(width))
                                let x1 = max(x0 + 6, vp.x(for: run.end, width: Double(width)))
                                return clickX >= x0 - 3 && clickX <= x1 + 3
                            }
                            let target = hit?.start ?? clickTime
                            if audioPlayer.isAvailable {
                                if hit != nil { audioPlayer.play(from: target) } else { audioPlayer.seek(to: target) }
                            }
                            onSeekCommitted?(target)
                        }
                )
                .onContinuousHover(coordinateSpace: .local) { phase in
                    handleHover(phase, snap: snap, vp: vp, width: width, rows: nil)
                }
            }
            .frame(height: soundLaneHeight)
        }
        .frame(height: soundLaneHeight)
    }

    /// Category chips (`All 227 · Music 187 · Reactions 8`) + a `‹ Laughter · 14:22 ›` stepper.
    /// Height is pinned so the strip can never grow vertically.
    private func soundChipsRow(snap: TimelineSnapshot) -> some View {
        let focusedRuns = soundCategory.flatMap { snap.runsByCategory[$0] } ?? snap.soundRuns
        let t = audioPlayer.currentTime
        let current = MeetingSoundTimeline.current(in: focusedRuns, at: t)
        let prev = MeetingSoundTimeline.step(in: focusedRuns, from: t, forward: false)
        let next = MeetingSoundTimeline.step(in: focusedRuns, from: t, forward: true)

        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    soundChip(title: "All", symbol: nil, count: doc.soundEvents.count, category: nil, selected: soundCategory == nil)
                    ForEach(snap.soundGroups) { group in
                        soundChip(
                            title: group.title, symbol: group.symbolName, count: group.count,
                            category: group.category, selected: soundCategory == group.category)
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 14)
                .frame(height: chipsHeight)
            }
            .frame(height: chipsHeight)
            .mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                }
            )

            if let current {
                HStack(spacing: 1) {
                    stepperArrow("chevron.left", help: "Previous sound", target: prev)
                    Button {
                        if audioPlayer.isAvailable { audioPlayer.play(from: current.start) }
                        onSeekCommitted?(current.start)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: current.symbolName)
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(MeetingSoundPalette.color(current.category))
                            Text(current.label)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.85))
                                .lineLimit(1)
                            Text(MeetingFormatting.clock(current.start))
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                            if current.count > 1 {
                                Text("×\(current.count)")
                                    .font(.system(size: 9).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 20)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Play \(current.label) at \(MeetingFormatting.clock(current.start))" + (current.count > 1 ? " (\(current.count) hits until \(MeetingFormatting.clock(current.end)))" : ""))
                    stepperArrow("chevron.right", help: "Next sound", target: next)
                }
                .padding(.horizontal, 2)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )
                .fixedSize()
                .padding(.trailing, 6)
            }
        }
        .frame(height: chipsHeight)
        .clipped()
    }

    private func soundChip(title: String, symbol: String?, count: Int, category: String?, selected: Bool) -> some View {
        let tint = category.map { MeetingSoundPalette.color($0) } ?? Palette.ink(scheme)
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                soundCategory = (selected && category != nil) ? nil : category
            }
        } label: {
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Text("\(count)")
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 7)
            .frame(height: 19)
            .background(
                Capsule().fill(selected ? tint.opacity(scheme == .dark ? 0.2 : 0.13) : Color.clear)
            )
            .overlay(
                Capsule().strokeBorder(selected ? tint.opacity(0.55) : Surface.hairline(scheme), lineWidth: 0.5)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(category == nil ? "Show every sound event" : "Only \(title.lowercased()) on the Sounds lane")
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func stepperArrow(_ symbol: String, help: String, target: MeetingSoundRun?) -> some View {
        Button {
            guard let target else { return }
            if audioPlayer.isAvailable { audioPlayer.play(from: target.start) }
            onSeekCommitted?(target.start)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(target == nil ? Color.secondary.opacity(0.35) : Color.secondary)
                .frame(width: 16, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .help(target.map { "\(help): \($0.label) at \(MeetingFormatting.clock($0.start))" } ?? help)
        .accessibilityLabel(help)
    }

    // MARK: Overview minimap

    private func minimapRow(
        snap: TimelineSnapshot,
        vp: MeetingTimelineViewport,
        colors: [String: Color],
        search: TimelineSearchInfo
    ) -> some View {
        let plan = snap.lanePlan
        let maxRows = 4
        var rowIds: [[String]] = plan.all.prefix(maxRows).map { [$0.speakerId] }
        if plan.all.count > maxRows {
            rowIds[maxRows - 1] = plan.all.dropFirst(maxRows - 1).map(\.speakerId)
        }
        let rowColors = rowIds.map { ids in ids.map { colors[$0] ?? Color.secondary } }

        return HStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.dashed")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                if vp.isZoomed {
                    Text("\(MeetingFormatting.clock(vp.start))–\(MeetingFormatting.clock(vp.end))")
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    Text("Overview")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(width: headerWidth, height: minimapHeight)
            .background(headerCellBackground)

            columnDivider

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let full = MeetingTimelineViewport.fit(duration: snap.duration)
                ZStack(alignment: .topLeading) {
                    TimelineMinimapCanvas(
                        contentKey: snap.key,
                        duration: snap.duration,
                        rowSpeakerIds: rowIds,
                        rowColors: rowColors,
                        segmentsBySpeaker: snap.segmentsBySpeaker,
                        momentTimes: moments.map(\.timestampSeconds),
                        matchStarts: search.starts,
                        searchKey: search.key,
                        scheme: scheme
                    )
                    .equatable()
                    .frame(width: width, height: minimapHeight)

                    if vp.isZoomed {
                        let x0 = CGFloat(full.x(for: vp.start, width: Double(width)))
                        let x1 = CGFloat(full.x(for: vp.end, width: Double(width)))
                        let w = max(6, x1 - x0)
                        // Frost everything outside the visible window…
                        Rectangle()
                            .fill(Surface.card(scheme).opacity(0.62))
                            .frame(width: max(0, x0), height: minimapHeight)
                        Rectangle()
                            .fill(Surface.card(scheme).opacity(0.62))
                            .frame(width: max(0, width - x0 - w), height: minimapHeight)
                            .offset(x: x0 + w)
                        // …and outline the window itself.
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.primary.opacity(scheme == .dark ? 0.05 : 0.03))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(Palette.ink(scheme).opacity(scheme == .dark ? 0.55 : 0.45), lineWidth: 1)
                            )
                            .frame(width: w, height: minimapHeight - 3)
                            .offset(x: min(x0, width - w), y: 1.5)
                            .allowsHitTesting(false)
                    }

                    if let brushRange {
                        let bx0 = CGFloat(full.x(for: brushRange.lowerBound, width: Double(width)))
                        let bx1 = CGFloat(full.x(for: brushRange.upperBound, width: Double(width)))
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Palette.accent.opacity(0.16))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(Palette.accent.opacity(0.7), lineWidth: 1)
                            )
                            .frame(width: max(2, bx1 - bx0), height: minimapHeight - 3)
                            .offset(x: bx0, y: 1.5)
                            .allowsHitTesting(false)
                    }

                    if audioPlayer.isAvailable {
                        let px = CGFloat(full.x(for: audioPlayer.currentTime, width: Double(width)))
                        Rectangle()
                            .fill(Palette.accent)
                            .frame(width: 1, height: minimapHeight)
                            .offset(x: px - 0.5)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: width, height: minimapHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(minimapGesture(vp: vp, width: width))
                .help(vp.isZoomed
                    ? "Drag the window to pan · click to jump there · drag elsewhere to zoom to a range"
                    : "Drag across the overview to zoom into a range · click to zoom in there")
                .accessibilityElement()
                .accessibilityLabel("Meeting overview")
                .accessibilityValue(vp.isZoomed ? "Showing \(MeetingFormatting.clock(vp.start)) to \(MeetingFormatting.clock(vp.end))" : "Whole meeting")
            }
            .frame(height: minimapHeight)
        }
        .frame(height: minimapHeight)
    }

    private func minimapGesture(vp: MeetingTimelineViewport, width: CGFloat) -> some Gesture {
        let full = MeetingTimelineViewport.fit(duration: vp.duration)
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                let t = full.time(forX: Double(value.location.x), width: Double(width))
                if minimapDrag == nil {
                    let t0 = full.time(forX: Double(value.startLocation.x), width: Double(width))
                    minimapDrag = vp.isZoomed && vp.contains(t0) ? .pan(offset: t0 - vp.start) : .brush(anchor: t0)
                }
                switch minimapDrag {
                case .pan(let offset)?:
                    var next = vp
                    next.start = t - offset
                    applyViewport(next.clamped())
                    if audioPlayer.isPlaying { followPlayhead = false }
                case .brush(let anchor)?:
                    if abs(value.translation.width) > 3 {
                        brushRange = min(anchor, t)...max(anchor, t)
                    }
                case nil:
                    break
                }
            }
            .onEnded { value in
                let t = full.time(forX: Double(value.location.x), width: Double(width))
                if case .brush? = minimapDrag {
                    if let range = brushRange {
                        applyViewport(vp.showing(from: range.lowerBound, to: range.upperBound))
                    } else if vp.isZoomed {
                        applyViewport(vp.centered(on: t))
                    } else {
                        // Click at Fit: zoom so ~5 minutes are visible, centred on the click.
                        let level = max(2, min(MeetingTimelineViewport.maxZoom(duration: vp.duration), vp.duration / 300))
                        applyViewport(vp.zoomed(to: level).centered(on: t))
                    }
                    if audioPlayer.isPlaying { followPlayhead = false }
                }
                minimapDrag = nil
                brushRange = nil
            }
    }

    // MARK: Scrub + hover

    private func scrubGesture(snap: TimelineSnapshot, vp: MeetingTimelineViewport, width: CGFloat, rows: [LaneRow]?) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                hover.isScrubbing = true
                let x = min(width, max(0, value.location.x))
                let t = vp.time(forX: Double(x), width: Double(width))
                if audioPlayer.isAvailable { audioPlayer.seek(to: t) }
                updateHover(x: x, y: value.location.y, width: width, snap: snap, vp: vp, rows: rows)
            }
            .onEnded { value in
                hover.isScrubbing = false
                let x = min(width, max(0, value.location.x))
                let t = vp.time(forX: Double(x), width: Double(width))
                onSeekCommitted?(t)
            }
    }

    private func handleHover(_ phase: HoverPhase, snap: TimelineSnapshot, vp: MeetingTimelineViewport, width: CGFloat, rows: [LaneRow]?) {
        switch phase {
        case .active(let p):
            updateHover(x: p.x, y: p.y, width: width, snap: snap, vp: vp, rows: rows)
        case .ended:
            hover.scheduleEnd()
        }
    }

    private func updateHover(x: CGFloat, y: CGFloat?, width: CGFloat, snap: TimelineSnapshot, vp: MeetingTimelineViewport, rows: [LaneRow]?) {
        let cx = min(width, max(0, x))
        var prefer: Set<String>? = nil
        if let rows, let y {
            var top: CGFloat = 0
            for row in rows {
                if y >= top && y < top + row.height {
                    switch row.kind {
                    case .speaker(let e): prefer = [e.speakerId]
                    case .minorAggregate(let es): prefer = Set(es.map(\.speakerId))
                    case .foldFooter: break
                    }
                    break
                }
                top += row.height
            }
        }
        hover.preferIds = prefer
        hover.update(x: cx, width: width, readout: readout(at: vp.time(forX: Double(cx), width: Double(width)), snap: snap, prefer: prefer))
    }

    private func readout(at t: Double, snap: TimelineSnapshot, prefer: Set<String>?) -> TimelineHoverReadout {
        guard let seg = snap.index.segment(at: t, preferring: prefer) else {
            return TimelineHoverReadout(time: t, speaker: nil, color: .secondary, snippet: "", isUnnamed: false)
        }
        let label = doc.resolvedLabel(for: seg.speakerId)
        let idx = snap.speakerIndexById[seg.speakerId] ?? 0
        let spk = doc.speakers.indices.contains(idx) ? doc.speakers[idx] : MeetingSpeaker(id: seg.speakerId, displayName: label)
        return TimelineHoverReadout(
            time: t,
            speaker: label,
            color: colorForSpeaker(spk, idx),
            snippet: MeetingTimelineSnippet.snippet(for: seg, at: t),
            isUnnamed: !spk.isYou && MeetingSpeaker.isUnnamedLabel(label),
            mood: seg.moodEmotion.flatMap { $0.isExpressive ? $0 : nil })
    }

    /// Trackpad: horizontal swipe pans, pinch zooms around the pointer. Mouse: ⌘/⌥ + wheel zooms,
    /// plain wheel pans when zoomed (unless the lanes themselves need to scroll vertically).
    private func handleScrollEvent(_ event: NSEvent) -> Bool {
        guard let x = hover.x, hover.width > 1, let snap = snapshot else { return false }
        let vp = resolvedViewport(snap.duration)
        let width = Double(hover.width)
        let anchor = vp.time(forX: Double(x), width: width)

        func apply(_ next: MeetingTimelineViewport, manualPan: Bool) {
            applyViewport(next)
            if manualPan && audioPlayer.isPlaying { followPlayhead = false }
            hover.update(x: x, width: hover.width, readout: readout(at: next.time(forX: Double(x), width: width), snap: snap, prefer: hover.preferIds))
        }

        switch event.type {
        case .magnify:
            apply(vp.zoomed(by: 1 + Double(event.magnification), anchor: anchor), manualPan: false)
            return true
        case .scrollWheel:
            let dx = Double(event.scrollingDeltaX)
            let dy = Double(event.scrollingDeltaY)
            let precise = event.hasPreciseScrollingDeltas
            if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
                guard dy != 0 else { return false }
                apply(vp.zoomed(by: exp(dy * (precise ? 0.012 : 0.12)), anchor: anchor), manualPan: false)
                return true
            }
            guard vp.isZoomed else { return false }
            if abs(dx) > abs(dy) {
                apply(vp.panned(by: -dx / width * vp.span * (precise ? 1 : 6)), manualPan: true)
                return true
            }
            if !precise, !hover.lanesScroll, dy != 0 {
                apply(vp.panned(by: -dy * vp.span * 0.06), manualPan: true)
                return true
            }
            return false
        default:
            return false
        }
    }

    /// Page-turn follow while playing, and always reveal discrete jumps (transcript clicks,
    /// search steps, moment ticks) that land outside the zoomed window.
    private func followPlayheadIfNeeded(old: Double, new: Double) {
        guard zoomedViewport != nil, !hover.isScrubbing, minimapDrag == nil,
              let snap = snapshot else { return }
        let vp = resolvedViewport(snap.duration)
        let jumped = abs(new - old) > 1.5
        guard (audioPlayer.isPlaying && followPlayhead) || jumped else { return }
        if jumped && !vp.contains(new) {
            applyViewport(vp.centered(on: new))
        } else {
            let next = vp.revealing(new)
            if next != vp { applyViewport(next) }
        }
    }

    // MARK: Preview hooks (deterministic UI renders)

    private func applyPreviewStateIfNeeded(snap: TimelineSnapshot) {
        guard let preview = store.previewTimeline else { return }
        if preview.zoom > 1 {
            applyViewport(MeetingTimelineViewport.fit(duration: snap.duration).zoomed(to: preview.zoom).centered(on: preview.center))
        }
        soundCategory = preview.soundCategory
        showAllSpeakers = preview.showAllSpeakers
    }

    private func applyPreviewHoverIfNeeded(snap: TimelineSnapshot, vp: MeetingTimelineViewport, width: CGFloat, rows: [LaneRow]) {
        guard let preview = store.previewTimeline, let hoverTime = preview.hoverTime else { return }
        // Several lane blocks exist (scrolling + pinned fold row); only the one holding the target lane applies.
        if let id = preview.hoverSpeakerId, !rows.contains(where: { $0.id == id }) { return }
        DispatchQueue.main.async {
            let v = resolvedViewport(snap.duration)
            let x = CGFloat(v.x(for: hoverTime, width: Double(width)))
            var y: CGFloat? = nil
            if let id = preview.hoverSpeakerId {
                var top: CGFloat = 0
                for row in rows {
                    if row.id == id { y = top + row.height / 2; break }
                    top += row.height
                }
            }
            updateHover(x: x, y: y, width: width, snap: snap, vp: v, rows: rows)
        }
    }
}

/// Deterministic timeline state for preview renders (zoom, hover, sound filter).
struct MeetingTimelinePreviewState {
    var zoom: Double = 1
    var center: Double = 0
    var hoverTime: Double? = nil
    var hoverSpeakerId: String? = nil
    var soundCategory: String? = nil
    var showAllSpeakers = false
}

// MARK: - Timeline support types

private struct LaneRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case speaker(MeetingSpeakerLanePlan.Entry)
        case minorAggregate([MeetingSpeakerLanePlan.Entry])
        case foldFooter(Int)
    }

    let id: String
    let kind: Kind
    let height: CGFloat
}

private struct CanvasLane: Equatable {
    enum Style: Equatable { case full, aggregate, empty }
    let id: String
    let speakerIds: [String]
    let colors: [Color]
    let height: CGFloat
    let style: Style
    let dimmed: Bool
}

/// Everything derived from the transcript once (not per 30 Hz tick).
struct TimelineSnapshot {
    let documentID: String
    let revision: Int
    let key: String
    let duration: Double
    let index: MeetingTimelineIndex
    let segmentsBySpeaker: [String: [MeetingSegment]]
    let speakerIndexById: [String: Int]
    let youIds: Set<String>
    let lanePlan: MeetingSpeakerLanePlan
    let soundGroups: [MeetingSoundGroup]
    let soundRuns: [MeetingSoundRun]
    let runsByCategory: [String: [MeetingSoundRun]]
    var hasMood: Bool = false
    var moodExpressiveCount: Int = 0
}

struct TimelineSearchInfo {
    var key: String = ""
    var starts: [Double] = []
    var ids: Set<String>? = nil
}

/// Memo table for `TimelineSnapshot` and search ticks; a reference type so updating it during
/// `body` never schedules another render.
final class TimelineModelCache {
    private var lastSearch = TimelineSearchInfo()

    static func build(doc: MeetingTranscriptDocument, audioDuration: Double, pinned: String?, key: String, revision: Int) -> TimelineSnapshot {
        let index = MeetingTimelineIndex(doc.segments)
        let duration = max(0.5, max(audioDuration, max(doc.metrics.durationSeconds, index.segments.map(\.end).max() ?? 0)))
        var bySpeaker: [String: [MeetingSegment]] = [:]
        for seg in index.segments { bySpeaker[seg.speakerId, default: []].append(seg) }
        var indexById: [String: Int] = [:]
        for (i, s) in doc.speakers.enumerated() { indexById[s.id] = i }
        let runs = MeetingSoundTimeline.runs(doc.soundEvents)
        let snap = TimelineSnapshot(
            documentID: doc.id, revision: revision,
            key: key,
            duration: duration,
            index: index,
            segmentsBySpeaker: bySpeaker,
            speakerIndexById: indexById,
            youIds: Set(doc.speakers.filter(\.isYou).map(\.id)),
            lanePlan: MeetingSpeakerLanePlan.make(
                speakers: doc.speakers, segments: index.segments, pinned: pinned.map { [$0] } ?? []),
            soundGroups: MeetingSoundTimeline.groups(doc.soundEvents),
            soundRuns: runs,
            runsByCategory: Dictionary(grouping: runs, by: \.category),
            hasMood: MeetingMoodTimeline.hasMood(index.segments),
            moodExpressiveCount: MeetingMoodTimeline.expressiveCount(index.segments))
        return snap
    }

    func search(_ matches: [MeetingSegment]?) -> TimelineSearchInfo {
        guard let matches else {
            if !lastSearch.key.isEmpty { lastSearch = TimelineSearchInfo() }
            return lastSearch
        }
        let key = "\(matches.count)|\(matches.first?.id ?? "")|\(matches.last?.id ?? "")"
        if lastSearch.key == key { return lastSearch }
        lastSearch = TimelineSearchInfo(key: key, starts: matches.map(\.start).sorted(), ids: Set(matches.map(\.id)))
        return lastSearch
    }
}

struct TimelineHoverReadout: Equatable {
    let time: Double
    let speaker: String?
    let color: Color
    let snippet: String
    let isUnnamed: Bool
    /// Expressive mood of the hovered turn, when the meeting was mood-tagged.
    var mood: MeetingEmotion? = nil
}

/// Hover/scrub state observed only by the ghost hairlines and the hover card.
final class TimelineHoverState: ObservableObject {
    @Published private(set) var x: CGFloat? = nil
    @Published private(set) var width: CGFloat = 1
    @Published private(set) var readout: TimelineHoverReadout? = nil
    /// Plain (unpublished) flags read by gesture and scroll handlers.
    var isScrubbing = false
    var lanesScroll = false
    var preferIds: Set<String>? = nil
    private var generation: UInt64 = 0

    func update(x: CGFloat, width: CGFloat, readout: TimelineHoverReadout) {
        generation &+= 1
        if self.x != x { self.x = x }
        if self.width != width { self.width = width }
        if self.readout != readout { self.readout = readout }
    }

    /// Debounced so crossing the 0.5 pt hairline between rows never blinks the card.
    func scheduleEnd() {
        generation &+= 1
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            guard let self, self.generation == gen, !self.isScrubbing else { return }
            self.clear()
        }
    }

    func clear() {
        if x != nil { x = nil }
        if readout != nil { readout = nil }
    }
}

/// Local scroll-wheel / pinch monitor, only acting while the pointer is over the timeline.
final class TimelineScrollMonitor {
    private var onEvent: ((NSEvent) -> Bool)?
    private var monitor: Any?

    /// Refreshed on every render so the handler always sees the current view values.
    func setHandler(_ handler: @escaping (NSEvent) -> Bool) {
        onEvent = handler
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
            guard let self, let handler = self.onEvent else { return event }
            return handler(event) ? nil : event
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit { remove() }
}

/// Ghost hairline at the pointer, repeated in every row so it reads as one line across lanes.
private struct TimelineHoverGhost: View {
    @ObservedObject var hover: TimelineHoverState
    let color: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let x = hover.x {
                Rectangle()
                    .fill(color.opacity(0.5))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
                    .offset(x: x - 0.5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// `42:18  ● Pooja  …noise floor alag hoga.` riding the ruler next to the pointer, flipping to
/// the left near the right edge so it never clips.
private struct TimelineHoverCard: View {
    @ObservedObject var hover: TimelineHoverState
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Full-width base: without it the ZStack hugs the card and the guide has no effect.
            Color.clear
            if let x = hover.x, let r = hover.readout {
                let width = hover.width
                // Size the snippet to the roomier side of the pointer so the card never covers it.
                let room = max(width - x - 14, x - 14)
                card(r, maxChars: max(12, min(72, Int((room - 125) / 5.6))))
                    .fixedSize()
                    .alignmentGuide(.leading) { d in
                        let right = x + 7
                        let left = x - 7 - d.width
                        let lead = right + d.width <= width ? right : max(0, left)
                        return -lead
                    }
                    .alignmentGuide(.top) { _ in -1.5 }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func card(_ r: TimelineHoverReadout, maxChars: Int) -> some View {
        let snippet = r.snippet.count > maxChars ? String(r.snippet.prefix(maxChars - 1)) + "…" : r.snippet
        return HStack(spacing: 5) {
            Text(MeetingFormatting.clock(r.time))
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
            if let speaker = r.speaker {
                Circle()
                    .fill(r.isUnnamed ? Color.clear : r.color)
                    .overlay(Circle().strokeBorder(r.color, lineWidth: r.isUnnamed ? 1.2 : 0))
                    .frame(width: 5.5, height: 5.5)
                Text(speaker.count > 18 ? String(speaker.prefix(17)) + "…" : speaker)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.9))
                if let mood = r.mood {
                    Text(mood.label)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(MeetingMoodPalette.color(mood, scheme: scheme))
                        .padding(.horizontal, 4)
                        .frame(height: 13)
                        .background(
                            Capsule().fill(MeetingMoodPalette.color(mood, scheme: scheme).opacity(scheme == .dark ? 0.2 : 0.13))
                        )
                }
                if !snippet.isEmpty {
                    Text(snippet)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Silence")
                    .font(.system(size: 10).italic())
                    .foregroundStyle(.tertiary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
        .frame(height: 17)
        .background(
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(Surface.card(scheme))
                .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.12), radius: 3, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
        )
    }
}

/// The ember playhead cap sitting on the ruler's baseline.
private struct PlayheadFlag: View {
    var color: Color = Palette.accent

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(color)
                .frame(width: 7, height: 5)
        }
        .frame(width: 7, height: 5)
    }
}

enum MeetingSoundPalette {
    static func color(_ category: String) -> Color {
        switch category {
        case "reaction": return Color(red: 0.92, green: 0.60, blue: 0.18) // Amber
        case "alert": return Color(red: 0.90, green: 0.30, blue: 0.30)    // Red
        case "workspace": return Color(red: 0.28, green: 0.58, blue: 0.96) // Cobalt
        case "music": return Color(red: 0.68, green: 0.46, blue: 0.94)    // Violet
        case "animal": return Color(red: 0.22, green: 0.74, blue: 0.50)   // Emerald
        case "environment": return Color(red: 0.20, green: 0.70, blue: 0.76) // Teal
        default: return Color.secondary
        }
    }
}

/// Mood colors: warm amber / emerald for upbeat & excited, crimson for heated, cool indigo for
/// reflective, and plain ink for calm so the caret orange stays the only accent that means "you".
enum MeetingMoodPalette {
    static func color(_ mood: MeetingEmotion, scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        switch mood {
        case .happy: return dark ? Color(red: 0.96, green: 0.72, blue: 0.27) : Color(red: 0.84, green: 0.55, blue: 0.06)
        case .surprised: return dark ? Color(red: 0.30, green: 0.80, blue: 0.58) : Color(red: 0.10, green: 0.60, blue: 0.40)
        case .angry: return dark ? Color(red: 0.95, green: 0.38, blue: 0.45) : Color(red: 0.80, green: 0.18, blue: 0.28)
        case .sad: return dark ? Color(red: 0.55, green: 0.60, blue: 0.98) : Color(red: 0.33, green: 0.38, blue: 0.86)
        case .neutral: return dark ? Color.white : Color.black
        }
    }
}

// MARK: - Equatable Canvas layers

/// Adaptive monospaced ruler + ink search-hit ticks.
private struct TimeRulerCanvas: View, Equatable {
    let viewStart: Double
    let viewSpan: Double
    let majorStep: Double
    let matchStarts: [Double]
    let searchKey: String
    let scheme: ColorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewStart == rhs.viewStart && lhs.viewSpan == rhs.viewSpan && lhs.majorStep == rhs.majorStep
            && lhs.searchKey == rhs.searchKey && lhs.scheme == rhs.scheme
    }

    var body: some View {
        let ink = Palette.ink(scheme)
        Canvas { ctx, size in
            let vp = MeetingTimelineViewport(duration: viewStart + viewSpan, start: viewStart, span: viewSpan)
            let w = Double(size.width)
            let h = size.height
            let minor = MeetingTimelineRuler.minorStep(for: majorStep)

            var minorPath = Path()
            for t in MeetingTimelineRuler.ticks(from: viewStart, to: viewStart + viewSpan, step: minor) {
                let x = CGFloat(vp.x(for: t, width: w)).rounded() + 0.25
                minorPath.move(to: CGPoint(x: x, y: h - 3))
                minorPath.addLine(to: CGPoint(x: x, y: h))
            }
            ctx.stroke(minorPath, with: .color(ink.opacity(scheme == .dark ? 0.16 : 0.14)), lineWidth: 0.5)

            var majorPath = Path()
            for t in MeetingTimelineRuler.ticks(from: viewStart, to: viewStart + viewSpan, step: majorStep) {
                let x = CGFloat(vp.x(for: t, width: w)).rounded() + 0.25
                majorPath.move(to: CGPoint(x: x, y: h - 7))
                majorPath.addLine(to: CGPoint(x: x, y: h))
                let label = ctx.resolve(
                    Text(MeetingTimelineRuler.label(t))
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundColor(ink.opacity(scheme == .dark ? 0.5 : 0.46)))
                let labelSize = label.measure(in: CGSize(width: 80, height: h))
                if x + 3 + labelSize.width <= size.width - 1 {
                    ctx.draw(label, at: CGPoint(x: x + 3, y: h / 2 - 1.5), anchor: .leading)
                }
            }
            ctx.stroke(majorPath, with: .color(ink.opacity(scheme == .dark ? 0.32 : 0.28)), lineWidth: 0.5)

            // Search hits: crisp ink notches on the baseline.
            if !matchStarts.isEmpty {
                var hits = Path()
                for t in matchStarts where t >= viewStart && t <= viewStart + viewSpan {
                    let x = CGFloat(vp.x(for: t, width: w)).rounded()
                    hits.addRoundedRect(in: CGRect(x: x - 1, y: h - 6, width: 2, height: 6), cornerSize: CGSize(width: 1, height: 1))
                }
                ctx.fill(hits, with: .color(ink.opacity(0.88)))
            }
        }
    }
}

/// Equatable static Canvas for multitrack speaker clips & waveform bars so 30 Hz playhead ticks
/// only move the lightweight playhead overlay without re-rasterizing paths. Culls everything
/// outside the zoomed window.
private struct MultitrackWaveformCanvas: View, Equatable {
    let contentKey: String
    let segmentsBySpeaker: [String: [MeetingSegment]]
    let lanes: [CanvasLane]
    let youIds: Set<String>
    let captureMode: MeetingCaptureMode
    let viewStart: Double
    let viewSpan: Double
    let duration: Double
    let gridStep: Double
    let activeSegId: String?
    let searchKey: String
    let searchMatchIds: Set<String>?
    let micBins: [Float]
    let sysBins: [Float]
    let mixedBins: [Float]
    let momentTimes: [Double]
    let scheme: ColorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contentKey == rhs.contentKey
            && lhs.lanes == rhs.lanes
            && lhs.captureMode == rhs.captureMode
            && lhs.viewStart == rhs.viewStart
            && lhs.viewSpan == rhs.viewSpan
            && lhs.duration == rhs.duration
            && lhs.gridStep == rhs.gridStep
            && lhs.activeSegId == rhs.activeSegId
            && lhs.searchKey == rhs.searchKey
            && lhs.micBins.count == rhs.micBins.count
            && lhs.sysBins.count == rhs.sysBins.count
            && lhs.mixedBins.count == rhs.mixedBins.count
            && lhs.momentTimes == rhs.momentTimes
            && lhs.scheme == rhs.scheme
    }

    private func bins(for speakerId: String) -> [Float] {
        if captureMode == .dualChannel { return youIds.contains(speakerId) ? micBins : sysBins }
        return mixedBins
    }

    /// Linear-interpolated envelope value at `t`.
    private func amplitude(_ bins: [Float], at t: Double) -> CGFloat {
        guard !bins.isEmpty, duration > 0 else { return 0.22 }
        let pos = min(Double(bins.count - 1), max(0, t / duration * Double(bins.count) - 0.5))
        let i0 = Int(pos)
        let i1 = min(bins.count - 1, i0 + 1)
        let f = Float(pos - Double(i0))
        return CGFloat(bins[i0] * (1 - f) + bins[i1] * f)
    }

    var body: some View {
        let hairColor = scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.07)
        let tickColor = scheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.045)
        let viewEnd = viewStart + viewSpan
        let searching = searchMatchIds != nil

        Canvas { ctx, size in
            let w = Double(size.width)
            func xOf(_ t: Double) -> CGFloat { CGFloat((t - viewStart) / max(0.001, viewSpan) * w) }

            // Vertical time guides on the ruler's major ticks (one batched path).
            var guidePath = Path()
            for t in MeetingTimelineRuler.ticks(from: viewStart, to: viewEnd, step: gridStep) where t > viewStart {
                let gx = xOf(t).rounded() + 0.25
                guidePath.move(to: CGPoint(x: gx, y: 0))
                guidePath.addLine(to: CGPoint(x: gx, y: size.height))
            }
            ctx.stroke(guidePath, with: .color(tickColor), lineWidth: 0.5)

            var dividerPath = Path()
            var laneTop: CGFloat = 0
            for (rowIdx, lane) in lanes.enumerated() {
                defer { laneTop += lane.height }
                if rowIdx > 0 {
                    dividerPath.move(to: CGPoint(x: 0, y: laneTop))
                    dividerPath.addLine(to: CGPoint(x: size.width, y: laneTop))
                }
                guard lane.style != .empty else { continue }
                let isFull = lane.style == .full
                let inset: CGFloat = isFull ? 5 : 6

                for (k, speakerId) in lane.speakerIds.enumerated() {
                    let color = k < lane.colors.count ? lane.colors[k] : Palette.accent
                    let spkBins = bins(for: speakerId)
                    var normalClips = Path()
                    var faintClips = Path()
                    var strongClips = Path()
                    var activeClips = Path()
                    var normalBars = Path()
                    var faintBars = Path()
                    var strongBars = Path()

                    for seg in segmentsBySpeaker[speakerId] ?? [] {
                        if seg.end < viewStart { continue }
                        if seg.start > viewEnd { break }
                        let x0 = xOf(max(0, seg.start))
                        let x1 = xOf(min(duration, max(seg.start, seg.end)))
                        let clipW = max(isFull ? 3 : 2, x1 - x0)
                        let clipRect = CGRect(x: x0, y: laneTop + inset, width: clipW, height: lane.height - inset * 2)
                        let corner = CGSize(width: isFull ? 3.5 : 2, height: isFull ? 3.5 : 2)
                        let isActive = activeSegId == seg.id
                        let isMatch = searchMatchIds?.contains(seg.id) ?? false
                        let faint = searching && !isMatch && !isActive

                        if isActive {
                            activeClips.addRoundedRect(in: clipRect, cornerSize: corner)
                        } else if faint {
                            faintClips.addRoundedRect(in: clipRect, cornerSize: corner)
                        } else if isMatch {
                            strongClips.addRoundedRect(in: clipRect, cornerSize: corner)
                        } else {
                            normalClips.addRoundedRect(in: clipRect, cornerSize: corner)
                        }

                        // REAL RMS amplitude bars inside the clip, culled to the visible width.
                        guard isFull, clipW >= 6 else { continue }
                        let barStep: CGFloat = 2.6
                        let barW: CGFloat = 1.4
                        let maxBarH = clipRect.height - 4.0
                        let midY = clipRect.midY
                        var bx = clipRect.minX + 2.0
                        if bx < 0 { bx += ((-bx) / barStep).rounded(.down) * barStep }
                        let barEnd = min(clipRect.maxX - 1.5, size.width)
                        while bx + barW <= barEnd {
                            let t = viewStart + Double(bx + barW / 2) / w * viewSpan
                            let amp = amplitude(spkBins, at: t)
                            let bh = max(2.0, min(maxBarH, 2.0 + amp * (maxBarH - 2.0)))
                            let barRect = CGRect(x: bx, y: midY - bh / 2, width: barW, height: bh)
                            let barCorner = CGSize(width: 0.7, height: 0.7)
                            if isActive || isMatch {
                                strongBars.addRoundedRect(in: barRect, cornerSize: barCorner)
                            } else if faint {
                                faintBars.addRoundedRect(in: barRect, cornerSize: barCorner)
                            } else {
                                normalBars.addRoundedRect(in: barRect, cornerSize: barCorner)
                            }
                            bx += barStep
                        }
                    }

                    let base: Double = lane.dimmed ? 0.18 : (scheme == .dark ? 0.56 : 0.68)
                    let aggregateBase: Double = lane.dimmed ? 0.16 : (scheme == .dark ? 0.5 : 0.6)
                    ctx.fill(normalClips, with: .color(color.opacity(isFull ? base : aggregateBase)))
                    ctx.fill(normalBars, with: .color(Color.white.opacity(lane.dimmed ? 0.25 : 0.72)))
                    if !faintClips.isEmpty {
                        ctx.fill(faintClips, with: .color(color.opacity(lane.dimmed ? 0.08 : 0.15)))
                        ctx.fill(faintBars, with: .color(Color.white.opacity(0.2)))
                    }
                    if !strongClips.isEmpty || !activeClips.isEmpty {
                        let strongOpacity: Double = lane.dimmed ? 0.3 : 0.95
                        ctx.fill(strongClips, with: .color(color.opacity(strongOpacity)))
                        ctx.fill(activeClips, with: .color(color.opacity(lane.dimmed ? 0.2 : 0.92)))
                        ctx.stroke(activeClips, with: .color(Color.white.opacity(scheme == .dark ? 0.55 : 0.7)), lineWidth: 0.75)
                        if searching {
                            ctx.stroke(strongClips, with: .color(Palette.ink(scheme).opacity(scheme == .dark ? 0.7 : 0.55)), lineWidth: 0.75)
                        }
                        ctx.fill(strongBars, with: .color(Color.white.opacity(lane.dimmed ? 0.3 : 0.94)))
                    }
                }
            }
            ctx.stroke(dividerPath, with: .color(hairColor), lineWidth: 0.5)

            // Faint guides continuing each moment tick down through the lanes (single batched path).
            if !momentTimes.isEmpty {
                var momentPath = Path()
                for t in momentTimes where t >= viewStart && t <= viewEnd {
                    let mx = xOf(t)
                    momentPath.move(to: CGPoint(x: mx, y: 0))
                    momentPath.addLine(to: CGPoint(x: mx, y: size.height))
                }
                ctx.stroke(momentPath, with: .color(Palette.accent.opacity(scheme == .dark ? 0.30 : 0.26)), lineWidth: 0.75)
            }
        }
    }
}

/// Equatable single-Canvas renderer for sound runs (O(1) SwiftUI view count with 200+ events).
private struct SoundEventsCanvas: View, Equatable {
    let contentKey: String
    let runs: [MeetingSoundRun]
    let activeRunId: String?
    let focusCategory: String?
    let viewStart: Double
    let viewSpan: Double
    let scheme: ColorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contentKey == rhs.contentKey
            && lhs.activeRunId == rhs.activeRunId
            && lhs.focusCategory == rhs.focusCategory
            && lhs.viewStart == rhs.viewStart
            && lhs.viewSpan == rhs.viewSpan
            && lhs.scheme == rhs.scheme
    }

    var body: some View {
        Canvas { ctx, size in
            let w = Double(size.width)
            let viewEnd = viewStart + viewSpan
            func xOf(_ t: Double) -> CGFloat { CGFloat((t - viewStart) / max(0.001, viewSpan) * w) }
            // Unfocused categories first so focused runs always paint on top.
            let ordered = runs.sorted { a, b in
                let fa = focusCategory == nil || a.category == focusCategory
                let fb = focusCategory == nil || b.category == focusCategory
                return fa != fb ? !fa : a.start < b.start
            }
            for run in ordered where run.end >= viewStart && run.start <= viewEnd {
                let focused = focusCategory == nil || run.category == focusCategory
                let x0 = max(-4, xOf(run.start))
                let x1 = min(size.width + 4, max(x0 + 6, xOf(run.end)))
                let color = MeetingSoundPalette.color(run.category)
                let isActive = activeRunId == run.id
                let h: CGFloat = isActive ? 11 : (focused ? 8 : 5)
                let rect = CGRect(x: x0, y: (size.height - h) * 0.5, width: x1 - x0, height: h)
                let path = Path(roundedRect: rect, cornerRadius: min(3.5, h / 2))
                let fill: Double = isActive ? 0.92 : (focused ? (scheme == .dark ? 0.55 : 0.45) : 0.14)
                ctx.fill(path, with: .color(color.opacity(fill)))
                if focused {
                    ctx.stroke(path, with: .color(color.opacity(isActive ? 1 : 0.8)), lineWidth: isActive ? 1 : 0.5)
                }
            }
        }
    }
}

/// Whole-meeting overview: micro speaker rows + orange moment ticks + ink search ticks.
private struct TimelineMinimapCanvas: View, Equatable {
    let contentKey: String
    let duration: Double
    let rowSpeakerIds: [[String]]
    let rowColors: [[Color]]
    let segmentsBySpeaker: [String: [MeetingSegment]]
    let momentTimes: [Double]
    let matchStarts: [Double]
    let searchKey: String
    let scheme: ColorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contentKey == rhs.contentKey && lhs.duration == rhs.duration
            && lhs.rowSpeakerIds == rhs.rowSpeakerIds && lhs.rowColors == rhs.rowColors
            && lhs.momentTimes == rhs.momentTimes && lhs.searchKey == rhs.searchKey && lhs.scheme == rhs.scheme
    }

    var body: some View {
        Canvas { ctx, size in
            let w = Double(size.width)
            func xOf(_ t: Double) -> CGFloat { CGFloat(t / max(0.001, duration) * w) }
            let rows = max(1, rowSpeakerIds.count)
            let pad: CGFloat = 4
            let rowH = (size.height - pad * 2) / CGFloat(rows)
            let searching = !matchStarts.isEmpty
            for (r, ids) in rowSpeakerIds.enumerated() {
                let y = pad + CGFloat(r) * rowH
                for (k, id) in ids.enumerated() {
                    let color = r < rowColors.count && k < rowColors[r].count ? rowColors[r][k] : Color.secondary
                    var path = Path()
                    for seg in segmentsBySpeaker[id] ?? [] {
                        let x0 = xOf(seg.start)
                        let x1 = max(x0 + 1, xOf(seg.end))
                        path.addRect(CGRect(x: x0, y: y + 0.5, width: x1 - x0, height: max(1, rowH - 1)))
                    }
                    ctx.fill(path, with: .color(color.opacity(searching ? 0.4 : (scheme == .dark ? 0.7 : 0.75))))
                }
            }
            if !momentTimes.isEmpty {
                var p = Path()
                for t in momentTimes {
                    let x = xOf(t)
                    p.addRect(CGRect(x: x - 0.75, y: 1, width: 1.5, height: size.height - 2))
                }
                ctx.fill(p, with: .color(Palette.accent.opacity(0.9)))
            }
            if searching {
                var p = Path()
                for t in matchStarts {
                    let x = xOf(t).rounded()
                    p.addRect(CGRect(x: x - 0.5, y: 0, width: 1.5, height: 4))
                }
                ctx.fill(p, with: .color(Palette.ink(scheme).opacity(0.8)))
            }
        }
    }
}

// MARK: - 08 Scratchpad Quiet Live Transcript Rail (Right Pane During Active Call)

/// Right-hand quiet live transcript & dual-channel audio meter rail shown alongside the Scratchpad
/// while a meeting is actively recording.
struct MeetingLiveTranscriptRail: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text("Live transcript")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                LiveSegmentedMeterRow(
                    label: "Mic",
                    tint: Palette.accent,
                    paused: store.isMeetingPaused,
                    levelProvider: store.meetingMicLevelProvider
                )
                if store.meetingActiveCaptureMode == .dualChannel {
                    LiveSegmentedMeterRow(
                        label: "System",
                        tint: Color(red: 0.28, green: 0.58, blue: 0.96),
                        paused: store.isMeetingPaused,
                        levelProvider: store.meetingSystemLevelProvider
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if store.meetingLiveSegments.isEmpty {
                            Text(
                                store.isMeetingPaused
                                    ? "Paused"
                                    : "Listening…"
                            )
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 12)
                        }
                        ForEach(store.meetingLiveSegments) { seg in
                            let isYou = seg.speakerId == "YOU"
                            // The colour this person has everywhere else, the deck beside this included.
                            let color = MeetingSpeakerPalette.textColor(
                                MeetingSpeakerPalette.color(
                                    forLabel: seg.speakerLabel, fallbackIndex: 1, isYou: isYou, profiles: store.speakerProfiles),
                                isYou: isYou, scheme: scheme)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(seg.speakerLabel)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(color)
                                    Spacer()
                                    Text(MeetingFormatting.clock(seg.start))
                                        .font(.system(size: 9.5).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                Text(seg.text)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(seg.isProvisional ? Color.secondary : Color.primary.opacity(0.86))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .bilingualSubtitle(for: seg, sessionID: store.activeMeetingId ?? "", isAmbient: false, size: 11)
                            }
                            .id(seg.id)
                        }
                        Color.clear.frame(height: 1).id("rail-bottom")
                    }
                    .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: store.meetingLiveSegments.count) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("rail-bottom", anchor: .bottom)
                    }
                }
            }

            if store.isMeetingPaused {
                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)

                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                    Text(store.collabRoom.pausedByName.map { "Paused by \($0)" } ?? "Paused")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
            }
        }
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}

private struct LiveSegmentedMeterRow: View {
    let label: String
    let tint: Color
    let paused: Bool
    let levelProvider: (() -> Float)?
    @Environment(\.colorScheme) private var scheme

    private let barCount = 34

    var body: some View {
        HStack(spacing: 7) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .leading)

            if paused {
                idleBars
            } else {
                TabVisibilityReader { isActiveTab, windowOnScreen in
                    if !windowOnScreen || !isActiveTab {
                        idleBars
                    } else {
                        TimelineView(.animation(minimumInterval: 0.08)) { ctx in
                            let level = CGFloat(min(1, max(0, levelProvider?() ?? 0)))
                            let t = ctx.date.timeIntervalSinceReferenceDate
                            let litCount = Int((level * CGFloat(barCount)).rounded())
                            HStack(spacing: 0) {
                                ForEach(0..<barCount, id: \.self) { i in
                                    let isLit = i < litCount
                                    let wave = isLit ? (0.45 + 0.55 * CGFloat(abs(sin(t * 9.0 + Double(i) * 0.65)))) : 0
                                    let h: CGFloat = isLit ? max(4, min(12, 4 + 8 * wave * max(0.4, level))) : 3
                                    Capsule()
                                        .fill(isLit ? tint.opacity(0.88) : Color.primary.opacity(scheme == .dark ? 0.14 : 0.12))
                                        .frame(width: 2.2, height: h)
                                    if i < barCount - 1 { Spacer(minLength: 0) }
                                }
                            }
                            .frame(height: 12)
                        }
                    }
                }
            }
        }
    }

    private var idleBars: some View {
        HStack(spacing: 0) {
            ForEach(0..<barCount, id: \.self) { i in
                Capsule()
                    .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.12))
                    .frame(width: 2.2, height: 3)
                if i < barCount - 1 { Spacer(minLength: 0) }
            }
        }
        .frame(height: 12)
    }
}

// MARK: - Flush Recent Dictations Pane

/// Clean, flush-aligned Recent Dictations panel for Home's right pane (replaces the old overlapping
/// floating mini-window stack so Meetings and Dictations sit side-by-side in one unified chrome).
struct RecentDictationsCard: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @State private var hoveredID: String?
    @State private var copiedID: String?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let recent = Array(store.historyDays.lazy.flatMap(\.items).prefix(10))

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Recent dictations")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    store.selectedTab = .history
                } label: {
                    HStack(spacing: 2) {
                        Text("All \(store.historyEntries.count)")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .offset(y: -0.5)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
                .help("Open full dictation history")
            }
            .padding(.horizontal, 12)
            .frame(height: 32)

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(recent) { item in
                        let entry = item.entry
                        let hovered = hoveredID == item.id
                        let copied = copiedID == item.id
                        let clockText = item.time
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2.5) {
                                Text(entry.text)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 5) {
                                    if !clockText.isEmpty {
                                        Text(clockText)
                                    }
                                    if let ms = entry.transcribeMs, ms > 0 {
                                        if !clockText.isEmpty { Text("·") }
                                        Text("\(Int(ms.rounded())) ms")
                                    }
                                }
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 4)
                            Button {
                                store.onCopyText?(entry.text)
                                copiedID = item.id
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                    if copiedID == item.id { copiedID = nil }
                                }
                            } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10, weight: copied ? .bold : .regular))
                                    .foregroundStyle(copied ? Color.green : Color.secondary)
                                    .frame(width: 20, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity((hovered || copied) ? 1 : 0)
                            .allowsHitTesting(hovered || copied)
                            .help("Copy dictation")
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(hovered ? Surface.wash(scheme) : Color.clear)
                        .contentShape(Rectangle())
                        .onHover { hoveredID = $0 ? item.id : (hoveredID == item.id ? nil : hoveredID) }

                        if item.id != recent.last?.id {
                            Rectangle()
                                .fill(Surface.faintHairline(scheme))
                                .frame(height: 0.5)
                                .padding(.horizontal, 10)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}
