import Combine
import SwiftUI
import YapCore

// Who spoke when, under one playhead.
//
//   Tracks     on a conversation's deck: a track for each speaker in their own tint, with the
//              speed under the names and the time under the tracks
//   Docked     the same drawn as one line, over the end of the page while the deck is scrolled
//              away and the transcript is read
//   Mac        what a meeting from the Mac says about where its sound is coming from
//
// A finger along the tracks moves the playhead, and a touch on them moves it there.

// MARK: - Drawing

/// The spans of the tracks. Drawn again when the conversation changes, and not as it plays.
private struct YapSpeakerTrackCanvas: View, Equatable {
    let tracks: YapSpeakerTracks
    let colors: [Color]
    let groove: Color
    let laneHeight: CGFloat
    let spacing: CGFloat
    /// Everybody on one line.
    let isMerged: Bool

    var body: some View {
        Canvas { context, size in
            func y(_ lane: Int) -> CGFloat { isMerged ? 0 : CGFloat(lane) * (laneHeight + spacing) }
            // Without a speaker, one that is empty.
            for lane in 0..<(isMerged ? 1 : max(1, tracks.lanes.count)) {
                context.fill(Self.bar(x: 0, y: y(lane), width: size.width, height: laneHeight), with: .color(groove))
            }
            let inset: CGFloat = 2
            for (index, lane) in tracks.lanes.enumerated() {
                var path = Path()
                for span in lane.spans {
                    let start = tracks.fraction(at: span.start) * size.width
                    let end = tracks.fraction(at: span.end) * size.width
                    // The shortest answer is still a dot.
                    let width = max(laneHeight - 2 * inset, end - start - 1)
                    path.addPath(Self.bar(
                        x: min(start, size.width - width), y: y(index) + inset, width: width, height: laneHeight - 2 * inset))
                }
                context.fill(path, with: .color(colors[index]))
            }
        }
    }

    private static func bar(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: height / 2, style: .continuous)
    }
}

/// The tracks with the playhead over them, and what moves it.
private struct YapSpeakerTrackScrubber: View {
    let tracks: YapSpeakerTracks
    let colors: [Color]
    let ink: Color
    let laneHeight: CGFloat
    let spacing: CGFloat
    var isMerged = false
    let position: Double
    /// The playhead is wanted at this many seconds. `true` while a finger is still down.
    let onScrub: (Double, Bool) -> Void

    @State private var isScrubbing = false

    private var height: CGFloat {
        let count = CGFloat(isMerged ? 1 : max(1, tracks.lanes.count))
        return count * laneHeight + (count - 1) * spacing
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let head = tracks.fraction(at: position) * width
            let canvas = YapSpeakerTrackCanvas(
                tracks: tracks, colors: colors, groove: ink.opacity(0.1), laneHeight: laneHeight, spacing: spacing, isMerged: isMerged)
            ZStack(alignment: .topLeading) {
                canvas.equatable().opacity(0.55)
                canvas.equatable()
                    .mask(alignment: .leading) { Rectangle().frame(width: max(0, head)) }
                Capsule()
                    .fill(ink)
                    .frame(width: isScrubbing ? 4 : 2.5, height: height + 10)
                    .offset(x: min(max(0, head - 1.25), max(0, width - 2.5)), y: -5)
                    .animation(.snappy(duration: 0.15), value: isScrubbing)
            }
            // From the top: the playhead is taller than the tracks, and must not move them.
            .frame(height: height, alignment: .top)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        if !isScrubbing {
                            isScrubbing = true
                            YapHaptics.light()
                        }
                        onScrub(tracks.seconds(at: value.location.x, width: width), true)
                    }
                    .onEnded { value in
                        isScrubbing = false
                        onScrub(tracks.seconds(at: value.location.x, width: width), false)
                    }
            )
        }
        // As tall as a thumb, however thin the tracks are.
        .frame(height: max(44, height + 12))
    }
}

// MARK: - Speed

/// "1×". A menu of the four speeds.
private struct YapPlaybackRateMenu: View {
    @ObservedObject var playback: YapMeetingPlayback
    let ink: Color

    var body: some View {
        Menu {
            Picker("Speed", selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })) {
                ForEach(YapPlaybackRate.all, id: \.self) { Text(YapPlaybackRate.label($0)).tag($0) }
            }
        } label: {
            Text(YapPlaybackRate.label(playback.rate))
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .foregroundStyle(ink)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Playback Speed")
        .accessibilityValue(YapPlaybackRate.label(playback.rate))
        .accessibilityIdentifier("playback_rate")
    }
}

// MARK: - On the Deck

/// The speaker tracks as a deck has them.
struct YapSpeakerTrackView: View {
    let deck: YapDeck
    let tracks: YapSpeakerTracks
    let tints: [String: YapSpeakerTint]
    @ObservedObject var playback: YapMeetingPlayback

