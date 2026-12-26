import AppKit
import Foundation
import SwiftUI

// The chat with Makima on the Mac. What a question is about, what is looked at for it and what of an answer is
// believed is the same code as on the iPhone (`YapMeshMakima…`). Here is what this Mac has: its index, its
// language model, and the things she may do on it.

// MARK: - What she looks through

extension YapGlobalSearchIndex {
    private static let mostMakimaRows = 12_000

    /// Whatever may hold the answer: everything of the time that is asked about, or what has one of the words or
    /// names. The newest first. Nothing sealed, and nothing that is being forgotten.
    func sources(for question: YapMakimaQuestion) async -> [YapMakimaSource]? {
        var rule = "", values: [YapSearchDatabase.Value] = []
        var spans: [ClosedRange<Double>]?
        if let when = question.when {
            spans = [when.range.lowerBound.timeIntervalSince1970...when.range.upperBound.timeIntervalSince1970.nextDown]
        } else {
            let names = question.people.compactMap { YapMakimaText.words($0).first }
            // A name narrows it down more than words do, and all of theirs is wanted.
            let some = names.isEmpty ? question.terms.map { "\($0)*" } : names
            let words = some + (question.title.map { YapMakimaText.words($0) } ?? [])
            if words.isEmpty {
                guard question.isOpenJournalQuestion || question.wantsLatestMeeting else { return [] }
                // Open-ended journal question ("Catch me up", "Summarize my last meeting", "Any action items?"):
                // pull the recent journal window instead of returning empty.
            } else {
                let matchExpr = words.map { word in
                    let isStem = word.hasSuffix("*"), bare = (isStem ? String(word.dropLast()) : word).replacingOccurrences(of: "\"", with: "")
                    return "\"\(bare)\"\(isStem ? "*" : "")"
                }.joined(separator: " OR ")
                if question.title == nil {
                    values = [.text(matchExpr)]
                    rule = " AND i.rowid IN (SELECT rowid FROM search_fts WHERE search_fts MATCH ?)"
                } else {
                    // Quoted text may be either an exact meeting title (kind = 2) or a phrase spoken inside a turn/note.
                    values = [.text(matchExpr), .text(matchExpr)]
                    rule = " AND (i.session_id IN (SELECT session_id FROM search_items WHERE kind = 2 AND rowid IN (SELECT rowid FROM search_fts WHERE search_fts MATCH ?)) OR i.rowid IN (SELECT rowid FROM search_fts WHERE search_fts MATCH ?))"
                }
            }
        }
        // Something is sealed or deleted while it looks: once more, without it.
        for _ in 0..<3 {
            if let hits = await makimaHits(rule, values, spans, limit: Self.mostMakimaRows) { return hits.compactMap(YapMakimaSource.init) }
            guard !Task.isCancelled else { return nil }
        }
        return nil
    }
}

private extension YapMakimaSource {
    init?(_ hit: YapSearchHit) {
        let kind: Kind
        var text = hit.bodySnippet
        switch hit.kind {
        case .ambientTurn: kind = .ambient
        case .meetingTurn: kind = .meeting
        // The notes of a meeting.
        case .sessionMeta: kind = hit.isAmbient ? .ambient : .meeting
        case .bookmark: kind = .note
        case .visual:
            kind = .visual
            text = [hit.title, text].filter { !$0.isEmpty }.joined(separator: ". ")
        case .dictation:
            kind = .dictation
        case .person:
            kind = .person
            text = [hit.title, hit.subtitle, text].filter { !$0.isEmpty }.joined(separator: " — ")
        }
        guard !text.isEmpty else { return nil }
        let resolvedSpeaker: String
        switch hit.kind {
        case .sessionMeta: resolvedSpeaker = ""
        case .dictation: resolvedSpeaker = hit.speaker.isEmpty ? "You" : hit.speaker
        case .person: resolvedSpeaker = hit.title
        default: resolvedSpeaker = hit.speaker
        }
        self.init(
            kind: kind, session: hit.sessionID, item: hit.itemID, title: hit.kind.isTurn || kind == .note ? hit.context : hit.kind == .visual ? "" : hit.title,
            speaker: resolvedSpeaker, text: text, at: hit.date, offset: hit.offset)
    }

    /// The same place, for whatever opens what was searched for.
    var hit: YapSearchHit {
        let kind: YapSearchKind = switch self.kind {
        case .ambient, .meeting: item == session ? .sessionMeta : self.kind == .ambient ? .ambientTurn : .meetingTurn
        case .note, .loop, .chat: .bookmark
        case .visual: .visual
        case .dictation: .dictation
        case .person: .person
        }
        return YapSearchHit(
            uid: id, kind: kind, isAmbient: self.kind != .meeting, sessionID: session, itemID: item, dayKey: "", timestamp: at.timeIntervalSince1970,
            offset: offset, speaker: speaker, title: title, subtitle: "", context: "", bodySnippet: text, titleSnippet: "", speakerSnippet: "")
    }
}

// MARK: - What she does on this Mac

