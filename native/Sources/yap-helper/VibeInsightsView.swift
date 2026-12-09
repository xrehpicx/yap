import AppKit
import SwiftUI

// MARK: - Vibes & Mood Insights View

struct VibeInsightsView: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    @State private var report: VibeAnalytics.Report?
    @State private var loading = false
    @State private var copiedCard = false

    private static let moodOrder: [MeetingEmotion] = [.neutral, .happy, .surprised, .sad, .angry]

    private func moodColor(_ mood: MeetingEmotion) -> Color {
        switch mood {
        case .neutral: return Color(red: 0.38, green: 0.68, blue: 0.86)
        case .happy: return Color(red: 0.24, green: 0.74, blue: 0.50)
        case .surprised: return Color(red: 0.95, green: 0.64, blue: 0.22)
        case .sad: return Color(red: 0.58, green: 0.52, blue: 0.90)
        case .angry: return Color(red: 0.92, green: 0.34, blue: 0.28)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerRow

                if let report {
                    if report.totalYourSamples == 0 && report.speakers.isEmpty {
                        emptyState(report: report)
                    } else {
                        heroVibeCard(report: report)
                        moodTimelineCard(report: report)
                        if !report.awards.isEmpty {
                            awardsSection(awards: report.awards)
                        }
                        if !report.speakers.isEmpty {
                            leaderboardCard(report: report)
                        }
                    }
                } else if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Crunching your voice vibes…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 26)
        }
        .onAppear { reloadReport() }
        .onChange(of: store.historyRevision) { _, _ in reloadReport() }
        .onChange(of: store.meetingsRevision) { _, _ in reloadReport() }
        .onChange(of: store.vibeScanInProgress) { _, scanning in
            if !scanning { reloadReport() }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Voice Vibes")
                    .font(.system(size: 18, weight: .semibold))
                Text("Mood & chill insights across your dictations and meetings — 100% local on your Mac.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if store.vibeScanInProgress {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(store.vibeScanStatus ?? "Scanning…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Surface.control(scheme)))
            } else if let report, report.untaggedMeetingCount > 0 {
                Button {
                    store.scanUntaggedMeetingsForMood()
                } label: {
                    Label(
                        "Scan \(report.untaggedMeetingCount) meeting\(report.untaggedMeetingCount == 1 ? "" : "s")",
                        systemImage: "waveform.badge.magnifyingglass"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(MatteButtonStyle())
            }
            if let report, report.totalYourSamples > 0 {
                Button {
                    copyShareCard(report: report)
                } label: {
                    Label(copiedCard ? "Copied Card" : "Share Card", systemImage: copiedCard ? "checkmark" : "square.and.arrow.up")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(MatteButtonStyle())
            }
        }
    }

    private func emptyState(report: VibeAnalytics.Report) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Palette.accent)
            Text("Start building your Voice Vibe")
                .font(.system(size: 15, weight: .semibold))
            Text(
                MeetingEmotionAnalyzer.isModelCached
                    ? "Every new dictation (on any model) and meeting turn is now tagged with SenseVoice locally. You can also scan your past meetings right now."
                    : "SenseVoice is downloading in the background. Once ready, every dictation and meeting turn will populate your chill score and meeting leaderboard."
            )
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 440)

            if report.untaggedMeetingCount > 0 && MeetingEmotionAnalyzer.isModelCached && !store.vibeScanInProgress {
                Button {
                    store.scanUntaggedMeetingsForMood()
                } label: {
                    Label("Scan \(report.untaggedMeetingCount) past meetings now", systemImage: "sparkles")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.accent)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .background(cardBackground)
    }

    private func heroVibeCard(report: VibeAnalytics.Report) -> some View {
        let arch = report.archetype
        return HStack(spacing: 18) {
            // Chill score gauge
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(scheme == .dark ? 0.1 : 0.08), lineWidth: 8)
                Circle()
                    .trim(from: 0, to: CGFloat(report.yourChillScore) / 100.0)
                    .stroke(
                        AngularGradient(
                            colors: [moodColor(.neutral), moodColor(.happy), Palette.accent],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 8, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 1) {
                    Text("\(report.yourChillScore)%")
                        .font(.system(size: 22, weight: .bold).monospacedDigit())
                    Text("CHILL")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(1.1)
                }
            }
            .frame(width: 88, height: 88)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(arch.title)
                        .font(.system(size: 16, weight: .semibold))
                    Text("\(report.totalYourSamples) moments")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }

                if let comp = report.chillComparison {
                    Text(comp.headline)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.accent)
                    Text(comp.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    Text(arch.tagline)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }

                // Solo dictations vs. meetings comparison pills
                HStack(spacing: 12) {
                    statChip(
                        label: "Dictations",
                        value: report.yourDictations.total > 0 ? "\(report.yourDictations.chillScore)% chill · \(report.yourDictations.total)" : "Waiting for takes",
                        symbol: "mic.fill"
                    )
                    statChip(
                        label: "Meetings",
                        value: report.yourMeetings.total > 0 ? "\(report.yourMeetings.chillScore)% chill · \(report.yourMeetings.total) turns" : "No tagged turns yet",
                        symbol: "person.2.wave.2.fill"
                    )
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(cardBackground)
    }

    private func statChip(label: String, value: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                Text(value)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.05 : 0.04))
        )
    }

    private func moodTimelineCard(report: VibeAnalytics.Report) -> some View {
        let maxDayTotal = max(1, report.timeline.map(\.total).max() ?? 1)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("14-Day Mood Graph")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                HStack(spacing: 10) {
                    ForEach(Self.moodOrder, id: \.self) { mood in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(moodColor(mood))
                                .frame(width: 6, height: 6)
                            Text("\(mood.label) \(Int((report.yourOverall.fraction(for: mood) * 100).rounded()))%")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // Proportional overall mood bar
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(Self.moodOrder, id: \.self) { mood in
                        let frac = report.yourOverall.fraction(for: mood)
                        if frac > 0.005 {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(moodColor(mood))
                                .frame(width: max(4, geo.size.width * CGFloat(frac) - 2))
                                .help("\(mood.label): \(report.yourOverall.count(for: mood)) moments (\(Int((frac * 100).rounded()))%)")
                        }
                    }
                }
            }
            .frame(height: 10)

            // 14-day stacked mood column chart
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(report.timeline) { day in
                    VStack(spacing: 5) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(scheme == .dark ? 0.05 : 0.04))
                                .frame(height: 86)

                            if day.total > 0 {
                                let barHeight = max(8, CGFloat(day.total) / CGFloat(maxDayTotal) * 86.0)
                                VStack(spacing: 1) {
                                    ForEach(Self.moodOrder.reversed(), id: \.self) { mood in
                                        let c = day.distribution.count(for: mood)
                                        if c > 0 {
                                            Rectangle()
                                                .fill(moodColor(mood))
                                                .frame(height: max(2, barHeight * CGFloat(c) / CGFloat(day.total)))
                                        }
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .help("\(day.shortLabel): \(day.chillScore)% chill (\(day.total) moments)")
                            }
                        }
                        Text(day.shortLabel.split(separator: " ").last.map(String.init) ?? "")
                            .font(.system(size: 9.5).monospacedDigit())
                            .foregroundStyle(day.total > 0 ? .secondary : .tertiary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private func awardsSection(awards: [VibeAnalytics.Award]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Meeting Superlatives")
                .font(.system(size: 13.5, weight: .semibold))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(awards) { award in
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(moodColor(award.mood).opacity(scheme == .dark ? 0.22 : 0.14))
                                .frame(width: 34, height: 34)
                            Image(systemName: award.symbol)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(moodColor(award.mood))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(award.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 2)
                                Text(award.metricLabel)
                                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(moodColor(award.mood))
                            }
                            Text(award.winnerName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                            Text(award.subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .padding(11)
                    .background(cardBackground)
                }
            }
        }
    }

    private func leaderboardCard(report: VibeAnalytics.Report) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Meeting Vibe Leaderboard")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Text("Ranked by Chill Score · \(report.taggedMeetingCount) meeting\(report.taggedMeetingCount == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            VStack(spacing: 6) {
                ForEach(Array(report.speakers.enumerated()), id: \.element.id) { idx, sp in
                    HStack(spacing: 10) {
                        Text("#\(idx + 1)")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(idx == 0 ? Palette.accent : .secondary)
                            .frame(width: 24, alignment: .leading)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(sp.displayName)
                                    .font(.system(size: 12.5, weight: sp.isYou ? .semibold : .medium))
                                if sp.isYou {
                                    Text("YOU")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Palette.accent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Palette.accent.opacity(0.16)))
                                }
                                Text(sp.dominantMood.label)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(moodColor(sp.dominantMood))
                            }
                            Text(
                                sp.isYou && sp.dictationCount > 0
                                    ? "\(sp.dictationCount) dictations · \(sp.turnCount) meeting turns"
                                    : "\(sp.turnCount) turns across \(sp.meetingCount) meeting\(sp.meetingCount == 1 ? "" : "s")"
                            )
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                        }
                        .frame(width: 190, alignment: .leading)

                        // Mini mood bar
                        GeometryReader { geo in
                            HStack(spacing: 1.5) {
                                ForEach(Self.moodOrder, id: \.self) { mood in
                                    let f = sp.distribution.fraction(for: mood)
                                    if f > 0.01 {
                                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                                            .fill(moodColor(mood))
                                            .frame(width: max(3, geo.size.width * CGFloat(f) - 1.5))
                                    }
                                }
                            }
                        }
                        .frame(height: 8)

                        Text("\(sp.chillScore)%")
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .frame(width: 40, alignment: .trailing)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                sp.isYou
                                    ? Palette.accent.opacity(scheme == .dark ? 0.12 : 0.08)
                                    : Color.primary.opacity(scheme == .dark ? 0.035 : 0.025)
                            )
                    )
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return shape
            .fill(Surface.card(scheme))
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private func reloadReport() {
        loading = true
        Task.detached(priority: .userInitiated) {
            let entries = History.entries(limit: 1000)
            let summaries = MeetingStore.listSessions()
            let docs: [MeetingTranscriptDocument] = summaries.compactMap { summary in
                MeetingStore.loadTranscript(in: MeetingStore.sessionDirectory(id: summary.id))
            }
            let built = VibeAnalytics.buildReport(history: entries, meetings: docs)
            await MainActor.run {
                self.report = built
                self.loading = false
            }
        }
    }

    @MainActor
    private func copyShareCard(report: VibeAnalytics.Report) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(report.shareText, forType: .string)

        let cardView = VibeShareCardSnapshot(report: report)
        let renderer = ImageRenderer(content: cardView)
        renderer.scale = 2.0
        if let nsImage = renderer.nsImage, let tiff = nsImage.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:])
        {
            pb.setData(png, forType: .png)
        }
        copiedCard = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            copiedCard = false
        }
    }
}

private struct VibeShareCardSnapshot: View {
    let report: VibeAnalytics.Report

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Yap · Voice Vibe Check")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Text("100% Local · Mac")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(report.yourChillScore)%")
                    .font(.system(size: 46, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.archetype.title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.25))
                    if let comp = report.chillComparison {
                        Text(comp.headline)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            if !report.awards.isEmpty {
                HStack(spacing: 10) {
                    ForEach(report.awards.prefix(3)) { award in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(award.title.uppercased())
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.55))
                            Text(award.winnerName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            Text(award.metricLabel)
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.08)))
                    }
                }
            }
            Text("yap.raj.how")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
        }
        .padding(22)
        .frame(width: 480)
        .background(
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.12, blue: 0.15), Color(red: 0.07, green: 0.08, blue: 0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
