import SwiftUI
import YapCore
import YapMesh

// What the chat with Lyla has that no other has: she is always at the top, and under what she says is where it
// comes from. The bubbles, the field and the microphone are those of every chat.

/// Lyla in the list, above everybody. A row like the others.
struct YapChatLylaRow: View {
    @ObservedObject var lyla: YapLylaChat
    @ObservedObject var chats: YapChatsModel
    let isSelected: Bool
    let open: () -> Void
    @State private var isClearing = false

    var body: some View {
        Button(action: open) {
            YapChatRowView(
                chat: lyla.conversation, contact: nil, isNearby: false, isSelected: isSelected, invitation: "Ask about anything you heard",
                chats: chats)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat_lyla_row")
        .contextMenu {
            if !lyla.turns.isEmpty { Button("Clear Chat…", systemImage: "trash", role: .destructive) { isClearing = true } }
        }
        .modifier(YapChatLylaClearing(lyla: lyla, isAsking: $isClearing))
    }
}

struct YapChatLylaClearing: ViewModifier {
    let lyla: YapLylaChat
    @Binding var isAsking: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Clear the chat with Lyla?", isPresented: $isAsking, titleVisibility: .visible) {
            Button("Clear Chat", role: .destructive) { lyla.clear() }
        } message: { Text("What you asked and what she said is deleted. What she found stays where it is.") }
    }
}

/// Before anything was asked.
struct YapChatLylaStart: View {
    let lyla: YapLylaChat

    private static let asks = ["What happened today?", "What did I promise this week?", "Summarize yesterday"]

    var body: some View {
        VStack(spacing: 10) {
            YapChatAvatar(card: YapLyla.card, size: 72)
            Text("Lyla").font(.yap(20, .bold, relativeTo: .title3, limit: 2.4))
            Text("Ask about anything Yap heard, or that you wrote down or took a photo of. Every answer shows where it’s from.")
                .font(.yap(15, relativeTo: .subheadline, limit: 2.6)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 4) {
                ForEach(Self.asks, id: \.self) { text in
                    Button(text) { lyla.ask(text) }
                        .font(.yap(15, .medium, relativeTo: .subheadline, limit: 2.2))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(YapEditorialPalette.card, in: Capsule())
                        .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                }
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 20).padding(.vertical, 40)
        .frame(maxWidth: .infinity)
    }
}

/// Under something Lyla says: the lines it is from, each a tap away, those of one conversation together. And the
/// two buttons when a Mac waits for a yes.
struct YapChatLylaSources: View {
    let turn: YapLylaTurn
    let lyla: YapLylaChat
    let maxWidth: CGFloat
    /// It is not there any more.
    let onGone: () -> Void
    @EnvironmentObject private var model: YapAppModel

    private var groups: [[YapLylaSource]] {
        turn.sources.reduce(into: []) { groups, source in
            if let last = groups.last?.last, let session = source.session, last.session == session {
                groups[groups.count - 1].append(source)
            } else { groups.append([source]) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(groups, id: \.first?.id) { group in
                VStack(spacing: 0) {
                    ForEach(group) { source in
                        if source != group.first { YapHairline().padding(.leading, 46) }
                        card(source, isFirst: source == group.first)
                    }
                }
                .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            if turn.asks {
                HStack(spacing: 10) {
                    Button("Do It") { lyla.confirm(true) }.buttonStyle(YapMatteButtonStyle(height: 44)).accessibilityIdentifier("lyla_confirm")
                    Button("Don’t") { lyla.confirm(false) }.buttonStyle(YapQuietActionStyle()).frame(minWidth: 44, minHeight: 44)
                }
            }
            if let by = turn.by {
                Text(turn.sources.isEmpty ? by : "Written on \(by)").font(.yap(12, relativeTo: .caption1, limit: 2)).foregroundStyle(.secondary)
                    .padding(.leading, 12)
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, turn.sources.isEmpty && !turn.asks && turn.by == nil ? 0 : 6)
    }

    private func card(_ source: YapLylaSource, isFirst: Bool) -> some View {
        Button {
            YapHaptics.light()
            if !model.open(source) { onGone() }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                mark(source).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.yap(14, relativeTo: .subheadline, limit: 2.8)).foregroundStyle(YapEditorialPalette.ink)
                        .lineLimit(3).multilineTextAlignment(.leading)
                    Text(meta(source, isFirst: isFirst))
                        .font(.yap(12, relativeTo: .caption1, limit: 2.2).monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(plays(source) ? "Plays it" : "Shows it where it’s from")
        .accessibilityIdentifier("lyla_source")
    }

    @ViewBuilder private func mark(_ source: YapLylaSource) -> some View {
        if source.kind == .visual, let photo = YapVisualCaptureService.shared.moments.first(where: { $0.id.uuidString == source.item }) {
            YapVisualThumbnail(moment: photo, side: 26, cornerRadius: 6, showsDuration: false)
        } else if plays(source) {
            Image(systemName: "play.circle.fill").font(.system(size: 22)).foregroundStyle(YapEditorialPalette.accent)
        } else {
            Image(systemName: source.kind == .note ? "note.text" : source.kind == .meeting ? "person.2.wave.2" : source.kind == .visual ? "photo" : "waveform")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
        }
    }

    /// The meeting's audio is on this iPhone. Ambient Listening keeps none.
    private func plays(_ source: YapLylaSource) -> Bool {
        source.kind == .meeting && UUID(uuidString: source.item) != nil
            && source.session.flatMap(YapMeetingLibrary.sessionID(fromLocalID:)).map { YapMeetingAudioRecorder.stored(for: $0) != nil } == true
    }

    /// "Yesterday, 3:40 PM · Pooja · Launch Review". What the line above says already is not said again.
    private func meta(_ source: YapLylaSource, isFirst: Bool) -> String {
        let day = YapMeetingLibrary.dayLabel(YapVibesDates.dayKey(for: source.at, calendar: .current))
        let time = source.at.formatted(date: .omitted, time: .shortened)
        let kind = source.kind == .note ? "Note" : source.kind == .visual ? "Photo" : ""
        return [isFirst ? "\(day), \(time)" : time, kind, source.speaker, isFirst && source.kind != .note ? source.title : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Under a search field: the same words, asked of Lyla.
struct YapAskLylaRow: View {
    let question: String
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Button { model.askLyla(question) } label: {
            HStack(spacing: 10) {
                YapChatAvatar(card: YapLyla.card, size: 26)
                Text("Ask Lyla “\(question)”").lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
            }
            .font(.yap(14, .medium, relativeTo: .subheadline))
            .foregroundStyle(YapEditorialPalette.ink)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens your chat with Lyla")
        .accessibilityIdentifier("ask_lyla_row")
    }
}
