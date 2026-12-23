import SwiftUI
import YapCore

/// Quick Sort, over whatever page asked for it. It is gone the moment Privacy Lock comes on: the
/// batch is, and it is what this is shown for.
struct YapQuickSortHost: ViewModifier {
    @ObservedObject var people: YapPeopleModel

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(
            get: { people.batch != nil },
            set: { if !$0 { people.endSorting() } }
        )) {
            YapQuickSortView(people: people).tint(YapTheme.control)
        }
    }
}

/// A card a voice: hear it, read a line, and say who it is with one tap or a swipe. Right is yes,
/// left is not a person, up is not sure, and each has a button.
struct YapQuickSortView: View {
    @ObservedObject var people: YapPeopleModel
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var drag = CGSize.zero
    @State private var isNaming = false
    @State private var name = ""
    @FocusState private var isTyping: Bool

    private static let threshold: CGFloat = 96

    var body: some View {
        if let batch = people.batch {
            VStack(spacing: 0) {
                header(batch)
                if let card = batch.current {
                    ScrollView {
                        VStack(spacing: 16) {
                            face(card)
                                .offset(x: reducesMotion ? 0 : drag.width, y: reducesMotion ? 0 : min(0, drag.height))
                                .rotationEffect(.degrees(reducesMotion ? 0 : Double(drag.width) / 24))
                                .overlay(alignment: .top) { swipeHint(card) }
                                .gesture(swipe(card))
                            answers(card)
                            if let problem = people.problem { YapPeopleProblem(text: problem) }
                        }
                        .padding(YapEditorialPalette.margin)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.interactively)
                    .id(card.id)
                } else {
                    end(batch)
                }
            }
            .yapEditorialCanvas()
            .onChange(of: batch.index) { _, _ in reset() }
            .onChange(of: batch.current?.id) { _, _ in reset() }
        }
    }

    private func reset() {
        drag = .zero
        isNaming = false
        name = ""
    }

