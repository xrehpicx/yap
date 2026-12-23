import AppKit
import SwiftUI

/// What of a meeting is to be found outside Yap: the two switches of System Surface.
struct SystemSurfaceSettings: View {
    @Binding var spotlight: Bool
    @Binding var folder: Bool
    let isVaultOn: Bool

    private static var hasSpotlight: Bool {
        if #available(macOS 15, *) { true } else { false }
    }

    var body: some View {
        Section {
            Toggle(isOn: $spotlight) {
                Text("Show meetings in Spotlight")
                Text(Self.hasSpotlight
                    ? "Titles and dates only, never what was said. Cleared when Privacy Lock comes on."
                    : "Needs macOS 15 or later.")
            }
            .disabled(!Self.hasSpotlight)

            Toggle(isOn: $folder) {
                Text("Keep copies in a Yap Meetings folder")
                Text("Transcripts and audio in your home folder, not encrypted: Finder, Spotlight, backups and other apps can read them. Taken away while Privacy Lock is on. Your own changes there are not kept.")
            }
            if folder, !isVaultOn {
                LabeledContent("~/\(MeetingsFolder.standard.lastPathComponent)") {
                    Button("Show in Finder") { NSWorkspace.shared.open(MeetingsFolder.standard) }
                        .buttonStyle(MatteButtonStyle())
                }
            }
        } header: {
            Text("Finder & Spotlight")
        } footer: {
            Text(isVaultOn
                ? "Nothing is shown outside Yap while the Ambient Vault is on."
                : "Ambient moments and meetings where somebody muted themselves are left out. Audio is left out when you dictated during the meeting.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }
}
