import SwiftUI

// MARK: - TE Composer: a sampler with a black glass screen, a grille and square keys

/// The sampler beside the Ambient timeline: a black screen with the session clock, the room's
/// level and the last lines heard; a perforated grille; six square keys; and a slot along the
/// foot of the deck that takes dropped files.
struct TEComposerAmbientDeck: View {
    let deck: DeckTheme
    let content: AmbientDeckContent
    let actions: AmbientDeckActions
    @ObservedObject var feed: DeckLevelFeed
    var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            DeckOLED { screen.padding(18) }
                .frame(minHeight: 304, maxHeight: 400)
                .padding(.horizontal, 16)
                .padding(.top, 16)
            // Height the window has to spare goes to the grille, then to the screen.
            DeckGrille(deck: deck)
                .frame(minHeight: 44, maxHeight: 148)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            keys.padding(.horizontal, 16).padding(.bottom, 16)
            Spacer(minLength: 0).layoutPriority(-1)
            DeckSeam(deck: deck)
            slot
                .padding(.horizontal, 18)
                .frame(height: 54)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(deck.chassis)
    }

    private var screen: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeckTicking(previewNow: content.previewNow, live: content.isLive) { now in
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(content.clock(at: now))
                        .font(.system(size: 42, weight: .light, design: .monospaced))
                        .foregroundStyle(DeckLamp.screenInk)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Spacer(minLength: 12)
                    HStack(spacing: 7) {
                        DeckStatusLight(deck: .teDark, input: content.ledInput, size: 5, previewNow: content.previewNow)
                        DeckLegend(content.statusLabel, size: 11, color: DeckLamp.screenInk.opacity(0.72))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Ambient \(content.statusLabel)")
                .accessibilityValue(content.spoken(at: now))
            }
            DeckLiveBars(feed: feed, live: content.isLive)
                .frame(minHeight: 56, maxHeight: 110)
                .padding(.top, 14)
            transcript.padding(.top, 18)
            Spacer(minLength: 22)
            HStack(spacing: 0) {
                if let mics = actions.mics {
                    DeckMicButton(
                        deck: .teDark, picker: mics, feed: feed, live: content.isLive, muted: content.status == .muted,
                        look: .compact(ink: DeckLamp.screenInk.opacity(0.72)))
                    .padding(.trailing, 14)
                }
                if let stats = content.stats {
                    DeckLegend(stats, color: DeckLamp.screenInk.opacity(0.5))
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                if let phone = content.phoneName {
                    Image(systemName: "iphone")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DeckLamp.screenInk.opacity(0.5))
                        .help("\(phone) is paired")
                        .accessibilityHidden(true)
                }
            }
        }
    }

    @ViewBuilder
    private var transcript: some View {
        if content.vaultLocked {
            DeckVaultLockLine()
        } else {
            let shown = Array(content.lines.suffix(3))
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, line in
                    let newest = index == shown.count - 1
                    DeckScreenLine(line: line, nameWidth: 44, newest: newest, live: content.isLive)
                        .opacity(newest ? 1 : 0.55)
                }
            }
        }
    }

    private var keys: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                DeckPad(deck: deck, key: content.meetingKey(actions), accent: true, height: 78)
                DeckPad(deck: deck, key: content.markKey(actions), height: 78)
                DeckPad(deck: deck, key: content.catchUpKey(actions), height: 78)
            }
            HStack(spacing: 8) {
                DeckPad(deck: deck, key: content.snapKey(actions), height: 78)
                DeckPad(deck: deck, key: content.regionKey(actions), height: 78)
                DeckPad(deck: deck, key: content.muteKey(actions), height: 78)
            }
        }
    }

    /// A card slot along the foot of the deck: the drop target, drawn as hardware. Clicking it
    /// opens the file picker.
    private var slot: some View {
        Button(action: actions.chooseFiles) {
            HStack(spacing: 16) {
                DeckLegend("Drop files", size: 11, color: deck.engrave)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.black.opacity(deck.dark ? 0.75 : 0.82))
                    .frame(height: 8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.black, Color.white.opacity(deck.dark ? 0.14 : 0.6)],
                                    startPoint: .top, endPoint: .bottom),
                                lineWidth: 1)
                    )
                    .overlay {
                        // Lit only while a file is held over the deck.
                        Capsule()
                            .fill(DeckLamp.orange)
                            .frame(height: 2.5)
                            .padding(.horizontal, 5)
                            .opacity(dropTargeted ? 1 : 0)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(DeckGlyphButtonStyle())
        .help("Drop files here, or click to choose them")
        .accessibilityLabel("Drop slot: attach files")
        .animation(.easeOut(duration: 0.18), value: dropTargeted)
    }
}