    private func header(_ batch: YapQuickSortBatch<YapSortReceipt>) -> some View {
        HStack {
            Button("Close") { people.endSorting() }
                .accessibilityIdentifier("quick_sort_close")
            Spacer()
            HStack(spacing: 6) {
                ForEach(batch.cards.indices, id: \.self) { index in
                    Circle()
                        .fill(index < batch.index ? Color.green : index == batch.index ? YapEditorialPalette.accent : YapEditorialPalette.control)
                        .frame(width: 8, height: 8)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(batch.isFinished ? "All sorted" : "Voice \(batch.index + 1) of \(batch.cards.count)")
            Spacer()
            Button("Undo") { people.undoLast() }
                .disabled(!batch.canUndo)
                .accessibilityIdentifier("quick_sort_undo")
        }
        .font(.yap(16, relativeTo: .body, limit: 1.3))
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.vertical, 12)
    }

    // MARK: The voice

    private func face(_ card: YapVoiceGroup) -> some View {
        let details = people.details
        let hasAudio = people.hasAudio
        return VStack(alignment: .leading, spacing: 14) {
            if hasAudio {
                let isPlaying = people.playingVoice != nil
                Button { people.tapClip() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(YapEditorialPalette.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Int(YapQuickSort.clipSeconds)) s").font(.yap(17, .semibold, relativeTo: .headline))
                            Text(isPlaying ? "Tap to stop" : details.count > 1 ? "Tap to replay, again for another one" : "Tap to replay")
                                .font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "Stop the clip" : "Play the clip")
                .accessibilityIdentifier("quick_sort_clip")
            } else {
                Label("No audio kept", systemImage: "speaker.slash")
                    .font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
            }
            ForEach(Array(details.flatMap(\.quotes).prefix(hasAudio ? 2 : 3).enumerated()), id: \.offset) { _, quote in
                Text("“\(quote)”")
                    .font(.yap(17, relativeTo: .body))
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text([details.first?.conversationTitle, card.lastHeardAt.map { YapPeopleFormat.day($0) }, card.extent]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
        .yapEditorialCard(radius: 20)
        .contentShape(Rectangle())
    }

    private enum Direction { case yes, notAPerson, notSure }

    private func direction(_ move: CGSize, _ card: YapVoiceGroup) -> Direction? {
        if move.height < -Self.threshold, abs(move.height) > abs(move.width) { return .notSure }
        if move.width > Self.threshold, card.suggestion != nil { return .yes }
        return move.width < -Self.threshold ? .notAPerson : nil
    }

    private func swipe(_ card: YapVoiceGroup) -> some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { drag = $0.translation }
            .onEnded { value in
                let direction = direction(value.translation, card)
                withAnimation(.snappy(duration: 0.2)) { drag = .zero }
                switch direction {
                case .yes: people.accept()
                case .notAPerson: people.markNotAPerson()
                case .notSure: people.skip()
                case nil: break
                }
            }
    }

    @ViewBuilder private func swipeHint(_ card: YapVoiceGroup) -> some View {
        if let direction = direction(drag, card) {
            let text = switch direction {
            case .yes: "Yes, \(card.suggestion?.name ?? "")"
            case .notAPerson: "Not a person"
            case .notSure: "Not sure"
            }
            Text(text)
                .font(.yap(15, .semibold, relativeTo: .subheadline))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 12)
                .accessibilityHidden(true)
        }
    }

    // MARK: The answers

    @ViewBuilder private func answers(_ card: YapVoiceGroup) -> some View {
        if let suggestion = card.suggestion {
            VStack(spacing: 10) {
                Text("Sounds like \(suggestion.isSelf ? "you" : suggestion.name) · \(suggestion.percent)%")
                    .font(.yap(16, .semibold, relativeTo: .headline))
                Button(suggestion.isSelf ? "Yes, That’s Me" : "Yes, \(suggestion.name)") { people.accept() }
                    .buttonStyle(YapAccentButtonStyle(isWide: true))
                    .accessibilityIdentifier("quick_sort_accept")
            }
        } else {
            Text("Who is this?").font(.yap(16, .semibold, relativeTo: .headline))
        }
        VibeFlowLayout(spacing: 8, lineSpacing: 8) {
            Button("Me") { people.name(YapPeopleLibrary.selfName) }.accessibilityIdentifier("quick_sort_me")
            // The one it sounds like has the big button.
            ForEach(people.choices.filter { $0.personID != card.suggestion?.personID }) { candidate in
                Button(candidate.name) { people.name(candidate.name) }
            }
            Button("Someone New") {
                isNaming = true
                isTyping = true
            }
            .accessibilityIdentifier("quick_sort_new")
            Button("Not a Person") { people.markNotAPerson() }.accessibilityIdentifier("quick_sort_not_a_person")
        }
        .buttonStyle(YapMatteButtonStyle(height: 44))
        if isNaming {
            HStack(spacing: 8) {
                TextField("Their name", text: $name)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($isTyping)
                    .onSubmit(saveName)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("quick_sort_name")
                Button("Save", action: saveName)
                    .buttonStyle(YapAccentButtonStyle())
                    .disabled(YapSpeakerLabel.cleaned(name) == nil)
            }
            .onAppear { isTyping = true }
        }
        Button("Not Sure") { people.skip() }
            .font(.yap(15, relativeTo: .subheadline))
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .accessibilityIdentifier("quick_sort_not_sure")
    }

    private func saveName() {
        guard YapSpeakerLabel.cleaned(name) != nil else { return }
        people.name(name)
    }

    private func end(_ batch: YapQuickSortBatch<YapSortReceipt>) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle").font(.system(size: 48, weight: .light)).foregroundStyle(.green)
            Text(batch.summary)
                .font(.yap(19, .semibold, relativeTo: .title3))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("quick_sort_summary")
            if let problem = people.problem { YapPeopleProblem(text: problem) }
            if batch.canUndo {
                Text("You can undo these until the next batch begins.")
                    .font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Spacer()
            Button(people.hasMore ? "Sort More" : "Done") { people.endSorting(startNext: people.hasMore) }
                .buttonStyle(YapAccentButtonStyle(isWide: true))
                .accessibilityIdentifier("quick_sort_done")
            Button("Undo All") { people.undoAll() }
                .buttonStyle(YapMatteButtonStyle(height: 44))
                .disabled(!batch.canUndo)
                .accessibilityIdentifier("quick_sort_undo_all")
        }
        .padding(YapEditorialPalette.margin)
    }
}
