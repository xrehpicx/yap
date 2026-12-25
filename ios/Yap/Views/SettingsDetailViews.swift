import SwiftUI
import UIKit
import YapCore

// MARK: - Ambient Alerts

/// Settings → Ambient & Meetings → Sound & Mention Notifications: a notification when a watched word is said or a watched sound
/// is heard while Yap is listening. iOS is asked for permission when the first alert is
/// switched on here, and not before.
struct AmbientAlertsView: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var notifier = YapLocalNotifier.shared
    @Environment(\.openURL) private var openURL

    /// What is in the field, saved as it is typed.
    @State private var watchWords: String = ""

    private var alerts: YapAmbientAlertSettings {
        model.settings.ambientAlerts
    }

    private func update(_ change: (inout YapAmbientAlertSettings) -> Void) {
        var next = alerts
        change(&next)
        model.setAmbientAlerts(next)
    }

    var body: some View {
        Form {
            if alerts.needsNotifications, notifier.permission == .denied {
                Section {
                    Label("Notifications are turned off for Yap.", systemImage: "bell.slash")
                        .foregroundStyle(.secondary)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .accessibilityIdentifier("alerts_open_settings")
                }
            }

            Section {
                Toggle("Mention Alerts", isOn: Binding(
                    get: { alerts.mentionAlertsEnabled },
                    set: { isOn in update { $0.mentionAlertsEnabled = isOn } }
                ))
                .yapSettingRow("alerts_mention_toggle")

                if alerts.mentionAlertsEnabled {
                    // One line, so Return finishes instead of adding a line break.
                    TextField("Your name, urgent", text: $watchWords)
                        .submitLabel(.done)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Words to listen for")
                        .accessibilityIdentifier("alerts_watch_words")
                        .onChange(of: watchWords) { _, newValue in
                            update { $0.watchWords = newValue }
                        }
                }
            } header: {
                Text("Mentions")
            } footer: {
                Text(mentionFooter)
            }

            Section {
                Toggle("Sound Alerts", isOn: Binding(
                    get: { alerts.soundAlertsEnabled },
                    set: { isOn in update { $0.soundAlertsEnabled = isOn } }
                ))
                .yapSettingRow("alerts_sound_toggle")

                if alerts.soundAlertsEnabled {
                    ForEach(YapSoundAlertCategory.allCases) { category in
                        categoryRow(category)
                    }
                }
            } header: {
                Text("Sounds")
            } footer: {
                Text(soundFooter)
            }

            Section {
            } footer: {
                Text("Alerts are worked out on this iPhone while Ambient Listening or a meeting recording is on. Each one stays quiet for 45 seconds after it fires. With Privacy Lock on, a notification never shows what was said.")
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .yapSettingsPage()
        .navigationTitle("Ambient Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            watchWords = alerts.watchWords
        }
        .task {
            await notifier.refresh()
        }
    }

    private var mentionFooter: String {
        guard alerts.mentionAlertsEnabled else {
            return "Get a notification when a word you choose, like your name, is said."
        }
        let count = alerts.parsedWatchWords.count
        if count == 0 {
            return "Add the words to listen for, separated by commas."
        }
        return "Listening for \(count) \(count == 1 ? "word" : "words"). Separate words with commas."
    }

    private var soundFooter: String {
        guard YapNeuralPipeline.isBundled(.soundTagger) else {
            return "Sound detection isn't included in this build of Yap."
        }
        return "Get a notification when one of these sounds is heard, even when nobody is talking."
    }

    private func categoryRow(_ category: YapSoundAlertCategory) -> some View {
        let isOn = alerts.soundCategories.contains(category)
        return Button {
            YapHaptics.light()
            update { settings in
                if isOn {
                    settings.soundCategories.remove(category)
                } else {
                    settings.soundCategories.insert(category)
                }
            }
        } label: {
            HStack(spacing: 12) {
                Label {
                    Text(category.displayName)
                        .foregroundStyle(YapTheme.textPrimary)
                } icon: {
                    Image(systemName: category.symbolName)
                        .symbolVariant(.none)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                // Orange marks what is selected, as everywhere else in Settings.
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(YapTheme.accent)
                    .opacity(isOn ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("alerts_sound_\(category.rawValue)")
    }
}

// MARK: - Vocabulary

struct VocabularySettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @State private var spoken: String = ""
    @State private var replacement: String = ""

    private var canAdd: Bool {
        !spoken.trimmingCharacters(in: .whitespaces).isEmpty &&
        !replacement.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        Form {
            Section {
                TextField("When I say", text: $spoken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("vocab_spoken_field")
                TextField("Write", text: $replacement)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("vocab_replacement_field")
                Button {
                    model.addVocabulary(spoken: spoken, replacement: replacement)
                    spoken = ""
                    replacement = ""
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .disabled(!canAdd)
                .accessibilityIdentifier("vocab_add_button")
            } header: {
                Text("New Word")
            } footer: {
                Text("For names and terms the recognizer gets wrong, like “tail scale” → Tailscale.")
            }

            Section {
                if model.settings.activeVocabulary.isEmpty {
                    Text("No words yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.settings.activeVocabulary) { entry in
                        LabeledContent(entry.spokenForm, value: entry.replacement)
                    }
                    .onDelete { offsets in
                        let entries = model.settings.activeVocabulary
                        for index in offsets {
                            model.removeVocabulary(id: entries[index].id)
                        }
                    }
                }
            } header: {
                Text("Words")
            }
        }
        .navigationTitle("Vocabulary")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !model.settings.activeVocabulary.isEmpty {
                EditButton()
            }
        }
    }
}

// MARK: - Snippets

struct SnippetsSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @State private var label: String = ""
    @State private var trigger: String = ""
    @State private var expansion: String = ""

    private var canAdd: Bool {
        ![label, trigger, expansion].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $label)
                TextField("When I say", text: $trigger)
                    .textInputAutocapitalization(.never)
                TextField("Insert", text: $expansion, axis: .vertical)
                    .lineLimit(1...4)
                Button {
                    model.addSnippet(label: label, trigger: trigger, expansion: expansion)
                    label = ""
                    trigger = ""
                    expansion = ""
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .disabled(!canAdd)
            } header: {
                Text("New Snippet")
            } footer: {
                Text("Say the phrase while dictating, or tap the snippet in Yap Keyboard.")
            }

            Section {
                if model.settings.activeSnippets.isEmpty {
                    Text("No snippets yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.settings.activeSnippets) { snippet in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(snippet.label)
                            Text("“\(snippet.trigger)”")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Text(snippet.expansion)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { offsets in
                        let snippets = model.settings.activeSnippets
                        for index in offsets {
                            model.removeSnippet(id: snippets[index].id)
                        }
                    }
                }
            } header: {
                Text("Snippets")
            }
        }
        .navigationTitle("Snippets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !model.settings.activeSnippets.isEmpty {
                EditButton()
            }
        }
    }
}

// MARK: - Learned Corrections

/// Settings → Learned Corrections: the sound-alikes Yap for Mac has learned from the edits
/// made after dictating, synced here so the iPhone's dictations get them too. Forgetting one
/// turns it off on the Mac as well.
struct LearnedCorrectionsView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        Group {
            if model.learnedCorrections.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .navigationTitle("Learned Corrections")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            // In a task of its own: the list redraws when the sync lands, and SwiftUI
            // cancels a refresh action whose view was redrawn.
            let sync = sync
            await Task { await sync.syncNow(full: false) }.value
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(model.learnedCorrections) { correction in
                    LearnedCorrectionRow(correction: correction)
                        // A full swipe is not enough: forgetting also mutes it on the Mac.
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                YapHaptics.light()
                                withAnimation {
                                    model.forgetLearnedCorrection(correction)
                                }
                            } label: {
                                Label("Forget", systemImage: "trash")
                            }
                            .tint(.red)
                            .accessibilityIdentifier("learned_forget_button")
                        }
                }
            } footer: {
                Text(footer)
            }
        }
        .accessibilityIdentifier("learned_corrections_list")
    }

    private var footer: String {
        let mac = sync.state.macName ?? "your Mac"
        return "Yap learns these on \(mac) from the edits you make after dictating. Swipe one to forget it. It is then turned off on \(mac) too, and Yap won't learn it again by itself."
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Learned Corrections", systemImage: "wand.and.stars")
        } description: {
            Text(sync.isPaired
                ? "When you fix a word after dictating on your Mac, Yap learns it and brings it here."
                : "Yap for Mac learns from the words you fix after dictating. Pair your Mac to bring what it has learned to this iPhone.")
        } actions: {
            if !sync.isPaired {
                NavigationLink {
                    MacSyncView()
                } label: {
                    Text("Pair Mac")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("learned_pair_mac")
            }
        }
        .accessibilityIdentifier("learned_corrections_empty")
    }
}

private struct LearnedCorrectionRow: View {
    let correction: YapLearnedCorrection

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(correction.heard)
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text(correction.intended)
                        .fontWeight(.medium)
                }
                .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let kind = correction.kind {
                Text(kind.displayLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    /// A contextual correction says where it applies; the others apply everywhere.
    private var detail: String? {
        guard correction.isContextual else { return nil }
        let words = (correction.contextBefore + correction.contextAfter).prefix(4)
        return words.isEmpty ? "Only where the sentence fits" : "Near " + words.joined(separator: ", ")
    }

    private var spoken: String {
        var parts = ["\(correction.heard) becomes \(correction.intended)"]
        if let kind = correction.kind { parts.append(kind.displayLabel) }
        if let detail { parts.append(detail) }
        return parts.joined(separator: ", ")
    }
}