/// What she does on this Mac: the commands somebody approved, and what her computer control allows.
struct MakimaChatActions {
    /// Approved in Settings, and on.
    var commands: () -> [EventHook]
    var run: (EventHook, [EventHook]) -> Void
    var engine: () -> MakimaControlEngine?

    /// One of them, by its phrase. One that is only for a certain voice is not for the keyboard.
    func command(_ text: String) -> EventHook? {
        let all = commands()
        guard let match = MakimaMatcher.match(text, rules: MakimaTrigger.rules(all)), let hook = all.first(where: { $0.id == match.id }),
              hook.makima?.speaker == nil, hook.makima?.action.isNarration == false else { return nil }
        return hook
    }

    func act(_ text: String) -> YapMakimaMeans.Deed? {
        if let hook = command(text) {
            run(hook, commands())
            return .init("Okay. “\(hook.makima?.phrase ?? text)” is running.")
        }
        guard let engine = engine() else { return .init("Turn on Makima’s computer control in Settings and I can do that.") }
        guard let actions = engine.router.route(text), !actions.isEmpty, !actions.contains(where: \.isControlMeta) else { return nil }
        return deed(engine.executeRouted(actions).last)
    }

    func confirm(_ isYes: Bool) -> YapMakimaMeans.Deed {
        guard let engine = engine(), engine.hasPendingConfirmation else { return .init("That is no longer waiting. Ask again.") }
        return deed(engine.executeRouted([isYes ? .confirmPending : .denyPending]).last)
    }

    private func deed(_ result: MakimaControlStepResult?) -> YapMakimaMeans.Deed {
        guard let result else { return .init("Nothing was done.") }
        return .init(result.requiresConfirmation ? result.confirmationReason ?? result.message : result.message, asks: result.requiresConfirmation)
    }
}

extension AppStore {
    /// "Ask Makima" from anywhere: her chat, with the question asked.
    func askMakima(_ question: String = "") {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        globalSearch.close()
        selectedTab = .chats
        guard !mesh.isLockedNow else { return }
        chats.showMakima()
        if !question.isEmpty { mesh.makima.ask(question) }
    }

    /// Where a card of hers is from. False when it is not there any more, or was sealed since.
    func open(_ source: YapMakimaSource) -> Bool {
        guard !mesh.isLockedNow else { return true }
        if let id = source.session {
            guard let session = meetingSessions.first(where: { $0.id == id }), !session.isEncrypted else { return false }
        }
        jump(to: source.hit)
        return true
    }
}

// MARK: - Her row and her cards

/// Above everybody else. The row of every other chat.
struct ChatMakimaRow: View {
    @ObservedObject var makima: YapMakimaChat
    @ObservedObject var model: ChatsModel
    @State private var isClearing = false

    var body: some View {
        Button { model.showMakima() } label: {
            ChatRow(
                chat: makima.conversation, contact: nil, isNearby: false, isSelected: model.selected == YapMakima.id,
                invitation: "Ask about anything you heard", desk: model.desk)
        }
        .buttonStyle(.plain)
        .contextMenu { if !makima.turns.isEmpty { Button("Clear Chat…") { isClearing = true } } }
        .modifier(ChatMakimaClearing(makima: makima, isAsking: $isClearing))
    }
}

struct ChatMakimaClearing: ViewModifier {
    let makima: YapMakimaChat
    @Binding var isAsking: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Clear the chat with Makima?", isPresented: $isAsking) {
            Button("Clear Chat", role: .destructive) { makima.clear() }
        } message: { Text("What you asked and what she said is deleted. What she found stays where it is.") }
    }
}

/// Under her name: how far she is while she answers, and otherwise where the last answer was really written, or before
/// there is one where the next will be. In one line, so that nothing under it moves.
struct ChatMakimaStanding: View {
    @ObservedObject var makima: YapMakimaChat
    @AppStorage(YapMakimaPriority.key) private var priority = YapMakimaPriority.standard
    @State private var next: YapMakimaPlace?

    var body: some View {
        Text(makima.stage?.words ?? (makima.place ?? next)?.words ?? "On this Mac")
            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        .onChange(of: priority, initial: true) { _, priority in next = MakimaChatWriters.next(priority) }
    }
}

/// What can be done about her chat: who answers, and Clear Chat.
struct ChatMakimaMenu: View {
    @ObservedObject var makima: YapMakimaChat
    @Binding var isClearing: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Menu {
            MakimaPriorityPicker(makima: makima).pickerStyle(.inline)
            Divider()
            Button("Clear Chat…") { isClearing = true }.disabled(makima.turns.isEmpty)
        } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(Palette.ink(scheme)).frame(width: 28, height: 26)
            .help("More").accessibilityLabel("More")
            .modifier(ChatMakimaClearing(makima: makima, isAsking: $isClearing))
    }
}

/// Who writes her answers, and who when that one cannot. The same choice in her chat and in Settings.
struct MakimaPriorityPicker: View {
    /// Nil in Settings, which reads no chat.
    var makima: YapMakimaChat?
    @AppStorage(YapMakimaPriority.key) private var priority = YapMakimaPriority.standard

