import SwiftUI
import YapCore

// The head of a live meeting's deck, in each housing: the clock and the microphone's level
// as hardware. `LiveMeetingView` puts the title, the transcript, the attached visuals and
// the transport under it.
//
//   Monolith Disc   the black platter: the sweep is how far into the hour the meeting is,
//                   the outer lamps what the microphone heard, the inner ones where turns
//                   were written down; the hub keeps the clock
//   TE Composer     the clock on black glass beside the level
//   Alabaster       the level round the halo platter, and the clock on a dot-matrix pill
//
// The transcript is what a meeting's page is for: the head is as low as it can be and still
// be read from across a table.

/// The head of the live meeting's deck in the chosen housing.
struct YapLiveMeetingHead: View {
    let deck: YapDeck
    let isPaused: Bool
    /// How many people have spoken. `nil` under Privacy Lock.
    let speakers: Int?
    let isLocked: Bool
    /// When each turn began, in seconds from the meeting's start.
    let turnOffsets: [Double]
    /// The height of the whole page: the head takes its share of it.
    let height: CGFloat

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        Group {
            switch deck.style {
            case .monolith: monolith
            case .teComposer: composer
            case .alabaster: alabaster
            }
        }
        // One thing to VoiceOver, however it is drawn: that it is recording, and for how long.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status)
        .accessibilityValue(
            [YapEditorialFormat.clock(model.meetingElapsed() ?? 0), speakerLine].compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityIdentifier("live_meeting_clock")
    }

    private var status: String {
        guard isPaused else { return "Recording" }
        return model.isMeetingMicMuted ? "Muted" : "Paused"
    }

    private var speakerLine: String? {
        guard let speakers, speakers > 0 else { return nil }
        return speakers == 1 ? "1 speaker" : "\(speakers) speakers"
    }

    private func clock(at date: Date) -> String {
        YapEditorialFormat.clock(model.meetingElapsed(at: date) ?? 0)
    }

    // MARK: C · Monolith Disc

