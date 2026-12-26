import SwiftUI

/// Tactile Sound Pack Studio card grid and audition stage for macOS Settings.
struct MacSoundPackStudioView: View {
    @Binding var selectedPack: SoundPack
    let soundsEnabled: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeCue: SoundCue = .press
    @State private var playingCue: SoundCue?
    @State private var isPlayingCycle = false
    @State private var playheadProgress: CGFloat = 0
    @State private var pulseGeneration = 0
    @State private var sequenceTask: Task<Void, Never>?
    @State private var clearPulseTask: Task<Void, Never>?

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    private var selectedAccent: Color {
        Color(soundAccentHex: selectedPack.accentHex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !soundsEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("Live dictation sounds are off. Click any pack or cue below to preview it.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Surface.stage(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            auditionStage
            packGrid
        }
        .padding(.vertical, 4)
        .onDisappear {
            cancelSequence()
            clearPulseTask?.cancel()
            clearPulseTask = nil
        }
    }

    // MARK: - Audition Stage

    private var auditionStage: some View {
        let bars = SoundSynth.waveformBars(selectedPack, activeCue, count: 40)
        let durationMs = Int((Double(SoundSynth.samples(selectedPack, activeCue).count) / SoundSynth.sampleRate * 1_000).rounded())
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selectedAccent.opacity(scheme == .dark ? 0.22 : 0.14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(selectedAccent.opacity(0.35), lineWidth: 0.6)
                        }
                    Image(systemName: selectedPack.symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(selectedAccent)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(selectedPack.name)
                            .font(.system(size: 14, weight: .semibold))
                        characterBadge(selectedPack.character, accent: selectedAccent, emphasized: true)
                    }
                    Text(selectedPack.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(playingCue != nil ? selectedAccent : Color.primary.opacity(0.2))
                            .frame(width: 6, height: 6)
                        Text("\(activeCue.name.uppercased()) · \(durationMs) ms")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(playingCue != nil ? selectedAccent : .secondary)
                    }
                    Text(cueDescription(activeCue))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }

            MacSoundWaveformStrip(
                bars: bars,
                accent: selectedAccent,
                isActive: playingCue != nil,
                playheadProgress: playheadProgress,
                reduceMotion: reduceMotion
            )
            .frame(height: 34)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Surface.stage(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        playingCue != nil ? selectedAccent.opacity(0.36) : Surface.faintHairline(scheme),
                        lineWidth: 0.6
                    )
            }

            HStack(spacing: 6) {
                ForEach(SoundCue.allCases, id: \.self) { cue in
                    cueButton(cue)
                }
                Spacer(minLength: 4)
                Button {
                    playFullCycle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isPlayingCycle ? "waveform" : "play.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(isPlayingCycle ? "Playing…" : "Sequence")
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: isPlayingCycle))
                .help("Plays Press, Latch, and Release in sequence")
            }
        }
        .padding(12)
        .background {
            shape.fill(Surface.card(scheme))
            shape.fill(selectedAccent.opacity(scheme == .dark ? 0.10 : 0.05))
        }
        .overlay {
            shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.6)
        }
    }

    private func cueButton(_ cue: SoundCue) -> some View {
        let isHighlighted = playingCue == cue
        return Button {
            auditionCue(cue)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: cueSymbol(cue))
                    .font(.system(size: 10.5, weight: .semibold))
                Text(cue.name)
            }
        }
        .buttonStyle(ChipButtonStyle(selected: isHighlighted))
        .help(cueDescription(cue))
    }

    // MARK: - Pack Grid

    private var packGrid: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(SoundPack.allCases, id: \.self) { pack in
                MacSoundPackCard(
                    pack: pack,
                    isSelected: selectedPack == pack,
                    onSelect: { selectPack(pack) }
                )
            }
        }
    }

    private func characterBadge(_ text: String, accent: Color, emphasized: Bool) -> some View {
        Text(text)
            .onOneLine()
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(emphasized ? accent : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(emphasized ? accent.opacity(scheme == .dark ? 0.22 : 0.14) : Surface.stage(scheme))
            )
    }

    // MARK: - Audition Actions

    private func cancelSequence() {
        sequenceTask?.cancel()
        sequenceTask = nil
        isPlayingCycle = false
        SoundPlayer.shared.stop()
    }

    private func selectPack(_ pack: SoundPack) {
        selectedPack = pack
        playSequence(
            [(.press, .zero), (.release, .milliseconds(SoundSynth.previewGap(after: .press, in: pack, usually: 185)))],
            in: pack,
            isCycle: false
        )
    }

    private func auditionCue(_ cue: SoundCue) {
        cancelSequence()
        triggerVisual(for: cue, in: selectedPack)
        SoundPlayer.shared.play(cue, in: selectedPack)
    }

    private func playFullCycle() {
        playSequence(
            [
                (.press, .zero),
                (.latch, .milliseconds(SoundSynth.previewGap(after: .press, in: selectedPack, usually: 250))),
                (.release, .milliseconds(SoundSynth.previewGap(after: .latch, in: selectedPack, usually: 340))),
            ],
            in: selectedPack,
            isCycle: true
        )
    }

    private func playSequence(
        _ steps: [(cue: SoundCue, delay: Duration)],
        in pack: SoundPack,
        isCycle: Bool
    ) {
        cancelSequence()
        isPlayingCycle = isCycle
        sequenceTask = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    isPlayingCycle = false
                }
            }
            for (index, step) in steps.enumerated() {
                if index > 0 && step.delay > .zero {
                    do {
                        try await Task.sleep(for: step.delay)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                triggerVisual(for: step.cue, in: pack)
                SoundPlayer.shared.play(step.cue, in: pack)
            }
            let lastDur = Double(SoundSynth.samples(pack, steps.last?.cue ?? .press).count) / SoundSynth.sampleRate
            try? await Task.sleep(for: .seconds(max(0.12, lastDur + 0.08)))
        }
    }

    private func triggerVisual(for cue: SoundCue, in pack: SoundPack) {
        clearPulseTask?.cancel()
        activeCue = cue
        playingCue = cue
        pulseGeneration += 1
        let gen = pulseGeneration
        let duration = max(0.14, Double(SoundSynth.samples(pack, cue).count) / SoundSynth.sampleRate + 0.08)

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
            guard !Task.isCancelled, pulseGeneration == gen else { return }
            playingCue = nil
            playheadProgress = 0
        }
    }

    private func cueSymbol(_ cue: SoundCue) -> String {
        switch cue {
        case .press: return "arrow.down.circle.fill"
        case .release: return "arrow.up.circle"
        case .latch: return "lock.circle.fill"
        }
    }

    private func cueDescription(_ cue: SoundCue) -> String {
        switch cue {
        case .press: return "Recording starts"
        case .release: return "Recording ends"
        case .latch: return "Hands-free locked"
        }
    }
}

