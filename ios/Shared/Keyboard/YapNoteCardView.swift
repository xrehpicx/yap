import SwiftUI
import YapCore

// The notes on the keyboard: the card that takes the keys' place, and the line over the letters
// while something is written in a note. What may be shown and what a tap does is
// `YapNoteCardModel`'s; this draws it.

/// The notes, or the one that is open.
struct YapNoteCardView: View {
    /// What the card can ask of the keyboard. Each is `nil` where there is no such thing.
    struct Actions {
        let onInsert: (String) -> Void
        /// Writes in the open note with the letter keys.
        var onJot: (() -> Void)?
        /// Speaks into a note, or finishes that.
        var onDictate: ((UUID) -> Void)?
        /// Types a Scratchpad draft. Without it a draft is typed as a note is.
        var onPasteDraft: ((_ id: UUID, _ text: String, _ state: YapNoteDraft.State) -> Void)?
        var onCopyDraft: ((String) -> Void)?
        /// The microphone at the end of the bar speaks into the open draft, and the card has none of
        /// its own for that: there is one key that starts it, and it is the one that finishes.
        var hasMicOnBar = false
    }

    @ObservedObject var model: YapNoteCardModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    /// Heard so far of what is spoken into the note.
    let liveText: String
    let actions: Actions

    var body: some View {
        switch model.page {
        case .closed, .reading:
            Color.clear
        case .unreadable:
            VStack(spacing: 0) {
                YapDrawerMessage(text: "The notes can’t be read right now. They are still there.", palette: palette)
                pill("Try Again", "arrow.clockwise", id: "retry") {
                    feedback.tap()
                    model.tryAgain()
                }
                .padding(.bottom, 6)
            }
        case .list:
            list
        case .note:
            if let card = model.card { note(card) }
        }
    }

    // MARK: All of Them

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                sides
                messageText(
                    model.message ?? (model.side == .notes && model.unlisted > 0 ? "\(model.unlisted) more in Yap" : ""))
                if actions.onJot != nil || actions.onDictate != nil {
                    pill(model.side == .drafts ? "New Draft" : "New Note", "square.and.pencil", id: "new") {
                        feedback.tap()
                        model.openNewNote()
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            let shown = model.side == .drafts ? model.drafts : model.shelf
            if shown.isEmpty {
                YapDrawerMessage(
                    text: model.side == .drafts
                        ? "No drafts. Say something here first, and paste it when it is right."
                        : "No notes yet. What you write here is in Yap’s Notes too.",
                    palette: palette
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(shown) { row($0) }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
                }
                .yapWithoutScrollEdgeEffect()
            }
        }
    }

