import SwiftUI
import YapCore

/// Quick Catch-Up: the last 5, 10 or 15 minutes, and who said what in them.
///
///   Header    the clock badge, what stretch it covers, and the 5m · 10m · 15m switch
///   Card      For You first, then what just happened, decisions, open threads and who said
///             what. A line opens the words it is about
///   Footer    who wrote it and what it does not cover, and the turns it was made of
///   Actions   Copy, Read Aloud, Share
struct QuickCatchUpSheetView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var copied = false
    @State private var showsTranscript = false
    @State private var showsEngineReason = false
    /// The line whose words are open.
    @State private var openedItem: String?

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
            if let digest = summary.digest, !digest.card.isEmpty {
                card(digest)
                photos(summary.photoBullets ?? [])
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
            }

            provenance(summary)

            let recent = recentTurns(summary)
            if !recent.isEmpty {
                transcriptDrawer(recent)
            }
        }
    }

    // MARK: - Card

    @ViewBuilder
    private func card(_ digest: YapCatchUpDigest) -> some View {
        let tints = YapSpeakerPalette.tints(for: digest.speakers.map(\.speaker.name))
        let sections = digest.card.sections
        VStack(alignment: .leading, spacing: 18) {
            if digest.card.isThin {
                Text("Not much was said in the last \(digest.windowMinutes) min.")
                    .font(.yap(15, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
            }
            // What is asked of the reader comes before everything else.
            ForEach(sections.filter { $0.section == .forYou }, id: \.section) { entry in
                section(entry.section, entry.items, digest, tints)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        YapEditorialPalette.accent.opacity(scheme == .dark ? 0.16 : 0.09),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
            }
            if !digest.card.gist.isEmpty {
                Text(digest.card.gist)
                    .font(.yap(17, .semibold, relativeTo: .headline))
                    .tracking(-0.2)
                    .lineSpacing(2)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("catchup_gist")
            }
            ForEach(sections.filter { $0.section != .forYou }, id: \.section) { entry in
                section(entry.section, entry.items, digest, tints)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("catchup_bullets")
    }

    private func section(
        _ kind: YapCatchUpCard.Section, _ items: [YapCatchUpItem], _ digest: YapCatchUpDigest, _ tints: [String: YapSpeakerTint]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !digest.card.isThin {
                Label(kind.title, systemImage: kind.symbolName)
                    .font(.yap(12, .semibold, relativeTo: .caption1))
                    .foregroundStyle(kind == .forYou ? YapEditorialPalette.accent : Color.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(items) { itemRow($0, digest, tints) }
        }
    }

    private func itemRow(_ item: YapCatchUpItem, _ digest: YapCatchUpDigest, _ tints: [String: YapSpeakerTint]) -> some View {
        let isOpen = openedItem == item.id
        let nameColor = item.speaker.kind == .unidentified
            ? Color.secondary
            : YapSpeakerPalette.tint(for: item.speaker.name, in: tints).textColor(scheme)
        return Button {
            guard !item.isVerbatim else { return }
            withAnimation(.snappy(duration: 0.2)) { openedItem = isOpen ? nil : item.id }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    (Text(item.speaker.displayName).fontWeight(.semibold).foregroundColor(nameColor)
                        + Text(item.continuesName ? " \(item.text)" : "  \(item.text)").foregroundColor(YapEditorialPalette.ink))
                        .font(.yap(16, relativeTo: .body))
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text(item.agoLabel(now: Date(timeIntervalSince1970: digest.generatedAt)))
                        .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.2))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if isOpen {
                    Text("“\(item.quote)”")
                        .font(.yap(14, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(item.isVerbatim ? "" : (isOpen ? "Hides what was said" : "Shows what was said"))
    }

    @ViewBuilder
    private func photos(_ bullets: [String]) -> some View {
        if !bullets.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(bullets.enumerated()), id: \.offset) { _, bullet in bulletRow(bullet) }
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

    /// Who wrote the summary, or that it is still being written, and what it does not cover.
    private func provenance(_ summary: YapCatchUpSummary) -> some View {
        let fromMac = summary.engineDescription.hasPrefix("From ")
        let digest = summary.digest
        let reason = digest?.engineExplanation
        var parts = [digest?.engineLabel(on: fromMac ? "your Mac" : "this iPhone") ?? (fromMac ? summary.engineDescription : "Key highlights")]
        if fromMac, digest != nil { parts.append(summary.engineDescription) }
        if summary.turnCount > 0 { parts.append(VibeFormat.count(summary.turnCount, "turn")) }
        if summary.speakerCount > 1 { parts.append(VibeFormat.count(summary.speakerCount, "speaker")) }
        return VStack(alignment: .leading, spacing: 6) {
            if model.isImprovingCatchUp {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(fromMac ? "Your Mac is writing a summary…" : "Writing a summary…")
                }
                .accessibilityIdentifier("catchup_improving")
            } else {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { showsEngineReason.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: engineSymbol(digest, fromMac: fromMac))
                            .imageScale(.small)
                        Text(parts.joined(separator: " · "))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if reason != nil { Image(systemName: "info.circle").imageScale(.small) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(reason != nil)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("catchup_provenance")
                if showsEngineReason, let reason {
                    Text(reason).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(digest?.coverageLines ?? [], id: \.self) { line in
                Text(line).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.yap(12, relativeTo: .caption1))
        .foregroundStyle(.secondary)
    }

    /// The symbol for Apple Intelligence came with iOS 18.1.
    private func engineSymbol(_ digest: YapCatchUpDigest?, fromMac: Bool) -> String {
        guard let name = digest?.engineSymbolName else { return fromMac ? "desktopcomputer" : "text.quote" }
        return UIImage(systemName: name) == nil ? "sparkles" : name
    }

    /// The turns the summary was made of: this iPhone's own, or those a paired Mac sent with its
    /// summary. A Mac from before that sends none.
    private func recentTurns(_ summary: YapCatchUpSummary) -> [YapCatchUpDigest.SourceTurn] {
        guard model.catchUpSource == .thisDevice else { return summary.digest?.turns ?? [] }
        let from = summary.generatedAt.addingTimeInterval(-summary.window.seconds)
        return model.turns.withoutOneRoomDuplicates(from: from, through: summary.generatedAt).map {
            YapCatchUpDigest.SourceTurn(
                id: $0.id.uuidString, speaker: .resolving(label: $0.speaker), text: $0.text, at: $0.timestamp.timeIntervalSince1970
            )
        }
    }

    private func transcriptDrawer(_ turns: [YapCatchUpDigest.SourceTurn]) -> some View {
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
                            Text(turn.date.formatted(date: .omitted, time: .shortened))
                                .foregroundStyle(.tertiary)
                                .fixedSize()
                            (Text(turn.speaker.displayName + "  ").fontWeight(.semibold) + Text(turn.text))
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
