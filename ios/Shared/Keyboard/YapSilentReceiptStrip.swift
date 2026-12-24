import SwiftUI
import YapCore

/// What Yap has just written, on the bar until the next key. The words that were not typed are
/// tinted, and those that would change the meaning if they were wrong have a chip after them: a tap
/// puts in the next thing the word may be. Tapping the sentence closes it.
///
/// In the app the text is plain: the tint is only ever here.
struct YapSilentReceiptStrip: View {
    let edit: YapSilentEdit
    @ObservedObject var silent: YapSilentTypingCoordinator
    let palette: YapKeyboardPalette
    let height: CGFloat

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        GeometryReader { bar in
            HStack(spacing: 6) {
                sentence
                // On a narrow keyboard the chips are pushed along, and the sentence can still be read.
                if !edit.chips.isEmpty { checks.frame(maxWidth: bar.size.width * 0.56).fixedSize(horizontal: true, vertical: false) }
            }
            .padding(.horizontal, 12)
            .frame(width: bar.size.width)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_silent_receipt")
    }

    private var checks: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(edit.chips) { check in
                    chip(check.word, Self.symbol(of: check.kind)) { silent.chooseNext(for: check) }
                        .accessibilityLabel("Check “\(check.word)”")
                        .accessibilityHint(check.alternates.first.map { "Changes it to “\($0)”" } ?? "")
                        .accessibilityIdentifier("yap_silent_check_\(check.id)")
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .yapWithoutScrollEdgeEffect()
    }

    private var sentence: some View {
        Button { silent.closeReceipt() } label: {
            text
                .font(.system(size: 14))
                .lineLimit(1)
                // The end is where the cursor is.
                .truncationMode(.head)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Yap wrote: \(edit.inserted)")
        .accessibilityHint("Delete brings back what you typed")
    }

    /// The words one after another. A lane that did not say which are new has them all in one color.
    private var text: Text {
        guard !edit.words.isEmpty else { return Text(edit.inserted).foregroundColor(palette.candidateLabel) }
        return edit.words.enumerated().reduce(Text(verbatim: "")) { line, word in
            let space = word.offset == 0 ? "" : " "
            let piece = Text(verbatim: word.element.text)
            // Heavier as well: the tint alone is not for every eye.
            let isPlain = contrast == .increased
            return line + Text(verbatim: space) + (word.element.isAdded
                ? piece.foregroundColor(isPlain ? palette.label : YapTheme.accent).fontWeight(.semibold).underline(isPlain)
                : piece.foregroundColor(palette.candidateLabel))
        }
    }

    private func chip(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.activeCandidateLabel)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: min(34, max(height - 10, 22)))
                .background(Capsule().fill(palette.activeCandidateFill))
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private static func symbol(of kind: YapSilentSafetyChip.Kind) -> String {
        switch kind {
        case .name: return "person"
        case .time: return "clock"
        case .negation: return "exclamationmark.circle"
        }
    }
}

extension YapSilentTypingCoordinator {
    /// A safety chip was tapped: another word takes the place of the one it is about.
    func chooseNext(for chip: YapSilentSafetyChip) {
        guard let shorthand = lanes.lazy.compactMap({ $0 as? YapShorthandLane }).first else { return }
        shorthand.chooseNext(for: chip)
    }
}
