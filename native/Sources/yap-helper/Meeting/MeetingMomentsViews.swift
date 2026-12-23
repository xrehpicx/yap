import SwiftUI

/// Compact list of a meeting's timestamped moments for the review Notes pane. Clicking `[14:22]`
/// asks the transcript to seek, scroll and highlight that moment (`AppStore.meetingMomentJump`).
struct MeetingMomentsList: View {
    @ObservedObject var store: AppStore
    let meetingId: String
    let moments: [MeetingMoment]
    @Environment(\.colorScheme) private var scheme
    @State private var expandedIds: Set<String> = []
    @State private var hoveredClockId: String?
    @State private var hoveredId: String?

    private var session: MeetingSessionRecord? { store.meetingSessions.first { $0.id == meetingId } }

    /// What the grip drags out: the note, and the sound around it where that was kept.
    private func clip(_ moment: MeetingMoment) -> TranscriptClip? {
        guard let session, !session.isEncrypted, !moment.isLiveDraft, store.activeMeetingId != meetingId else { return nil }
        let directory = MeetingStore.sessionDirectory(id: meetingId)
        let hasAudio = ["audio.m4a", "audio.wav"].contains {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        return TranscriptClip(moment: moment, session: directory, isAmbient: session.isAmbient, hasAudio: hasAudio)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(moments) { moment in
                row(moment)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func row(_ moment: MeetingMoment) -> some View {
        let expanded = expandedIds.contains(moment.id)
        let quote = MeetingStore.oneLine(moment.sourceQuote ?? "")
        let hasContext = !quote.isEmpty && quote != moment.displayNote
        let clockHovered = hoveredClockId == moment.id
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Button {
                store.meetingMomentJump = MeetingMomentJump(
                    meetingId: meetingId, timestampSeconds: moment.timestampSeconds, segmentId: moment.segmentId)
            } label: {
                Text(moment.clockLabel)
                    .onOneLine()
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(clockHovered ? Palette.accent : Palette.ink(scheme).opacity(0.78))
                    .padding(.horizontal, 5.5)
                    .frame(height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(clockHovered ? Palette.accent.opacity(scheme == .dark ? 0.20 : 0.12) : Surface.control(scheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(clockHovered ? Palette.accent.opacity(0.5) : Surface.hairline(scheme), lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveredClockId = $0 ? moment.id : (hoveredClockId == moment.id ? nil : hoveredClockId) }
            .help("Play from \(moment.clockLabel) and show it in the transcript")
            .accessibilityLabel("Jump to \(moment.clockLabel)")

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if moment.isBookmarkOnly {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Palette.accent.opacity(0.85))
                            .accessibilityHidden(true)
                    }
                    Text(moment.displayNote)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if moment.isLiveDraft || (!moment.speakerNames.isEmpty && !expanded) {
                    Text(metaLine(moment))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if expanded && hasContext {
                    Text(quote)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.leading, 7)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Surface.hairline(scheme)).frame(width: 1.5)
                        }
                }
            }
            Spacer(minLength: 0)
            if hasContext {
                Button {
                    if expanded { expandedIds.remove(moment.id) } else { expandedIds.insert(moment.id) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(expanded ? "Hide what was said" : "Show what was said around \(moment.clockLabel)")
                .accessibilityLabel(expanded ? "Hide context" : "Show context")
            }
            // Always there, and only seen under the pointer: a drag ends with the view it began in.
            if let clip = clip(moment) {
                TranscriptDragHandle(clip: clip).opacity(hoveredId == moment.id ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .onHover { hoveredId = $0 ? moment.id : (hoveredId == moment.id ? nil : hoveredId) }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .animation(.easeOut(duration: 0.16), value: expanded)
    }

    private func metaLine(_ moment: MeetingMoment) -> String {
        var parts: [String] = []
        if moment.isLiveDraft { parts.append("live draft") }
        if !moment.speakerNames.isEmpty { parts.append(moment.speakerNames.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }
}
