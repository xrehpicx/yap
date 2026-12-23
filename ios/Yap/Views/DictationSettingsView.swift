import SwiftUI
import YapCore

/// Settings → Dictation & Correction: where a dictation goes, how it is cleaned up, and the
/// words and phrases Yap has been taught.
struct DictationSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @ObservedObject private var translation = YapOfflineTranslationService.shared

    var body: some View {
        Form {
            deliverySection
            translationSection
            raiseSection
            formattingSection
            fineTuneSection
            personalizationSection
        }
        .yapSettingsPage()
        .navigationTitle("Dictation & Correction")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Output & Delivery

    private var deliverySection: some View {
        Section {
            Toggle("Copy Dictations to Clipboard", isOn: model.settingBinding(\.autoCopyDictations))
                .yapSettingRow("settings_auto_copy")

            if sync.isPaired {
                Toggle("Auto-Paste to Paired Mac", isOn: model.settingBinding(\.autoPasteToMacEnabled))
                    .yapSettingRow("settings_auto_paste")
            } else {
                NavigationLink(value: YapSettingsRoute.macSync) {
                    LabeledContent("Auto-Paste to Paired Mac", value: "Pair a Mac first")
                }
                .yapSettingRow("settings_auto_paste")
            }

            Picker("Stay Ready For", selection: Binding(
                get: { model.settings.bridgeKeepWarmMinutes },
                set: { model.setKeepWarmMinutes($0) }
            )) {
                ForEach(YapSettings.keepWarmChoices, id: \.self) { minutes in
                    Text(YapSettings.keepWarmLabel(minutes)).tag(minutes)
                }
            }
            .yapSettingRow("settings_keep_warm")
        } header: {
            Text("Output & Delivery")
        } footer: {
            Text(deliveryFooter)
        }
    }

    private var deliveryFooter: String {
        let stayReady = "Stay Ready For is how long the microphone is kept ready for Yap Keyboard after it was last used. Every dictation starts the time over."
        guard sync.isPaired else { return stayReady }
        let mac = sync.state.macName ?? "your Mac"
        return "Auto-Paste puts what you dictate from the Action Button into whatever you’re typing in on \(mac). It’s always copied on this iPhone too. \(stayReady)"
    }

    // MARK: - Translation

    /// Speak one language, paste another. The packs are Apple's, and only the button here
    /// downloads one.
    private var translationSection: some View {
        Section {
            Toggle("Translate My Dictations", isOn: $translation.dictation.isEnabled)
                .disabled(!YapAppleOfflineTranslator.isSupported)
                .yapSettingRow("settings_dictation_translation")
            YapDictationTranslationRows()
        } header: {
            Text("Translation")
        } footer: {
            Text(YapAppleOfflineTranslator.isSupported
                ? "Speak one language and paste another. It works offline, on this iPhone, with language packs you have installed. Without the pack, or with Privacy Lock on, your words are pasted as you said them."
                : "Translating on this iPhone needs iOS 18 or later.")
        }
    }

    // MARK: - Raise to Talk

    private var raiseSection: some View {
        Section {
            Toggle("Raise to Talk", isOn: model.settingBinding(\.raiseToTalk))
                .yapSettingRow("settings_raise_to_talk")
        } header: {
            Text("Raise to Talk")
        } footer: {
            Text("With the Dictation page open, lift your iPhone to your ear to dictate and lower it to finish. The screen turns off while something covers the top of your iPhone. It doesn’t start while Privacy Lock is on or while audio is playing.")
        }
    }

    // MARK: - Formatting & Repair

    private var formattingSection: some View {
        Section {
            Toggle("Neural Formatting & Repair", isOn: model.settingBinding(\.neuralFormattingEnabled))
                .yapSettingRow("settings_neural_formatting")
            Toggle("AI Dictation Polish", isOn: model.settingBinding(\.smartRewriteEnabled))
                .yapSettingRow("settings_ai_polish")
        } header: {
            Text("Formatting & Repair")
        } footer: {
            Text("Neural Formatting and AI Dictation Polish run on this iPhone, or on a paired Mac when Compute sends a dictation there, and a polish that changes what you said is thrown away.")
        }
    }

    /// The four stages every dictation goes through first, in the order they run.
    private var fineTuneSection: some View {
        YapFineTuneSection(page: .dictation) {
            stage(1, "Remove Filler Words", isOn: model.settingBinding(\.formatting.removeFillerWords))
                .yapSettingRow("settings_stage_fillers")
            stage(2, "Clean Up Restarts", isOn: model.settingBinding(\.formatting.cleanSelfRepairs))
                .yapSettingRow("settings_stage_restarts")
            stage(3, "Smart Punctuation", isOn: model.settingBinding(\.formatting.smartPunctuation))
                .yapSettingRow("settings_stage_punctuation")
            stage(4, "Auto-Capitalization", isOn: model.settingBinding(\.formatting.autoCapitalize))
                .yapSettingRow("settings_stage_capitalization")
        } footer: {
            Text("Restarts are phrases like “at 3, wait no, 4”. Yap keeps the correction. These run before Neural Formatting, in this order.")
        }
    }

    private func stage(_ number: Int, _ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: "\(number).circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel("Stage \(number), \(title)")
    }

    // MARK: - Personalization

    private var personalizationSection: some View {
        Section {
            NavigationLink {
                VocabularySettingsView()
            } label: {
                LabeledContent {
                    Text("\(model.settings.activeVocabulary.count)")
                        .monospacedDigit()
                } label: {
                    YapRowLabel("Personal Vocabulary", systemImage: "character.book.closed")
                }
            }
            .accessibilityIdentifier("settings_vocabulary")

            NavigationLink {
                LearnedCorrectionsView()
            } label: {
                LabeledContent {
                    Text("\(model.learnedCorrections.count)")
                        .monospacedDigit()
                } label: {
                    YapRowLabel("Learned Corrections", systemImage: "wand.and.stars")
                }
            }
            .accessibilityIdentifier("settings_learned_corrections")

            NavigationLink {
                SnippetsSettingsView()
            } label: {
                LabeledContent {
                    Text("\(model.settings.activeSnippets.count)")
                        .monospacedDigit()
                } label: {
                    YapRowLabel("Snippets", systemImage: "text.badge.plus")
                }
            }
            .accessibilityIdentifier("settings_snippets")
        } header: {
            Text("Personalization")
        } footer: {
            Text("Vocabulary, snippets and learned corrections sync with your Mac.")
        }
    }
}
