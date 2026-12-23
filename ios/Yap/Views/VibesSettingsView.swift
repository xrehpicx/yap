import SwiftUI
import YapCore

/// Settings → Vibes & Visual Capture: what happens to the photos taken in Yap, and what is
/// read off a conversation besides its words.
struct VibesSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        Form {
            Section {
                Toggle("Real-Photo Day Covers", isOn: model.settingBinding(\.useRealPhotoDayCovers))
                    .yapSettingRow("vibes_settings_photo_covers")
                Toggle("Automatic Text Recognition (OCR)", isOn: model.settingBinding(\.visualCaptureAutoOCR))
                    .yapSettingRow("vibes_settings_auto_ocr")
                Toggle("Sync Visual Captures to Paired Mac", isOn: model.settingBinding(\.syncVisualMediaToMac))
                    .yapSettingRow("vibes_settings_sync_media")
                Toggle("Save Snaps to Photos", isOn: model.settingBinding(\.saveSnapsToPhotos))
                    .yapSettingRow("vibes_settings_save_to_photos")
            } header: {
                Text("Day Covers & Visual Capture")
            } footer: {
                Text(captureFooter)
            }

            Section {
                Toggle("Day Look", isOn: model.settingBinding(\.dayLookEnabled))
                    .yapSettingRow("vibes_settings_day_look")
                Toggle("Look Off for Documents", isOn: model.settingBinding(\.lookOffForDocuments))
                    .yapSettingRow("vibes_settings_look_off_documents")
                Toggle("Glimpse", isOn: model.settingBinding(\.glimpseEnabled))
                    .yapSettingRow("vibes_settings_glimpse")
                Toggle("Snap Context", isOn: model.settingBinding(\.snapContextEnabled))
                    .yapSettingRow("vibes_settings_snap_context")
                Toggle("Snap Paste", isOn: model.settingBinding(\.snapPasteEnabled))
                    .yapSettingRow("vibes_settings_snap_paste")
                Toggle("Day Chord", isOn: model.settingBinding(\.dayChordEnabled))
                    .yapSettingRow("vibes_settings_day_chord")
            } header: {
                Text("Look & Snaps")
            } footer: {
                Text("Day Look shows photos and clips in the gentle colors of their day. The photo itself is never changed: touch and hold one to see the original. Whiteboards, documents and anything else with writing on it stay as they are while Look Off for Documents is on.\n\nGlimpse, Snap Context, Snap Paste and Day Chord are on their way.")
            }

            Section {
                Toggle("Sound Tagging", isOn: model.settingBinding(\.soundTaggingEnabled))
                    .yapSettingRow("vibes_settings_sound_tagging")
                Toggle("Mood Analysis", isOn: model.settingBinding(\.moodAnalysisEnabled))
                    .yapSettingRow("vibes_settings_mood_analysis")
            } header: {
                Text("Audio Intelligence")
            } footer: {
                Text("Sound Tagging notes sounds like laughter, applause or a doorbell beside what was said. Mood Analysis reads a mood off each turn. Both are worked out on this iPhone, and turning one off only affects what is captured from then on.")
            }
        }
        .yapSettingsPage()
        .navigationTitle("Vibes & Visual Capture")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var captureFooter: String {
        var text = "Whiteboards, slides and moments captured with Snap Whiteboard appear on your timeline, and can be the cover of their day in Vibes."
        // Off, a photo can still be chosen as a cover. It is not shown as one.
        if !model.settings.useRealPhotoDayCovers {
            text = "Whiteboards, slides and moments captured with Snap Whiteboard appear on your timeline. With Real-Photo Day Covers off, Vibes shows each day’s painted cover or its colors, never a photo."
        }
        if model.settings.privacyLockEnabled {
            text += " While Privacy Lock is on, no photo is sent to a Mac or saved to Photos."
        } else if !sync.isPaired {
            text += " Photos stay on this iPhone until a Mac is paired."
        }
        return text
    }
}
