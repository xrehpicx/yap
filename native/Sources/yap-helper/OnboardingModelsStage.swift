import SwiftUI

/// Onboarding stage that lets users review and start background downloads for Yap's on-device
/// enhancement and local MLX language models so every feature works out of the box.
struct OnboardingModelsStage: View {
    @ObservedObject var store: AppStore
    @StateObject private var llmState = LocalLLMModelState()
    @Environment(\.colorScheme) private var scheme

    private var recommendedLLM: LocalLLMModelChoice {
        store.config.localLLMModel.resolved()
    }

    private var isLLMCached: Bool {
        llmState.cached[recommendedLLM] ?? LocalLLMPaths.isCached(recommendedLLM)
    }

    private var llmProgress: Double? {
        llmState.progress[recommendedLLM]
    }

    private var anyMissing: Bool {
        if store.config.meetingEmotionHeatmap, !store.enhancementModelState(.senseVoice).isReady { return true }
        if store.config.meetingDenoiseBeforeTranscribe, !store.enhancementModelState(.localVqe).isReady { return true }
        if !store.enhancementModelState(.campPlus).isReady { return true }
        if recommendedLLM.engine == .mlx, SpeechRewriter.isMLXHelperAvailable, !isLLMCached { return true }
        return false
    }

    private var anyDownloading: Bool {
        MeetingEnhancementModel.allCases.contains { store.enhancementModelState($0).isDownloading }
            || llmProgress != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            modelRow(
                title: "Voice mood & vibes",
                detail: "SenseVoice · tone",
                enabled: Binding(
                    get: { store.config.meetingEmotionHeatmap },
                    set: { on in
                        store.updateConfig { $0.meetingEmotionHeatmap = on }
                        if on { store.downloadEnhancementModel(.senseVoice) }
                    }
                ),
                status: enhancementStatus(.senseVoice)
            )

            modelRow(
                title: "Noise cleanup",
                detail: "LocalVQE · denoise",
                enabled: Binding(
                    get: { store.config.meetingDenoiseBeforeTranscribe },
                    set: { on in
                        store.updateConfig { $0.meetingDenoiseBeforeTranscribe = on }
                        if on { store.downloadEnhancementModel(.localVqe) }
                    }
                ),
                status: enhancementStatus(.localVqe)
            )

            modelRow(
                title: "Speaker verification",
                detail: "CAM++ · long-meeting stitching",
                enabled: nil,
                status: enhancementStatus(.campPlus)
            )

            modelRow(
                title: recommendedLLM.shortName,
                detail: "Local MLX · titles, polish & vibes",
                enabled: nil,
                status: llmStatus
            )

            Spacer(minLength: 4)

            if anyMissing {
                Button {
                    startAllEnabledDownloads()
                } label: {
                    HStack(spacing: 6) {
                        if anyDownloading {
                            ProgressView().controlSize(.mini)
                            Text("Downloading in background…")
                        } else {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("Start downloads now")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(MatteButtonStyle(prominent: !anyDownloading))
                .disabled(anyDownloading)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.green)
                    Text("All local models are ready on this Mac.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)
            }
        }
        .padding(14)
        .onAppear {
            llmState.refresh()
        }
    }

    func startAllEnabledDownloads() {
        if store.config.meetingEmotionHeatmap {
            store.downloadEnhancementModel(.senseVoice)
        }
        if store.config.meetingDenoiseBeforeTranscribe {
            store.downloadEnhancementModel(.localVqe)
        }
        store.downloadEnhancementModel(.campPlus)
        if recommendedLLM.engine == .mlx, SpeechRewriter.isMLXHelperAvailable, !isLLMCached {
            llmState.download(recommendedLLM)
        }
    }

    private enum RowStatus {
        case ready
        case downloading(Double)
        case pending
        case unavailable
    }

    private func enhancementStatus(_ model: MeetingEnhancementModel) -> RowStatus {
        switch store.enhancementModelState(model) {
        case .ready: return .ready
        case .downloading(let p): return .downloading(p)
        case .notDownloaded, .failed: return .pending
        }
    }

    private var llmStatus: RowStatus {
        if isLLMCached { return .ready }
        if let p = llmProgress { return .downloading(p) }
        if recommendedLLM.engine == .mlx && !SpeechRewriter.isMLXHelperAvailable { return .unavailable }
        return .pending
    }

    private func modelRow(
        title: String,
        detail: String,
        enabled: Binding<Bool>?,
        status: RowStatus
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                statusBadge(status)
                if let enabled {
                    Toggle("", isOn: enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            }

            if case .downloading(let fraction) = status {
                ProgressView(value: max(0.03, min(1, fraction)))
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(shape.fill(Surface.control(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    @ViewBuilder
    private func statusBadge(_ status: RowStatus) -> some View {
        switch status {
        case .ready:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.green)
        case .downloading(let fraction):
            Text("\(Int((fraction * 100).rounded()))%")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Palette.accent)
        case .pending:
            Text("Queued")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
        case .unavailable:
            Text("Optional")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
        }
    }
}
