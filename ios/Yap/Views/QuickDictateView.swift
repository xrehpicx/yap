import SwiftUI
import YapCore

/// The full-screen dictation sheet ("Open Yap Dictation Screen", and the Action Button while Yap
/// is already on screen): listen, clean up, copy, and paste into the paired Mac when it
/// is in reach. Nothing else on screen.
struct QuickDictateView: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var translation = YapOfflineTranslationService.shared
    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            content
            Spacer(minLength: 24)
            actions
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .animation(.snappy(duration: 0.25), value: model.quickDictate)
    }

    private var listeningPrompt: String {
        model.pastesToMac ? "Say what you want to paste on your Mac." : "Say what you want to copy."
    }

    @ViewBuilder
    private var content: some View {
        switch model.quickDictate {
        case .listening, .none:
            VStack(spacing: 28) {
                YapWaveformView(
                    level: model.audioLevel,
                    isActive: model.isDictating,
                    barCount: 21,
                    tint: YapTheme.textPrimary,
                    maxBarHeight: 64,
                    barWidth: 4,
                    spacing: 5
                )
                HStack(spacing: 8) {
                    Circle()
                        .fill(YapTheme.recording)
                        .frame(width: 8, height: 8)
                    Text("Listening")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                // Only while they are: what is pasted will not be the words just heard.
                if translation.dictation.isEnabled {
                    YapDictationTranslationPill()
                }
                Text(model.livePartialText.isEmpty ? listeningPrompt : model.livePartialText)
                    .font(.title3)
                    .foregroundStyle(model.livePartialText.isEmpty ? .secondary : .primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                    .frame(minHeight: 84, alignment: .top)
                    .accessibilityIdentifier("quick_dictate_live_text")
            }

        case .formatting:
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text("Cleaning up…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

        case .copied(let text):
            VStack(spacing: 22) {
                deliveryStatus

                ScrollView {
                    Text(text)
                        .font(.title3)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 260)
            }

        case .nothingHeard:
            ContentUnavailableView(
                "Didn't Catch That",
                systemImage: "mic.slash",
                description: Text("Yap didn't hear anything to copy.")
            )

        case .failed(let message):
            ContentUnavailableView(
                "Can't Listen Right Now",
                systemImage: "exclamationmark.triangle",
                description: Text(message)
            )
        }
    }

    /// Where the text went. Reaching the Mac is a bonus: when it can't be reached this is
    /// the same quiet "Copied to Clipboard" as without a Mac, never an error.
    private var deliveryStatus: some View {
        let feedback: YapPasteFeedback
        let isSending: Bool
        switch model.quickDelivery {
        case .sendingToMac:
            feedback = YapPasteFeedback(outcome: nil)
            isSending = true
        case .done(let done):
            feedback = done
            isSending = false
        }

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: feedback.didPasteOnMac ? "macbook.and.iphone" : "checkmark.circle.fill")
                    .foregroundStyle(feedback.didPasteOnMac ? YapTheme.textPrimary : YapTheme.success)
                Text(feedback.title)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.headline)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("quick_dictate_copied_pill")

            Group {
                if isSending {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Sending to \(sync.state.macName ?? "your Mac")…")
                    }
                } else if let subtitle = feedback.subtitle {
                    Text("\(subtitle) · Saved to Yap history")
                } else {
                    Text("Saved to Yap history")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(height: 18)
            .accessibilityIdentifier("quick_dictate_delivery_detail")
        }
        .padding(.horizontal, 24)
        .animation(.snappy(duration: 0.2), value: model.quickDelivery)
    }

    @ViewBuilder
    private var actions: some View {
        switch model.quickDictate {
        case .listening, .none:
            VStack(spacing: 12) {
                Button("Done") {
                    model.finishQuickDictate()
                }
                .buttonStyle(YapPrimaryButtonStyle())
                .accessibilityIdentifier("quick_dictate_done")

                Button("Cancel") {
                    model.dismissQuickDictate()
                }
                .font(.body)
                .foregroundStyle(.secondary)

                Text("Stops by itself after a short pause.")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }

        case .formatting:
            EmptyView()

        case .copied:
            // The text is already on the clipboard: Done, or go again.
            VStack(spacing: 12) {
                doneButton
                Button {
                    model.beginQuickDictate()
                } label: {
                    Label("Dictate Again", systemImage: "mic")
                }
                .buttonStyle(YapSecondaryButtonStyle())
                .accessibilityIdentifier("quick_dictate_again")
            }

        case .nothingHeard, .failed:
            VStack(spacing: 12) {
                doneButton
                Button {
                    model.beginQuickDictate()
                } label: {
                    Label("Try Again", systemImage: "mic")
                }
                .buttonStyle(YapSecondaryButtonStyle())
            }
        }
    }

    private var doneButton: some View {
        Button("Done") {
            model.dismissQuickDictate()
        }
        .buttonStyle(YapPrimaryButtonStyle())
        .accessibilityIdentifier("quick_dictate_close")
    }
}
