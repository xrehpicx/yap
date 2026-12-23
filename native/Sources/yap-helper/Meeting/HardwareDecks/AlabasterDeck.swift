import SwiftUI

// MARK: - Alabaster: a matte platter lit from its rim, a dot-matrix pill and a jog dial

/// The matte deck beside the Ambient timeline: a platter whose ring of level marks follows the
/// room, a black dot-matrix clock with a jog dial, a row for each source and three round keys.
/// White stone by day, smoked graphite after dark; the clock is black glass in both. The chassis
/// is one piece: everything on it is set into it, and one seam marks off the keys.
struct AlabasterAmbientDeck: View {
    let deck: DeckTheme
    let content: AmbientDeckContent
    let actions: AmbientDeckActions
    @ObservedObject var feed: DeckLevelFeed

    var body: some View {
        VStack(spacing: 0) {
            DeckTicking(previewNow: content.previewNow, live: content.isLive) { now in
                VStack(spacing: 0) {
                    AlabasterHaloPlatter(deck: deck, content: content, feed: feed, now: now)
                        .frame(width: 296, height: 296)
                    DeckPill(deck: deck, text: pillText(now), dial: jog)
                        .padding(.top, 18)
                }
            }
            .padding(.top, 20)
            // As wide as the pill above it.
            sources.frame(width: 322).padding(.top, 14)
            Spacer(minLength: 14)
            DeckSeam(deck: deck).padding(.horizontal, 17)
            DeckRoundKeyRow(
                deck: deck,
                keys: [content.markKey(actions), content.catchUpKey(actions), content.meetingKey(actions)], size: 46)
            .padding(.horizontal, 17)
            .padding(.top, 16)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(deck.chassis)
    }

    private func pillText(_ now: Date) -> String {
        content.listeningSince == nil ? "--:--" : DeckClock.minutes(content.elapsed(at: now))
    }

    /// The jog dial steps through the timeline: left and right walk the days, up and down walk
    /// the moments of the day in view, and the hub mutes or resumes listening.
    private var jog: DeckJogDial.Actions {
        DeckJogDial.Actions(
            left: .init(
                symbol: "chevron.left", help: "Earlier day", enabled: actions.earlierDay != nil,
                action: { actions.earlierDay?() }),
            up: .init(symbol: "chevron.up", help: "Newer moment", action: { actions.stepMoment(-1) }),
            right: .init(
                symbol: "chevron.right", help: "Later day", enabled: actions.laterDay != nil,
                action: { actions.laterDay?() }),
            down: .init(symbol: "chevron.down", help: "Older moment", action: { actions.stepMoment(1) }),
            hub: .init(
                symbol: content.status == .muted ? "mic.slash.fill" : "mic.fill",
                help: content.status == .muted ? "Resume listening" : "Mute Ambient",
                enabled: content.status != .off, action: actions.toggleMute))
    }

    /// What the deck hears: this Mac's microphone and how loud it is, the paired iPhone and when
    /// it last sent something, and what that has come to.
    private var sources: some View {
        VStack(spacing: 11) {
            if let mics = actions.mics {
                DeckMicButton(
                    deck: deck, picker: mics, feed: feed, live: content.isLive, muted: content.status == .muted,
                    look: .row)
            } else {
                MacRow(deck: deck, feed: feed, live: content.isLive)
            }
            if let phone = content.phoneName {
                let last = content.phoneTimes.max().map { AmbientFormat.time.string(from: $0) }
                DeckSourceRow(deck: deck, name: phone, symbol: "iphone") {
                    if let last { DeckLegend(last, size: 11, color: deck.engrave) }
                }
                .accessibilityLabel(phone)
                .accessibilityValue(last.map { "Last synced at \($0)" } ?? "Paired")
            }
            if let summary = content.vaultLocked ? "Vault locked" : content.stats {
                DeckSourceRow(
                    deck: deck, name: summary, symbol: content.vaultLocked ? "lock.fill" : "text.bubble"
                ) { EmptyView() }
                .accessibilityLabel(content.vaultLocked ? "Locked in the Ambient Vault" : summary)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 13)
        .background(DeckInset(deck: deck, radius: 14))
    }

    private struct MacRow: View {
        let deck: DeckTheme
        @ObservedObject var feed: DeckLevelFeed
        let live: Bool

        var body: some View {
            DeckSourceRow(deck: deck, name: "This Mac", symbol: "desktopcomputer") {
                DeckMeter(deck: deck, level: live ? feed.level : 0)
            }
            .accessibilityLabel("This Mac’s microphone level")
            .accessibilityValue(live ? "\(Int(feed.level * 100)) percent" : "Off")
        }
    }
}

/// The platter: stone on stone, lit from its rim, with a ring of level marks that is written
/// round and round as the room is heard. The newest marks are orange; the lamp at its centre is
/// lit while Ambient listens.
struct AlabasterHaloPlatter: View {
    let deck: DeckTheme
    let content: AmbientDeckContent
    @ObservedObject var feed: DeckLevelFeed
    let now: Date
    static let marks = 120

    var body: some View {
        let ring = feed.history.ring(slots: Self.marks, gap: 8)
        let ink = deck.dark ? Color.white : Color.black
        ZStack {
            // The dish it sits in, cut into the chassis: dark at the top, lit along its lower lip.
            Circle()
                .fill(
                    LinearGradient(
                        colors: deck.dark
                            ? [Color(deckHex: 0x101112), Color(deckHex: 0x1D1E20)]
                            : [Color(deckHex: 0xC6C7C5), Color(deckHex: 0xE4E5E3)],
                        startPoint: .top, endPoint: .bottom))
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(
                            colors: deck.dark
                                ? [Color.black.opacity(0.7), Color.white.opacity(0.13)]
                                : [Color.black.opacity(0.12), Color.white],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
                )
                .frame(width: 284, height: 284)
            // The platter, its chamfer catching the light from above.
            Circle()
                .fill(
                    LinearGradient(
                        colors: deck.dark
                            ? [Color(deckHex: 0x3B3C3F), Color(deckHex: 0x2A2B2D)]
                            : [Color.white, Color(deckHex: 0xF1F1EF)],
                        startPoint: .top, endPoint: .bottom))
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(
                            colors: deck.dark
                                ? [Color.white.opacity(0.26), Color.white.opacity(0.05)]
                                : [Color.white, Color.black.opacity(0.07)],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: deck.dark ? 1 : 1.5)
                )
                .frame(width: 266, height: 266)
                .shadow(color: .black.opacity(deck.dark ? 0.55 : 0.2), radius: 5, y: 4)
            Canvas { ctx, size in
                let dial = DeckDial(ctx: ctx, centre: CGPoint(x: size.width / 2, y: size.height / 2))
                for i in 0..<Self.marks {
                    let value = i < ring.marks.count ? ring.marks[i] : nil
                    let level = CGFloat(content.isLive ? (value ?? 0) : 0)
                    let quiet = value == nil || !content.isLive
                    // The eight newest marks, counting back from the one just written.
                    let age = ((ring.head - i) % Self.marks + Self.marks) % Self.marks
                    let newest = !quiet && age < 8
                    let length = quiet ? 2 : 3 + level * 16
                    let color: Color = newest
                        ? DeckLamp.orange
                        : ink.opacity(quiet ? 0.16 : (deck.dark ? 0.36 : 0.28) + 0.3 * Double(level))
                    dial.tick(Double(i) * 3, from: 118 - length, to: 118, color, width: 1.6)
                }
            }
            VStack(spacing: 9) {
                DeckStatusLight(deck: deck, input: content.ledInput, size: 6, previewNow: content.previewNow)
                DeckLegend(content.statusLabel, size: 13, color: deck.ink)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ambient \(content.statusLabel)")
        .accessibilityValue(content.spoken(at: now))
    }
}

/// The tray along the foot of the timeline in the Alabaster style: a pocket that takes dropped
/// files, and the two capture keys.
struct AlabasterCaptureTray: View {
    let deck: DeckTheme
    let actions: AmbientDeckActions
    var dropTargeted = false
    /// How many of Ambient's attachments the vault withholds: a count, never a name.
    var withheld = 0

    var body: some View {
        HStack(spacing: 10) {
            Button(action: actions.chooseFiles) {
                HStack(spacing: 10) {
                    Image(systemName: dropTargeted ? "arrow.down.to.line" : "paperclip")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(dropTargeted ? DeckLamp.orange : deck.ink2)
                    Text(dropTargeted ? "Release to attach" : "Drop files here")
                        .font(.deckUI(12.5, .medium))
                        .foregroundStyle(dropTargeted ? deck.ink : deck.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if withheld > 0 {
                        Label("\(withheld)", systemImage: "lock.fill")
                            .font(.deckUI(11).monospacedDigit())
                            .foregroundStyle(deck.ink2)
                            .help("\(withheld) locked in the Ambient Vault")
                    }
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(dropTargeted ? DeckLamp.orange.opacity(0.08) : deck.ink.opacity(0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            dropTargeted ? DeckLamp.orange.opacity(0.75) : deck.ink.opacity(0.18),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(DeckGlyphButtonStyle())
            .help("Drop files on the timeline, or click to choose them")
            .accessibilityLabel(withheld > 0 ? "Attach files, \(withheld) locked in the Ambient Vault" : "Attach files")
            trayKey(
                "Snap", "camera", spoken: "Snap a photo or clip", strong: true, help: "Open Quick Capture (⌥⌘C)",
                action: actions.snap)
            trayKey(
                "Region", "rectangle.dashed", spoken: "Capture a region of the screen", strong: false,
                help: "Capture a region of the screen", action: actions.grabScreen)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: deck.dark
                            ? [Color(deckHex: 0x2E2F31), Color(deckHex: 0x262729)]
                            : [Color.white, Color(deckHex: 0xF1F1EF)],
                        startPoint: .top, endPoint: .bottom))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(deck.dark ? Color.white.opacity(0.1) : Color.black.opacity(0.1), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(deck.dark ? 0.35 : 0.1), radius: 7, y: 3)
        .animation(.easeOut(duration: 0.15), value: dropTargeted)
    }

    private func trayKey(
        _ title: String, _ symbol: String, spoken: String, strong: Bool, help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(TrayKeyStyle(deck: deck, title: title, symbol: symbol, strong: strong))
            .help(help)
            .accessibilityLabel(spoken)
    }

    /// A capsule key. The strong one is the ink of the chassis: black on white stone, ivory on
    /// graphite.
    private struct TrayKeyStyle: ButtonStyle {
        let deck: DeckTheme
        let title: String
        let symbol: String
        let strong: Bool

        func makeBody(configuration: Configuration) -> some View {
            let pressed = configuration.isPressed
            let fill: [Color]
            let ink: Color
            switch (strong, deck.dark) {
            case (true, false): (fill, ink) = ([Color(deckHex: 0x2C2C2C), Color(deckHex: 0x111111)], .white)
            case (true, true): (fill, ink) = ([Color(deckHex: 0xF3F0E8), Color(deckHex: 0xDEDAD0)], Color(deckHex: 0x1C1C1C))
            case (false, false): (fill, ink) = ([Color.white, Color(deckHex: 0xEDEDEB)], deck.ink)
            case (false, true): (fill, ink) = ([Color(deckHex: 0x45464A), Color(deckHex: 0x36373A)], deck.ink)
            }
            return HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                Text(title).font(.deckUI(12, .semibold)).fixedSize()
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(
                ZStack {
                    Capsule().fill(Color.black.opacity(strong ? 0.14 : 0.1)).padding(-0.75).offset(y: 1.25)
                    Capsule().fill(
                        LinearGradient(colors: pressed ? fill.reversed() : fill, startPoint: .top, endPoint: .bottom))
                }
            )
            .offset(y: pressed ? 0.8 : 0)
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.08), value: pressed)
        }
    }
}
