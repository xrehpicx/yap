import SwiftUI
import UniformTypeIdentifiers
import YapCore

/// Settings → Privacy & Data: Privacy Lock, the diagnostic log, and what is kept on this
/// iPhone.
struct PrivacySettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @ObservedObject private var visual = YapVisualCaptureService.shared
    /// Looked up once the page is up: the disk is not read while it is being drawn.
    @State private var hasDiagnosticLog = true

    @State private var isConfirmingClearHistory = false
    @State private var isConfirmingClearTimeline = false

    private var hasTimeline: Bool {
        !model.turns.isEmpty || !model.bookmarks.isEmpty || !visual.moments.isEmpty
    }

    private var isLocked: Bool {
        model.settings.privacyLockEnabled
    }

    var body: some View {
        Form {
            lockSection
            diagnosticsSection
            YapResourceUsageSection()
            exportSection
            clearSection
        }
        .navigationTitle("Privacy & Data")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Privacy Lock

    private var lockSection: some View {
        Section {
            // The one Privacy Lock switch. It goes through the model, which stops a summary
            // being read aloud and redraws Live Activities the moment it is turned on.
            Toggle("Privacy Lock", isOn: Binding(
                get: { model.settings.privacyLockEnabled },
                set: { model.setPrivacyLockEnabled($0) }
            ))
            .accessibilityIdentifier("settings_privacy_lock")
        } header: {
            Text("Privacy Lock")
        } footer: {
            Text(lockFooter)
        }
    }

    /// What Privacy Lock hides, and, while a paired Mac may be sent what is dictated, that
    /// the lock is not what decides that.
    private var lockFooter: String {
        guard sync.computeRoute.usesMac else { return YapPrivacyLock.explanation }
        return "\(YapPrivacyLock.explanation) It doesn’t change where audio is processed: Mac Compute sends what you dictate to your own paired Mac. To keep audio on this iPhone, choose This iPhone Only in Compute & Streaming."
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        Section {
            Toggle("Sync Diagnostic Logs to Mac", isOn: model.settingBinding(\.syncDiagnosticLogsToMac))
                .accessibilityIdentifier("privacy_sync_diagnostics")

            ShareLink(item: YapDiagnosticLog.shared.fileURL) {
                Label("Share Diagnostic Log", systemImage: "square.and.arrow.up")
            }
            // Nothing has been logged yet on a first launch.
            .disabled(!hasDiagnosticLog)
            .task {
                hasDiagnosticLog = await Task.detached {
                    FileManager.default.fileExists(atPath: YapDiagnosticLog.shared.fileURL.path)
                }.value
            }
            .accessibilityIdentifier("privacy_share_diagnostics")
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("The log holds timings and the health of each part of Yap. It never includes what you said, a transcript or audio. Resource usage goes to your Mac with it.")
        }
    }

    // MARK: - Export

    private var exportSection: some View {
        Section {
            ShareLink(
                item: YapHistoryExport(history: model.history, turns: model.turns),
                preview: SharePreview("Yap History", image: Image(systemName: "doc.text"))
            ) {
                Label("Export History & Transcripts", systemImage: "doc.text")
            }
            .disabled(isLocked || (model.history.isEmpty && model.turns.isEmpty))
            .accessibilityIdentifier("privacy_export")
        } header: {
            Text("Your Data")
        } footer: {
            Text(isLocked
                ? "Turn Privacy Lock off to export what was said."
                : "A text file of your dictations and the Ambient timeline on this iPhone. It goes only where you send it.")
        }
    }

    // MARK: - Clear

    private var clearSection: some View {
        Section {
            Button("Clear Dictation History", role: .destructive) {
                isConfirmingClearHistory = true
            }
            .disabled(model.history.isEmpty)
            .accessibilityIdentifier("privacy_clear_history")
            .confirmationDialog(
                "Clear Dictation History?",
                isPresented: $isConfirmingClearHistory,
                titleVisibility: .visible
            ) {
                Button("Clear History", role: .destructive) {
                    model.clearDictationHistory()
                }
            } message: {
                Text(sync.isPaired
                    ? "Every dictation is removed from this iPhone, and a later sync won’t bring them back. This can’t be undone."
                    : "Every dictation is removed from this iPhone. This can’t be undone.")
            }

            Button("Clear Ambient Timeline & Photos", role: .destructive) {
                isConfirmingClearTimeline = true
            }
            .disabled(!hasTimeline)
            .accessibilityIdentifier("privacy_clear_timeline")
            .confirmationDialog(
                "Clear Timeline?",
                isPresented: $isConfirmingClearTimeline,
                titleVisibility: .visible
            ) {
                Button("Clear Timeline", role: .destructive) {
                    model.clearAmbientTurns()
                    visual.clearTimelinePhotos()
                }
            } message: {
                Text(visual.moments.isEmpty
                    ? "Every turn and marked moment is removed from this iPhone. This can’t be undone."
                    : "Every turn, marked moment and photo is removed from this iPhone. This can’t be undone.")
            }
        } footer: {
            Text("Vocabulary, snippets and learned corrections are not affected.")
        }
    }
}

/// The dictations and the Ambient timeline as one Markdown file, written when it is shared.
struct YapHistoryExport: Transferable {
    let history: [YapDictationItem]
    let turns: [YapTranscriptTurn]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { export in
            Data(export.markdown.utf8)
        }
        .suggestedFileName("Yap History.md")
    }

    var markdown: String {
        var lines: [String] = ["# Yap History", ""]
        let stamp = Date.FormatStyle(date: .abbreviated, time: .shortened)

        lines.append("## Dictations")
        lines.append("")
        if history.isEmpty {
            lines.append("None.")
        }
        for item in history {
            lines.append("- **\(item.createdAt.formatted(stamp))** · \(item.source.displayLabel)")
            lines.append("  \(item.formattedText)")
        }
        lines.append("")

        lines.append("## Ambient & Meetings")
        lines.append("")
        if turns.isEmpty {
            lines.append("None.")
        }
        for turn in turns.sorted(by: { $0.timestamp < $1.timestamp }) {
            let source = turn.source == .meeting ? "Meeting" : "Ambient"
            lines.append("- **\(turn.timestamp.formatted(stamp))** · \(source) · \(turn.speaker): \(turn.text)")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
