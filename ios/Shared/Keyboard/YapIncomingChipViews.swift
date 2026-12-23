import SwiftUI
import UIKit
import YapCore

// MARK: - The Clipboard

/// The system's clipboard for the chip. What kind of thing is there is asked with
/// `detectPatterns`, which shows it to nobody: iOS puts up no "Pasted from" for it.
@MainActor
final class YapSystemIncomingClipboard: YapIncomingClipboard {
    var changeCount: Int { UIPasteboard.general.changeCount }

    func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>, Bool) -> Void) {
        let isConcealed = YapKeyboardPasteboard.types.contains(where: YapClipboardSafety.isConcealed)
        guard !isConcealed else { return answer([], true) }
        UIPasteboard.general.detectPatterns(for: [\.probableWebURL, \.phoneNumbers, \.number]) { result in
            var found: Set<YapClipboardPattern> = []
            if case .success(let patterns) = result {
                if patterns.contains(\.probableWebURL) { found.insert(.webURL) }
                if patterns.contains(\.phoneNumbers) { found.insert(.phoneNumber) }
                if patterns.contains(\.number) { found.insert(.number) }
            }
            DispatchQueue.main.async { [found] in
                MainActor.assumeIsolated { answer(found, false) }
            }
        }
    }

    /// Off the main thread: iOS may ask the user first.
    func read(_ answer: @escaping @MainActor (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let text = YapKeyboardPasteboard.text()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { answer(text) }
            }
        }
    }
}

// MARK: - The Chip

/// The chip at the start of the bar: a capsule that types what it is about, and a small cross
/// that says no.
struct YapIncomingChipBar: View {
    let chip: YapIncomingChip
    let palette: YapKeyboardPalette
    let height: CGFloat
    let capsuleHeight: CGFloat
    let onUse: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onUse) {
                HStack(spacing: 6) {
                    Image(systemName: chip.symbolName)
                        .font(.system(size: 13, weight: .semibold))
                    Text(chip.title)
                        .font(.system(size: 15))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(palette.activeCandidateLabel)
                .padding(.horizontal, 12)
                .frame(height: capsuleHeight)
                .background(Capsule().fill(palette.activeCandidateFill))
                .frame(height: height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(chip.label)
            .accessibilityValue(chip.title == chip.label ? "" : chip.title)
            .accessibilityHint("Types it at the cursor")
            .accessibilityIdentifier(Self.identifier(of: chip))
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.secondaryLabel)
                    .frame(width: 32, height: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier(Self.identifier(of: chip) + "_dismiss")
        }
        .padding(.leading, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    static func identifier(of chip: YapIncomingChip) -> String {
        if case .mac = chip.source { return "yap_keyboard_mac_chip" }
        return "yap_keyboard_incoming_chip"
    }
}

/// The same chip once the user types on: its symbol alone, before the suggestions, which have
/// the room again.
struct YapTuckedChipKey: View {
    static let width: CGFloat = 38

    let chip: YapIncomingChip
    let palette: YapKeyboardPalette
    let height: CGFloat
    let capsuleHeight: CGFloat
    let onUse: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onUse) {
            Image(systemName: chip.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.activeCandidateLabel)
                .frame(width: Self.width - 6, height: capsuleHeight)
                .background(Capsule().fill(palette.activeCandidateFill))
                .frame(width: Self.width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button("Dismiss", systemImage: "xmark", action: onDismiss) }
        .accessibilityLabel(chip.label)
        .accessibilityValue(chip.title == chip.label ? "" : chip.title)
        .accessibilityAction(named: "Dismiss", onDismiss)
        .accessibilityIdentifier("yap_keyboard_incoming_chip_tucked")
    }
}
