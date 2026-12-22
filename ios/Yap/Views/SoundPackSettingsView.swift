import SwiftUI
import YapCore

/// Settings → Sound Pack: the deck's own pack, the seven to choose from, and the sounds in the
/// chosen one. Tapping a pack chooses it and plays its press.
struct SoundPackSettingsView: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Form {
            Section {
                matchDeckRow
            } footer: {
                Text("The sounds change with the hardware deck.")
            }
            Section {
                ForEach(YapSoundPack.allCases) { pack in
                    row(pack)
                }
            }
            Section {
                HStack(spacing: 10) {
                    ForEach(YapSoundCue.allCases) { cue in
                        Button {
                            model.previewSound(cue)
                        } label: {
                            Text(cue.displayName)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("sound_preview_\(cue.rawValue)")
                    }
                }
                .tint(.primary)
            } header: {
                Text("Preview")
            } footer: {
                Text("Press starts a recording and Release ends it. Latch starts a hands-free dictation.")
            }
        }
        .navigationTitle("Sound Pack")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var isFollowingDeck: Bool {
        model.settingsState.overrides.isFollowingDeck(.soundPack)
    }

    private var matchDeckRow: some View {
        let deck = model.settings.hardwareDeckStyle
        return row(
            "Match Deck",
            detail: "\(YapHardwareSet.companion(for: deck).soundPack.displayName), with \(deck.displayName)",
            isSelected: isFollowingDeck, identifier: "sound_pack_match_deck"
        ) {
            choose(nil)
        }
    }

    private func row(_ pack: YapSoundPack) -> some View {
        row(
            pack.displayName, detail: pack.subtitle,
            isSelected: !isFollowingDeck && model.settings.soundPack == pack,
            identifier: "sound_pack_\(pack.rawValue)"
        ) {
            choose(pack)
        }
    }

    /// `nil` matches the deck.
    private func choose(_ pack: YapSoundPack?) {
        model.changeSettings { $0.selectSoundPack(pack) }
        model.previewSound(.press)
    }

    private func row(
        _ title: String, detail: String, isSelected: Bool, identifier: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(YapTheme.textPrimary)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if isSelected {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(YapTheme.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(identifier)
    }
}