    private static let nameWidth: CGFloat = 78
    private static let laneHeight: CGFloat = 11
    private static let spacing: CGFloat = 9

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tracks.lanes) { lane in
                        let isSpeaking = lane.isSpeaking(at: playback.position)
                        Text(lane.name)
                            .font(.system(size: 12.5, weight: isSpeaking ? .semibold : .regular))
                            .foregroundStyle(isSpeaking ? color(lane, isName: true) : deck.ink2)
                            .lineLimit(1)
                            .frame(width: Self.nameWidth, height: Self.laneHeight + Self.spacing, alignment: .leading)
                    }
                }
                .accessibilityHidden(true)
                YapSpeakerTrackScrubber(
                    tracks: tracks, colors: tracks.lanes.map { color($0, isName: false) }, ink: deck.ink,
                    laneHeight: Self.laneHeight, spacing: Self.spacing, position: playback.position
                ) { seconds, isDragging in
                    isDragging ? playback.scrub(to: seconds) : playback.release(at: seconds)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Speaker Tracks")
                .accessibilityValue(spoken)
                .accessibilityAdjustableAction { playback.skip($0 == .increment ? 15 : -15) }
                .accessibilityIdentifier("playback_speaker_tracks")
            }
            HStack(alignment: .center, spacing: 10) {
                YapPlaybackRateMenu(playback: playback, ink: playback.rate == 1 ? deck.ink2 : deck.ink)
                    .frame(width: Self.nameWidth, alignment: .leading)
                YapPlaybackTimes(playback: playback, ink: deck.ink2)
            }
        }
        .padding(.horizontal, 18)
        .accessibilityElement(children: .contain)
    }

    private func color(_ lane: YapSpeakerTracks.Lane, isName: Bool) -> Color {
        guard !lane.isShared else { return deck.ink2 }
        let tint = YapSpeakerPalette.tint(for: lane.name, in: tints)
        return isName ? deck.voice(tint) : tint.fillColor
    }

    private var spoken: String {
        let at = "\(YapCameraReadout.clock(playback.position)) of \(YapCameraReadout.clock(playback.duration))"
        guard let lane = tracks.lanes.first(where: { $0.isSpeaking(at: playback.position) }) else { return at }
        return "\(lane.name) speaking, \(at)"
    }
}

/// How far in, and how much is left.
private struct YapPlaybackTimes: View {
    @ObservedObject var playback: YapMeetingPlayback
    let ink: Color

    var body: some View {
        HStack {
            Text(YapCameraReadout.clock(playback.position))
            Spacer(minLength: 8)
            Text("-" + YapCameraReadout.clock(max(0, playback.duration - playback.position)))
        }
        .font(.system(size: 12.5).monospacedDigit())
        .foregroundStyle(ink)
        .accessibilityHidden(true)
    }
}

// MARK: - Docked

/// The player while the deck is scrolled away: play, everybody on one line, and the time.
struct YapDockedTrackPlayer: View {
    let data: YapPlaybackDeckData
    @ObservedObject var playback: YapMeetingPlayback
    /// The deck says which turn is under the playhead. While it is away, this does.
    let activeTurn: (UUID?) -> Void

    private var tracks: YapSpeakerTracks { data.tracks }