    var body: some View {
        Picker("Who Answers", selection: Binding(get: { priority.offered(mayUseCloud: YapMakimaAppleEngine.mayUseCloud) }, set: { choice in
            priority = choice
            makima?.priorityChanged()
        })) {
            ForEach(YapMakimaPriority.offered(mayUseCloud: YapMakimaAppleEngine.mayUseCloud)) { Text($0.title).accessibilityLabel($0.spoken).tag($0) }
        }
    }
}

/// Before anything was asked: what she is, and questions there is something to answer from.
struct ChatMakimaStart: View {
    let makima: YapMakimaChat
    /// There is something on this Mac older than a week.
    let hasMore: Bool
    /// Nil until what is here was looked at: nothing is offered that may lead nowhere.
    @State private var suggestions: YapMakimaSuggestions?
    @State private var hasWriter = true

    var body: some View {
        VStack(spacing: 8) {
            ChatAvatar(card: YapMakima.card, size: 52)
            Text("Makima").font(.system(size: 15, weight: .semibold))
            YapperHint("Ask about anything Yap heard, or that you saved or photographed, and go on from there. Every answer shows where it’s from.")
                .multilineTextAlignment(.center).frame(maxWidth: 320)
            if let note = suggestions?.note { YapperHint(note).multilineTextAlignment(.center).frame(maxWidth: 320) }
            if !hasWriter {
                YapperHint("To talk, Makima needs Apple Intelligence or Yap’s language model. Until then she shows the lines that fit.")
                    .multilineTextAlignment(.center).frame(maxWidth: 320)
            }
            ForEach(suggestions?.asks ?? [], id: \.self) { text in
                Button(text) { makima.ask(text) }.buttonStyle(MatteButtonStyle())
            }
        }
        .padding(.vertical, 40).frame(maxWidth: .infinity)
        .task {
            hasWriter = MakimaChatWriters.canWrite
            suggestions = await makima.suggestions(hasMore: hasMore)
        }
    }
}

/// Under something Makima says: the lines it is from, each a click away. Two of them, and the rest for whoever asks.
///
/// It is what the turn it is given says: drawn again when that is another one, and not when she says something else.
struct ChatMakimaSources: View, Equatable {
    let turn: YapMakimaTurn
    let makima: YapMakimaChat
    let maxWidth: CGFloat
    let open: (YapMakimaSource) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: String?
    @State private var showsAll = false

    static let shownAtFirst = 2

    static func == (a: ChatMakimaSources, b: ChatMakimaSources) -> Bool { a.turn == b.turn && a.maxWidth == b.maxWidth }

    private var hidden: Int { max(0, turn.sources.count - Self.shownAtFirst) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(turn.sources.prefix(showsAll ? turn.sources.count : Self.shownAtFirst)) { source in
                Button { open(source) } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: symbol(source.kind)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).frame(width: 18, height: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(source.text).font(.system(size: 12)).foregroundStyle(Palette.ink(scheme)).lineLimit(3).multilineTextAlignment(.leading)
                            Text(meta(source)).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hovered == source.id ? Surface.wash(scheme) : Surface.stage(scheme)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? source.id : hovered == source.id ? nil : hovered }
                .help("Show it where it’s from")
                .accessibilityElement(children: .combine)
            }
            if hidden > 0 {
                Button(showsAll ? "Show fewer" : "Show \(hidden) more") { showsAll.toggle() }.buttonStyle(QuietButtonStyle()).padding(.leading, 3)
            }
            if turn.asks {
                HStack {
                    Button("Do It") { makima.confirm(true) }.buttonStyle(MatteButtonStyle(prominent: true))
                    Button("Don’t") { makima.confirm(false) }.buttonStyle(QuietButtonStyle())
                }
            }
            if let line = Self.line(turn) { Text(line).font(.system(size: 10.5)).foregroundStyle(.secondary).padding(.leading, 9) }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, turn.sources.isEmpty && !turn.asks && Self.line(turn) == nil ? 0 : 5)
    }

    /// Where it was written, and that it is not all of it.
    static func line(_ turn: YapMakimaTurn) -> String? {
        let words = [turn.isStopped == true ? "Stopped" : nil, turn.place].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }

    private func symbol(_ kind: YapMakimaSource.Kind) -> String {
        switch kind {
        case .ambient: return "waveform"
        case .meeting: return "person.2.wave.2"
        case .note: return "bookmark"
        case .visual: return "photo"
        case .dictation: return "mic"
        case .person: return "person.crop.circle"
        case .chat: return "bubble.left.and.bubble.right"
        case .loop: return "checkmark.circle"
        }
    }

    private func meta(_ source: YapMakimaSource) -> String {
        ["\(YapMeshWords.day(source.at)), \(YapMeshWords.time(source.at))", source.speaker, source.title].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Under a search field: the same words, asked of Makima.
struct AskMakimaRow: View {
    let question: String
    let ask: () -> Void

    var body: some View {
        Button(action: ask) {
            HStack(spacing: 8) {
                ChatAvatar(card: YapMakima.card, size: 18)
                Text("Ask Makima “\(question)”").font(.system(size: 12.5)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3).contentShape(Rectangle())
        }
        .buttonStyle(QuietButtonStyle())
        .accessibilityHint("Opens your chat with Makima")
    }
}