private struct MacSoundPackCard: View {
    let pack: SoundPack
    let isSelected: Bool
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var isHovering = false

    private var accent: Color { Color(soundAccentHex: pack.accentHex) }

    var body: some View {
        let bars = SoundSynth.waveformBars(pack, .press, count: 16)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 2) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(accent.opacity(isSelected ? (scheme == .dark ? 0.28 : 0.18) : (scheme == .dark ? 0.15 : 0.10)))
                        Image(systemName: pack.symbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    .frame(width: 24, height: 24)

                    Spacer(minLength: 2)

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(accent)
                    } else {
                        Text(pack.character)
                            .onOneLine()
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule(style: .continuous).fill(Surface.stage(scheme)))
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(pack.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(pack.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                MacSoundMiniWaveform(
                    bars: bars,
                    color: isSelected ? accent : Color.primary.opacity(scheme == .dark ? 0.32 : 0.25)
                )
                .frame(height: 14)
            }
            .padding(9)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background {
                shape.fill(Surface.card(scheme))
                if isSelected {
                    shape.fill(accent.opacity(scheme == .dark ? 0.15 : 0.08))
                } else if isHovering {
                    shape.fill(Surface.wash(scheme))
                }
            }
            .overlay {
                shape.strokeBorder(
                    isSelected ? accent.opacity(0.75) : Surface.hairline(scheme),
                    lineWidth: isSelected ? 1.25 : 0.5
                )
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .animation(.easeOut(duration: 0.12), value: isSelected)
    }
}

private struct MacSoundWaveformStrip: View {
    let bars: [Float]
    let accent: Color
    let isActive: Bool
    let playheadProgress: CGFloat
    let reduceMotion: Bool

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let count = max(1, bars.count)
            let spacing: CGFloat = 2
            let barWidth = max(2, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            let midY = geo.size.height / 2

            Canvas { context, size in
                let baseline = CGRect(x: 0, y: midY - 0.5, width: size.width, height: 1)
                context.fill(
                    Path(baseline),
                    with: .color(Color.primary.opacity(scheme == .dark ? 0.08 : 0.06))
                )

                for (index, amplitude) in bars.enumerated() {
                    let fraction = CGFloat(index) / CGFloat(max(1, count - 1))
                    let x = CGFloat(index) * (barWidth + spacing)
                    let passed = isActive && fraction <= playheadProgress
                    let nearPlayhead = isActive && !reduceMotion && abs(fraction - playheadProgress) < 0.10
                    let boost: CGFloat = nearPlayhead ? 1.18 : (passed ? 1.05 : 1.0)
                    let clamped = max(0.08, min(1.0, CGFloat(amplitude) * boost))
                    let barHeight = max(3, clamped * (size.height - 4))
                    let rect = CGRect(x: x, y: midY - barHeight / 2, width: barWidth, height: barHeight)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                    let color: Color = nearPlayhead
                        ? accent
                        : (passed ? accent.opacity(0.88) : accent.opacity(scheme == .dark ? 0.40 : 0.34))
                    context.fill(path, with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct MacSoundMiniWaveform: View {
    let bars: [Float]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let count = max(1, bars.count)
            let spacing: CGFloat = 1.5
            let barWidth = max(1.5, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            let midY = geo.size.height / 2

            Canvas { context, size in
                for (index, amplitude) in bars.enumerated() {
                    let x = CGFloat(index) * (barWidth + spacing)
                    let barHeight = max(2, CGFloat(amplitude) * (size.height - 2))
                    let rect = CGRect(x: x, y: midY - barHeight / 2, width: barWidth, height: barHeight)
                    context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private extension Color {
    init(soundAccentHex hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}
