import SwiftUI
import YapCore

/// Settings → Privacy & Data → Privacy Lock Details: what the lock does, and the two things that can
/// be let through it. Both are off until somebody turns them on.
struct YapPrivacyLockDetailView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    private var isLocked: Bool { model.settings.privacyLockEnabled }

    var body: some View {
        Form {
            Section {
                Toggle("Privacy Lock", isOn: Binding(
                    get: { isLocked },
                    set: { model.setPrivacyLockEnabled($0) }
                ))
                .accessibilityIdentifier("privacy_lock_detail_switch")
                LabeledContent("Dictation runs on", value: place)
                    .accessibilityIdentifier("privacy_lock_detail_place")
            }

            Section {
                fact("eye.slash", "Hidden", "Transcripts, summaries, photos, and covers, in Yap, Yap Keyboard, widgets, and Live Activities.")
                fact("speaker.slash", "Stopped", "Read Aloud and meeting playback.")
                fact("arrow.up.forward.circle", "Not sent", "What you dictate and what is heard around you. Saved meetings, to be named or summed up.")
                fact("checkmark.circle", "Still works", "Dictation, on this iPhone. Syncing with your primary Mac.")
            } header: {
                Text("While It’s On")
            }

            Section {
                Toggle(isOn: model.settingBinding(\.lockAllowsPairedMacs)) {
                    choice("Your Macs", "Transcribe with their models.")
                }
                .yapSettingRow("privacy_lock_allow_macs")
                Toggle(isOn: model.settingBinding(\.lockAllowsComputeServers)) {
                    choice("Linux Servers", "Transcribe on yap server, which keeps nothing.")
                }
                .yapSettingRow("privacy_lock_allow_servers")
            } header: {
                Text("Allow While Locked")
            } footer: {
                Text("Only for what you dictate, never for Ambient Listening, meetings, or anything saved. With both off, no audio leaves this iPhone while Privacy Lock is on.\n\nIf Yap can’t read its settings, it acts as if Privacy Lock is on and both of these are off.")
            }
        }
        .yapSettingsPage()
        .navigationTitle("Privacy Lock Details")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Where the next dictation goes, as things are set now.
    private var place: String { sync.shownComputeRoute.macs.first?.macName ?? "This iPhone" }

    private func fact(_ symbol: String, _ title: String, _ detail: String) -> some View {
        Label {
            choice(title, detail)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func choice(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
