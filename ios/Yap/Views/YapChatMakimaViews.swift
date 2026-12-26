import SwiftUI
import YapCore
import YapMesh

// What the chat with Makima has that no other has: she is always at the top, and under what she says is where it
// comes from. The bubbles, the field and the microphone are those of every chat.

/// Makima in the list, above everybody. A row like the others.
struct YapChatMakimaRow: View {
    @ObservedObject var makima: YapMakimaChat
    @ObservedObject var chats: YapChatsModel
    let isSelected: Bool
    let open: () -> Void
    @State private var isClearing = false

    var body: some View {
        Button(action: open) {
            YapChatRowView(
                chat: makima.conversation, contact: nil, isNearby: false, isSelected: isSelected, invitation: "Ask about anything you heard",
                chats: chats)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat_makima_row")
        .contextMenu {
            if !makima.turns.isEmpty { Button("Clear Chat History…", systemImage: "trash", role: .destructive) { isClearing = true } }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !makima.turns.isEmpty {
                Button(role: .destructive) { isClearing = true } label: {
                    Label("Clear", systemImage: "trash")
                }
                .tint(.red)
            }
        }
        .modifier(YapChatMakimaClearing(makima: makima, isAsking: $isClearing))
    }
}

struct YapChatMakimaClearing: ViewModifier {
    let makima: YapMakimaChat
    @Binding var isAsking: Bool

    func body(content: Content) -> some View {
        content.alert("Clear Makima Chat History?", isPresented: $isAsking) {
            Button("Clear Chat", role: .destructive) { makima.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("What you asked and what Makima replied will be deleted. Your recordings, notes, and photos stay where they are.")
        }
    }
}

/// Above her chat, under her picture: her name, and where her answers are written. Pressed, it says who else could.
struct YapChatMakimaTitle: View {
    @ObservedObject var makima: YapMakimaChat
    let name: String
    let service: YapMakimaService
    @Binding var isClearing: Bool
    @AppStorage(YapMakimaPriority.key) private var priority = YapMakimaPriority.standard

    var body: some View {
        Menu {
            // A line of its own: a section around an inline picker does not show its name.
            Text("Who Answers")
            YapMakimaPriorityPicker(makima: makima).pickerStyle(.inline)
            Divider()
            Button("Clear Chat History…", systemImage: "trash", role: .destructive) { isClearing = true }
                .disabled(makima.turns.isEmpty)
        } label: { YapChatTitle(name: name, line: line, sign: "chevron.down") { EmptyView() } }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name), \(line)")
            .accessibilityHint("Shows who answers")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("chat_title")
    }

    /// While she answers, how far she is. Otherwise where the last answer was really written, and before there is one
    /// where the next will be. In one line, so that nothing under it moves.
    private var line: String { makima.stage?.words ?? (makima.place ?? service.next(priority))?.words ?? "On this iPhone" }
}

/// Who writes her answers, and who when that one cannot. The same choice above her chat, in its menu and in Settings.
struct YapMakimaPriorityPicker: View {
    let makima: YapMakimaChat
    @AppStorage(YapMakimaPriority.key) private var priority = YapMakimaPriority.standard

    var body: some View {
        Picker("Who Answers", selection: Binding(get: { priority.offered(mayUseCloud: YapMakimaAppleEngine.mayUseCloud) }, set: { choice in
            priority = choice
            makima.priorityChanged()
        })) {
            ForEach(YapMakimaPriority.offered(mayUseCloud: YapMakimaAppleEngine.mayUseCloud)) { Text($0.title).accessibilityLabel($0.spoken).tag($0) }
        }
    }
}

/// The `•••` of her chat: who answers, and Clear Chat.
struct YapChatMakimaMenu: View {
    @ObservedObject var makima: YapMakimaChat
    @Binding var isClearing: Bool
    @AppStorage(YapMakimaPriority.key) private var priority = YapMakimaPriority.standard

    var body: some View {
        Menu {
            // One row that says what is chosen, and opens the others.
            Menu { YapMakimaPriorityPicker(makima: makima).pickerStyle(.inline) } label: {
                Label("Who Answers", systemImage: "sparkles")
                Text(priority.offered(mayUseCloud: YapMakimaAppleEngine.mayUseCloud).title)
            }
            Button("Clear Chat History…", systemImage: "trash", role: .destructive) { isClearing = true }
                .disabled(makima.turns.isEmpty)
        } label: { Image(systemName: "ellipsis") }
            .accessibilityLabel("More")
            .accessibilityIdentifier("chat_makima_more")
    }
}

/// Before anything was asked: what she is, and questions there is something to answer from.
struct YapChatMakimaStart: View {
    let makima: YapMakimaChat
    let service: YapMakimaService
    /// Nil until what is here was looked at: nothing is offered that may lead nowhere.
    @State private var suggestions: YapMakimaSuggestions?

