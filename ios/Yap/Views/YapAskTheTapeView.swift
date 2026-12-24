import SwiftUI
import YapCore

/// Puts the sheet up over whatever page asked for it.
struct YapAskTheTapeHost: ViewModifier {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var tape = YapAskTheTapeService.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: $tape.isPresented, onDismiss: { tape.clear() }) {
            YapAskTheTapeSheet()
                .environmentObject(model)
                .tint(YapTheme.control)
                .presentationDetents([.medium, .large])
        }
    }
}

/// Under a search field: the same words, as a question. Not there at all on an iPhone that can never
/// answer one.
struct YapAskTheTapeRow: View {
    let question: String

    static var isOffered: Bool {
        switch YapAskTheTapeService.shared.availability {
        case .available, .notEnabled, .modelNotReady, .unknown: return true
        case .deviceNotEligible, .unsupportedOS: return false
        }
    }

    var body: some View {
        if Self.isOffered {
            Button {
                YapAskTheTapeService.shared.present(asking: question)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "text.magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text("Ask the Tape")
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                }
                .font(.yap(14, .medium, relativeTo: .subheadline))
                .foregroundStyle(YapEditorialPalette.ink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Asks a question about what was said")
            .accessibilityIdentifier("ask_the_tape_row")
        }
    }
}

/// A question, a short answer, and under every sentence of it the moments it comes from. A tap on one
/// goes there, and plays it when its meeting's audio was kept.
struct YapAskTheTapeSheet: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var tape = YapAskTheTapeService.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    private var isLocked: Bool { model.settings.privacyLockEnabled || tape.conversation.isLocked }

    var body: some View {
        NavigationStack {
            Group {
                if isLocked {
                    ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
                        .accessibilityIdentifier("ask_the_tape_locked")
                } else {
                    page
                }
            }
            .background { YapEditorialPalette.canvas.ignoresSafeArea() }
            .navigationTitle("Ask the Tape")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("ask_the_tape_done")
                }
            }
        }
        .onAppear { if !isLocked { isFocused = true } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ask_the_tape_sheet")
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                field
                if let explanation {
                    Text(explanation)
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ask_the_tape_explanation")
                }
                answer
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var field: some View {
        HStack(spacing: 8) {
            TextField("What did we decide about the launch?", text: $tape.draft, axis: .vertical)
                .font(.yap(16, relativeTo: .callout))
                .lineLimit(1...3)
                .submitLabel(.send)
                .focused($isFocused)
                // Return sends the question: a field that grows would put a new line in it.
                .onChange(of: tape.draft) { _, text in
                    guard text.contains("\n") else { return }
                    tape.draft = text.replacingOccurrences(of: "\n", with: " ")
                    ask()
                }
                .accessibilityIdentifier("ask_the_tape_field")
            Button(action: ask) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(YapEditorialPalette.canvas)
                    .frame(width: 30, height: 30)
                    .background(YapEditorialPalette.ink, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBlank)
            .opacity(isBlank ? 0.35 : 1)
            .accessibilityLabel("Ask")
            .accessibilityIdentifier("ask_the_tape_send")
        }
        .padding(.leading, 14)
        .padding(.trailing, 2)
        .frame(minHeight: 48)
        .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var isBlank: Bool { tape.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func ask() {
        guard !isBlank else { return }
        isFocused = false
        tape.ask(tape.draft)
    }

    /// Why there is no answer to be had, and what there is in its place.
    private var explanation: String? {
        switch tape.availability {
        case .available:
            return tape.conversation.phase == .idle ? "Answers come from what Yap heard and wrote down, on this iPhone. Nothing is sent anywhere." : nil
        case .notEnabled:
            return "Turn on Apple Intelligence in Settings to get answers. Until then, Yap shows the lines that fit."
        case .modelNotReady:
            return "Apple Intelligence is still getting ready. Until then, Yap shows the lines that fit."
        case .deviceNotEligible, .unsupportedOS, .unknown:
            return "Answers need an iPhone with Apple Intelligence and iOS 26. Yap shows the lines that fit."
        }
    }

    // MARK: - Answer

    @ViewBuilder
    private var answer: some View {
        switch tape.conversation.phase {
        case .idle:
            EmptyView()
        case .asking:
            HStack(spacing: 10) {
                ProgressView()
                Text("Going through the tape…")
                    .font(.yap(15, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("ask_the_tape_asking")
            lines
        case .answered(let answer):
            VStack(alignment: .leading, spacing: 16) {
                ForEach(answer.sentences) { sentence in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(sentence.text)
                            .font(.yap(18, .medium, relativeTo: .body))
                            .foregroundStyle(YapEditorialPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("ask_the_tape_sentence")
                        ForEach(sentence.citations) { row($0) }
                    }
                }
            }
        case .notFound, .failed:
            Text(message)
                .font(.yap(15, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ask_the_tape_nothing")
            lines
        }
    }

    private var message: String {
        guard !tape.found.isEmpty else { return "Nothing on the tape fits that." }
        guard tape.availability.isAvailable else { return "These lines fit best." }
        return tape.conversation.phase == .failed ? "That couldn’t be answered just now. These lines fit best." : "No clear answer on the tape. These lines fit best."
    }

    @ViewBuilder
    private var lines: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(tape.found) { row($0) }
        }
    }

    private func row(_ citation: YapTapeCitation) -> some View {
        Button {
            YapHaptics.light()
            dismiss()
            model.openTape(at: citation)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: plays(citation) ? "play.circle.fill" : "arrow.turn.down.right")
                    .font(.system(size: plays(citation) ? 22 : 15, weight: .medium))
                    .foregroundStyle(plays(citation) ? AnyShapeStyle(YapEditorialPalette.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(citation.quote)
                        .font(.yap(14, relativeTo: .subheadline))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    Text(meta(citation))
                        .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(minHeight: 44)
            .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(plays(citation) ? "Plays it" : "Shows it where it was said")
        .accessibilityIdentifier("ask_the_tape_citation")
    }

    /// The meeting's audio is on this iPhone. Ambient Listening keeps none.
    private func plays(_ citation: YapTapeCitation) -> Bool {
        citation.kind == .meeting && citation.turnID != nil
            && YapMeetingLibrary.sessionID(fromLocalID: citation.documentID).map { YapMeetingAudioRecorder.stored(for: $0) != nil } == true
    }

    /// "Yesterday, 3:40 PM · Maya · Launch Review".
    private func meta(_ citation: YapTapeCitation) -> String {
        let day = YapMeetingLibrary.dayLabel(YapVibesDates.dayKey(for: citation.at, calendar: .current))
        return ["\(day), \(citation.at.formatted(date: .omitted, time: .shortened))", citation.speaker, citation.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
