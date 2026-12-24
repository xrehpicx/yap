import SwiftUI
import UIKit
import YapCore

// The notes, side by side on their papers. A note's page grows out of its place here and goes back
// into it.

extension View {
    /// The paper a note's page grows out of. From iOS 18; before that the page slides in.
    @ViewBuilder
    func yapNoteZoomSource(_ id: UUID, in namespace: Namespace.ID, radius: CGFloat) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(id: id, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func yapNoteZoom(from id: UUID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }
}

struct NotesWallView: View {
    @ObservedObject var notes: YapNotesModel
    let papers: Namespace.ID
    let open: (UUID) -> Void

    @State private var query = ""
    @ObservedObject private var tagger = YapShelfTaggerService.shared
    @FocusState private var searchFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let spacing: CGFloat = 10

    private var shown: [YapNote] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = notes.kept
        guard !needle.isEmpty else { return notes }
        return notes.filter {
            $0.text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || YapMeetingLibrary.tagged(tagger.shelf.words(for: YapShelfDocument.noteID($0.id)), needle) != nil
        }
    }

    var body: some View {
        Group {
            if notes.isPrivacyLocked {
                NotesLockedView(detail: "Your notes are kept. They can be read and added to once the lock is off.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if notes.couldNotRead {
                NotesUnreadableView { notes.open() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                wall
            }
        }
        .yapEditorialCanvas()
        .navigationTitle("Notes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !notes.isSealed {
                    Button {
                        YapHaptics.light()
                        open(notes.cleanSheetID)
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .yapNoteZoomSource(notes.cleanSheetID, in: papers, radius: 12)
                    }
                    .accessibilityLabel("New Note")
                    .accessibilityIdentifier("notes_new")
                }
            }
        }
        .overlay(alignment: .bottom) { putBackBar }
        .animation(.snappy(duration: 0.25), value: notes.removed)
        .onAppear { notes.open() }
        // What was looked for is a word of a note.
        .onChange(of: notes.isPrivacyLocked) { _, _ in
            query = ""
            searchFocused = false
        }
    }

    // MARK: - The Wall