    private var monolith: some View {
        let size = min(196, max(140, height * 0.28))
        return TimelineView(YapDeckTick.second) { context in
            let elapsed = model.meetingElapsed(at: context.date) ?? 0
            YapDeckMonoPlatter(
                deck: deck,
                size: size,
                // How far into the hour the meeting is: the lit sweep is the meeting so far.
                sweep: YapDeckHourRing.sweep(at: Date(timeIntervalSince1970: elapsed)),
                hub: size * 0.42,
                quarters: nil,
                outer: meter.meeting.buckets,
                inner: wordsHeard(elapsed: elapsed)
            ) {
                VStack(spacing: 3) {
                    YapDeckStatusLight(deck: deck, isRecording: true, isHeld: isPaused)
                    YapDeckLegend(YapEditorialFormat.clock(elapsed), size: size > 170 ? 19 : 16, color: YapDeckInk.keyInkDark, weight: .medium)
                    if isPaused {
                        YapDeckLegend(status, size: 11, color: Color(hex: 0x5A5A58))
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    /// The inner ring: where in this hour of the meeting a turn was written down.
    private func wordsHeard(elapsed: Double) -> [Double] {
        guard !isLocked else { return [] }
        var lamps = YapDeckHourRing(lamps: 72)
        let lap = (elapsed / 3_600).rounded(.down) * 3_600
        for offset in turnOffsets where offset >= lap && offset <= elapsed {
            lamps.record(level: 1, at: Date(timeIntervalSince1970: offset))
        }
        return lamps.buckets
    }

    // MARK: A · TE Composer

    private var composer: some View {
        YapDeckOLED(radius: 18) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    YapDeckStatusLight(deck: deck, isRecording: true, isHeld: isPaused)
                    YapDeckLegend(status, size: 13, color: YapDeckInk.glass.opacity(0.72))
                    Spacer(minLength: 6)
                    if let speakerLine {
                        YapDeckLegend(speakerLine, size: 13, color: YapDeckInk.glass.opacity(0.55), weight: .regular)
                    }
                }
                Spacer(minLength: 0)
                HStack(alignment: .center, spacing: 18) {
                    TimelineView(YapDeckTick.second) { context in
                        Text(clock(at: context.date))
                            .font(.system(size: 52, weight: .light).monospacedDigit())
                            .foregroundStyle(YapDeckInk.glass)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                    YapDeckLevelBars(levels: isPaused ? [] : meter.history.levels, color: YapDeckInk.glass, barWidth: 2.5, gap: 2.5)
                        .frame(height: 42)
                        .frame(minWidth: 60)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 8)
        }
        .frame(height: 116)
        .padding(.horizontal, 14)
        .padding(.top, 2)
    }

    // MARK: B · Alabaster

    private var alabaster: some View {
        let disc = min(136, max(104, height * 0.19))
        return HStack(spacing: 20) {
            YapDeckHaloDisc(
                deck: deck, size: disc, label: nil,
                levels: isPaused ? [] : meter.history.bars(112),
                isLive: !isPaused
            ) {
                YapDeckHaloPin()
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    YapDeckStatusLight(deck: deck, isRecording: true, isHeld: isPaused, size: 6)
                    YapDeckLegend(status, size: 13, color: deck.ink)
                    if let speakerLine {
                        YapDeckLegend(speakerLine, size: 13, color: deck.ink3, weight: .regular)
                    }
                }
                .padding(.leading, 6)
                TimelineView(YapDeckTick.second) { context in
                    YapDeckRecessedPill(text: clock(at: context.date), pitch: 3.3, height: 54)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 2)
    }
}

/// What is left of the head while the keyboard is up: the lamp, the clock and the level.
struct YapLiveMeetingCompactHead: View {
    let deck: YapDeck
    let isPaused: Bool

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        YapDeckOLED(radius: 10) {
            HStack(spacing: 9) {
                YapDeckStatusLight(deck: deck, isRecording: true, isHeld: isPaused)
                TimelineView(YapDeckTick.second) { context in
                    YapDeckLegend(
                        YapEditorialFormat.clock(model.meetingElapsed(at: context.date) ?? 0),
                        size: 14, color: YapDeckInk.glass
                    )
                }
                YapDeckLevelBars(levels: isPaused ? [] : meter.history.levels, color: YapDeckInk.glass, barWidth: 2, gap: 2)
                    .frame(height: 16)
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
        }
        .frame(height: 38)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isPaused ? (model.isMeetingMicMuted ? "Muted" : "Paused") : "Recording")
        .accessibilityValue(YapEditorialFormat.clock(model.meetingElapsed() ?? 0))
        .accessibilityIdentifier("live_meeting_clock")
    }
}

/// A photo or a clip in the live meeting's strip: its picture over what it is and when.
/// The one just taken is outlined.
struct YapLiveMeetingVisualTile: View {
    let deck: YapDeck
    let moment: YapVisualMoment
    /// `12:04`: how far into the meeting it was taken.
    let stamp: String
    let isFresh: Bool

    /// Outlined as new for this long after it was taken.
    static let freshFor: TimeInterval = 90
    private static let width: CGFloat = 92

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let lit = isFresh && context.date.timeIntervalSince(moment.capturedAt) < Self.freshFor
            VStack(alignment: .leading, spacing: 5) {
                YapDeckVisualThumb(moment: moment, width: Self.width, height: 62, radius: 7)
                    .overlay {
                        if lit {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(YapDeckInk.orange, lineWidth: 1.5)
                        }
                    }
                    .yapMediaZoomSource(moment.id, group: "live", cornerRadius: 7)
                YapDeckLegend("\(moment.kind.displayLabel) \(stamp)", size: 11, color: deck.ink2, weight: .regular, fitted: true)
                    .frame(width: Self.width, alignment: .leading)
            }
        }
    }
}
