import SwiftUI
import YapCore

/// Settings → Sound Pack: a tactile studio for auditioning and choosing Yap's acoustic packs.
/// Tapping any pack chooses it and plays its Press → Release signature cadence; explicit preview
/// buttons audition Press, Release, Latch, or the full Press → Latch → Release cycle.
///
/// The pack follows the hardware deck until one is chosen here; "Match Deck" goes back to that.
struct SoundPackSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @YapSettingsMotionReader private var motion

    @State private var activeCue: YapSoundCue = .press
    @State private var playingCue: YapSoundCue?
    @State private var isPlayingCycle = false
    @State private var pulseGeneration = 0
    @State private var playheadProgress: CGFloat = 0
    @State private var clearPulseTask: Task<Void, Never>?

    private var selectedPack: YapSoundPack { model.settings.soundPack }
    private var selectedAccent: Color { Color(hex: selectedPack.accentHex) }
    private var isFollowingDeck: Bool { model.settingsState.overrides.isFollowingDeck(.soundPack) }

    private var gridColumns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible(), spacing: 12)]
        }
        return [
            GridItem(.flexible(), spacing: 11),
            GridItem(.flexible(), spacing: 11),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                auditionStageCard
                liveSoundsToggleCard
                packGridSection
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .yapEditorialCanvas()
        .navigationTitle("Sound Pack")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.warmSoundPreview()
        }
        .onDisappear {
            clearPulseTask?.cancel()
            clearPulseTask = nil
            model.endSoundPreview()
        }
    }

    // MARK: - Live Audition Stage

    private var auditionStageCard: some View {
        let bars = selectedPack.waveformBars(for: activeCue, count: 36)
        let durationMs = Int((selectedPack.duration(for: activeCue) * 1_000).rounded())

        return VStack(alignment: .leading, spacing: 14) {
            // Selected pack identity header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selectedAccent.opacity(scheme == .dark ? 0.22 : 0.14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(selectedAccent.opacity(0.35), lineWidth: 0.75)
                        }
                    Image(systemName: selectedPack.symbolName)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(selectedAccent)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(selectedPack.displayName)
                            .font(.yap(19, .semibold, relativeTo: .headline, limit: 1.3))
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(1)
                        characterPill(selectedPack.character, accent: selectedAccent, emphasized: true)
                    }
                    Text(selectedPack.subtitle)
                        .font(.yap(13, relativeTo: .footnote, limit: 1.3))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
            }

            // Recessed waveform scope
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(playingCue != nil ? selectedAccent : YapEditorialPalette.ink.opacity(0.22))
                        .frame(width: 6, height: 6)
                        .shadow(color: playingCue != nil ? selectedAccent.opacity(0.75) : .clear, radius: 4)
                    Text(activeCue.displayName.uppercased())
                        .font(.yap(11, .semibold, mono: true, relativeTo: .caption2, limit: 1.2))
                        .foregroundStyle(playingCue != nil ? selectedAccent : .secondary)
                    Text("·")
                        .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.2))
                        .foregroundStyle(.tertiary)
                    Text("\(durationMs) ms")
                        .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.2))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(cueDescription(activeCue))
                        .font(.yap(11, relativeTo: .caption2, limit: 1.2))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                SoundWaveformStrip(
                    bars: bars,
                    accent: selectedAccent,
                    isActive: playingCue != nil,
                    playheadProgress: playheadProgress,
                    reduceMotion: reduceMotion
                )
                .frame(height: 44)
                .id("\(selectedPack.rawValue)-\(activeCue.rawValue)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                YapEditorialPalette.stage,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        playingCue != nil ? selectedAccent.opacity(0.32) : YapEditorialPalette.faintHairline,
                        lineWidth: 0.75
                    )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(selectedPack.displayName) \(activeCue.displayName) waveform, \(durationMs) milliseconds")

            // Audition buttons: Press, Release, Latch + Full Cycle
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(YapSoundCue.allCases) { cue in
                        auditionCueButton(cue)
                    }
                }

                Button {
                    playFullCycle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isPlayingCycle ? "waveform" : "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(isPlayingCycle ? "Playing Press → Latch → Release…" : "Play Full Cycle")
                            .font(.yap(13.5, .semibold, relativeTo: .footnote, limit: 1.25))
                    }
                    .foregroundStyle(isPlayingCycle ? selectedAccent : YapEditorialPalette.ink)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                isPlayingCycle
                                    ? selectedAccent.opacity(scheme == .dark ? 0.22 : 0.14)
                                    : YapEditorialPalette.control
                            )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isPlayingCycle ? selectedAccent.opacity(0.55) : YapEditorialPalette.hairline,
                                lineWidth: isPlayingCycle ? 1 : 0.5
                            )
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sound_preview_cycle")
                .accessibilityHint("Plays Press, Latch, and Release in sequence.")
            }
        }
        .padding(16)
        .yapEditorialCard(radius: 16, wash: selectedAccent)
    }

    private func auditionCueButton(_ cue: YapSoundCue) -> some View {
        let isHighlighted = playingCue == cue
        let isSelectedCue = activeCue == cue
        return Button {
            auditionSingleCue(cue)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: cueSymbol(cue))
                    .font(.system(size: 13, weight: .semibold))
                Text(cue.displayName)
                    .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.2))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(
                isHighlighted
                    ? (scheme == .dark ? .white : selectedAccent)
                    : (isSelectedCue ? YapEditorialPalette.ink : YapEditorialPalette.ink.opacity(0.8))
            )
            .frame(maxWidth: .infinity)
            .frame(minHeight: 46)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isHighlighted
                            ? selectedAccent.opacity(scheme == .dark ? 0.30 : 0.16)
                            : YapEditorialPalette.control
                    )
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isHighlighted
                            ? selectedAccent.opacity(0.75)
                            : (isSelectedCue ? selectedAccent.opacity(0.28) : YapEditorialPalette.hairline),
                        lineWidth: isHighlighted ? 1.25 : 0.5
                    )
            }
            .scaleEffect(isHighlighted && !reduceMotion ? 0.97 : 1.0)
            .animation(motion.curve(for: .soundCue).map(Animation.init), value: isHighlighted)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sound_preview_\(cue.rawValue)")
        .accessibilityLabel("Preview \(cue.displayName)")
        .accessibilityHint(cueDescription(cue))
    }

    // MARK: - Recording Sounds Toggle

    private var liveSoundsToggleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: model.settingBinding(\.soundEffectsEnabled)) {
                HStack(spacing: 10) {
                    Image(systemName: model.settings.soundEffectsEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.settings.soundEffectsEnabled ? YapEditorialPalette.accent : .secondary)
                        .frame(width: 24)
                    Text("Play sounds during dictation & meetings")
                        .font(.yap(14.5, .medium, relativeTo: .subheadline, limit: 1.3))
                        .foregroundStyle(YapEditorialPalette.ink)
                }
            }
            .tint(YapEditorialPalette.accent)
            .accessibilityIdentifier("sound_studio_effects_toggle")

            if !model.settings.soundEffectsEnabled {
                Text("Live recording cues are muted. Preview taps here still play audibly so you can test packs.")
                    .font(.yap(12, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(YapEditorialPalette.ochre)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 34)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .yapEditorialCard(radius: 14)
    }

    // MARK: - Visual Pack Grid

    private var packGridSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ACOUSTIC PACKS")
                    .font(.yap(11.5, .semibold, mono: true, relativeTo: .caption2, limit: 1.25))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(YapSoundPack.allCases.count) packs")
                    .font(.yap(11.5, mono: true, relativeTo: .caption2, limit: 1.25))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)

            matchDeckCard

            LazyVGrid(columns: gridColumns, spacing: 11) {
                ForEach(YapSoundPack.allCases) { pack in
                    packCard(pack)
                }
            }
        }
    }

    /// The deck's own pack, and the sounds change with the deck again.
    private var matchDeckCard: some View {
        let deck = model.settings.hardwareDeckStyle
        let companion = YapHardwareSet.companion(for: deck).soundPack
        return Button {
            selectPack(nil)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isFollowingDeck ? YapEditorialPalette.accent : .secondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Match Deck")
                        .font(.yap(14.5, .medium, relativeTo: .subheadline, limit: 1.3))
                        .foregroundStyle(YapEditorialPalette.ink)
                    Text("\(companion.displayName), with \(deck.displayName)")
                        .font(.yap(12, relativeTo: .caption1, limit: 1.3))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isFollowingDeck {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(YapEditorialPalette.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .yapEditorialCard(radius: 14)
        .accessibilityElement(children: .combine)
        .accessibilityHint("The sounds change with the hardware deck.")
        .accessibilityAddTraits(isFollowingDeck ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("sound_pack_match_deck")
    }

    private func packCard(_ pack: YapSoundPack) -> some View {
        let isSelected = selectedPack == pack
        let accent = Color(hex: pack.accentHex)
        let previewBars = pack.waveformBars(for: .press, count: 18)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return Button {
            selectPack(pack)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(accent.opacity(isSelected ? (scheme == .dark ? 0.28 : 0.18) : (scheme == .dark ? 0.14 : 0.10)))
                        Image(systemName: pack.symbolName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)

                    Spacer(minLength: 4)

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(accent)
                            .accessibilityHidden(true)
                    } else {
                        characterPill(pack.character, accent: accent, emphasized: false)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(pack.displayName)
                        .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.25))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .lineLimit(1)
                    Text(pack.subtitle)
                        .font(.yap(12, relativeTo: .caption1, limit: 1.25))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                // Miniature waveform fingerprint of this pack's Press cue
                SoundMiniWaveform(
                    bars: previewBars,
                    color: isSelected ? accent : YapEditorialPalette.ink.opacity(scheme == .dark ? 0.36 : 0.28)
                )
                .frame(height: 18)
                .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
            .background {
                shape.fill(YapEditorialPalette.card)
                if isSelected {
                    shape.fill(accent.opacity(scheme == .dark ? 0.14 : 0.08))
                }
            }
            .overlay {
                shape.strokeBorder(
                    isSelected ? accent.opacity(0.75) : YapEditorialPalette.hairline,
                    lineWidth: isSelected ? 1.5 : 0.5
                )
            }
            .shadow(
                color: isSelected
                    ? accent.opacity(scheme == .dark ? 0.20 : 0.12)
                    : .black.opacity(scheme == .dark ? 0.22 : 0.04),
                radius: isSelected ? 8 : 4,
                y: 2
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(pack.displayName), \(pack.subtitle), \(pack.character)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("sound_pack_\(pack.rawValue)")
    }

    private func characterPill(_ text: String, accent: Color, emphasized: Bool) -> some View {
        Text(text)
            .font(.yap(10.5, .semibold, relativeTo: .caption2, limit: 1.2))
            .foregroundStyle(emphasized ? accent : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(emphasized ? accent.opacity(scheme == .dark ? 0.22 : 0.14) : YapEditorialPalette.stage)
            )
            .lineLimit(1)
    }

    // MARK: - Audition Actions

    /// `nil` matches the deck.
    private func selectPack(_ choice: YapSoundPack?) {
        isPlayingCycle = false
        let before = selectedPack
        // Saved as a choice apart from the deck, or as following it, before it is played.
        model.changeSettings { $0.selectSoundPack(choice) }
        let pack = selectedPack
        if pack != before {
            yapLog(.app, "sound.pack", ["pack": pack.rawValue])
        }
        model.setSoundPack(
            pack,
            onCue: { cue in
                triggerStageVisual(for: cue, in: pack)
            },
            onComplete: {
                playingCue = nil
            }
        )
    }

    private func auditionSingleCue(_ cue: YapSoundCue) {
        isPlayingCycle = false
        triggerStageVisual(for: cue, in: selectedPack)
        model.previewSound(cue, in: selectedPack)
    }

    private func playFullCycle() {
        let pack = selectedPack
        isPlayingCycle = true
        model.previewSoundSequence(
            [
                (.press, .zero),
                (.latch, pack.previewGap(after: .press, usually: 250)),
                (.release, pack.previewGap(after: .latch, usually: 340)),
            ],
            in: pack,
            onCue: { cue in
                triggerStageVisual(for: cue, in: pack)
            },
            onComplete: {
                isPlayingCycle = false
                playingCue = nil
            }
        )
    }

    private func triggerStageVisual(for cue: YapSoundCue, in pack: YapSoundPack) {
        clearPulseTask?.cancel()
        activeCue = cue
        playingCue = cue
        pulseGeneration += 1
        let generation = pulseGeneration
        let duration = max(0.14, pack.duration(for: cue) + 0.08)

        if reduceMotion {
            playheadProgress = 1
        } else {
            playheadProgress = 0
            withAnimation(.easeOut(duration: duration)) {
                playheadProgress = 1
            }
        }

        clearPulseTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration + 0.12))
            guard !Task.isCancelled, pulseGeneration == generation else { return }
            playingCue = nil
            if !reduceMotion {
                withAnimation(.easeOut(duration: 0.18)) {
                    playheadProgress = 0
                }
            } else {
                playheadProgress = 0
            }
        }
    }

    private func cueSymbol(_ cue: YapSoundCue) -> String {
        switch cue {
        case .press: return "arrow.down.circle.fill"
        case .release: return "arrow.up.circle"
        case .latch: return "lock.circle.fill"
        }
    }

    private func cueDescription(_ cue: YapSoundCue) -> String {
        switch cue {
        case .press: return "Recording starts"
        case .release: return "Recording ends"
        case .latch: return "Hands-free locked"
        }
    }
}

