import SwiftUI
import YapCore

/// Quick Catch-Up: the last 5, 10 or 15 minutes in a few lines.
///
///   Header    the clock badge, what stretch it covers, and the 5m · 10m · 15m switch
///   Bullets   each with its orange dot, and a tag where it is a decision, a thing to do
///             or a question
///   Footer    where the summary came from, and the turns it was made of
///   Actions   Copy, Read Aloud, Share
struct QuickCatchUpSheetView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var copied = false
    @State private var showsTranscript = false

    var body: some View {
        let summary = model.catchUpSummary
        VStack(spacing: 0) {
            header(summary)
            YapHairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    content(summary)
                }
                .padding(.horizontal, YapEditorialPalette.margin)
                .padding(.top, 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !summary.isPrivacyLocked, !summary.isEmpty {
                YapHairline()
                actions(summary)
            }
        }
        .yapEditorialCanvas()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("catchup_sheet")
    }

    // MARK: - Header

    private func header(_ summary: YapCatchUpSummary) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(YapEditorialPalette.accent.opacity(scheme == .dark ? 0.20 : 0.14))
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(YapEditorialPalette.accent)
            }
            .frame(width: 34, height: 34)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text("Catch-Up")
                    .font(.yap(17, .semibold, relativeTo: .headline, limit: 1.25))
                    .accessibilityAddTraits(.isHeader)
                Text(summary.timeSpanDescription)
                    .font(.yap(12, relativeTo: .caption1, limit: 1.25).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 4)

            windowSwitcher

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(YapEditorialPalette.control, in: Circle())
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("catchup_close")
        }
        .padding(.leading, YapEditorialPalette.margin)
        .padding(.trailing, 10)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    /// "5m 10m 15m": switching redraws the summary in place.
    private var windowSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(YapCatchUpWindow.allCases) { window in
                let selected = model.selectedCatchUpWindow == window
                Button {
                    guard !selected else { return }
                    copied = false
                    YapHaptics.light()
                    model.setCatchUpWindow(window)
                } label: {
                    Text(window.shortLabel)
                        .font(.yap(13, selected ? .semibold : .medium, mono: true, relativeTo: .footnote, limit: 1.2))
                        .foregroundStyle(selected ? YapEditorialPalette.ink : Color.secondary)
                        .frame(minWidth: 38, minHeight: 30)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(YapEditorialPalette.card)
                                    .shadow(color: .black.opacity(0.1), radius: 1, y: 0.5)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(window.displayTitle)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityIdentifier("ambient_catchup_window")
    }

    // MARK: - Body

    @ViewBuilder
    private func content(_ summary: YapCatchUpSummary) -> some View {
        if summary.isPrivacyLocked {
            Label("Privacy Lock is on. Turn it off to see the summary.", systemImage: "lock.fill")
                .font(.yap(15, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("catchup_locked")
        } else if summary.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Nothing to Catch Up On")
                    .font(.yap(16, .semibold, relativeTo: .headline))
                Text("Nothing was said in the last \(summary.window.displayTitle).")
                    .font(.yap(15, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("catchup_empty")
        } else {
            Text(summary.headline)
                .font(.yap(17, .semibold, relativeTo: .headline))
                .tracking(-0.2)
                .foregroundStyle(YapEditorialPalette.ink)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(summary.bullets.enumerated()), id: \.offset) { _, bullet in
                    bulletRow(bullet)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("catchup_bullets")

            provenance(summary)

            let recent = recentTurns(summary)
            if !recent.isEmpty {
                transcriptDrawer(recent)
            }
        }
    }

    private func bulletRow(_ bullet: String) -> some View {
        let parsed = YapWidgetBulletTag.parse(bullet)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(YapEditorialPalette.accent)
                .frame(width: 5, height: 5)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 4 }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let tag = parsed.tag {
                    YapEditorialTag(title: tag.label, systemImage: tag.symbolName)
                }
                Text(parsed.body)
                    .font(.yap(16, relativeTo: .body))
                    .lineSpacing(2)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Where the summary came from: rewritten by the on-device model, picked out of what
    /// was said, or sent by a paired Mac.
    private func provenance(_ summary: YapCatchUpSummary) -> some View {
        let fromModel = summary.engineDescription.localizedCaseInsensitiveContains("Foundation Models")
        let fromMac = summary.engineDescription.hasPrefix("From ")
        let title = fromMac ? summary.engineDescription : (fromModel ? "On-device AI" : "Key highlights")
        var parts = [title]
        if summary.turnCount > 0 { parts.append(VibeFormat.count(summary.turnCount, "turn")) }
        if let names = YapEditorialFormat.namedSpeakers(summary.speakers) { parts.append(names) }
        return HStack(spacing: 6) {
            Image(systemName: fromMac ? "desktopcomputer" : (fromModel ? "sparkles" : "text.quote"))
                .imageScale(.small)
            Text(parts.joined(separator: " · "))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .font(.yap(12, relativeTo: .caption1))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("catchup_provenance")
    }

    /// The turns the summary was made of. Only this iPhone's own: a paired Mac's summary
    /// comes without the turns behind it.
    private func recentTurns(_ summary: YapCatchUpSummary) -> [YapTranscriptTurn] {
        guard model.catchUpSource == .thisDevice else { return [] }
        let from = summary.generatedAt.addingTimeInterval(-summary.window.seconds)
        return model.turns.withoutOneRoomDuplicates(from: from, through: summary.generatedAt)
    }

    private func transcriptDrawer(_ turns: [YapTranscriptTurn]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { showsTranscript.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                        .rotationEffect(.degrees(showsTranscript ? 90 : 0))
                    Text("Recent transcript (\(turns.count))")
                        .font(.yap(13, .medium, relativeTo: .footnote))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(showsTranscript ? "Hides the turns" : "Shows the turns")
            .accessibilityIdentifier("catchup_transcript_toggle")

            if showsTranscript {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(turns) { turn in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(turn.timestamp.formatted(date: .omitted, time: .shortened))
                                .foregroundStyle(.tertiary)
                                .fixedSize()
                            (Text(turn.speaker + "  ").fontWeight(.semibold) + Text(turn.text))
                                .foregroundStyle(YapEditorialPalette.ink.opacity(0.86))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .transition(.opacity)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("catchup_transcript")
            }
        }
        .overlay(alignment: .top) { YapHairline(faint: true) }
    }

    // MARK: - Actions

    private func actions(_ summary: YapCatchUpSummary) -> some View {
        HStack(spacing: 8) {
            Button {
                model.copyToClipboard(summary.shareableText)
                YapHaptics.light()
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.8))
                    copied = false
                }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .accessibilityIdentifier("catchup_copy")

            CatchUpReadAloudButton(speech: model.speechService)

            ShareLink(item: summary.shareableText) {
                Label("Share", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .accessibilityIdentifier("catchup_share")
        }
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.vertical, 10)
        .animation(.snappy(duration: 0.18), value: copied)
    }
}

/// "Read Aloud", and "Stop" while it is reading. It follows the speech service itself, so
/// it changes back when the reading ends without anyone touching it.
private struct CatchUpReadAloudButton: View {
    @ObservedObject var speech: YapSpeechService
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Button {
            model.toggleReadAloudCatchUp()
        } label: {
            Label(
                speech.isSpeakingCatchUp ? "Stop" : "Read Aloud",
                systemImage: speech.isSpeakingCatchUp ? "stop.fill" : "speaker.wave.2"
            )
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(YapMatteButtonStyle(height: 44))
        .accessibilityLabel(speech.isSpeakingCatchUp ? "Stop Reading" : "Read Aloud")
        .accessibilityIdentifier("catchup_read_aloud")
    }
}
