import AppKit
import SwiftUI

// MARK: - 04 Multitrack Timeline (Real Audio Waveforms + Interactive Scrubbing + Speaker Solo)

/// Native SwiftUI multitrack speaker timeline driven by real audio RMS envelopes (`MeetingAudioPlayer`)
/// and diarized speaker segments (`MeetingTranscriptDocument`). Each speaker gets a color-coded lane
/// with real waveform bars clipped to their speaking turns, a `MIC`/`SYS`/`ROOM` badge, a `S` (Solo)
/// filter button, and a 30 Hz scrubbable ember playhead.
struct MeetingMultitrackTimeline: View {
    let doc: MeetingTranscriptDocument
    @ObservedObject var audioPlayer: MeetingAudioPlayer
    @ObservedObject var store: AppStore
    @Binding var selectedSpeakerFilter: String?
    /// Bookmarks and timestamped notes, drawn as orange ticks above the lanes.
    var moments: [MeetingMoment] = []
    /// Called when a tick is clicked; defaults to seeking playback there.
    var onSelectMoment: ((MeetingMoment) -> Void)? = nil
    let colorForSpeaker: (_ speaker: MeetingSpeaker, _ index: Int) -> Color
    let onRenameSpeaker: (_ speakerId: String, _ currentLabel: String) -> Void
    var onTagSpeakerAsMe: ((_ speakerId: String) -> Void)? = nil
    let onOpenSpeakerProfile: (_ profile: SpeakerVoiceprintStore.Entry) -> Void

    @Environment(\.colorScheme) private var scheme

    private let rowHeight: CGFloat = 29
    private let headerWidth: CGFloat = 132

    private var totalDuration: Double {
        let segMax = doc.segments.map(\.end).max() ?? 0
        return max(0.5, max(audioPlayer.duration, max(doc.metrics.durationSeconds, segMax)))
    }

    private var activeSegment: MeetingSegment? {
        guard audioPlayer.isAvailable && (audioPlayer.isPlaying || audioPlayer.currentTime > 0) else {
            return nil
        }
        guard let id = MeetingAudioPlayer.activeSegmentID(in: doc.segments, at: audioPlayer.currentTime) else {
            return nil
        }
        return doc.segments.first { $0.id == id }
    }

    private var rateLabel: String {
        let r = audioPlayer.playbackRate
        if abs(r - round(r)) < 0.01 { return "\(Int(round(r)))×" }
        return String(format: "%.2g×", r)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let activeSeg = activeSegment
        let speakers = doc.speakers
        let visibleRows = min(max(speakers.count, 1), 4)
        let lanesAreaHeight = CGFloat(visibleRows) * rowHeight

        VStack(spacing: 0) {
            transportBar

            if !moments.isEmpty {
                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)
                momentsLane
            }

            if !speakers.isEmpty {
                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)

                Group {
                    if speakers.count > 4 {
                        ScrollView(.vertical, showsIndicators: true) {
                            multitrackRows(speakers: speakers, activeSeg: activeSeg)
                        }
                        .frame(height: lanesAreaHeight)
                    } else {
                        multitrackRows(speakers: speakers, activeSeg: activeSeg)
                            .frame(height: lanesAreaHeight)
                    }
                }
            }