    /// Drafts and notes, side by side.
    private var sides: some View {
        HStack(spacing: 0) {
            ForEach(YapNoteCardModel.Side.allCases) { side in
                let isOn = model.side == side
                Button {
                    feedback.tap()
                    model.show(side)
                } label: {
                    Text(side.title)
                        .font(.system(size: 13, weight: isOn ? .semibold : .regular))
                        .foregroundStyle(isOn ? palette.activeCandidateLabel : palette.secondaryLabel)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 56)
                        .frame(height: 28)
                        .background { if isOn { Capsule().fill(palette.activeCandidateFill) } }
                        .frame(height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("yap_keyboard_note_side_\(side.rawValue)")
            }
        }
        .fixedSize()
    }

    /// How old a draft is, and whether it was used: "Pasted 2m ago".
    private func age(of note: YapNoteSummary, _ draft: YapNoteDraft) -> some View {
        let isPasted = draft.state == .pasted
        return HStack(spacing: 3) {
            if isPasted { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)) }
            Text(YapDraftAge.text(for: draft, updatedAtMillis: note.updatedAtMillis))
        }
        .font(.system(size: 12))
        .foregroundStyle(palette.keySecondaryLabel)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func row(_ note: YapNoteSummary) -> some View {
        Button {
            feedback.tap()
            model.openNote(note.id)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(note.title.isEmpty ? "Untitled" : note.title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.keyLabel)
                    if !note.detail.isEmpty {
                        Text(note.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.keySecondaryLabel)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let draft = note.draft { age(of: note, draft) }
                if note.boxes > 0 {
                    Text("\(note.done)/\(note.boxes)")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(palette.keySecondaryLabel)
                        .accessibilityLabel("\(note.done) of \(note.boxes) done")
                }
                if note.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.keySecondaryLabel)
                        .accessibilityLabel("Pinned")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(YapKeycapShape(palette: palette, cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens it")
        .accessibilityIdentifier("yap_keyboard_note_row")
    }

    // MARK: One of Them

    private func note(_ card: YapNoteCard) -> some View {
        let isDraft = card.draft != nil, isListening = model.dictating == card.id
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !model.isScratch {
                    symbol("chevron.left", isDraft ? "All Drafts" : "All Notes", id: "back") { model.backToList() }
                }
                if isListening {
                    // On the pad the words are where they will be, and there is room for them.
                    messageText(isDraft ? "Draft" : liveText.isEmpty ? "Listening…" : liveText, truncation: .head)
                } else {
                    messageText(
                        model.message ?? (model.isScratch ? "Not saved: Notes need Full Access" : isDraft ? "Draft" : progress(card)))
                }
                if let onDictate = actions.onDictate, !model.isScratch, !isDraft || !actions.hasMicOnBar {
                    symbol(
                        isListening ? "stop.circle.fill" : "mic", isListening ? "Finish Dictating" : "Dictate Into Note",
                        id: "dictate", color: isListening ? YapTheme.accent : nil
                    ) {
                        if isListening {
                            onDictate(card.id)
                        } else if let id = model.noteToDictateInto() {
                            onDictate(id)
                        }
                    }
                }
                if let onJot = actions.onJot, !isListening || !isDraft {
                    symbol("square.and.pencil", isDraft ? "Write in Draft" : "Write in Note", id: "write", action: onJot)
                }
                if isDraft, !card.isBlank, !isListening, let onCopyDraft = actions.onCopyDraft {
                    symbol("doc.on.doc", "Copy Draft", id: "copy") {
                        if let text = model.textToInsert() { onCopyDraft(text) }
                    }
                }
                if let draft = card.draft, !card.isBlank, !isListening {
                    pill(model.selectedLine == nil ? "Paste" : "Paste Line", "text.insert", id: "paste") {
                        let isWhole = model.selectedLine == nil
                        guard let text = model.textToInsert() else { return feedback.tap() }
                        feedback.keyDown(.character)
                        if isWhole, let onPasteDraft = actions.onPasteDraft {
                            onPasteDraft(card.id, text, draft.state)
                        } else {
                            actions.onInsert(text)
                            if isWhole { model.mark(card.id, as: .pasted) }
                        }
                    }
                } else if !isDraft, !card.isBlank {
                    pill(model.selectedLine == nil ? "Insert" : "Insert Line", "text.insert", id: "insert") {
                        guard let text = model.textToInsert() else { return feedback.tap() }
                        feedback.keyDown(.character)
                        actions.onInsert(text)
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            if card.isBlank, !(isDraft && isListening) {
                YapDrawerMessage(text: isDraft ? emptyDraftText : emptyText, palette: palette)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(card.lines) { line($0) }
                        if isDraft, isListening { spoken }
                        if card.text == nil {
                            Text("The rest of it is in Yap")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.keySecondaryLabel)
                                .padding(10)
                        }
                    }
                    .padding(.vertical, 4)
                    .background(YapKeycapShape(palette: palette, cornerRadius: 10))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
                }
                .yapWithoutScrollEdgeEffect()
                // What was said last is what is being read.
                .yapFollowsSpeech(isDraft && isListening)
                .id("\(card.id)\(isDraft && isListening)")
            }
        }
    }

    /// Heard so far, as it comes, and where it will be.
    private var spoken: some View {
        (Text(liveText.isEmpty ? "Listening…" : liveText)
            .foregroundStyle(liveText.isEmpty ? palette.keySecondaryLabel : palette.keyLabel)
            + Text(" ▍").foregroundStyle(YapTheme.accent))
            .font(.system(size: 16))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .accessibilityLabel(liveText.isEmpty ? "Listening" : liveText)
            .accessibilityIdentifier("yap_keyboard_draft_live_text")
    }

    private var emptyDraftText: String {
        if actions.onDictate != nil { return "Tap the microphone and say it. Nothing is typed until you paste it." }
        return actions.onJot != nil ? "Tap the pencil to write." : "Nothing on it yet."
    }

    private var emptyText: String {
        if actions.onJot != nil { return "Tap the pencil to write. The first line is the title." }
        return actions.onDictate != nil ? "Tap the microphone and say it." : "Nothing on it yet."
    }

    private func progress(_ card: YapNoteCard) -> String {
        card.boxes > 0 ? "\(card.done) of \(card.boxes) done" : ""
    }

    private func line(_ line: YapNoteLine) -> some View {
        let isSelected = model.selectedLine == line.id
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            if line.list?.isBox == true {
                Button {
                    feedback.tap()
                    model.tick(line)
                } label: {
                    Image(systemName: line.isDone ? "checkmark.square.fill" : "square")
                        .font(.system(size: 17))
                        .foregroundStyle(line.isDone ? YapTheme.accent : palette.keySecondaryLabel)
                        .frame(width: 38, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(line.text)
                .accessibilityValue(line.isDone ? "Done" : "Not done")
                .accessibilityIdentifier("yap_keyboard_note_box")
            } else if !line.label.isEmpty {
                Text(line.label)
                    .font(.system(size: 15))
                    .foregroundStyle(palette.keySecondaryLabel)
                    .frame(minWidth: 26, alignment: .trailing)
                    .padding(.trailing, 6)
                    .accessibilityHidden(true)
            }
            Button {
                feedback.tap()
                model.select(line)
            } label: {
                Text(line.text)
                    .font(.system(size: 15, weight: line.isTitle ? .semibold : .regular))
                    .strikethrough(line.isDone)
                    .foregroundStyle(line.isDone ? palette.keySecondaryLabel : palette.keyLabel)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Selects the line for Insert")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("yap_keyboard_note_line")
        }
        .padding(.leading, line.list == nil ? 12 : 2)
        .padding(.trailing, 10)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(YapTheme.accent.opacity(0.22))
                    .padding(.horizontal, 4)
            }
        }
    }

    // MARK: Parts

    private func messageText(_ text: String, truncation: Text.TruncationMode = .tail) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(palette.secondaryLabel)
            .lineLimit(truncation == .head ? 1 : 2)
            .truncationMode(truncation)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("yap_keyboard_note_message")
    }