    private var wall: some View {
        GeometryReader { proxy in
            let width = proxy.size.width - YapEditorialPalette.margin * 2
            let least: CGFloat = typeSize.isAccessibilitySize ? 300 : 160
            let count = max(Int((width + Self.spacing) / (least + Self.spacing)), 1)
            ScrollView {
                VStack(spacing: 14) {
                    if notes.kept.count > 3 || !query.isEmpty {
                        YapEditorialSearchField(prompt: "Search notes", text: $query, isFocused: $searchFocused)
                            .accessibilityIdentifier("notes_search_field")
                    }
                    if query.isEmpty { NoteDraftsShelf(notes: notes, open: open) }
                    if notes.kept.isEmpty {
                        if notes.notes.isEmpty { empty }
                    } else if shown.isEmpty {
                        Text("No note says “\(query)”.")
                            .font(.yap(14, relativeTo: .subheadline))
                            .foregroundStyle(.secondary)
                            .padding(.top, 40)
                            .accessibilityIdentifier("notes_no_matches")
                    } else {
                        columns(count)
                    }
                }
                .padding(.horizontal, YapEditorialPalette.margin)
                .padding(.top, 8)
                .padding(.bottom, 80)
                .animation(.snappy(duration: 0.3), value: shown.map(\.id))
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func columns(_ count: Int) -> some View {
        HStack(alignment: .top, spacing: Self.spacing) {
            ForEach(Array(Self.divided(shown, into: count).enumerated()), id: \.offset) { _, column in
                LazyVStack(spacing: Self.spacing) {
                    ForEach(column) { note in tile(note) }
                }
            }
        }
    }

    /// Each note under the shortest column so far, by how many lines of it are shown.
    private static func divided(_ notes: [YapNote], into count: Int) -> [[YapNote]] {
        var columns = [[YapNote]](repeating: [], count: count)
        var heights = [Int](repeating: 0, count: count)
        for note in notes {
            let shortest = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            columns[shortest].append(note)
            var lines = 0
            YapNoteText.eachLine(note.forShow().text) { start, end in lines += 1 + (end - start) / 24 }
            heights[shortest] += min(lines, NoteTile.mostLines) + 2
        }
        return columns
    }

    private func tile(_ note: YapNote) -> some View {
        Button {
            YapHaptics.light()
            open(note.id)
        } label: {
            NoteTile(note: note, isUnsaved: notes.unsaved.contains(note.id))
        }
        .buttonStyle(NoteTileButtonStyle())
        .yapNoteZoomSource(note.id, in: papers, radius: NoteTile.radius)
        .contextMenu {
            Button {
                notes.pin(note.id)
            } label: {
                Label(note.isPinned ? "Unpin" : "Pin", systemImage: note.isPinned ? "pin.slash" : "pin")
            }
            if !note.isBlank {
                ShareLink(item: note.text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            Button(role: .destructive) {
                notes.remove(note.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityIdentifier("notes_tile")
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "note.text")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            Text("Nothing Here Yet")
                .font(.yap(18, .semibold, relativeTo: .headline))
            Text("Write a note, or tap the microphone on one and say it. Notes stay on this iPhone.")
                .font(.yap(15, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("New Note") { open(notes.cleanSheetID) }
                .buttonStyle(YapMatteButtonStyle())
                .padding(.top, 8)
                .accessibilityIdentifier("notes_empty_new")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 96)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notes_empty_state")
    }

    @ViewBuilder
    private var putBackBar: some View {
        if notes.removed != nil {
            HStack(spacing: 0) {
                Text("Note deleted")
                    .font(.yap(14, .medium, relativeTo: .subheadline))
                Button {
                    YapHaptics.light()
                    notes.putBack()
                } label: {
                    // All of this end of the bar, and not just the word.
                    Text("Undo")
                        .font(.yap(14, .bold, relativeTo: .subheadline))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("notes_put_back")
            }
            .padding(.leading, 18)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
            .padding(.bottom, 14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

// MARK: - A Note On It

private struct NoteTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

private struct NoteTile: View {
    let note: YapNote
    let isUnsaved: Bool

    static let radius: CGFloat = 20
    static let mostLines = 9

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let paper = YapNotePaper.paper(note.paper, isDark: scheme == .dark)
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if note.isPinned || isUnsaved {
                HStack(spacing: 8) {
                    if note.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .accessibilityLabel("Pinned")
                    }
                    if isUnsaved {
                        Label("Not saved yet", systemImage: "exclamationmark.triangle")
                            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.25))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .foregroundStyle(paper.accent.color)
            }
            Text(Self.preview(note, on: paper))
                .lineLimit(Self.mostLines)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .topLeading)
            if let (done, all) = YapNoteText.progress(note.text) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(paper.text.color.opacity(0.14))
                        Capsule().fill(paper.accent.color)
                            .frame(width: proxy.size.width * CGFloat(done) / CGFloat(all))
                    }
                }
                .frame(height: 5)
                .accessibilityElement()
                .accessibilityLabel("\(done) of \(all) done")
            }
        }
        .padding(16)
        .background(paper.sheet.color, in: shape)
        .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
        .contentShape(shape)
    }

    /// The note as it looks, smaller, with its boxes as characters.
    private static func preview(_ note: YapNote, on paper: YapNotePaper) -> AttributedString {
        let note = note.forShow()
        let units = note.text.noteUnits
        let ink = paper.text.color
        var preview = AttributedString()
        for run in YapNoteText.runs(units, note.marks) {
            var words = String(decoding: units[run.start..<run.end], as: UTF16.self)
            // As a character, and not as the emoji of it.
            if case .box = run.part { words.insert("\u{FE0E}", at: words.index(after: words.startIndex)) }
            var part = AttributedString(words)
            let isTitle = run.styles.contains(.title), isHeading = run.styles.contains(.heading)
            let isMark = run.part != .text && run.part != .doneText
            var font = Font.yap(
                isTitle ? 18 : isHeading ? 15 : 14,
                isTitle || isMark || run.styles.contains(.bold) ? .bold : isHeading ? .semibold : .regular,
                relativeTo: .subheadline
            )
            if run.styles.contains(.italic) { font = font.italic() }
            part.font = font
            part.foregroundColor = isMark ? paper.accent.color : run.part == .doneText ? ink.opacity(0.5) : ink
            if run.styles.contains(.highlight) { part.backgroundColor = paper.highlight.color }
            if run.styles.contains(.underline) { part.underlineStyle = .single }
            if run.styles.contains(.strike) || run.part == .doneText { part.strikethroughStyle = .single }
            preview.append(part)
        }
        return preview
    }
}

// MARK: - The Way In

/// The row on Dictation that leads to the notes. It says how many there are, and none of what is
/// in them.
struct NotesEntryRow: View {
    @ObservedObject var notes: YapNotesModel
    let open: () -> Void

    var body: some View {
        Button {
            YapHaptics.light()
            open()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: notes.isPrivacyLocked ? "lock.fill" : "note.text")
                    .font(.yap(17, .medium, relativeTo: .body, limit: 1.2))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Notes")
                        .font(.yap(16, .semibold, relativeTo: .body))
                        .foregroundStyle(YapEditorialPalette.ink)
                    Text(caption)
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                    .foregroundStyle(.quaternary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .yapEditorialCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { notes.open() }
    }

    private var caption: String {
        if notes.isPrivacyLocked { return "Hidden by Privacy Lock" }
        let kept = notes.kept.count, drafts = notes.drafts.count
        let said = [(kept, "note"), (drafts, "draft")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return said.isEmpty ? "Write one, or say it" : said.joined(separator: " · ")
    }
}

// MARK: - Nothing To Show

struct NotesLockedView: View {
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Hidden by Privacy Lock")
                .font(.yap(16, .semibold, relativeTo: .headline))
            Text(detail)
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("notes_locked")
    }
}

/// The file is there and cannot be read now. Not the same as no notes.
struct NotesUnreadableView: View {
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Notes Can’t Be Opened")
                .font(.yap(16, .semibold, relativeTo: .headline))
            Text("They are still on this iPhone, and nothing was changed.")
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Try Again", action: retry)
                .buttonStyle(YapMatteButtonStyle())
                .padding(.top, 8)
        }
        .padding(32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notes_unreadable")
    }
}