    var body: some View {
        VStack(spacing: 10) {
            YapChatAvatar(card: YapMakima.card, size: 72)
            Text("Makima").font(.yap(20, .bold, relativeTo: .title3, limit: 2.4))
            Text("Ask about anything Yap heard, or that you wrote down or took a photo of, and go on from there. Every answer shows where it’s from.")
                .font(.yap(15, relativeTo: .subheadline, limit: 2.6)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let note = suggestions?.note { quiet(note).accessibilityIdentifier("makima_nothing_yet") }
            if !service.hasWriter {
                quiet("To talk, Makima needs Apple Intelligence or your Mac. Until then she shows the lines that fit.")
                    .accessibilityIdentifier("makima_no_writer")
            }
            VStack(spacing: 4) {
                ForEach(suggestions?.asks ?? [], id: \.self) { text in
                    Button(text) { makima.ask(text) }
                        .font(.yap(15, .medium, relativeTo: .subheadline, limit: 2.2))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(YapEditorialPalette.card, in: Capsule())
                        .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("makima_suggestion")
                }
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 20).padding(.vertical, 40)
        .frame(maxWidth: .infinity)
        .task { suggestions = await service.suggestions() }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }
}

/// Under something Makima says: the lines it is from, each a tap away, those of one conversation together. Two of
/// them, and the rest for whoever asks. And the two buttons when a Mac waits for a yes.
///
/// It is what the turn it is given says: drawn again when that is another one, and not when she says something else.
struct YapChatMakimaSources: View, Equatable {
    let turn: YapMakimaTurn
    let makima: YapMakimaChat
    let maxWidth: CGFloat
    /// It is not here: deleted since, or on a Mac.
    let onGone: (YapMakimaSource) -> Void
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsAll = false

    static let shownAtFirst = 2

    static func == (a: YapChatMakimaSources, b: YapChatMakimaSources) -> Bool { a.turn == b.turn && a.maxWidth == b.maxWidth }

    private var hidden: Int { max(0, turn.sources.count - Self.shownAtFirst) }

    /// Of those that are shown, the ones of one conversation together.
    private var groups: [[YapMakimaSource]] {
        turn.sources.prefix(showsAll ? turn.sources.count : Self.shownAtFirst).reduce(into: []) { groups, source in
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
            if hidden > 0 {
                Button(showsAll ? "Show fewer" : "Show \(hidden) more") {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { showsAll.toggle() }
                }
                .buttonStyle(YapQuietActionStyle()).padding(.leading, 12).frame(minHeight: 44)
                .accessibilityIdentifier("makima_sources_more")
            }
            if turn.asks {
                HStack(spacing: 10) {
                    Button("Do It") { makima.confirm(true) }.buttonStyle(YapMatteButtonStyle(height: 44)).accessibilityIdentifier("makima_confirm")
                    Button("Don’t") { makima.confirm(false) }.buttonStyle(YapQuietActionStyle()).frame(minWidth: 44, minHeight: 44)
                }
            }
            if let line {
                Text(line).font(.yap(12, relativeTo: .caption1, limit: 2)).foregroundStyle(.secondary)
                    .padding(.leading, 12)
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, turn.sources.isEmpty && !turn.asks && line == nil ? 0 : 6)
    }

    /// Where it was written, and that it is not all of it.
    private var line: String? {
        let words = [turn.isStopped == true ? "Stopped" : nil, turn.place].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }

    private func card(_ source: YapMakimaSource, isFirst: Bool) -> some View {
        Button {
            YapHaptics.light()
            if !model.open(source) { onGone(source) }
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
        .accessibilityIdentifier("makima_source")
    }

    @ViewBuilder private func mark(_ source: YapMakimaSource) -> some View {
        if source.kind == .visual, let photo = YapVisualCaptureService.shared.moments.first(where: { $0.id.uuidString == source.item }) {
            YapVisualThumbnail(moment: photo, side: 26, cornerRadius: 6, showsDuration: false)
        } else if plays(source) {
            Image(systemName: "play.circle.fill").font(.system(size: 22)).foregroundStyle(YapEditorialPalette.accent)
        } else {
            Image(systemName: symbol(for: source.kind))
                .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
        }
    }

    private func symbol(for kind: YapMakimaSource.Kind) -> String {
        switch kind {
        case .note: return "note.text"
        case .meeting: return "person.2.wave.2"
        case .visual: return "photo"
        case .dictation: return "mic"
        case .person: return "person.crop.circle"
        case .chat: return "bubble.left.and.bubble.right"
        case .loop: return "checkmark.circle"
        case .ambient: return "waveform"
        }
    }

    /// The meeting's audio is on this iPhone. Ambient Listening keeps none.
    private func plays(_ source: YapMakimaSource) -> Bool {
        source.kind == .meeting && UUID(uuidString: source.item) != nil
            && source.session.flatMap(YapMeetingLibrary.sessionID(fromLocalID:)).map { YapMeetingAudioRecorder.stored(for: $0) != nil } == true
    }

    /// "Yesterday, 3:40 PM · Pooja · Launch Review". What the line above says already is not said again.
    private func meta(_ source: YapMakimaSource, isFirst: Bool) -> String {
        let day = YapMeetingLibrary.dayLabel(YapVibesDates.dayKey(for: source.at, calendar: .current))
        let time = source.at.formatted(date: .omitted, time: .shortened)
        let kind: String = switch source.kind {
        case .note: "Note"
        case .visual: "Photo"
        case .dictation: "Dictation"
        case .person: "Person"
        case .chat: "Chat"
        case .loop: "Open loop"
        case .ambient, .meeting: ""
        }
        return [isFirst ? "\(day), \(time)" : time, kind, source.speaker, isFirst && source.kind != .note ? source.title : "", source.mac ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Under a search field: the same words, asked of Makima.
struct YapAskMakimaRow: View {
    let question: String
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Button { model.askMakima(question) } label: {
            HStack(spacing: 10) {
                YapChatAvatar(card: YapMakima.card, size: 26)
                Text("Ask Makima “\(question)”").lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
            }
            .font(.yap(14, .medium, relativeTo: .subheadline))
            .foregroundStyle(YapEditorialPalette.ink)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens your chat with Makima")
        .accessibilityIdentifier("ask_makima_row")
    }
}