    private func pill(_ title: String, _ symbolName: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.keyLabel)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(YapKeycapShape(palette: palette, cornerRadius: 8))
                .frame(height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("yap_keyboard_note_\(id)")
    }

    private func symbol(
        _ symbolName: String, _ title: String, id: String, color: Color? = nil, action: @escaping () -> Void
    ) -> some View {
        Button {
            feedback.tap()
            action()
        } label: {
            Image(systemName: symbolName)
                .font(.system(size: 17))
                .foregroundStyle(color ?? palette.label)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("yap_keyboard_note_\(id)")
    }
}

/// The bar while the letters write in a note: a box or none, the line with its cursor, and the way
/// back to the note. Return is the next line.
struct YapNoteJotBar: View {
    @ObservedObject var model: YapNoteCardModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onDone: () -> Void

    var body: some View {
        if let draft = model.draft {
            HStack(spacing: 6) {
                Button {
                    feedback.tap()
                    model.setDraftIsBox(!draft.isBox)
                } label: {
                    Image(systemName: draft.isBox ? "square" : "text.alignleft")
                        .font(.system(size: 17))
                        .foregroundStyle(palette.secondaryLabel)
                        .frame(width: 36)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Checklist Item")
                .accessibilityValue(draft.isBox ? "On" : "Off")
                .accessibilityIdentifier("yap_keyboard_note_draft_box")

                line(draft)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 32)
                    .background(Capsule().fill(palette.functionKey))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Note Line")
                    .accessibilityValue(draft.text)
                    .accessibilityIdentifier("yap_keyboard_note_draft")

                Button("Done") {
                    feedback.tap()
                    onDone()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.label)
                .buttonStyle(.plain)
                .frame(minWidth: 48, maxHeight: .infinity)
                .contentShape(Rectangle())
                .accessibilityIdentifier("yap_keyboard_note_done")
            }
            .padding(.horizontal, 4)
        }
    }

    /// The end nearest the cursor stays in sight.
    private func line(_ draft: YapNoteCardModel.Draft) -> some View {
        HStack(spacing: 1) {
            if !draft.before.isEmpty {
                Text(draft.before).truncationMode(.head).layoutPriority(1)
            }
            Capsule().fill(YapTheme.accent).frame(width: 2, height: 17)
            if draft.text.isEmpty {
                Text(model.message ?? (model.card?.isBlank == true ? "Title" : "Next line"))
                    .foregroundStyle(palette.functionKeyLabel.opacity(0.6))
            } else if !draft.after.isEmpty {
                Text(draft.after).truncationMode(.tail)
            }
        }
        .font(.system(size: 15))
        .foregroundStyle(palette.functionKeyLabel)
        .lineLimit(1)
    }
}

extension View {
    /// Keeps the end of a scroll view in sight while words are added to it. Fewer than fill it stay
    /// at its top, where one begins to read. Before iOS 18 the two could not be told apart, and the
    /// words that were said last matter more.
    @ViewBuilder
    func yapFollowsSpeech(_ isOn: Bool = true) -> some View {
        if #available(iOS 18.0, *) {
            defaultScrollAnchor(isOn ? .bottom : .top).defaultScrollAnchor(.top, for: .alignment)
        } else {
            defaultScrollAnchor(isOn ? .bottom : .top)
        }
    }
}
