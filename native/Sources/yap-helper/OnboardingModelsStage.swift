import SwiftUI

/// Onboarding stage ("Local AI Pack & Storage") that shows live Mac free disk & RAM,
/// pre-selects the hardware-recommended storage tier, and lets users pick Tier 1, 2, or 3
/// with non-blocking background downloads.
struct OnboardingModelsStage: View {
    @ObservedObject var store: AppStore
    @ObservedObject var storage = ModelStorageManager.shared
    @Environment(\.colorScheme) private var scheme

    private var recommendation: ModelTierRecommendation {
        storage.hasLoadedSnapshot
            ? storage.snapshot.recommendation
            : ModelTierRecommender.recommendCurrent()
    }

    private var selectedTier: ModelStorageTier {
        store.onboardingSelectedTier
            ?? store.config.selectedModelTier
            ?? recommendation.tier
    }

    private var selectedStatus: ModelTierInstallStatus {
        storage.snapshot.installStatusByTier[selectedTier] ?? .notInstalled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            liveHardwareChip

            VStack(spacing: 6) {
                ForEach(ModelStorageTier.allCases) { tier in
                    tierCard(tier)
                }
            }

            Spacer(minLength: 2)

            footerStatusBar
        }
        .padding(12)
        .onAppear {
            storage.refresh(llmChoice: store.config.localLLMModel)
            if store.onboardingSelectedTier == nil {
                store.onboardingSelectedTier = store.config.selectedModelTier ?? recommendation.tier
            }
        }
        .onChange(of: storage.hasLoadedSnapshot) {
            if store.onboardingSelectedTier == nil && store.config.selectedModelTier == nil {
                store.onboardingSelectedTier = storage.snapshot.recommendation.tier
            }
        }
    }

    private var liveHardwareChip: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return HStack(spacing: 5) {
            Image(systemName: "internaldrive")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text("\(recommendation.freeDiskLabel) free · \(recommendation.ramGB) GB RAM · Rec: \(recommendation.tier.shortName)")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(shape.fill(Surface.control(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private func tierCard(_ tier: ModelStorageTier) -> some View {
        let isSelected = selectedTier == tier
        let isRecommended = recommendation.tier == tier
        let status = storage.snapshot.installStatusByTier[tier] ?? .notInstalled
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        let sizeSummary: String = {
            if tier == .core {
                return "\(tier.approxTotalLabel) total"
            }
            return "\(tier.approxTotalLabel) total · \(tier.approxDeltaLabel) over Tier \(tier.tierNumber - 1)"
        }()

        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                store.onboardingSelectedTier = tier
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isSelected ? Palette.accent : .secondary)

                    Text("\(tier.tierLabel) · \(tier.shortName)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if isRecommended {
                        Text("Recommended")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Palette.accent)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(Palette.accent.opacity(scheme == .dark ? 0.22 : 0.14))
                            )
                    }

                    Spacer(minLength: 2)

                    if status.isFullyInstalled {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    } else {
                        Text(tier.approxTotalLabel)
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                Text(tier.compactHighlights)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 16.5)

                Text(sizeSummary)
                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .padding(.leading, 16.5)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                shape.fill(
                    isSelected
                        ? Palette.accent.opacity(scheme == .dark ? 0.13 : 0.08)
                        : Surface.control(scheme)
                )
            )
            .overlay(
                shape.strokeBorder(
                    isSelected ? Palette.accent.opacity(0.65) : Surface.hairline(scheme),
                    lineWidth: isSelected ? 1.0 : 0.5
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tier.tierLabel) \(tier.title), \(tier.approxTotalLabel)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var footerStatusBar: some View {
        if storage.isDownloading {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(storage.downloadStepLabel ?? "Downloading in background…")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text("\(Int((storage.downloadProgress * 100).rounded()))%")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Palette.accent)
                }
                ProgressView(value: max(0.03, min(1, storage.downloadProgress)))
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
            }
            .padding(.horizontal, 2)
        } else if selectedStatus.isFullyInstalled {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.green)
                Text("\(selectedTier.title) models are ready on this Mac.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 4)
        } else {
            Button {
                storage.installTier(selectedTier, store: store)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Download \(selectedTier.shortName) in background")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
        }
    }
}
