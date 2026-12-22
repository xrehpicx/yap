import SwiftUI
import YapCore

// The recorder at the top of the Meetings tab, in the housing chosen in Settings: where a
// meeting is started, and where the one being recorded is held while it runs.
//
//   Monolith Disc   the black platter with the clock on its hub, beside a strip of black glass
//   TE Composer     one screen of black glass: the title or the lamp, the clock, the level
//   Alabaster       the halo platter, beside a strip pressed into the white panel, where the
//                   dot-matrix clock comes up
//
// Ready, the display takes a title and the keys are Record and Camera. Recording, the same
// display is the clock and the level, and Record has come apart into Stop, Pause and Mark.
// Camera stays where it was. The deck is as tall either way: the list under it does not move.
//
// It is mounted for as long as Yap is open, so what moves on it is there only while a meeting
// is recording in front of someone (`isRunning`). Ready, paused, scrolled away or behind
// another tab it is a still picture: no timeline, and nothing that hears the meter.

/// The Meetings tab's recorder deck.
struct YapMeetingsRecorderDeckView: View {
    @Binding var path: [YapMeetingsRoute]
    /// Not scrolled away.
    let isOnScreen: Bool

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.yapIsTabShown) private var isTabShown
    @Environment(\.scenePhase) private var scenePhase
    @State private var title = ""
    @FocusState private var titleFocused: Bool
    /// `false` under the live meeting's own page, which leaves this one mounted.
    @State private var isAppeared = false
    @State private var isWatchingMeter = false

    private var isRecording: Bool {
        model.activeMeeting != nil
    }

    /// A meeting is being taken in, and this is where it can be seen.
    private var canRun: Bool {
        isRecording && !model.isMeetingPaused
            && isTabShown && isOnScreen && scenePhase == .active && !visual.isCameraPresented
    }

    /// The clock counts, the platter turns and the level moves. Otherwise nothing does.
    private var isRunning: Bool {
        isAppeared && canRun
    }

    var body: some View {
        let deck = model.deck
        VStack(spacing: 0) {
            display(deck)
                .frame(maxWidth: Self.maxWidth)
            keyRow(deck)
                .frame(maxWidth: Self.maxWidth)
            YapDeckSeam(deck: deck)
                .ignoresSafeArea(.container, edges: .horizontal)
        }
        .frame(maxWidth: .infinity)
        .background {
            ZStack {
                // From edge to edge, on a phone on its side too.
                deck.chassis
                    .ignoresSafeArea(.container, edges: .horizontal)
                if deck.style == .alabaster {
                    // The white panel the lower half is moulded from begins behind the platter.
                    YapDeckAlabasterPanel().padding(.top, 78)
                }
            }
        }
        .yapDeckSurface(deck)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: isRecording)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: model.isMeetingPaused)
        .onAppear {
            isAppeared = true
            watchMeter(canRun)
        }
        .onChange(of: isRunning) { _, running in watchMeter(running) }
        .onDisappear {
            isAppeared = false
            watchMeter(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings_recorder_deck")
    }

    /// One `watch` to one `unwatch`, however often and in whatever order this is asked.
    private func watchMeter(_ watching: Bool) {
        guard watching != isWatchingMeter else { return }
        isWatchingMeter = watching
        if watching {
            YapDeckMeter.shared.watch()
        } else {
            YapDeckMeter.shared.unwatch()
        }
    }

    /// On an iPad or a phone on its side the deck's parts stay within reach of each other.
    private static let maxWidth: CGFloat = 560
    private static let platter: CGFloat = 136

    // MARK: - Display

    @ViewBuilder
    private func display(_ deck: YapDeck) -> some View {
        switch deck.style {
        case .monolith:
            beside(deck, platter: YapRecorderMonoPlatter(
                deck: deck, size: Self.platter, isRecording: isRecording, isRunning: isRunning
            )) {
                YapDeckOLED(radius: 10) {
                    Group {
                        if isRecording {
                            HStack(spacing: 8) {
                                lamp(deck)
                                YapDeckLegend(status, size: 13, color: YapDeckInk.glass.opacity(0.8))
                                YapRecorderLevel(isRunning: isRunning)
                                    .frame(height: 20)
                            }
                        } else {
                            titleField(ink: YapDeckInk.glass, prompt: YapDeckInk.glass.opacity(0.55))
                        }
                    }
                    .padding(.horizontal, 13)
                    .frame(maxHeight: .infinity)
                }
                .frame(height: 48)
            }
        case .alabaster:
            beside(deck, platter: YapRecorderHaloPlatter(
                deck: deck, size: Self.platter, status: isRecording ? status : nil, isRunning: isRunning
            )) {
                Group {
                    if isRecording {
                        HStack(spacing: 10) {
                            YapRecorderClock(isRunning: isRunning) { YapDeckRecessedPill(text: $0, pitch: 2.7, height: 44, lamp: lampColor) }
                            if reduceMotion {
                                // The ring round the platter travels: this one stands still.
                                YapRecorderLevel(isRunning: isRunning)
                            }
                        }
                    } else {
                        titleField(ink: deck.ink, prompt: deck.ink2)
                            .padding(.horizontal, 13)
                            .frame(height: 46)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.045)))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        LinearGradient(colors: [Color.black.opacity(0.14), Color.white], startPoint: .top, endPoint: .bottom),
                                        lineWidth: 0.75)
                            )
                    }
                }
                .frame(height: 54)
            }
        case .teComposer:
            VStack(spacing: 9) {
                YapDeckOLED(radius: 18) { screen(deck) }
                    .frame(height: 116)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: openLive)
                route(deck)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 10)
        }
    }

    /// The two round housings: the platter, and beside it the strip. Under that is where the
    /// audio goes, and the way into the live meeting while there is one.
    private func beside(_ deck: YapDeck, platter: some View, @ViewBuilder strip: () -> some View) -> some View {
        HStack(spacing: 16) {
            platter
                .contentShape(Circle())
                .onTapGesture(perform: openLive)
            VStack(alignment: .leading, spacing: 6) {
                strip()
                HStack(spacing: 4) {
                    route(deck)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isRecording {
                        openKey(deck)
                    }
                }
                .frame(height: 44)
                .padding(.leading, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 12)
    }

    /// The sampler's screen.
    private func screen(_ deck: YapDeck) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if isRecording {
                    HStack(spacing: 7) {
                        lamp(deck)
                        YapDeckLegend(status, size: 13, color: YapDeckInk.glass.opacity(0.72))
                        Spacer(minLength: 6)
                        openKey(deck)
                    }
                } else {
                    titleField(ink: YapDeckInk.glass, prompt: YapDeckInk.glass.opacity(0.55))
                }
            }
            .frame(height: 40)
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 18) {
                YapRecorderClock(isRunning: isRunning) { clock in
                    Text(clock)
                        .font(.system(size: 46, weight: .light).monospacedDigit())
                        .foregroundStyle(YapDeckInk.glass.opacity(isRecording ? 1 : 0.4))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                .layoutPriority(1)
                YapRecorderLevel(isRunning: isRunning, barWidth: 2.5)
                    .frame(height: 38)
                    .frame(minWidth: 60)
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.top, 5)
        .padding(.bottom, 8)
    }

    // MARK: - Pieces

    private var status: String {
        model.isMeetingPaused ? "Paused" : "Recording"
    }

    /// The pill draws its own lamp, in the status light's colour.
    private var lampColor: Color? {
        light(model.deck).indicator(gate: model.pureYapGate, reducesMotion: true).color?.swiftUI
    }

    private func light(_ deck: YapDeck) -> YapDeckStatusLight {
        YapDeckStatusLight(deck: deck, isRecording: isRunning, isHeld: isRunning && model.isMeetingPaused)
    }

    private func lamp(_ deck: YapDeck) -> some View {
        light(deck)
    }

    private func titleField(ink: Color, prompt: Color) -> some View {
        TextField("Meeting title", text: $title, prompt: Text("Meeting title").foregroundStyle(prompt))
            .font(.yap(16, relativeTo: .body, limit: 1.25))
            .foregroundStyle(ink)
            .tint(YapDeckInk.orange)
            .submitLabel(.go)
            .focused($titleFocused)
            .onSubmit(start)
            .accessibilityHint("Optional")
            .accessibilityIdentifier("meetings_title_field")
    }

    /// Where the audio goes: what recognizes it here, or the Mac it is streamed to. Where
    /// there is no room for all of it, on the narrowest iPhones, the name alone.
    private func route(_ deck: YapDeck) -> some View {
        let route = self.route
        return ViewThatFits(in: .horizontal) {
            YapDeckLegend("\(route.place) · \(route.name)", size: 12, color: deck.ink2, weight: .regular)
            YapDeckLegend("\(route.place) · \(route.name)", size: 11, color: deck.ink2, weight: .regular)
            YapDeckLegend(route.name, size: 12, color: deck.ink2, weight: .regular, fitted: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(route.place), \(route.name)")
        .accessibilityIdentifier("meetings_route_caption")
    }

    private var route: (place: String, name: String) {
        if let mac = model.ambientStreamingMacName {
            return ("Streaming", mac)
        }
        switch model.effectiveSpeechEngine {
        case .parakeetLocal: return ("On device", "Parakeet")
        case .appleOnDevice: return ("On device", "Apple Speech")
        }
    }

    /// Into the live meeting's own page.
    private func openKey(_ deck: YapDeck) -> some View {
        Button {
            YapHaptics.light()
            openLive()
        } label: {
            HStack(spacing: 5) {
                YapDeckLegend("Open", size: 13, color: deck.keyInk, weight: .semibold)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(deck.keyInk)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(
                Capsule().fill(LinearGradient(colors: [deck.keyTop, deck.keyBottom], startPoint: .top, endPoint: .bottom))
            )
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(deck.dark ? 0.2 : 0.9), .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(deck.dark ? 0.5 : 0.16), radius: 1.5, y: 1.5)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(YapDeckPressStyle())
        .accessibilityLabel("Open Live Meeting")
        .accessibilityValue("\(status), \(YapEditorialFormat.clock(model.meetingElapsed() ?? 0))")
        .accessibilityIdentifier("meetings_open_live_button")
    }

    // MARK: - Keys

    private func keyRow(_ deck: YapDeck) -> some View {
        let isPads = deck.style == .teComposer
        return YapRecorderKeyLayout(spacing: isPads ? 8 : 0) {
            if isRecording {
                ForEach(transport(deck)) { key in
                    keycap(key, deck: deck)
                }
            } else {
                YapRecorderRecordKey(deck: deck, action: start)
                    .padding(.horizontal, isPads ? 0 : 8)
                    .transition(.opacity)
            }
            keycap(camera, deck: deck)
        }
        .padding(.horizontal, isPads ? 14 : 10)
        .padding(.bottom, isPads ? 12 : 14)
    }

    @ViewBuilder
    private func keycap(_ key: YapDeckKey, deck: YapDeck) -> some View {
        if deck.style == .teComposer {
            YapDeckPad(deck: deck, key: key, height: YapRecorderRecordKey.padHeight)
                .transition(.opacity)
        } else {
            YapDeckRoundKey(deck: deck, key: key)
                .transition(.opacity)
        }
    }

    private var camera: YapDeckKey {
        YapDeckKey(
            id: "meetings_snap_button",
            label: "Camera",
            symbol: "camera",
            accessibilityLabel: "Snap Whiteboard",
            accessibilityHint: "Press and hold to record a clip",
            action: { visual.openCamera(from: .meetingsTab) },
            holdAction: { visual.openCamera(from: .meetingsTab, media: .video) }
        )
    }

    /// Stop, Pause, Mark: as on the live meeting's own page.
    private func transport(_ deck: YapDeck) -> [YapDeckKey] {
        let meeting = model.activeMeeting?.id
        let marks = model.bookmarks.filter { $0.sessionId == meeting }.count
        return [
            YapDeckKey(
                id: "meeting_toggle_button",
                label: "Stop",
                symbol: "stop.fill",
                tone: .orange,
                accessibilityLabel: "End and Save Meeting",
                action: stop
            ),
            YapDeckKey(
                id: "meeting_pause_button",
                label: model.isMeetingPaused ? "Resume" : "Pause",
                symbol: model.isMeetingPaused ? "play.fill" : "pause.fill",
                lamp: model.isMeetingPaused ? YapDeckInk.amber : nil,
                accessibilityLabel: model.isMeetingPaused ? "Resume" : "Pause",
                action: { model.setMeetingPaused(!model.isMeetingPaused) }
            ),
            YapDeckKey(
                id: "ambient_mark_moment_button",
                label: "Mark",
                symbol: marks > 0 ? "bookmark.fill" : "bookmark",
                tone: deck.style == .teComposer ? .ivory : .plain,
                accessibilityLabel: "Bookmark",
                accessibilityValue: marks > 0 ? "\(marks) so far" : "",
                action: { model.markMoment() }
            )
        ]
    }

    // MARK: - Actions

    private func start() {
        titleFocused = false
        YapHaptics.medium()
        if model.startMeeting(titled: title) {
            title = ""
        }
    }

    /// Stops the meeting and opens the one that was just saved.
    private func stop() {
        let id = model.activeMeeting.map { YapMeetingLibrary.localID($0.id) }
        model.toggleMeetingRecording()
        if model.activeMeeting == nil, let id {
            path = [.meeting(id)]
        }
    }

    private func openLive() {
        guard isRecording else { return }
        path = [.live]
    }
}

// MARK: - Readings

/// Something drawn from how long the meeting has been recorded. While the deck is running it
/// is drawn again on every beat of `schedule`; otherwise there is no timeline, and it is drawn
/// once for where the clock stands.
private struct YapRecorderBeat<Schedule: TimelineSchedule, Content: View>: View {
    let schedule: Schedule
    let isRunning: Bool
    @ViewBuilder let content: (TimeInterval) -> Content

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        // The one takes the other's place unseen: a clock that is paused does not blink.
        if isRunning {
            TimelineView(schedule) { context in
                content(model.meetingElapsed(at: context.date) ?? 0)
            }
            .transition(.identity)
        } else {
            content(model.meetingElapsed() ?? 0)
                .transition(.identity)
        }
    }
}

/// The meeting's clock, `0:00` until there is one, kept up to date once a second.
private struct YapRecorderClock<Content: View>: View {
    let isRunning: Bool
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        YapRecorderBeat(schedule: YapDeckTick.second, isRunning: isRunning) { elapsed in
            content(YapEditorialFormat.clock(elapsed))
        }
    }
}

