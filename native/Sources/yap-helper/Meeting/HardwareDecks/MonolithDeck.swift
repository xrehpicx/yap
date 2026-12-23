import SwiftUI

// MARK: - Monolith Disc (the default): a black disc that keeps the hour

/// The black disc deck beside the Ambient timeline: a recessed platter that keeps the hour with
/// the session clock at its hub, four round keys, and a strip of black glass for the last line.
struct MonolithAmbientDeck: View {
    let deck: DeckTheme
    let content: AmbientDeckContent
    let actions: AmbientDeckActions
    @ObservedObject var feed: DeckLevelFeed

    var body: some View {
        VStack(spacing: 0) {
            DeckTicking(previewNow: content.previewNow, live: content.isLive) { now in
                MonolithPlatter(deck: deck, content: content, now: now)
            }
            .frame(width: MonolithPlatter.size, height: MonolithPlatter.size)
            .padding(.top, 32)

            Spacer(minLength: 24)

            DeckRoundKeyRow(
                deck: deck,
                keys: [
                    content.snapKey(actions), content.attachKey(actions), content.markKey(actions),
                    content.meetingKey(actions),
                ])
            .padding(.horizontal, 20)

            Spacer(minLength: 24)

            DeckOLED(radius: 10) {
                HStack(spacing: 12) {
                    Group {
                        if content.vaultLocked {
                            DeckVaultLockLine()
                        } else if let line = content.lines.last {
                            DeckScreenLine(line: line, live: content.isLive)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    DeckLiveBars(feed: feed, live: content.isLive)
                        .frame(width: 88, height: 20)
                }
                .padding(.horizontal, 14)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 50)
            .padding(.horizontal, 24)

            DeckLegend(content.stats ?? " ", color: deck.engrave)
                .accessibilityHidden(true)
                .padding(.top, 12)
                .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // In the corner the platter leaves free.
        .overlay(alignment: .topTrailing) {
            if let mics = actions.mics {
                DeckMicButton(
                    deck: deck, picker: mics, feed: feed, live: content.isLive, muted: content.status == .muted,
                    look: .compact(ink: deck.engrave))
                .padding(.top, 14)
                .padding(.trailing, 18)
            }
        }
        .background(deck.chassis)
    }
}

/// The platter reads as a clock face for the hour: the lit sweep is how long Ambient has been
/// listening this turn. The outer lamp ring is lit where this Mac's microphone heard speech,
/// the inner one where the paired iPhone sent something. The disc is black in both appearances.
struct MonolithPlatter: View {
    let deck: DeckTheme
    let content: AmbientDeckContent
    let now: Date
    /// Drawn at this size; every radius below is for 348.
    static let size: CGFloat = 348
    static let outerLamps = 90
    static let innerLamps = 72

    private var elapsed: Double { content.elapsed(at: now) }
    private var sweep: Double { content.listeningSince == nil ? 0 : HourPlatterMath.sweep(elapsed: elapsed) }
    private let legend = Color(deckHex: 0x8E8E8C)

    var body: some View {
        let turnStart = content.listeningSince.map { HourPlatterMath.turnStart(listeningSince: $0, now: now) }
        let outer = turnStart.map {
            HourPlatterMath.litLamps(count: Self.outerLamps, turnStart: $0, now: now, spans: content.micSpans)
        } ?? []
        let inner = turnStart.map {
            HourPlatterMath.litLamps(
                count: Self.innerLamps, turnStart: $0, now: now, spans: content.phoneTimes.map { $0...$0 })
        } ?? []
        let sweep = sweep
        ZStack {
            Circle().fill(Color.black)
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(
                            colors: [Color.black, Color.white.opacity(deck.dark ? 0.14 : 0.5)],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: 1.25)
                )
                .shadow(color: .black.opacity(deck.dark ? 0 : 0.28), radius: 10, y: 6)
            Circle()
                .fill(LinearGradient(colors: [Color(deckHex: 0x29292A), Color(deckHex: 0x1B1B1C)], startPoint: .top, endPoint: .bottom))
                .padding(5)
                .overlay(
                    Circle()
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.16), Color.white.opacity(0.02)], startPoint: .top, endPoint: .bottom),
                            lineWidth: 1)
                        .padding(5)
                )
            Canvas { ctx, size in
                let dial = DeckDial(ctx: ctx, centre: CGPoint(x: size.width / 2, y: size.height / 2))
                dial.arc(radius: 92, from: 0, to: 360, Color.black.opacity(0.75), width: 1)
                for i in 0..<120 {
                    let a = Double(i) * 3
                    let major = i % 10 == 0
                    let heard = content.listeningSince != nil && a <= sweep
                    dial.tick(
                        a, from: major ? 150 : 155, to: 162,
                        Color.white.opacity(heard ? (major ? 0.9 : 0.55) : (major ? 0.3 : 0.16)), width: major ? 1.4 : 1)
                }
                if content.listeningSince != nil {
                    dial.tick(sweep, from: 144, to: 165, DeckLamp.orange, width: 2)
                }
                for i in 0..<Self.outerLamps {
                    let on = i < outer.count && outer[i]
                    dial.dot(
                        Double(i) * 360 / Double(Self.outerLamps), radius: 136, size: 2.6,
                        on ? Color(deckHex: 0xF2F2EE) : Color.white.opacity(0.1))
                }
                // No second ring without an iPhone to fill it.
                for i in 0..<(content.phoneName == nil ? 0 : Self.innerLamps) {
                    let on = i < inner.count && inner[i]
                    dial.dot(
                        Double(i) * 360 / Double(Self.innerLamps), radius: 124, size: 2.6,
                        on ? DeckLamp.amber : Color.white.opacity(0.1))
                }
            }
            ForEach(Array(["00", "15", "30", "45"].enumerated()), id: \.offset) { i, label in
                Text(label)
                    .font(.deckUI(9.5, .medium).monospacedDigit())
                    .foregroundStyle(legend)
                    .offset(x: [0.0, 107, 0, -107][i], y: [-107.0, 0, 107, 0][i])
            }
            hub
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ambient \(content.statusLabel)")
        .accessibilityValue(content.spoken(at: now))
        .help(content.phoneName == nil
            ? "The last hour of speech near this Mac"
            : "Outer ring: speech near this Mac. Inner ring: your iPhone.")
    }

    private var hub: some View {
        ZStack {
            Circle().fill(Color.black).frame(width: 128, height: 128)
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(colors: [Color.black, Color.white.opacity(0.14)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
                )
            Circle()
                .fill(LinearGradient(colors: [Color.white, Color(deckHex: 0xE8E8E5)], startPoint: .top, endPoint: .bottom))
                .frame(width: 112, height: 112)
            VStack(spacing: 3) {
                DeckStatusLight(deck: .monolithLight, input: content.ledInput, size: 5, previewNow: content.previewNow)
                    .padding(.bottom, 3)
                Text(content.clock(at: now))
                    .font(.deckUI(content.elapsed(at: now) >= 3600 ? 19 : 23, .medium).monospacedDigit())
                    .foregroundStyle(Color(deckHex: 0x1C1C1C))
                DeckLegend(content.statusLabel, color: Color(deckHex: 0x646462))
            }
        }
    }
}
