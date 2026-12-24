import SwiftUI
import UIKit
import YapCore

// A saved conversation's deck: a scrub platter with the conversation once round it, its
// marks, photos and clips pinned to the rim where they were, the timecode, the turn under
// the playhead, and 15s back, 15s on, Mark and Share.
//
//   Monolith Disc   the black platter, lit as far as the playhead; the timecode on a
//                   dot-matrix pill
//   TE Composer     the timecode on black glass over the level of the whole conversation;
//                   the slate wheel with who spoke when round it
//   Alabaster       the white scrub wheel, dark up to the playhead; the timecode pill
//
// Under the timecode everybody has a track of their own, with the speed and the time left
// (`YapSpeakerTrackView`).
//
// The middle of the platter plays and pauses, on every housing. It is the only thing on the
// deck that does.
//
// Going round the platter with a finger moves the playhead through the conversation, and
// a touch on it moves the playhead there. A pin moves it to what it stands for.
//
// A meeting whose audio was kept plays it. One with none still has a playhead: Play moves
// it through the transcript at the speed it was said, and the deck says "Transcript only".

// MARK: - What a Deck Shows

/// A saved conversation as its deck draws it.
struct YapPlaybackDeckData {
    /// One turn at its place in the conversation.
    struct Line: Identifiable {
        let id: UUID
        let speaker: String
        let text: String
        let start: Double
        let tint: YapSpeakerTint
    }

    var timeline: YapPlaybackTimeline
    var lines: [Line]
    var pins: [YapDeckPin]
    var markCount: Int
    /// Who spoke when, a track each.
    var tracks: YapSpeakerTracks
    var tints: [String: YapSpeakerTint]
    /// How much was said in each of 120 parts of the conversation.
    var density: [Double]
    /// When it began: what every offset is counted from.
    var start: Date

    /// - Parameter ends: when a turn ends, where that is known. Otherwise it is taken from its words.
    init(
        entry: YapMeetingLibraryEntry, tints: [String: YapSpeakerTint], visuals: [YapVisualMoment], marks: [YapMomentBookmark],
        ends: [UUID: Double] = [:]
    ) {
        let start = entry.clockStart
        self.tints = tints
        self.start = start
        lines = entry.turns.map { turn in
            Line(
                id: turn.id, speaker: turn.speaker, text: turn.text,
                start: max(0, turn.timestamp.timeIntervalSince(start)),
                tint: YapSpeakerPalette.tint(for: turn.speaker, in: tints)
            )
        }
        var pins = marks.map { mark in
            YapDeckPin(id: "mark-\(mark.id.uuidString)", time: max(0, mark.timestamp.timeIntervalSince(start)), kind: .mark)
        }
        pins += visuals.map { moment in
            YapDeckPin(id: "visual-\(moment.id.uuidString)", time: max(0, moment.capturedAt.timeIntervalSince(start)), kind: .visual(moment))
        }
        self.pins = pins
        markCount = marks.count
        timeline = YapPlaybackTimeline(
            duration: entry.durationSeconds,
            turns: lines.map { (offset: $0.start, words: $0.text.split(whereSeparator: \.isWhitespace).count) },
            others: pins.map(\.time)
        )
        for (index, line) in lines.enumerated() {
            if let end = ends[line.id] { timeline.turns[index].end = min(max(end, line.start), timeline.span) }
        }
        tracks = YapSpeakerTracks(
            turns: zip(lines, timeline.turns).map { YapSpeakerTracks.Turn(speaker: $0.speaker, start: $1.start, end: $1.end) },
            duration: timeline.span)
        density = timeline.density(buckets: 120)
    }

    /// Who spoke when, as arcs round the slate wheel.
    var voices: [YapDeckVoiceArc] {
        zip(lines, timeline.turns).map { line, turn in
            YapDeckVoiceArc(
                from: YapPlaybackScrub.angle(forTime: turn.start, duration: timeline.span),
                to: YapPlaybackScrub.angle(forTime: turn.end, duration: timeline.span),
                color: line.tint.fill.color
            )
        }
    }

    /// The photo or clip pinned at or after `position`, within the next two minutes.
    func visual(after position: Double) -> (moment: YapVisualMoment, time: Double)? {
        let coming = pins.compactMap { pin -> (YapVisualMoment, Double)? in
            guard case .visual(let moment) = pin.kind, pin.time >= position - 5, pin.time <= position + 120 else { return nil }
            return (moment, pin.time)
        }
        return coming.min { $0.1 < $1.1 }.map { (moment: $0.0, time: $0.1) }
    }
}

struct YapPlaybackDeckActions {
    var openVisual: (YapVisualMoment) -> Void
    /// Mark the place the playhead is at. `nil` when this conversation cannot be marked.
    var mark: ((Double) -> Void)?
    /// What Share sends. `nil` when there is nothing to send.
    var shareText: String?
    /// The turn under the playhead changed while it was moving.
    var activeTurn: (UUID?) -> Void
}