/// Hands on the levels the microphone has heard, five times a second. The meter tells
/// everything that observes it whenever any deck is watching, Ambient's too, so this is only
/// ever there while the recorder is running.
private struct YapRecorderMeterReader<Content: View>: View {
    @ViewBuilder let content: (YapDeckMeter) -> Content

    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        content(meter)
    }
}

/// The microphone's level: bars that travel, or with Reduce Motion a row of segments that
/// stays where it is and is lit as far as the level goes.
private struct YapRecorderLevel: View {
    /// Ambient Listening may be on with no meeting: what it hears is not this recorder's.
    let isRunning: Bool
    var barWidth: CGFloat = 2

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isRunning {
            YapRecorderMeterReader { bars(level: $0.level, levels: $0.history.levels) }
                .transition(.identity)
        } else {
            bars(level: 0, levels: [])
                .transition(.identity)
        }
    }

    @ViewBuilder
    private func bars(level: Double, levels: [Double]) -> some View {
        if reduceMotion {
            YapLiveLevelBar(level: level, isActive: isRunning, segments: 10, tint: YapDeckInk.orange)
        } else {
            YapDeckLevelBars(levels: levels, color: YapDeckInk.glass, barWidth: barWidth, gap: barWidth)
        }
    }
}

/// A platter's second hand: a dot that goes round once a minute while the meeting records,
/// and stands where it is while it is paused. With Reduce Motion it stays at the top.
private struct YapRecorderIndex: View {
    let radius: CGFloat
    var size: CGFloat = 5
    let isRunning: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        YapRecorderBeat(schedule: .animation(minimumInterval: 1 / 15), isRunning: isRunning && !reduceMotion) { elapsed in
            Circle()
                .fill(YapDeckInk.orange)
                .frame(width: size, height: size)
                .offset(y: -radius)
                .rotationEffect(.degrees(reduceMotion ? 0 : elapsed.truncatingRemainder(dividingBy: 60) * 6))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Platters

/// The black platter: the sweep is how far into the hour the meeting is and the outer lamps
/// are what the microphone heard, as on the live meeting's page. The hub keeps the clock.
private struct YapRecorderMonoPlatter: View {
    let deck: YapDeck
    let size: CGFloat
    let isRecording: Bool
    let isRunning: Bool

    var body: some View {
        let hub = size * 0.46
        YapRecorderBeat(schedule: YapDeckTick.second, isRunning: isRunning) { elapsed in
            YapDeckMonoPlatter(
                deck: deck,
                size: size,
                sweep: YapDeckHourRing.sweep(at: Date(timeIntervalSince1970: elapsed)),
                hub: hub,
                quarters: nil,
                // Read on the clock's beat: a lamp is forty seconds of the meeting.
                outer: isRecording ? YapDeckMeter.shared.meeting.buckets : [],
                inner: []
            ) {
                ZStack {
                    if isRecording {
                        YapRecorderIndex(radius: hub / 2 - 5, size: 4, isRunning: isRunning)
                    }
                    YapDeckLegend(
                        YapEditorialFormat.clock(elapsed), size: 16,
                        color: isRecording ? YapDeckInk.keyInkDark : Color(hex: 0x5A5A58), fitted: true
                    )
                    .frame(width: hub - 18)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The white platter: the level round its rim, and what it is doing in the middle.
private struct YapRecorderHaloPlatter: View {
    let deck: YapDeck
    let size: CGFloat
    /// `nil` while no meeting is being recorded.
    let status: String?
    let isRunning: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if isRunning, !reduceMotion {
                YapRecorderMeterReader { disc(levels: $0.history.bars(112)) }
                    .transition(.identity)
            } else {
                disc(levels: [])
                    .transition(.identity)
            }
            if status != nil {
                // Where the playhead's knob runs when a meeting is played back.
                YapRecorderIndex(radius: 76 * size / 296, isRunning: isRunning)
            }
        }
        .accessibilityHidden(true)
    }

    private func disc(levels: [Double]) -> some View {
        YapDeckHaloDisc(deck: deck, size: size, label: status, levels: levels, isLive: isRunning) {
            YapDeckHaloPin()
        }
    }
}

// MARK: - Record Key

/// The key that starts a meeting, as wide as the three it comes apart into: a pad on the
/// sampler, a long round-ended key on the other two.
private struct YapRecorderRecordKey: View {
    let deck: YapDeck
    let action: () -> Void

    static let padHeight: CGFloat = 72

    var body: some View {
        let isPad = deck.style == .teComposer
        let well = isPad ? AnyShape(RoundedRectangle(cornerRadius: 7, style: .continuous)) : AnyShape(Capsule())
        let cap = isPad ? AnyShape(RoundedRectangle(cornerRadius: 5, style: .continuous)) : AnyShape(Capsule())
        Button(action: action) {
            ZStack {
                well.fill(deck.well)
                well.stroke(
                    LinearGradient(
                        colors: [Color.black.opacity(deck.dark ? 0.7 : 0.22), Color.white.opacity(deck.dark ? 0.1 : 0.9)],
                        startPoint: .top, endPoint: .bottom),
                    lineWidth: isPad ? 0 : 1)
                cap.fill(LinearGradient(colors: YapDeckKeyTone.orange.cap(deck), startPoint: .top, endPoint: .bottom))
                    .overlay(
                        cap.stroke(
                            LinearGradient(colors: [Color.white.opacity(0.5), Color.white.opacity(0)], startPoint: .top, endPoint: .center),
                            lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(deck.dark ? 0.6 : 0.2), radius: 2, y: 2)
                    .padding(isPad ? 3 : 5)
                HStack(spacing: 9) {
                    Circle().fill(.white).frame(width: 10, height: 10)
                    YapDeckLegend("Record", size: 17, color: .white, weight: .semibold)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: isPad ? Self.padHeight : 64)
            .contentShape(well)
        }
        .buttonStyle(YapDeckPressStyle())
        .accessibilityLabel("Record Meeting")
        .accessibilityHint("Ambient Listening, if on, carries on underneath")
        .accessibilityIdentifier("meeting_toggle_button")
    }
}

/// Four places in a row. The last key has the last one, and the others share the first
/// three: Record has them all, and Stop, Pause and Mark one each.
private struct YapRecorderKeyLayout: Layout {
    var spacing: CGFloat

    private func widths(_ count: Int, in width: CGFloat) -> (shared: CGFloat, last: CGFloat) {
        let place = max(0, (width - spacing * 3) / 4)
        let sharing = CGFloat(max(1, count - 1))
        return ((width - place - spacing * sharing) / sharing, place)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 360, height: 0)).width
        let each = widths(subviews.count, in: width)
        let height = subviews.indices.map { index in
            subviews[index].sizeThatFits(.init(width: index == subviews.count - 1 ? each.last : each.shared, height: nil)).height
        }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let each = widths(subviews.count, in: bounds.width)
        var x = bounds.minX
        for index in subviews.indices {
            let width = index == subviews.count - 1 ? each.last : each.shared
            subviews[index].place(
                at: CGPoint(x: x + width / 2, y: bounds.minY), anchor: .top,
                proposal: .init(width: width, height: nil))
            x += width + spacing
        }
    }
}

// MARK: - Bars

extension View {
    /// The navigation bar of a page with a deck at its head and a list under it. While the
    /// deck is under the bar the bar is the housing's; once the deck has been scrolled away
    /// it is the page's own paper or charcoal, in the system's appearance. The tab bar has
    /// the list behind it and is left as the system draws it.
    func yapDeckHeadBar(_ deck: YapDeck, isDeckUnderBar: Bool) -> some View {
        toolbarBackground(isDeckUnderBar ? deck.chassisTop : YapEditorialPalette.canvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(isDeckUnderBar ? deck.scheme : nil, for: .navigationBar)
    }
}
