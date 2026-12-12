import SwiftUI

/// Settings → Models top card: macOS-style segmented storage bar across Tier 1 / Tier 2 / Tier 3,
/// real free disk space & RAM recommendation, and 3 compact tier selector cards with one-click
/// Install/Upgrade (live progress + cancel) and safe Trim / Reclaim Space.
struct ModelStorageSection: View {
    @ObservedObject var store: AppStore
    @ObservedObject var storage = ModelStorageManager.shared
    @Environment(\.colorScheme) private var scheme

    @State private var pendingTrimTier: ModelStorageTier?

    private var snapshot: ModelTierDiskUsageSnapshot {
        storage.snapshot
    }

    private var recommendation: ModelTierRecommendation {
        snapshot.recommendation
    }

    private var activeTier: ModelStorageTier {
        store.config.selectedModelTier ?? recommendation.tier
    }

    // Tasteful macOS-style matte segment colors matching Yap's dark/light palette.
    private func tierColor(_ tier: ModelStorageTier) -> Color {
        switch tier {
        case .core: return Palette.accent
        case .smart: return Color(red: 0.30, green: 0.58, blue: 0.94)
        case .studio: return Color(red: 0.64, green: 0.45, blue: 0.92)
        }
    }

    var body: some View {
        Section {
            if storage.hasLoadedSnapshot {
                storageBarHeader
                VStack(spacing: 8) {
                    ForEach(ModelStorageTier.allCases) { tier in
                        tierCard(tier)
                    }
                }
                .padding(.vertical, 2)
            } else {
                ProgressView("Checking storage…").controlSize(.small)
            }

            if let err = storage.statusError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Dismiss") { storage.statusError = nil }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Model Storage & Tiers")
        } footer: {
            Text("All models run 100% locally on Apple Silicon. Trimming a tier removes only cached weights — your meetings, dictations, voiceprints, and notes are never touched.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            storage.refresh(llmChoice: store.config.localLLMModel)
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalImageGenerator.modelStatusDidChangeNotification)) { _ in
            storage.refresh(llmChoice: store.config.localLLMModel)
        }
        .onReceive(NotificationCenter.default.publisher(for: ModelStorageManager.storageDidChangeNotification)) { _ in
            storage.refresh(llmChoice: store.config.localLLMModel)
        }
        .alert(
            trimAlertTitle,
            isPresented: Binding(
                get: { pendingTrimTier != nil },
                set: { if !$0 { pendingTrimTier = nil } }
            ),
            presenting: pendingTrimTier
        ) { targetTier in
            Button("Cancel", role: .cancel) {
                pendingTrimTier = nil
            }
            Button(trimConfirmButtonTitle(for: targetTier), role: .destructive) {
                pendingTrimTier = nil
                storage.trimToTier(targetTier, store: store)
            }
        } message: { targetTier in
            Text(trimAlertMessage(for: targetTier))
        }
    }

    // MARK: - Segmented Storage Bar

    private var storageBarHeader: some View {
        let coreBytes = snapshot.bytesByTier[.core] ?? 0
        let smartBytes = snapshot.bytesByTier[.smart] ?? 0
        let studioBytes = snapshot.bytesByTier[.studio] ?? 0
        let totalUsed = coreBytes + smartBytes + studioBytes
        let freeBytes = snapshot.freeDiskBytes

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.accent)
                    Text("\(ModelTierRecommender.formatGB(totalUsed)) used by Yap models")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                }

                Spacer(minLength: 8)

                Text("\(ModelTierRecommender.formatGB(freeBytes)) free on Mac")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            segmentedStorageBar(
                coreBytes: coreBytes,
                smartBytes: smartBytes,
                studioBytes: studioBytes,
                freeBytes: freeBytes
            )

            // Legend row
            HStack(spacing: 12) {
                legendItem(color: tierColor(.core), label: "Tier 1 Core", bytes: coreBytes)
                legendItem(color: tierColor(.smart), label: "Tier 2 Smart", bytes: smartBytes)
                legendItem(color: tierColor(.studio), label: "Tier 3 Studio", bytes: studioBytes)
                Spacer(minLength: 0)
                Text("\(recommendation.ramGB) GB RAM")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            // Hardware recommendation callout
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                Text("Recommended: \(recommendation.tier.title) (\(recommendation.tier.tierLabel)) — \(recommendation.reason)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 1)
        }
        .padding(.vertical, 3)
    }

    private func segmentedStorageBar(
        coreBytes: Int64,
        smartBytes: Int64,
        studioBytes: Int64,
        freeBytes: Int64
    ) -> some View {
        let totalUsed = Double(max(0, coreBytes + smartBytes + studioBytes))
        // Cap the visual free-space denominator so model segments remain clearly legible even on 1 TB+ drives.
        let visualFree = min(Double(max(0, freeBytes)), max(totalUsed * 1.4, Double(16 * ModelTierRecommender.bytesPerDecimalGB)))
        let totalScale = max(totalUsed + visualFree, Double(12 * ModelTierRecommender.bytesPerDecimalGB))
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        return GeometryReader { geo in
            let w = geo.size.width
            let coreW = segmentWidth(bytes: coreBytes, totalScale: totalScale, fullWidth: w)
            let smartW = segmentWidth(bytes: smartBytes, totalScale: totalScale, fullWidth: w)
            let studioW = segmentWidth(bytes: studioBytes, totalScale: totalScale, fullWidth: w)

            ZStack(alignment: .leading) {
                shape
                    .fill(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))

                HStack(spacing: 1.5) {
                    if coreW > 0 {
                        Rectangle()
                            .fill(tierColor(.core))
                            .frame(width: coreW)
                    }
                    if smartW > 0 {
                        Rectangle()
                            .fill(tierColor(.smart))
                            .frame(width: smartW)
                    }
                    if studioW > 0 {
                        Rectangle()
                            .fill(tierColor(.studio))
                            .frame(width: studioW)
                    }
                }
                .clipShape(shape)
            }
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        }
        .frame(height: 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Model storage: Tier 1 Core \(ModelTierRecommender.formatGB(coreBytes)), Tier 2 Smart \(ModelTierRecommender.formatGB(smartBytes)), Tier 3 Studio \(ModelTierRecommender.formatGB(studioBytes)), \(ModelTierRecommender.formatGB(freeBytes)) free on Mac"
        )
    }

    private func segmentWidth(bytes: Int64, totalScale: Double, fullWidth: CGFloat) -> CGFloat {
        guard bytes > 0, totalScale > 0, fullWidth > 0 else { return 0 }
        let proportional = CGFloat(Double(bytes) / totalScale) * fullWidth
        return max(6, min(fullWidth, proportional))
    }

    private func legendItem(color: Color, label: String, bytes: Int64) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(ModelTierRecommender.formatGB(bytes))
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Tier Selector Cards

    private func tierCard(_ tier: ModelStorageTier) -> some View {
        let isSelected = activeTier == tier
        let isRecommended = recommendation.tier == tier
        let status = snapshot.installStatusByTier[tier] ?? .notInstalled
        let isDownloadingThis = storage.activeDownloadTier == tier
        let reclaimable = snapshot.reclaimableBytes(trimmingTo: tier)
        let ownBytes = snapshot.bytesByTier[tier] ?? 0
        let cumulativeBytes = snapshot.cumulativeBytesByTier[tier] ?? 0
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            // Top row: radio + title + badges (full horizontal breathing room, zero wrapping)
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13.5))
                    .foregroundStyle(isSelected ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.tertiary))
                    .accessibilityHidden(true)

                Text("\(tier.tierLabel) · \(tier.title)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if isRecommended {
                    pillBadge("Recommended", tint: Palette.accent)
                }

                statusPill(status)

                Spacer(minLength: 4)

                if !isDownloadingThis && status.isFullyInstalled && reclaimable == 0 && isSelected {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.green)
                        Text("Active")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Full-width description
            Text(tier.tagline)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 21.5)

            // Bottom row: exact size metadata + full-width non-truncating action button
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    sizeChip(tier: tier, ownBytes: ownBytes, cumulativeBytes: cumulativeBytes, status: status)
                    if tier != .core {
                        Text("\(tier.approxDeltaLabel) over Tier \(tier.tierNumber - 1)")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 8.5)
                    }
                }

                Spacer(minLength: 8)

                tierTrailingControl(
                    tier: tier,
                    isSelected: isSelected,
                    status: status,
                    isDownloadingThis: isDownloadingThis,
                    reclaimable: reclaimable
                )
            }
            .padding(.leading, 21.5)

            if isDownloadingThis {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(storage.downloadStepLabel ?? "Downloading \(tier.shortName)…")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(Int((storage.downloadProgress * 100).rounded()))%")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(Palette.accent)
                    }
                    ProgressView(value: max(0.02, min(1, storage.downloadProgress)))
                        .progressViewStyle(.linear)
                        .tint(Palette.accent)
                }
                .padding(.leading, 21.5)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            shape.fill(
                isSelected
                    ? Palette.accent.opacity(scheme == .dark ? 0.11 : 0.065)
                    : Surface.control(scheme)
            )
        )
        .overlay(
            shape.strokeBorder(
                isSelected ? Palette.accent.opacity(0.55) : Surface.hairline(scheme),
                lineWidth: isSelected ? 1 : 0.5
            )
        )
    }

    @ViewBuilder
    private func tierTrailingControl(
        tier: ModelStorageTier,
        isSelected: Bool,
        status: ModelTierInstallStatus,
        isDownloadingThis: Bool,
        reclaimable: Int64
    ) -> some View {
        if isDownloadingThis {
            Button("Cancel") {
                storage.cancelDownload(llmChoice: store.config.localLLMModel)
            }
            .buttonStyle(MatteButtonStyle())
            .fixedSize()
        } else if !status.isFullyInstalled {
            let remaining = snapshot.estimatedDownloadBytes(for: tier)
            let actionTitle: String = {
                let verb = tier > activeTier ? "Upgrade" : "Install"
                if remaining > 0 {
                    return "\(verb) (\(ModelTierRecommender.formatGB(remaining)))"
                }
                return verb
            }()
            Button(actionTitle) {
                storage.installTier(tier, store: store)
            }
            .buttonStyle(MatteButtonStyle(prominent: isSelected || tier == recommendation.tier))
            .fixedSize()
            .disabled(storage.isDownloading || storage.isTrimming)
        } else if reclaimable > 0 {
            Button(trimButtonLabel(for: tier, reclaimable: reclaimable)) {
                pendingTrimTier = tier
            }
            .buttonStyle(MatteButtonStyle())
            .fixedSize()
            .disabled(storage.isDownloading || storage.isTrimming)
            .help("Remove higher-tier cached model weights and reclaim disk space. Never touches user data.")
        } else if !isSelected {
            Button("Use Tier \(tier.tierNumber)") {
                store.updateConfig { $0.selectedModelTier = tier }
            }
            .buttonStyle(MatteButtonStyle())
            .fixedSize()
        }
    }

    private func trimButtonLabel(for targetTier: ModelStorageTier, reclaimable: Int64) -> String {
        let sizeText = ModelTierRecommender.formatGB(reclaimable)
        switch targetTier {
        case .core:
            return "Keep Core Only · Free \(sizeText)"
        case .smart:
            return "Remove Tier 3 · Free \(sizeText)"
        case .studio:
            return "Active"
        }
    }

    private func sizeChip(
        tier: ModelStorageTier,
        ownBytes: Int64,
        cumulativeBytes: Int64,
        status: ModelTierInstallStatus
    ) -> some View {
        let text: String
        if status == .notInstalled && ownBytes == 0 {
            text = "\(tier.approxTotalLabel) total"
        } else {
            text = "\(ModelTierRecommender.formatGB(cumulativeBytes)) on disk (\(tier.approxTotalLabel) full)"
        }
        return HStack(spacing: 3) {
            Circle()
                .fill(tierColor(tier))
                .frame(width: 5.5, height: 5.5)
            Text(text)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func statusPill(_ status: ModelTierInstallStatus) -> some View {
        switch status {
        case .installed:
            return pillBadge("Installed", tint: .green)
        case .partiallyInstalled:
            return pillBadge("Partially installed", tint: .orange)
        case .notInstalled:
            return pillBadge("Not installed", tint: nil)
        }
    }

    private func pillBadge(_ text: String, tint: Color?) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint ?? Color.secondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(
                    tint.map { $0.opacity(scheme == .dark ? 0.2 : 0.13) }
                        ?? Surface.wash(scheme)
                )
            )
    }

    // MARK: - Trim Confirmation Alert

    private var trimAlertTitle: String {
        guard let target = pendingTrimTier else { return "Reclaim Model Storage?" }
        let bytes = snapshot.reclaimableBytes(trimmingTo: target)
        switch target {
        case .core:
            return "Keep Core Only & Free \(ModelTierRecommender.formatGB(bytes))?"
        case .smart:
            return "Remove Tier 3 Studio & Free \(ModelTierRecommender.formatGB(bytes))?"
        case .studio:
            return "Trim Models?"
        }
    }

    private func trimConfirmButtonTitle(for target: ModelStorageTier) -> String {
        let bytes = snapshot.reclaimableBytes(trimmingTo: target)
        return "Free \(ModelTierRecommender.formatGB(bytes))"
    }

    private func trimAlertMessage(for target: ModelStorageTier) -> String {
        let removedNames = target.componentsAbove.map(\.displayName).joined(separator: ", ")
        return "This deletes cached weights for \(removedNames). You can re-download them anytime. Your meetings, dictations, voiceprints, and notes are never touched."
    }
}
