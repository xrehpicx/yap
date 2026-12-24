import SwiftUI
import YapCore

/// One note, on its paper from edge to edge, with its tools over the keyboard.
struct NotePageView: View {
    /// Not observed: it changes with every sound the microphone hears. `NoteMicButton` follows it.
    let model: YapAppModel
    let noteID: UUID

    @ObservedObject private var notes: YapNotesModel
    @ObservedObject private var page: YapNotePageModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.verticalSizeClass) private var heightClass

    init(model: YapAppModel, noteID: UUID) {
        self.model = model
        self.noteID = noteID
        notes = model.notes
        page = model.notes.page
    }

    var body: some View {
        Group {
            if let editing = page.editing, editing.id == noteID, !notes.isSealed {
                sheet(editing)
            } else if notes.isPrivacyLocked {
                NotesLockedView(detail: "The note is kept. It can be read and added to once the lock is off.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .yapEditorialCanvas()
            } else if notes.couldNotRead {
                NotesUnreadableView { open() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .yapEditorialCanvas()
            } else {
                YapEditorialPalette.canvas.ignoresSafeArea()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear { open() }
        .onDisappear { model.closeNote(noteID) }
        // The lock went off with the page still here: the note is opened again.
        .onChange(of: notes.isSealed) { _, isSealed in
            if !isSealed { open() }
        }
    }

    private func open() {
        guard !notes.openPage(noteID), !notes.isSealed else { return }
        // There is no such note any more: an empty one that was put away, say.
        model.meetingsNavigation.path.removeAll { $0 == .note(noteID) }
    }

    private func edit(_ work: (inout YapNoteEditing) -> Void) {
        notes.edit(noteID, work)
    }

    // MARK: - The Sheet

    private func sheet(_ editing: YapNoteEditing) -> some View {
        let isDark = scheme == .dark
        let paper = YapNotePaper.paper(editing.paper, isDark: isDark)
        return VStack(spacing: 0) {
            YapNoteTextView(editing: editing, paper: paper) { work in
                notes.edit(noteID, work)
            } onTick: { isDone in
                isDone ? YapHaptics.success() : YapHaptics.light()
            }
            .frame(maxWidth: 720)

            // Sideways, what little room there is goes to the words. Not while it is listening:
            // the way to stop that is in this row.
            if heightClass != .compact || page.dictation != nil {
                NotePaperPicker(index: editing.paper, isDark: isDark, cursor: editing.selection) { index in
                    edit { $0.paper = index }
                } content: {
                    HStack(spacing: 8) {
                        status(editing, paper: paper)
                        Spacer(minLength: 0)
                        NoteMicButton(model: model, page: page, noteID: noteID, paper: paper)
                    }
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: 720)
            } else if notes.unsaved.contains(noteID) {
                // That is worth a line, however little room there is.
                status(editing, paper: paper)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 2)
                    .frame(maxWidth: 720, alignment: .leading)
            }

            NoteToolsBar(editing: editing, paper: paper, edit: edit)
                .frame(maxWidth: 720)
                .padding(.bottom, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            paper.sheet.color
                .ignoresSafeArea()
                .animation(.easeOut(duration: 0.15), value: paper.sheet)
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    YapHaptics.light()
                    notes.pin(noteID)
                } label: {
                    Image(systemName: editing.isPinned ? "pin.fill" : "pin")
                }
                .accessibilityLabel(editing.isPinned ? "Unpin Note" : "Pin Note")
                .accessibilityIdentifier("note_pin")

                Menu {
                    if let draft = editing.draft {
                        Button {
                            YapHaptics.light()
                            notes.setDraft(noteID, nil)
                        } label: {
                            Label("Keep as Note", systemImage: "note.text")
                        }
                        Button {
                            YapHaptics.light()
                            notes.setDraft(noteID, draft.state == .done ? .open : .done)
                        } label: {
                            Label(
                                draft.state == .done ? "Move Back to Drafts" : "Mark Done",
                                systemImage: draft.state == .done ? "arrow.uturn.backward" : "checkmark")
                        }
                    }
                    if !editing.isBlank {
                        ShareLink(item: editing.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    Button(role: .destructive) {
                        model.deleteNote(noteID)
                        model.meetingsNavigation.path.removeAll { $0 == .note(noteID) }
                    } label: {
                        Label("Delete Note", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("note_more")
            }
        }
        .tint(paper.text.color)
    }

    @ViewBuilder
    private func status(_ editing: YapNoteEditing, paper: YapNotePaper) -> some View {
        Group {
            if notes.unsaved.contains(noteID) {
                Label("Not saved yet", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("note_not_saved")
            } else if let message = page.message {
                Text(message)
                    .accessibilityIdentifier("note_message")
            } else if let (done, all) = YapNoteText.progress(editing.units) {
                Text(done == all ? "All \(all) done" : "\(done) of \(all) done")
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .accessibilityIdentifier("note_progress")
            } else if let draft = editing.draft {
                Text(draft.state == .done ? "Done Draft" : "Draft · Ready on Yap Keyboard")
                    .accessibilityIdentifier("note_draft")
            }
        }
        .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.25))
        .foregroundStyle(paper.accent.color)
        .lineLimit(2)
        .minimumScaleFactor(0.8)
    }
}

// MARK: - Microphone

/// Speaks into the note at the cursor. It says what it is doing, and nothing else on the page is
/// drawn again for it.
private struct NoteMicButton: View {
    @ObservedObject var model: YapAppModel
    @ObservedObject var page: YapNotePageModel
    let noteID: UUID
    let paper: YapNotePaper

    var body: some View {
        let isMine = page.dictation?.noteID == noteID
        let isListening = isMine && model.isDictating
        Button {
            YapHaptics.medium()
            model.toggleNoteDictation(noteID)
        } label: {
            HStack(spacing: 7) {
                if isListening {
                    YapWaveformView(
                        level: model.audioLevel, isActive: true, barCount: 7, tint: paper.accent.ink.color, maxBarHeight: 16
                    )
                    Image(systemName: "stop.fill")
                } else if isMine {
                    ProgressView()
                        .controlSize(.small)
                        .tint(paper.accent.ink.color)
                } else {
                    Image(systemName: "mic.fill")
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle((isMine ? paper.accent.ink : paper.text).color)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 34)
            .background((isMine ? paper.accent.color : paper.text.color.opacity(0.1)), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: isListening)
        .animation(.snappy(duration: 0.2), value: isMine)
        .accessibilityLabel(isListening ? "Stop Dictation" : isMine ? "Polishing" : "Dictate into Note")
        .accessibilityIdentifier("note_dictate")
    }
}
