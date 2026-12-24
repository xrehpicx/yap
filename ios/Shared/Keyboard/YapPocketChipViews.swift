import SwiftUI
import YapCore

/// What a lane offers at the start of the bar: a Pocket draft by its label, or a reply.
///
/// A chip says whom or what a draft is about, and never what is in it: whoever looks over a shoulder
/// reads one word.
struct YapSilentChipSlot: View {
    @ObservedObject var silent: YapSilentTypingCoordinator
    let palette: YapKeyboardPalette
    let height: CGFloat
    let feedback: YapKeyboardFeedbackController

    var body: some View {
        ForEach(silent.chips) { chip in
            Button {
                feedback.barTap()
                silent.tap(chip)
            } label: {
                Label(chip.title, systemImage: chip.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.activeCandidateLabel)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: 128)
                    .frame(height: min(34, max(height - 10, 22)))
                    .background(Capsule().fill(palette.activeCandidateFill))
                    .frame(height: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
            .accessibilityLabel(chip.action == .pocket ? "Pocket Draft, \(chip.title)" : chip.title)
            .accessibilityHint(Self.hint(for: chip.action))
            .accessibilityIdentifier("yap_silent_chip_\(chip.id)")
        }
    }

    private static func hint(for action: YapGestureAction) -> String {
        switch action {
        case .pocket: return "Puts the draft in"
        case .replyPad: return "Reads what you copied, and opens the Reply Pad"
        default: return ""
        }
    }
}

/// The Pocket as the keyboard has it: labels, and nothing of what the drafts say.
@MainActor
final class YapPocketPanelModel: ObservableObject {
    @Published var matcher = YapPocketMatcher()

    var entries: [YapPocketEntry] { matcher.entries }
}

/// Every draft in the Pocket, in the keys' place, for whoever forgot what it was called.
struct YapPocketPanel: View {
    @ObservedObject var pocket: YapPocketPanelModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let insert: (UUID) -> Void

    private static let columns = [GridItem(.adaptive(minimum: 132), spacing: 6)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Self.columns, spacing: 6) {
                ForEach(pocket.entries) { entry in
                    Button {
                        feedback.barTap()
                        insert(entry.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.label)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(palette.keyLabel)
                            Text(entry.createdAt, format: .relative(presentation: .named))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.keySecondaryLabel)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .padding(.horizontal, 12)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.key))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Puts the draft in")
                    .accessibilityIdentifier("yap_pocket_draft")
                }
            }
            .padding(6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .yapWithoutScrollEdgeEffect()
    }
}