            if !doc.soundEvents.isEmpty {
                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)
                soundEventsLane(events: doc.soundEvents)
                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)
                soundEventsStrip(events: doc.soundEvents)
            }
        }
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private var transportBar: some View {
        HStack(spacing: 7) {
            if audioPlayer.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 22, height: 22)
                Text("Preparing audio waveforms…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else if audioPlayer.isAvailable {
                Button {
                    audioPlayer.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Palette.accent)
                        Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: audioPlayer.isPlaying ? 0 : 0.7)
                    }
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(audioPlayer.isPlaying ? "Pause playback" : "Play meeting audio")

                HStack(spacing: 2) {
                    Button {
                        audioPlayer.skip(by: -10)
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 19, height: 19)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Skip back 10 seconds")

                    Button {
                        audioPlayer.skip(by: 10)
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 19, height: 19)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Skip forward 10 seconds")
                }

                HStack(spacing: 3) {
                    Text(MeetingFormatting.clock(audioPlayer.currentTime))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(audioPlayer.isPlaying ? .primary : .secondary)
                    Text("/")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Text(MeetingFormatting.clock(totalDuration))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                Button {
                    audioPlayer.cyclePlaybackRate()
                } label: {
                    Text(rateLabel)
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
                .buttonStyle(.plain)
                .help("Playback speed (1×, 1.25×, 1.5×, 2×)")
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text("Timeline · \(MeetingFormatting.clock(totalDuration))")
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
            } else if audioPlayer.isAvailable {
                Text("Scrub lanes · S to solo")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
            .padding(.horizontal, 9)
        .frame(height: 33)
    }

    /// Thin strip of orange ticks, one per moment, aligned with the lanes below.
    private var momentsLane: some View {
        let laneHeight: CGFloat = 18
        let duration = totalDuration
        return HStack(spacing: 0) {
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
            .frame(width: headerWidth, height: laneHeight)
            .background(scheme == .dark ? Color.white.opacity(0.015) : Color.black.opacity(0.015))

            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: 0.5)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    ForEach(moments) { moment in
                        let x = max(0, min(width, CGFloat(moment.timestampSeconds / duration) * width))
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
                                .frame(width: 9, height: laneHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: x - 4.5)
                        .help("[\(moment.clockLabel)] \(moment.displayNote)")
                        .accessibilityLabel("Moment at \(moment.clockLabel): \(moment.displayNote)")
                    }
                }
                .frame(width: width, height: laneHeight, alignment: .leading)
            }
            .frame(height: laneHeight)
        }
        .frame(height: laneHeight)
    }

    private func soundEventColor(_ category: String) -> Color {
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

    private func soundEventsLane(events: [MeetingSoundEvent]) -> some View {
        let laneHeight: CGFloat = 24
        let duration = totalDuration
        let currentTime = audioPlayer.currentTime
        let playheadVisible = audioPlayer.isAvailable
        let activeEventId: String? = playheadVisible
            ? events.first(where: { currentTime >= $0.start && currentTime <= $0.end })?.id
            : nil

        return HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("Sounds")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(events.count)")
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 0.5)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(width: headerWidth, height: laneHeight)
            .background(scheme == .dark ? Color.white.opacity(0.015) : Color.black.opacity(0.015))

            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: 0.5)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    SoundEventsCanvas(
                        docId: doc.id,
                        events: events,
                        activeEventId: activeEventId,
                        duration: duration,
                        scheme: scheme
                    )
                    .equatable()
                    .frame(width: width, height: laneHeight)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                guard audioPlayer.isAvailable else { return }
                                let clickX = min(width, max(0, value.location.x))
                                let clickTime = Double(clickX / width) * duration
                                // Snap to a sound marker under the cursor if present; otherwise seek directly.
                                if let hit = events.first(where: { ev in
                                    let x0 = max(0, min(width - 8, CGFloat(ev.start / duration) * width))
                                    let spanW = max(8, CGFloat((ev.end - ev.start) / duration) * width)
                                    return clickX >= x0 - 2 && clickX <= x0 + spanW + 2
                                }) {
                                    audioPlayer.play(from: hit.start)
                                } else {
                                    audioPlayer.seek(to: clickTime)
                                }
                            }
                    )

                    // Synchronized vertical playhead line aligned with speaker lanes above.
                    if playheadVisible {
                        let px = max(0, min(width, CGFloat(currentTime / duration) * width))
                        Rectangle()
                            .fill(Palette.accent)
                            .frame(width: 1.5, height: laneHeight)
                            .offset(x: px - 0.75)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: width, height: laneHeight, alignment: .leading)
            }
            .frame(height: laneHeight)
        }
        .frame(height: laneHeight)
    }

    private func soundEventsStrip(events: [MeetingSoundEvent]) -> some View {
        let currentTime = audioPlayer.currentTime
        let playheadVisible = audioPlayer.isAvailable
        let activeEventId: String? = playheadVisible
            ? events.first(where: { currentTime >= $0.start && currentTime <= $0.end })?.id
            : nil
        return ScrollView(.horizontal, showsIndicators: false) {
            // LazyHStack keeps view count O(visible pills) instead of materializing hundreds of off-screen buttons.
            LazyHStack(spacing: 5) {
                ForEach(events) { ev in
                    let color = soundEventColor(ev.category)
                    let isActive = activeEventId == ev.id
                    Button {
                        if audioPlayer.isAvailable {
                            audioPlayer.play(from: ev.start)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: ev.symbolName)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(color)
                            Text(ev.label)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(isActive ? .primary : .secondary)
                            Text(MeetingFormatting.clock(ev.start))
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(
                            Capsule().fill(
                                isActive
                                    ? color.opacity(scheme == .dark ? 0.24 : 0.16)
                                    : Surface.control(scheme)
                            )
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isActive ? color.opacity(0.6) : Surface.hairline(scheme),
                                lineWidth: 0.5
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Jump to \(ev.label) at \(MeetingFormatting.clock(ev.start))")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .frame(height: 30)
    }

    private func multitrackRows(
        speakers: [MeetingSpeaker],
        activeSeg: MeetingSegment?
    ) -> some View {
        let totalHeight = CGFloat(speakers.count) * rowHeight
        let duration = totalDuration
        let currentTime = audioPlayer.currentTime
        let playheadVisible = audioPlayer.isAvailable
        let activeSegId = activeSeg?.id

        return HStack(spacing: 0) {
            // Left speaker headers (name menu, channel tag, Solo toggle)
            VStack(spacing: 0) {
                ForEach(Array(speakers.enumerated()), id: \.element.id) { idx, spk in
                    let label = doc.resolvedLabel(for: spk.id)
                    let isUnnamed = !spk.isYou && MeetingSpeaker.isUnnamedLabel(label)
                    let color = colorForSpeaker(spk, idx)
                    let isSolo = selectedSpeakerFilter == spk.id
                    let isSpeakingNow = activeSeg?.speakerId == spk.id
                    let matchedProfile = store.speakerProfiles.first {
                        $0.name.caseInsensitiveCompare(label) == .orderedSame
                    }
                    let channelTag: String = {
                        if doc.captureMode == .singleMic { return "ROOM" }
                        return spk.isYou ? "MIC" : "SYS"
                    }()

                    HStack(spacing: 5) {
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
                                Button("That’s me (\(store.config.resolvedCollabDisplayName))") {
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
                        .help(isUnnamed ? "Unnamed speaker — click to assign a name" : "Click to rename or open speaker profile")

                        Text(channelTag)
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .fixedSize()

                        Spacer(minLength: 2)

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
                        .help(isSolo ? "Un-solo \(label)" : "Solo \(label) in transcript")
                    }
                    .padding(.horizontal, 7)
                    .frame(width: headerWidth, height: rowHeight)
                    .background(
                        isSpeakingNow
                            ? color.opacity(scheme == .dark ? 0.16 : 0.12)
                            : (scheme == .dark ? Color.white.opacity(0.015) : Color.black.opacity(0.015))
                    )
                    .overlay(alignment: .bottom) {
                        if idx < speakers.count - 1 {
                            Rectangle()
                                .fill(Surface.faintHairline(scheme))
                                .frame(height: 0.5)
                        }
                    }
                }
            }

            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: 0.5)

            // Right multitrack waveform lanes (Equatable batched Canvas) + lightweight 30 Hz scrub playhead overlay
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let speakerColors = speakers.enumerated().map { colorForSpeaker($0.element, $0.offset) }

                ZStack(alignment: .topLeading) {
                    MultitrackWaveformCanvas(
                        docId: doc.id,
                        segments: doc.segments,
                        speakers: speakers,
                        speakerColors: speakerColors,
                        selectedSpeakerFilter: selectedSpeakerFilter,
                        activeSegId: activeSegId,
                        duration: duration,
                        captureMode: doc.captureMode,
                        micBins: audioPlayer.envelopeBins(for: .mic),
                        sysBins: audioPlayer.envelopeBins(for: .system),
                        mixedBins: audioPlayer.envelopeBins(for: .mixed),
                        moments: moments,
                        rowHeight: rowHeight,
                        scheme: scheme
                    )
                    .equatable()
                    .frame(width: width, height: totalHeight)

                    // Lightweight 30 Hz ember playhead overlay (never re-rasterizes clip/waveform paths).
                    if playheadVisible {
                        let px = CGFloat(min(1, max(0, currentTime / duration))) * width
                        ZStack(alignment: .topLeading) {
                            Rectangle()
                                .fill(Palette.accent)
                                .frame(width: 1.5, height: totalHeight)
                                .offset(x: px - 0.75)
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(Palette.accent)
                                .frame(width: 7, height: 4.5)
                                .offset(x: min(max(0, px - 3.5), max(0, width - 7)))
                        }
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: width, height: totalHeight)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard audioPlayer.isAvailable else { return }
                            let ratio = min(1, max(0, Double(value.location.x / width)))
                            audioPlayer.seek(to: ratio * duration)
                        }
                )
            }
            .frame(height: totalHeight)
        }
    }
}

/// Equatable static Canvas for multitrack speaker clips & waveform bars so 30 Hz playhead ticks
/// only move the lightweight playhead overlay without re-rasterizing paths.
private struct MultitrackWaveformCanvas: View, Equatable {
    let docId: String
    let segments: [MeetingSegment]
    let speakers: [MeetingSpeaker]
    let speakerColors: [Color]
    let selectedSpeakerFilter: String?
    let activeSegId: String?
    let duration: Double
    let captureMode: MeetingCaptureMode
    let micBins: [Float]
    let sysBins: [Float]
    let mixedBins: [Float]
    let moments: [MeetingMoment]
    let rowHeight: CGFloat
    let scheme: ColorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.docId == rhs.docId
            && lhs.segments.count == rhs.segments.count
            && lhs.speakers.count == rhs.speakers.count
            && lhs.selectedSpeakerFilter == rhs.selectedSpeakerFilter
            && lhs.activeSegId == rhs.activeSegId
            && lhs.duration == rhs.duration
            && lhs.captureMode == rhs.captureMode
            && lhs.micBins.count == rhs.micBins.count
            && lhs.sysBins.count == rhs.sysBins.count
            && lhs.mixedBins.count == rhs.mixedBins.count
            && lhs.moments.count == rhs.moments.count
            && lhs.rowHeight == rhs.rowHeight
            && lhs.scheme == rhs.scheme
    }

    var body: some View {
        let hairColor = scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.07)
        let tickColor = scheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.04)
        let segmentsBySpeaker = Dictionary(grouping: segments, by: \.speakerId)

        Canvas { ctx, size in
            // Subtle vertical time guide lines every ~15–120 s (single batched path)
            let stepSec: Double = duration > 600 ? 120 : (duration > 180 ? 30 : (duration > 60 ? 15 : 5))
            var guidePath = Path()
            var t = stepSec
            while t < duration {
                let gx = CGFloat(t / duration) * size.width
                guidePath.move(to: CGPoint(x: gx, y: 0))
                guidePath.addLine(to: CGPoint(x: gx, y: size.height))
                t += stepSec
            }
            ctx.stroke(guidePath, with: .color(tickColor), lineWidth: 0.5)

            // Horizontal lane dividers + batched colored clips + batched REAL audio waveform bars
            var dividerPath = Path()
            for (rowIdx, spk) in speakers.enumerated() {
                let laneTop = CGFloat(rowIdx) * rowHeight
                if rowIdx > 0 {
                    dividerPath.move(to: CGPoint(x: 0, y: laneTop))
                    dividerPath.addLine(to: CGPoint(x: size.width, y: laneTop))
                }

                let color = rowIdx < speakerColors.count ? speakerColors[rowIdx] : Palette.accent
                let dimmed = selectedSpeakerFilter != nil && selectedSpeakerFilter != spk.id
                let bins: [Float] = {
                    if captureMode == .dualChannel && spk.isYou { return micBins }
                    if captureMode == .dualChannel { return sysBins }
                    return mixedBins
                }()
                let spkSegments = segmentsBySpeaker[spk.id] ?? []

                var inactiveClips = Path()
                var activeClips = Path()
                var inactiveBars = Path()
                var activeBars = Path()

                for seg in spkSegments {
                    let x0 = CGFloat(max(0, seg.start) / duration) * size.width
                    let x1 = CGFloat(min(duration, max(seg.start, seg.end)) / duration) * size.width
                    let clipW = max(3.5, x1 - x0)
                    let clipRect = CGRect(x: x0, y: laneTop + 5, width: clipW, height: rowHeight - 10)
                    let isActive = activeSegId == seg.id

                    if isActive {
                        activeClips.addRoundedRect(in: clipRect, cornerSize: CGSize(width: 3.5, height: 3.5))
                    } else {
                        inactiveClips.addRoundedRect(in: clipRect, cornerSize: CGSize(width: 3.5, height: 3.5))
                    }

                    // Draw REAL RMS audio amplitude bars inside the clip (batched into 1 path).
                    if clipW >= 6 {
                        let barStep: CGFloat = 2.6
                        let barW: CGFloat = 1.4
                        var bx = clipRect.minX + 2.0
                        let maxBarH = clipRect.height - 4.0
                        let midY = clipRect.midY

                        while bx + barW <= clipRect.maxX - 1.5 {
                            let normPos = min(0.9999, max(0.0, Double(bx / size.width)))
                            let amp: CGFloat
                            if !bins.isEmpty {
                                let binIdx = min(bins.count - 1, Int(normPos * Double(bins.count)))
                                amp = CGFloat(bins[binIdx])
                            } else {
                                amp = 0.22
                            }
                            let bh = max(2.0, min(maxBarH, 2.0 + amp * (maxBarH - 2.0)))
                            let barRect = CGRect(x: bx, y: midY - bh / 2, width: barW, height: bh)
                            if isActive {
                                activeBars.addRoundedRect(in: barRect, cornerSize: CGSize(width: 0.7, height: 0.7))
                            } else {
                                inactiveBars.addRoundedRect(in: barRect, cornerSize: CGSize(width: 0.7, height: 0.7))
                            }
                            bx += barStep
                        }
                    }
                }

                let baseOpacity: Double = dimmed ? 0.18 : (scheme == .dark ? 0.56 : 0.68)
                ctx.fill(inactiveClips, with: .color(color.opacity(baseOpacity)))
                ctx.fill(inactiveBars, with: .color(Color.white.opacity(dimmed ? 0.25 : 0.72)))
                if !activeClips.isEmpty {
                    ctx.fill(activeClips, with: .color(color.opacity(dimmed ? 0.18 : 0.92)))
                    ctx.stroke(activeClips, with: .color(Color.white.opacity(scheme == .dark ? 0.55 : 0.7)), lineWidth: 0.75)
                    ctx.fill(activeBars, with: .color(Color.white.opacity(dimmed ? 0.25 : 0.92)))
                }
            }
            ctx.stroke(dividerPath, with: .color(hairColor), lineWidth: 0.5)

            // Faint guides continuing each moment tick down through the lanes (single batched path).
            if !moments.isEmpty {
                var momentPath = Path()
                for moment in moments {
                    let mx = CGFloat(min(1, max(0, moment.timestampSeconds / duration))) * size.width
                    momentPath.move(to: CGPoint(x: mx, y: 0))
                    momentPath.addLine(to: CGPoint(x: mx, y: size.height))
                }
                ctx.stroke(momentPath, with: .color(Palette.accent.opacity(scheme == .dark ? 0.30 : 0.26)), lineWidth: 0.75)
            }
        }
    }
}

