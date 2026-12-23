import SwiftUI

/// Quick Sort on the Mac: the batch on the left, the voice being asked about on the right. Every
/// answer has a key and a button.
struct QuickSortView: View {
    @ObservedObject var model: PeopleVoicesModel
    @Environment(\.colorScheme) private var scheme
    @FocusState private var hasKeys: Bool
    @FocusState private var isTyping: Bool
    @State private var isNaming = false
    @State private var name = ""
    @State private var isMerging = false

    var body: some View {
        if let batch = model.batch {
            HStack(spacing: 0) {
                queue(batch).frame(width: 190)
                Rectangle().fill(Surface.faintHairline(scheme)).frame(width: 0.5)
                VStack(spacing: 0) {
                    header(batch)
                    if let card = batch.current {
                        ScrollView { question(card).padding(18).frame(maxWidth: 560).frame(maxWidth: .infinity) }
                    } else {
                        end(batch)
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($hasKeys)
            .onAppear { hasKeys = true }
            .onKeyPress(phases: .down, action: pressed)
            .onChange(of: batch.index) { _, _ in stopTyping() }
            .onChange(of: batch.cards.count) { _, _ in stopTyping() }
        }
    }

    private func stopTyping() {
        isNaming = false
        isMerging = false
        name = ""
        hasKeys = true
    }

    private func pressed(_ press: KeyPress) -> KeyPress.Result {
        guard !isTyping else { return .ignored }
        guard press.modifiers.subtracting([.numericPad, .capsLock]).isEmpty else { return .ignored }
        if press.key == .escape {
            if isMerging { isMerging = false } else { model.endSorting() }
            return .handled
        }
        guard model.batch?.current != nil else {
            guard press.key == .return else { return .ignored }
            model.endSorting(startNext: hasMore)
            return .handled
        }
        switch press.key {
        case .space: model.tapClip()
        case .return: model.accept()
        case KeyEquivalent("n"):
            isNaming = true
            isTyping = true
        case KeyEquivalent("x"): model.markNotAPerson()
        case KeyEquivalent("m"): isMerging.toggle()
        case KeyEquivalent("s"): model.skip()
        default:
            guard let number = Int(press.characters), (1...9).contains(number) else { return .ignored }
            model.choose(number)
        }
        return .handled
    }

    // MARK: The batch

    private func queue(_ batch: YapQuickSortBatch<QuickSortDesk.Receipt>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(batch.cards.enumerated()), id: \.element.id) { index, card in
                    let isCurrent = index == batch.index
                    HStack(spacing: 7) {
                        Image(systemName: index < batch.index ? "checkmark.circle.fill" : isCurrent ? "waveform.circle.fill" : "circle")
                            .font(.system(size: 11))
                            .foregroundStyle(index < batch.index ? Color.green : isCurrent ? Palette.accent : Color.secondary.opacity(0.5))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(card.suggestion.map { "Sounds like \($0.isSelf ? "you" : $0.name)" } ?? "Unsorted voice")
                                .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular)).lineLimit(1)
                            Text(card.extent).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isCurrent ? Surface.wash(scheme) : .clear))
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
            }
            .padding(8)
        }
    }

    private func header(_ batch: YapQuickSortBatch<QuickSortDesk.Receipt>) -> some View {
        HStack(spacing: 8) {
            Text("Quick Sort").font(.system(size: 13, weight: .semibold))
            if !batch.isFinished {
                Text("\(batch.index + 1) of \(batch.cards.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            if model.isWorking { ProgressView().controlSize(.mini) }
            Spacer()
            Button("Undo") { model.undoLast() }
                .buttonStyle(MatteButtonStyle())
                .disabled(!batch.canUndo || model.isWorking)
                // In the name field ⌘Z is about what was typed.
                .keyboardShortcut(isNaming ? nil : KeyboardShortcut("z", modifiers: .command))
                .help("⌘Z")
            Button("Done") { model.endSorting() }.buttonStyle(MatteButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5) }
    }

    // MARK: The voice

    private func question(_ card: YapVoiceGroup) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            PeopleCard {
                VStack(alignment: .leading, spacing: 10) {
                    clip(card)
                    let voices = model.deck.voices(in: card)
                    let quotes = Array(voices.flatMap(\.quotes).prefix(model.clips.isEmpty ? 3 : 2))
                    ForEach(Array(quotes.enumerated()), id: \.offset) { _, quote in
                        Text("“\(quote)”").font(.system(size: 13)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    Text([voices.first?.conversationTitle, card.lastHeardAt.map { PeopleFormat.day($0) }, card.extent]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if let suggestion = card.suggestion {
                Text("Sounds like \(suggestion.isSelf ? "you" : suggestion.name) · \(suggestion.percent)%")
                    .font(.system(size: 13.5, weight: .semibold))
                Button { model.accept() } label: { keyed(suggestion.isSelf ? "Yes, that’s me" : "Yes, \(suggestion.name)", "↩") }
                    .buttonStyle(MatteButtonStyle(prominent: true))
            } else {
                Text("Who is this?").font(.system(size: 13.5, weight: .semibold))
            }
            FlowLayout(spacing: 8) {
                Button { model.choose(1) } label: { keyed("Me", "1") }
                ForEach(Array(model.choices.enumerated()), id: \.element.id) { index, candidate in
                    Button { model.choose(index + 2) } label: { keyed(candidate.name, "\(index + 2)") }
                }
            }
            .buttonStyle(MatteButtonStyle())
            if isNaming { nameField } else if isMerging { mergeList }
            HStack(spacing: 8) {
                Button { isNaming = true; isTyping = true } label: { keyed("Someone new", "N") }
                Button { model.markNotAPerson() } label: { keyed("Not a person", "X") }
                Button { isMerging.toggle() } label: { keyed("Merge", "M") }.disabled(model.mergeTargets.isEmpty)
                Button { model.skip() } label: { keyed("Not sure", "S") }
            }
            .buttonStyle(MatteButtonStyle())
            if let problem = model.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
        }
        .disabled(model.isWorking)
    }

    private func clip(_ card: YapVoiceGroup) -> some View {
        Group {
            if let clip = model.clip {
                let isPlaying = model.playingClip != nil
                Button { model.tapClip() } label: {
                    HStack(spacing: 9) {
                        Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                            .font(.system(size: 24)).foregroundStyle(Palette.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(max(1, Int((clip.sample.audioEnd - clip.sample.audioStart).rounded()))) s")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            Text(isPlaying ? "Space stops it" : model.clips.count > 1 ? "Space plays it again, then another one" : "Space plays it again")
                                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "Stop the clip" : "Play the clip")
            } else {
                PeopleNote(symbol: "speaker.slash", text: "No audio kept")
            }
        }
    }

    private func keyed(_ title: String, _ key: String) -> some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1)
            Text(key).font(.system(size: 10, weight: .semibold, design: .rounded)).opacity(0.55)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }

    private var nameField: some View {
        HStack(spacing: 8) {
            TextField("Their name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($isTyping)
                .onSubmit { model.name(name) }
                .onExitCommand { stopTyping() }
                .onAppear { isTyping = true }
            Button("Save") { model.name(name) }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .frame(maxWidth: 320)
    }

    private var mergeList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The same voice as").font(.system(size: 11)).foregroundStyle(.secondary)
            if model.mergeTargets.isEmpty {
                Text("There is no later voice in this batch.").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            ForEach(model.mergeTargets) { target in
                Button { model.merge(into: target.id) } label: {
                    Text(target.suggestion.map { "Sounds like \($0.isSelf ? "you" : $0.name)" } ?? model.deck.voices(in: target).first?.quotes.first ?? "Unsorted voice")
                        .lineLimit(1).truncationMode(.tail)
                }
                .buttonStyle(MatteButtonStyle(flexible: true))
            }
        }
    }

    // MARK: The end

    /// There are voices left that this batch did not have.
    private var hasMore: Bool {
        let done = Set(model.batch?.cards.flatMap(\.voices).map(\.id) ?? [])
        return model.contents.cards.contains { card in !card.voices.contains { done.contains($0.id) } }
    }

    private func end(_ batch: YapQuickSortBatch<QuickSortDesk.Receipt>) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle").font(.system(size: 28, weight: .light)).foregroundStyle(.green)
            Text(batch.summary).font(.system(size: 14, weight: .semibold))
            if let problem = model.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
            HStack(spacing: 8) {
                Button("Undo All") { model.undoAll() }.buttonStyle(MatteButtonStyle()).disabled(!batch.canUndo)
                Button(hasMore ? "Sort More" : "Done") { model.endSorting(startNext: hasMore) }.buttonStyle(MatteButtonStyle(prominent: true))
            }
            .disabled(model.isWorking)
            if batch.canUndo {
                Text("You can undo these until the next batch begins.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
