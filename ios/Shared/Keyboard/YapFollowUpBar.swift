import SwiftUI
import YapCore

/// What to say next, right after a message was sent: up to three chips in the suggestions' place, as
/// many as fit whole. Nothing here scrolls, for a swipe along the bar goes to whole sentences.
struct YapFollowUpBar: View {
    let chips: [YapFollowUp]
    let palette: YapKeyboardPalette
    let height: CGFloat
    let capsuleHeight: CGFloat
    /// A finger came down on a chip, or is gone again.
    let onPress: (Bool) -> Void
    let onTap: (Int) -> Void

    private static let spacing: CGFloat = 6

    var body: some View {
        HStack(spacing: 4) {
            // These come after what was sent, and are not the word being typed.
            Image(systemName: "arrowshape.turn.up.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 18)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                ForEach(Array((1...max(chips.count, 1)).reversed()), id: \.self) { count in row(count, isWhole: true) }
                // The likeliest alone, cut short.
                row(1, isWhole: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .frame(height: height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Follow-ups")
        .accessibilityIdentifier("yap_keyboard_follow_ups")
    }

    private func row(_ count: Int, isWhole: Bool) -> some View {
        HStack(spacing: Self.spacing) {
            ForEach(Array(chips.prefix(count).enumerated()), id: \.offset) { slot, chip in
                Button { onTap(slot) } label: {
                    Text(chip.text)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: isWhole, vertical: false)
                        .foregroundStyle(palette.activeCandidateLabel)
                        .padding(.horizontal, 11)
                        .frame(minWidth: 44)
                        .frame(height: capsuleHeight)
                        .background(
                            Capsule()
                                .fill(palette.activeCandidateFill)
                                .overlay(Capsule().strokeBorder(palette.divider, lineWidth: 0.5))
                        )
                        .frame(height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(YapFollowUpChipStyle(onPress: onPress))
                .accessibilityHint("Types this message")
                .accessibilityIdentifier("yap_keyboard_follow_up_\(slot)")
            }
        }
    }
}

/// Says when the finger came down: a tap is for what the bar showed as the thumb set out.
private struct YapFollowUpChipStyle: ButtonStyle {
    let onPress: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .onChange(of: configuration.isPressed) { _, isPressed in onPress(isPressed) }
    }
}

/// Between the field and everything that types into it by way of the keys: tells `YapFollowUpModel`
/// of each edit before the app gets it, for an app may answer at once.
@MainActor
final class YapFollowUpBridge: @preconcurrency YapTextInputBridge {
    private let field: any YapTextInputBridge
    private let model: YapFollowUpModel
    /// What goes in is typed or said by the user, and not pasted.
    var isUsersOwn = true

    init(_ field: any YapTextInputBridge, model: YapFollowUpModel) {
        self.field = field
        self.model = model
    }

    /// The field as the app shows it right now.
    var look: YapHostLook {
        let before = field.documentContextBeforeInput ?? ""
        let hasText = !before.isEmpty || field.hasText
        return YapHostLook(
            before: before,
            hasTextAfter: before.isEmpty && hasText && field.documentContextAfterInput?.isEmpty == false, hasText: hasText,
            selection: field.selectedText?.isEmpty == false ? .some : .none, documentID: field.documentIdentifier
        )
    }

    var documentContextBeforeInput: String? { field.documentContextBeforeInput }
    var documentContextAfterInput: String? { field.documentContextAfterInput }
    var selectedText: String? { field.selectedText }
    var hasText: Bool { field.hasText }
    var documentIdentifier: String? { field.documentIdentifier }
    var supportsMarkedText: Bool { field.supportsMarkedText }

    func insertText(_ text: String) {
        model.inserted(text, isUsersOwn: isUsersOwn)
        field.insertText(text)
    }

    func deleteBackward() {
        model.deleted()
        field.deleteBackward()
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        model.cursorMoved()
        field.adjustTextPosition(byCharacterOffset: offset)
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        model.marked(markedText)
        field.setMarkedText(markedText, selectedRange: selectedRange)
    }

    func unmarkText() {
        model.unmarked()
        field.unmarkText()
    }
}