/// Equatable single-Canvas renderer for sound event markers (O(1) SwiftUI view count even with 200+ events).
private struct SoundEventsCanvas: View, Equatable {
    let docId: String
    let events: [MeetingSoundEvent]
    let activeEventId: String?
    let duration: Double
    let scheme: ColorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.docId == rhs.docId
            && lhs.events.count == rhs.events.count
            && lhs.activeEventId == rhs.activeEventId
            && lhs.duration == rhs.duration
            && lhs.scheme == rhs.scheme
    }

    private func categoryColor(_ category: String) -> Color {
        switch category {
        case "reaction": return Color(red: 0.92, green: 0.60, blue: 0.18)
        case "alert": return Color(red: 0.90, green: 0.30, blue: 0.30)
        case "workspace": return Color(red: 0.28, green: 0.58, blue: 0.96)
        case "music": return Color(red: 0.68, green: 0.46, blue: 0.94)
        case "animal": return Color(red: 0.22, green: 0.74, blue: 0.50)
        case "environment": return Color(red: 0.20, green: 0.70, blue: 0.76)
        default: return Color.secondary
        }
    }

    var body: some View {
        Canvas { ctx, size in
            for ev in events {
                let x0 = max(0, min(size.width - 8, CGFloat(ev.start / duration) * size.width))
                let spanW = max(8, CGFloat((ev.end - ev.start) / duration) * size.width)
                let clampedW = min(spanW, size.width - x0)
                let color = categoryColor(ev.category)
                let isActive = activeEventId == ev.id
                let h: CGFloat = isActive ? 12 : 9
                let rect = CGRect(x: x0, y: (size.height - h) * 0.5, width: clampedW, height: h)
                let path = Path(roundedRect: rect, cornerRadius: 3.5)
                ctx.fill(path, with: .color(color.opacity(isActive ? 0.92 : (scheme == .dark ? 0.55 : 0.45))))
                ctx.stroke(path, with: .color(color.opacity(0.85)), lineWidth: isActive ? 1.0 : 0.5)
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
                    Text("LIVE TRANSCRIPT")
                        .font(.system(size: 9.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("On device")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }

                LiveSegmentedMeterRow(
                    label: "MIC",
                    tint: Palette.accent,
                    paused: store.isMeetingPaused,
                    levelProvider: store.meetingMicLevelProvider
                )
                if store.meetingActiveCaptureMode == .dualChannel {
                    LiveSegmentedMeterRow(
                        label: "SYS",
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
                                    ? "Recording paused — resume whenever you’re ready."
                                    : "Listening quietly… Live preview lines appear every few seconds while raw audio streams safely to disk."
                            )
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 12)
                        }
                        ForEach(store.meetingLiveSegments) { seg in
                            let isYou = seg.speakerId == "YOU"
                            let color: Color = isYou ? Palette.accent : Color(red: 0.28, green: 0.58, blue: 0.96)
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
                                    .foregroundStyle(.primary.opacity(0.86))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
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

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            HStack(spacing: 6) {
                Circle()
                    .fill(store.isMeetingPaused ? Color.orange : Color.green)
                    .frame(width: 6, height: 6)
                Text(
                    store.isMeetingPaused
                        ? (store.collabRoom.pausedByName.map { "Paused by \($0)" } ?? "Paused — audio muted cleanly")
                        : "Full diarization runs on Stop"
                )
                    .font(.system(size: 10))
                    .foregroundStyle(store.isMeetingPaused ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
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
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 22, alignment: .leading)

            if paused {
                HStack(spacing: 0) {
                    ForEach(0..<barCount, id: \.self) { i in
                        Capsule()
                            .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.12))
                            .frame(width: 2.2, height: 3)
                        if i < barCount - 1 { Spacer(minLength: 0) }
                    }
                }
                .frame(height: 12)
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
        let recent = Array(store.historyEntries.prefix(10))

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("RECENT DICTATIONS")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.5)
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
                    ForEach(recent) { entry in
                        let hovered = hoveredID == entry.id
                        let copied = copiedID == entry.id
                        let clockText = entry.date.map { Self.timeFormatter.string(from: $0) } ?? ""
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
                                copiedID = entry.id
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                    if copiedID == entry.id { copiedID = nil }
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
                        .onHover { hoveredID = $0 ? entry.id : (hoveredID == entry.id ? nil : hoveredID) }

                        if entry.id != recent.last?.id {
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