// MARK: - Waveform Visuals

/// Full live audition waveform strip with playhead sweep and active bar lift.
private struct SoundWaveformStrip: View {
    let bars: [Float]
    let accent: Color
    let isActive: Bool
    let playheadProgress: CGFloat
    let reduceMotion: Bool

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let count = max(1, bars.count)
            let spacing: CGFloat = 2.5
            let barWidth = max(2, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            let midY = geo.size.height / 2

            Canvas { context, size in
                // Subtle horizontal baseline
                let baseline = CGRect(x: 0, y: midY - 0.5, width: size.width, height: 1)
                context.fill(
                    Path(baseline),
                    with: .color(YapEditorialPalette.ink.opacity(scheme == .dark ? 0.08 : 0.06))
                )

                for (index, rawAmplitude) in bars.enumerated() {
                    let fraction = CGFloat(index) / CGFloat(max(1, count - 1))
                    let x = CGFloat(index) * (barWidth + spacing)
                    let passed = isActive && fraction <= playheadProgress
                    let nearPlayhead = isActive && !reduceMotion && abs(fraction - playheadProgress) < 0.11
                    let boost: CGFloat = nearPlayhead ? 1.18 : (passed ? 1.05 : 1.0)
                    let clamped = max(0.08, min(1.0, CGFloat(rawAmplitude) * boost))
                    let barHeight = max(3.5, clamped * (size.height - 4))
                    let rect = CGRect(x: x, y: midY - barHeight / 2, width: barWidth, height: barHeight)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                    let color: Color
                    if nearPlayhead {
                        color = accent
                    } else if passed {
                        color = accent.opacity(0.88)
                    } else {
                        color = accent.opacity(scheme == .dark ? 0.42 : 0.36)
                    }
                    context.fill(path, with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Compact miniature waveform fingerprint rendered on each pack card.
private struct SoundMiniWaveform: View {
    let bars: [Float]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let count = max(1, bars.count)
            let spacing: CGFloat = 2
            let barWidth = max(1.5, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            let midY = geo.size.height / 2

            Canvas { context, size in
                for (index, amplitude) in bars.enumerated() {
                    let x = CGFloat(index) * (barWidth + spacing)
                    let barHeight = max(2.5, CGFloat(amplitude) * (size.height - 2))
                    let rect = CGRect(x: x, y: midY - barHeight / 2, width: barWidth, height: barHeight)
                    context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
