import SwiftUI
import YapCore

/// Settings → Sound Pack: the seven packs, and the sounds in the chosen one. Tapping a pack
/// chooses it and plays its press.
struct SoundPackSettingsView: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Form {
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

    private func row(_ pack: YapSoundPack) -> some View {
        let isSelected = model.settings.soundPack == pack
        return Button {
            model.setSoundPack(pack)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(pack.displayName)
                        .foregroundStyle(YapTheme.textPrimary)
                    Text(pack.subtitle)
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
        .accessibilityIdentifier("sound_pack_\(pack.rawValue)")
    }
}