// MARK: - Deck

/// The playback deck in the chosen housing. `header` is the conversation's title block,
/// drawn at the top of the chassis.
struct YapPlaybackDeckView<Header: View>: View {
    let deck: YapDeck
    let data: YapPlaybackDeckData
    @ObservedObject var playback: YapMeetingPlayback
    let actions: YapPlaybackDeckActions
    /// The width the deck has: the platter is drawn smaller on a narrower iPhone.
    let width: CGFloat
    /// What a meeting from the Mac says about its sound. `nil` for one of this iPhone's.
    var macPage: YapMacMeetingPage?
    @ViewBuilder var header: Header

    @State private var isSharing = false

    var body: some View {
        let active = data.timeline.activeIndex(at: playback.position)
        VStack(spacing: 0) {
            header
            switch deck.style {
            case .monolith: monolith(active)
            case .teComposer: composer(active)
            case .alabaster: alabaster(active)
            }
        }
        .frame(maxWidth: .infinity)
        .background {
            if deck.style == .alabaster {
                ZStack(alignment: .top) {
                    deck.chassis
                    YapDeckAlabasterPanel().padding(.top, 250)
                }
            } else {
                deck.chassis
            }
        }
        .yapDeckSurface(deck)
        .onChange(of: active) { _, index in
            actions.activeTurn(index.map { data.lines[$0].id })
        }
        .sheet(isPresented: $isSharing) {
            YapActivitySheet(items: [actions.shareText ?? ""])
                .presentationDetents([.medium, .large])
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playback_deck")
    }

    // MARK: Pieces

    /// How much smaller than drawn the platter is: it never runs off a narrow screen.
    private func scale(for radius: CGFloat) -> CGFloat {
        min(1, (width - 16) / (2 * radius + 76))
    }

    private var timecode: String {
        "\(YapCameraReadout.clock(playback.position)) / \(YapCameraReadout.clock(playback.duration))"
    }

    private func scrub(_ seconds: Double, _ isDragging: Bool) {
        // It only settles on the start of a turn once it is let go of.
        if isDragging {
            playback.scrub(to: seconds)
        } else {
            playback.release(at: seconds)
        }
    }

    /// The platter with its pins standing off it, in a box no taller than the pins need.
    private func pinned<Platter: View>(radius: CGFloat, @ViewBuilder _ platter: () -> Platter) -> some View {
        ZStack {
            platter()
            YapDeckPinRing(deck: deck, radius: radius, pins: data.pins, duration: playback.duration) { pin in
                playback.seek(to: pin.time)
            }
        }
        // The pins stand 24 out from the rim and are 28 across: none reaches out of the box.
        .frame(height: 2 * radius + 82)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playback_platter")
    }

    /// What VoiceOver is told about the platter, and how it moves the playhead.
    private func scrubbable<Platter: View>(_ platter: Platter) -> some View {
        platter
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(YapCameraReadout.clock(playback.position)) of \(YapCameraReadout.clock(playback.duration))")
            .accessibilityAdjustableAction { direction in
                playback.skip(direction == .increment ? 15 : -15)
            }
            .accessibilityIdentifier("playback_scrubber")
    }

    /// The one control that plays and pauses.
    private func playButton<Label: View>(diameter: CGFloat, @ViewBuilder label: () -> Label) -> some View {
        Button {
            YapHaptics.light()
            playback.toggle()
        } label: {
            label()
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(playback.duration <= 0)
        .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
        .accessibilityHint(playback.hasAudio ? "" : "No audio was kept for this conversation: Play moves through the transcript")
        .accessibilityIdentifier("playback_play_button")
    }

    private func playSymbol(size: CGFloat, color: Color) -> some View {
        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(color)
            .contentTransition(.symbolEffect(.replace))
    }

    /// Why there is nothing to hear. Nothing is said when there is.
    @ViewBuilder
    private var silentNote: some View {
        if !playback.hasAudio, macPage == nil {
            YapDeckLegend("Transcript only", size: 12, color: deck.ink2, weight: .regular)
                .accessibilityIdentifier("playback_text_only")
        }
    }

    /// The speaker tracks, and for a Mac's meeting where its sound is coming from.
    @ViewBuilder
    private var tracks: some View {
        // The speed and the time are here too, for sound without a transcript as well.
        if !data.tracks.lanes.isEmpty || playback.hasAudio {
            YapSpeakerTrackView(deck: deck, tracks: data.tracks, tints: data.tints, playback: playback)
        }
        if let macPage {
            YapMacMeetingStatusLine(page: macPage, playback: playback, ink: deck.ink2, retryInk: deck.ink)
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
        }
    }

    /// 15s back, 15s on, Mark, Share: the same four on every housing.
    private var keys: [YapDeckKey] {
        [
            YapDeckKey(
                id: "playback_skip_back",
                label: "Back",
                symbol: "gobackward.15",
                isEnabled: playback.duration > 0,
                accessibilityLabel: "Back 15 Seconds",
                action: { playback.skip(-15) }
            ),
            YapDeckKey(
                id: "playback_skip_forward",
                label: "Forward",
                symbol: "goforward.15",
                isEnabled: playback.duration > 0,
                accessibilityLabel: "Forward 15 Seconds",
                action: { playback.skip(15) }
            ),
            YapDeckKey(
                id: "playback_mark_button",
                label: "Mark",
                symbol: "bookmark",
                tone: deck.style == .teComposer ? .ivory : .plain,
                isEnabled: actions.mark != nil,
                accessibilityLabel: "Mark This Place",
                accessibilityValue: data.markCount == 0 ? "" : (data.markCount == 1 ? "1 mark" : "\(data.markCount) marks"),
                action: { actions.mark?(playback.position) }
            ),
            YapDeckKey(
                id: "playback_share_button",
                label: "Share",
                symbol: "square.and.arrow.up",
                isEnabled: actions.shareText != nil,
                accessibilityLabel: "Share",
                action: { isSharing = true }
            )
        ]
    }

    // MARK: The Turn Under the Playhead

    /// The turn before the playhead, the one under it, the photo pinned next, and the turn
    /// after. A turn that is not the one under the playhead moves it there when pressed.
    @ViewBuilder
    private func transcript(_ active: Int?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if data.lines.isEmpty {
                Text(macPage == nil
                    ? "This conversation's transcript is not on this iPhone. Its marks and photos are round the platter."
                    : "This recording has no transcript.")
                    .font(.yap(14, relativeTo: .subheadline, limit: 1.25))
                    .foregroundStyle(deck.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            } else {
                if let active, active > 0 {
                    turnButton(data.lines[active - 1])
                }
                if let active {
                    activeTurn(data.lines[active])
                }
                let next = (active ?? -1) + 1
                let coming = data.visual(after: playback.position)
                let nextLine = next < data.lines.count ? data.lines[next] : nil
                // In the order they happened: a photo taken after the next turn is under it.
                let turnIsFirst = (nextLine?.start ?? .infinity) < (coming?.time ?? 0)
                if turnIsFirst, let nextLine {
                    turnButton(nextLine)
                }
                if let coming {
                    HStack(alignment: .top, spacing: 8) {
                        YapDeckTimeStamp(deck: deck, time: YapCameraReadout.clock(coming.time)).padding(.top, 5)
                        Button {
                            actions.openVisual(coming.moment)
                        } label: {
                            YapDeckVisualCard(
                                deck: deck, moment: coming.moment,
                                detail: coming.moment.trimmedCaption
                                    ?? coming.moment.trimmedOCRText.map { YapVisualOCRText.preview($0, lines: 1, limit: 60) }
                                    ?? coming.moment.capturedAt.formatted(date: .omitted, time: .shortened)
                            )
                        }
                        .buttonStyle(YapDeckPressStyle())
                        .accessibilityLabel("\(coming.moment.displayLabel) at \(YapCameraReadout.clock(coming.time))")
                        .accessibilityIdentifier("playback_visual_card")
                    }
                    .padding(.leading, 10)
                }
                if !turnIsFirst, let nextLine {
                    turnButton(nextLine)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playback_transcript")
    }

    private func turnButton(_ line: YapPlaybackDeckData.Line) -> some View {
        Button {
            YapHaptics.light()
            playback.seek(to: line.start)
        } label: {
            YapDeckTurnRow(
                deck: deck, time: YapCameraReadout.clock(line.start), name: line.speaker,
                nameColor: deck.voice(line.tint), text: line.text, dim: true, lineLimit: 4
            )
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Moves the playhead here")
    }

    /// The turn under the playhead, set apart from the ones around it.
    private func activeTurn(_ line: YapPlaybackDeckData.Line) -> some View {
        YapDeckTurnRow(
            deck: deck, time: YapCameraReadout.clock(line.start), name: line.speaker,
            nameColor: deck.voice(line.tint), text: line.text
        )
        .padding(.vertical, 9)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(YapDeckInk.orange.opacity(deck.dark ? 0.14 : 0.1))
        )
        .overlay(alignment: .leading) {
            Capsule().fill(YapDeckInk.orange).frame(width: 2.5).padding(.vertical, 8).padding(.leading, 3)
        }
        .accessibilityIdentifier("playback_active_turn")
    }

    // MARK: C · Monolith Disc

    private func monolith(_ active: Int?) -> some View {
        let k = scale(for: 98)
        let size = 196 * k
        let hub = 78 * k
        return VStack(spacing: 0) {
            pinned(radius: 98 * k) {
                scrubbable(
                    YapDeckMonoPlatter(
                        deck: deck, size: size, sweep: playback.progress * 360, hub: hub, quarters: nil,
                        // The outer lamps are where there was talk.
                        outer: data.density,
                        inner: [],
                        showsAhead: true
                    ) {
                        EmptyView()
                    }
                    .yapDeckScrubSurface(size: size, hubRadius: hub / 2 + 9, progress: playback.progress, duration: playback.duration, onScrub: scrub)
                )
                .overlay {
                    playButton(diameter: hub) {
                        playSymbol(size: hub * 0.34, color: YapDeckInk.orange)
                    }
                }
            }
            VStack(spacing: 8) {
                YapDeckMatrixPill(text: timecode, pitch: 2.6, height: 44)
                    .accessibilityIdentifier("playback_timecode")
                silentNote
            }
            .padding(.top, 4)
            .padding(.bottom, 14)
            tracks
            YapDeckSeam(deck: deck)
            // Over the transcript, not under it: a longer turn must not move the key a
            // finger is on its way to.
            YapDeckKeyRow(deck: deck, keys: keys)
                .padding(.top, 12)
                .padding(.bottom, 12)
            YapDeckSeam(deck: deck)
            transcript(active)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(deck.panel)
            YapDeckSeam(deck: deck)
        }
    }

    // MARK: A · TE Composer

    private func composer(_ active: Int?) -> some View {
        let k = scale(for: 86)
        let size = 172 * k
        return VStack(spacing: 0) {
            YapDeckOLED(radius: 18) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(YapCameraReadout.clock(playback.position))
                            .font(.system(size: 40, weight: .light).monospacedDigit())
                            .foregroundStyle(YapDeckInk.glass)
                        Text("/ \(YapCameraReadout.clock(playback.duration))")
                            .font(.system(size: 19, weight: .light).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.5))
                        Spacer(minLength: 0)
                        silentNote
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("playback_timecode")
                    Spacer(minLength: 0)
                    YapDeckLevelBars(
                        levels: data.density, color: YapDeckInk.glass, dim: Color.white.opacity(0.24),
                        barWidth: 2.5, gap: 2.5, played: playback.progress
                    )
                    .frame(height: 24)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Rectangle().fill(YapDeckInk.orange).frame(width: 2, height: geo.size.height + 8)
                                .offset(x: geo.size.width * playback.progress, y: -4)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 16)
            }
            .frame(height: 106)
            .padding(.horizontal, 14)
            .padding(.top, 6)
            pinned(radius: 86 * k) {
                scrubbable(
                    YapDeckSlatePlatter(deck: deck, size: size, progress: playback.progress, voices: data.voices) {
                        EmptyView()
                    }
                    .yapDeckScrubSurface(size: size, hubRadius: size * 0.18 + 6, progress: playback.progress, duration: playback.duration, onScrub: scrub)
                )
                .overlay {
                    playButton(diameter: size * 0.34 + 8) {
                        ZStack {
                            YapDeckKnob(deck: deck, tone: .orange, size: size * 0.34)
                            playSymbol(size: size * 0.115, color: .white)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 6)
            tracks
            YapDeckSeam(deck: deck)
            YapDeckKeyRow(deck: deck, keys: keys)
                .padding(.top, 12)
                .padding(.bottom, 12)
            YapDeckSeam(deck: deck)
            transcript(active)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(deck.panel)
            YapDeckSeam(deck: deck)
        }
    }

    // MARK: B · Alabaster

    private func alabaster(_ active: Int?) -> some View {
        let k = scale(for: 94)
        let size = 221 * k
        let hub = size * 92 / 296
        return VStack(spacing: 0) {
            pinned(radius: 94 * k) {
                scrubbable(
                    YapDeckHaloDisc(deck: deck, size: size, label: nil, levels: data.density, progress: playback.progress) {
                        EmptyView()
                    }
                    .yapDeckScrubSurface(size: size, hubRadius: hub / 2 + 6, progress: playback.progress, duration: playback.duration, onScrub: scrub)
                )
                .overlay {
                    playButton(diameter: hub) {
                        YapDeckHaloHub(diameter: hub) {
                            playSymbol(size: hub * 0.36, color: YapDeckInk.orange)
                        }
                    }
                }
            }
            VStack(spacing: 8) {
                YapDeckRecessedPill(text: timecode, pitch: 2.7, height: 46)
                    .accessibilityIdentifier("playback_timecode")
                silentNote
            }
            .padding(.top, 4)
            .padding(.bottom, 10)
            tracks
            YapDeckKeyRow(deck: deck, keys: keys)
                .padding(.top, 14)
            transcript(active)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: - Share

/// The system's share sheet, for a deck's Share key.
struct YapActivitySheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
