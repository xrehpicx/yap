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
    let colorForSpeaker: (_ speaker: MeetingSpeaker, _ index: Int) -> Color
    let onRenameSpeaker: (_ speakerId: String, _ currentLabel: String) -> Void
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
                    // Sound event markers placed at exact [start, end] on the timeline.
                    ForEach(events) { ev in
                        let x0 = max(0, min(width - 8, CGFloat(ev.start / duration) * width))
                        let spanW = max(8, CGFloat((ev.end - ev.start) / duration) * width)
                        let clampedW = min(spanW, width - x0)
                        let color = soundEventColor(ev.category)
                        let isActive = playheadVisible && currentTime >= ev.start && currentTime <= ev.end
                        Button {
                            if audioPlayer.isAvailable {
                                audioPlayer.play(from: ev.start)
                            }
                        } label: {
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .fill(color.opacity(isActive ? 0.92 : (scheme == .dark ? 0.55 : 0.45)))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                        .strokeBorder(color.opacity(0.85), lineWidth: isActive ? 1.0 : 0.5)
                                )
                                .frame(width: clampedW, height: isActive ? 12 : 9)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: x0)
                        .help("\(ev.label) · \(MeetingFormatting.clock(ev.start))–\(MeetingFormatting.clock(ev.end)) (\(Int((ev.confidence * 100).rounded()))%) — click to play")
                    }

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
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(events) { ev in
                    let color = soundEventColor(ev.category)
                    let isActive = playheadVisible && currentTime >= ev.start && currentTime <= ev.end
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
                        Circle()
                            .fill(color)
                            .frame(width: 6.5, height: 6.5)

                        Menu {
                            Button("Rename \(label)…") {
                                onRenameSpeaker(spk.id, label)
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
                            Text(label)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize(horizontal: true, vertical: false)
                        .help("Click to rename or open speaker profile")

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

            // Right multitrack waveform lanes + interactive scrub playhead
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let hairColor = scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.07)
                let tickColor = scheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.04)

                Canvas { ctx, size in
                    // Subtle vertical time guide lines every ~15–60 s
                    let stepSec: Double = duration > 600 ? 120 : (duration > 180 ? 30 : (duration > 60 ? 15 : 5))
                    var t = stepSec
                    while t < duration {
                        let gx = CGFloat(t / duration) * size.width
                        var line = Path()
                        line.move(to: CGPoint(x: gx, y: 0))
                        line.addLine(to: CGPoint(x: gx, y: size.height))
                        ctx.stroke(line, with: .color(tickColor), lineWidth: 0.5)
                        t += stepSec
                    }

                    // Horizontal lane dividers + colored clips with REAL audio waveform bars
                    for (rowIdx, spk) in speakers.enumerated() {
                        let laneTop = CGFloat(rowIdx) * rowHeight
                        if rowIdx > 0 {
                            var divider = Path()
                            divider.move(to: CGPoint(x: 0, y: laneTop))
                            divider.addLine(to: CGPoint(x: size.width, y: laneTop))
                            ctx.stroke(divider, with: .color(hairColor), lineWidth: 0.5)
                        }

                        let color = colorForSpeaker(spk, rowIdx)
                        let dimmed = selectedSpeakerFilter != nil && selectedSpeakerFilter != spk.id
                        let channel: MeetingChannel = (doc.captureMode == .dualChannel && spk.isYou)
                            ? .mic
                            : (doc.captureMode == .dualChannel ? .system : .mixed)
                        let bins = audioPlayer.envelopeBins(for: channel)

                        for seg in doc.segments where seg.speakerId == spk.id {
                            let x0 = CGFloat(max(0, seg.start) / duration) * size.width
                            let x1 = CGFloat(min(duration, max(seg.start, seg.end)) / duration) * size.width
                            let clipW = max(3.5, x1 - x0)
                            let clipRect = CGRect(x: x0, y: laneTop + 5, width: clipW, height: rowHeight - 10)
                            let clipPath = Path(roundedRect: clipRect, cornerRadius: 3.5)
                            let isActive = activeSegId == seg.id

                            let fillOpacity: Double = dimmed ? 0.18 : (isActive ? 0.92 : (scheme == .dark ? 0.56 : 0.68))
                            ctx.fill(clipPath, with: .color(color.opacity(fillOpacity)))
                            if isActive {
                                ctx.stroke(clipPath, with: .color(Color.white.opacity(scheme == .dark ? 0.55 : 0.7)), lineWidth: 0.75)
                            }

                            // Draw REAL RMS audio amplitude bars inside the clip!
                            if clipW >= 6 {
                                let barStep: CGFloat = 2.6
                                let barW: CGFloat = 1.4
                                var bx = clipRect.minX + 2.0
                                let maxBarH = clipRect.height - 4.0
                                let midY = clipRect.midY
                                let barColor = Color.white.opacity(dimmed ? 0.25 : (isActive ? 0.92 : 0.72))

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
                                    ctx.fill(Path(roundedRect: barRect, cornerRadius: 0.7), with: .color(barColor))
                                    bx += barStep
                                }
                            }
                        }
                    }

                    // Live ember playhead sweeping across all speaker lanes
                    if playheadVisible {
                        let px = CGFloat(min(1, max(0, currentTime / duration))) * size.width
                        var headLine = Path()
                        headLine.move(to: CGPoint(x: px, y: 0))
                        headLine.addLine(to: CGPoint(x: px, y: size.height))
                        ctx.stroke(headLine, with: .color(Palette.accent), lineWidth: 1.5)

                        let capRect = CGRect(x: min(max(0, px - 3.5), max(0, size.width - 7)), y: 0, width: 7, height: 4.5)
                        ctx.fill(Path(roundedRect: capRect, cornerRadius: 1.5), with: .color(Palette.accent))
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
                Text(store.isMeetingPaused ? "Paused — audio muted cleanly" : "Full diarization runs on Stop")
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

// MARK: - Home Day Activity Ribbon (04 Multitrack) & Flush Recent Dictations Pane

/// Compact full-width native SwiftUI Day Ribbon plotting today's dictations (ticks) and meetings
/// (clickable duration blocks) alongside today's speed & word summary.
struct DayActivityRibbon: View {
    @ObservedObject var store: AppStore
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    private struct DayMeetingBlock: Identifiable {
        let id: String
        let title: String
        let startMinute: Double
        let durationMinutes: Double
        let clockLabel: String
    }

    private var todayRangeAndItems: (
        minMinute: Double,
        maxMinute: Double,
        dictationMinutes: [Double],
        meetingBlocks: [DayMeetingBlock]
    ) {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let iso = ISO8601DateFormatter()

        var dictMins: [Double] = []
        for entry in store.historyEntries {
            guard let d = entry.date, cal.isDate(d, inSameDayAs: todayStart) else { continue }
            let mins = d.timeIntervalSince(todayStart) / 60.0
            dictMins.append(mins)
        }

        var blocks: [DayMeetingBlock] = []
        for session in store.meetingSessions {
            guard let d = iso.date(from: session.createdAt), cal.isDate(d, inSameDayAs: todayStart) else { continue }
            let startMin = d.timeIntervalSince(todayStart) / 60.0
            let durMin = max(1.0, session.durationSeconds / 60.0)
            blocks.append(DayMeetingBlock(
                id: session.id,
                title: session.title,
                startMinute: startMin,
                durationMinutes: durMin,
                clockLabel: MeetingFormatting.clock(session.durationSeconds)
            ))
        }

        let allStarts = dictMins + blocks.map(\.startMinute)
        let allEnds = dictMins + blocks.map { $0.startMinute + $0.durationMinutes }
        let nowMin = Date().timeIntervalSince(todayStart) / 60.0

        let rawMin = allStarts.min() ?? max(0, nowMin - 180)
        let rawMax = max(allEnds.max() ?? nowMin, nowMin)
        // Pad to clean hour boundaries with at least a 3-hour span.
        let minM = max(0, floor((rawMin - 20) / 60.0) * 60.0)
        let maxM = min(1440, max(minM + 180, ceil((rawMax + 20) / 60.0) * 60.0))
        return (minM, maxM, dictMins, blocks)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let stats = store.stats
        let data = todayRangeAndItems
        let span = max(60, data.maxMinute - data.minMinute)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(stats.title)
                    .font(.system(size: 11.5, weight: .semibold))
                Text("·")
                    .foregroundStyle(.tertiary)
                Group {
                    Text("\(stats.dictations) \(stats.dictations == 1 ? "dictation" : "dictations")")
                    Text("·")
                    Text("\(stats.words) words")
                    if let avgMs = stats.averageMs {
                        Text("·")
                        Text("\(avgMs) ms avg")
                            .foregroundStyle(Palette.accent)
                    }
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)

                Spacer()

                if !data.meetingBlocks.isEmpty {
                    Text("Click a block to open meeting")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let baseLineColor = scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.12)
                let trackFill = scheme == .dark ? Color.black.opacity(0.24) : Color.black.opacity(0.035)
                let tickColor = Palette.accent.opacity(0.55)

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(trackFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5)
                        )

                    Canvas { ctx, size in
                        let yLine = size.height - 7
                        var base = Path()
                        base.move(to: CGPoint(x: 8, y: yLine))
                        base.addLine(to: CGPoint(x: size.width - 8, y: yLine))
                        ctx.stroke(base, with: .color(baseLineColor), lineWidth: 1)

                        for m in data.dictationMinutes {
                            let ratio = min(1, max(0, (m - data.minMinute) / span))
                            let x = 8 + CGFloat(ratio) * (size.width - 16)
                            let tick = CGRect(x: x - 1, y: yLine - 6, width: 2, height: 8)
                            ctx.fill(Path(roundedRect: tick, cornerRadius: 1), with: .color(tickColor))
                        }
                    }

                    // Hour labels along top of ribbon
                    let firstHour = Int(ceil(data.minMinute / 60.0))
                    let lastHour = Int(floor(data.maxMinute / 60.0))
                    let hourStep = (lastHour - firstHour) > 6 ? 2 : 1
                    ForEach(Array(stride(from: firstHour, through: lastHour, by: hourStep)), id: \.self) { hour in
                        let ratio = (Double(hour * 60) - data.minMinute) / span
                        let x = 8 + CGFloat(ratio) * (w - 16)
                        if x > 22 && x < w - 22 {
                            Text(Self.shortHourLabel(hour))
                                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .position(x: x, y: 7)
                        }
                    }

                    // Clickable meeting blocks on the ribbon
                    ForEach(data.meetingBlocks) { block in
                        let startRatio = min(1, max(0, (block.startMinute - data.minMinute) / span))
                        let widthRatio = min(1 - startRatio, block.durationMinutes / span)
                        let bx = 8 + CGFloat(startRatio) * (w - 16)
                        let bw = max(10, CGFloat(widthRatio) * (w - 16))
                        Button {
                            onSelectMeeting(block.id)
                        } label: {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(Palette.accent)
                                .frame(width: bw, height: 9)
                        }
                        .buttonStyle(.plain)
                        .position(x: min(w - 8 - bw / 2, bx + bw / 2), y: geo.size.height - 7)
                        .help("\(block.title) (\(block.clockLabel)) — click to open")
                    }
                }
            }
            .frame(height: 24)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(shape.fill(Surface.card(scheme)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private static func shortHourLabel(_ hour24: Int) -> String {
        let h = ((hour24 % 24) + 24) % 24
        if h == 0 { return "12a" }
        if h < 12 { return "\(h)a" }
        if h == 12 { return "12p" }
        return "\(h - 12)p"
    }
}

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