    var body: some View {
        let active = data.timeline.activeIndex(at: playback.position)
        HStack(spacing: 10) {
            Button {
                YapHaptics.light()
                playback.toggle()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("playback_docked_play")
            VStack(spacing: -8) {
                YapSpeakerTrackScrubber(
                    tracks: tracks,
                    colors: tracks.lanes.map {
                        $0.isShared ? YapEditorialPalette.ink2 : YapSpeakerPalette.tint(for: $0.name, in: data.tints).fillColor
                    },
                    ink: YapEditorialPalette.ink, laneHeight: 11, spacing: 0, isMerged: true, position: playback.position
                ) { seconds, isDragging in
                    isDragging ? playback.scrub(to: seconds) : playback.release(at: seconds)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(YapCameraReadout.clock(playback.position)) of \(YapCameraReadout.clock(playback.duration))")
                .accessibilityAdjustableAction { playback.skip($0 == .increment ? 15 : -15) }
                YapPlaybackTimes(playback: playback, ink: YapEditorialPalette.ink2)
            }
            YapPlaybackRateMenu(playback: playback, ink: YapEditorialPalette.ink)
        }
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .yapEditorialCard()
        .onChange(of: active) { _, index in activeTurn(index.map { data.lines[$0].id }) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playback_docked")
    }
}

// MARK: - From the Mac

/// A Mac meeting's page, joined to what is streamed of it. Without anything streamed the page is what
/// the Mac's Vibes said.
@MainActor
final class YapMacMeetingPage: ObservableObject {
    @Published private(set) var recording: YapMacMeetingRecording?
    @Published private(set) var status: YapMacMeetingStream.Status = .idle

    private(set) var stream: YapMacMeetingStream?
    private var turns: [YapTranscriptTurn] = []
    private var speakers: [String] = []
    private var words = 0
    private var startedAt = Date.distantPast
    private var watching: Set<AnyCancellable> = []

    var macName: String { stream?.macName ?? "your Mac" }

    /// When each turn ends, which only the Mac's own transcript says.
    private(set) var ends: [UUID: Double] = [:]

    /// Meetings only: what Ambient Listening heard on the Mac stays there.
    static func canStream(_ entry: YapMeetingLibraryEntry) -> Bool {
        entry.source == .mac && !entry.isAmbient && !entry.isLocked && UUID(uuidString: entry.id) != nil
    }

    func open(_ entry: YapMeetingLibraryEntry, _ app: YapAppModel) {
        guard Self.canStream(entry), !app.settings.privacyLockEnabled else { return close() }
        startedAt = entry.startedAt
        if stream == nil {
            let stream = app.sync.makeMeetingStream()
            self.stream = stream
            stream.$recording.sink { [weak self] in self?.take($0) }.store(in: &watching)
            stream.$status.sink { [weak self] in self?.status = $0 }.store(in: &watching)
        }
        stream?.open(entry.id)
    }

    func close() { stream?.close() }

    private func take(_ next: YapMacMeetingRecording?) {
        guard next != recording else { return }
        turns = (next?.turns ?? []).map {
            YapTranscriptTurn(
                id: $0.id, speaker: $0.speaker, text: $0.text, timestamp: startedAt.addingTimeInterval($0.start), source: .meeting,
                origin: .mac)
        }
        ends = Dictionary((next?.turns ?? []).map { ($0.id, $0.end) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        speakers = turns.map(\.speaker).filter { seen.insert(YapSpeakerPalette.normalized($0)).inserted }
        words = turns.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        recording = next
    }

    /// The Mac has sound of `entry` for this iPhone, whether or not anything was written down of it.
    func hasSound(of entry: YapMeetingLibraryEntry) -> Bool {
        guard let recording, Self.canStream(entry) else { return false }
        return recording.hasSound && recording.id.caseInsensitiveCompare(entry.id) == .orderedSame
    }

    /// `entry` with who said what in it, for as long as the Mac lets this iPhone have it.
    func filled(_ entry: YapMeetingLibraryEntry, isPrivacyLocked: Bool) -> YapMeetingLibraryEntry {
        guard let recording, !isPrivacyLocked, Self.canStream(entry), !entry.hasTranscript,
              recording.id.caseInsensitiveCompare(entry.id) == .orderedSame else { return entry }
        var entry = entry
        entry.turns = turns
        entry.speakers = speakers
        entry.speakerCount = max(entry.speakerCount, speakers.count)
        entry.wordCount = max(entry.wordCount, words)
        entry.durationSeconds = recording.duration
        return entry
    }
}

/// Where the sound of a Mac's meeting is coming from, or why there is none.
struct YapMacMeetingStatusLine: View {
    @ObservedObject var page: YapMacMeetingPage
    @ObservedObject var playback: YapMeetingPlayback
    var ink: Color = YapEditorialPalette.ink2
    var retryInk: Color = YapEditorialPalette.ink

    var body: some View {
        if let line = page.status.line(
            mac: page.macName, isPlaying: playback.isPlaying, isWaiting: playback.isBuffering, hasRecording: page.recording != nil) {
            HStack(spacing: 7) {
                if isWorking {
                    ProgressView().controlSize(.mini).tint(ink)
                } else {
                    Image(systemName: symbol).font(.system(size: 12, weight: .medium)).accessibilityHidden(true)
                }
                Text(line)
                    .font(.system(size: 13))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if page.status.canRetry {
                    Button("Retry") { page.stream?.retry() }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(retryInk)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("mac_audio_retry")
                }
            }
            .foregroundStyle(ink)
            .frame(minHeight: page.status.canRetry ? 44 : 22)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mac_audio_status")
        }
    }

    private var isWorking: Bool {
        page.status == .opening || (page.status == .streaming && playback.isBuffering)
    }

    private var symbol: String {
        switch page.status {
        case .saved: return "checkmark.circle"
        case .offline: return "wifi.slash"
        case .macLocked: return "lock.fill"
        case .textOnly: return "text.quote"
        case .updateRequired: return "arrow.down.circle"
        case .gone, .unreadable: return "exclamationmark.circle"
        case .idle, .opening, .streaming: return "desktopcomputer"
        }
    }
}
