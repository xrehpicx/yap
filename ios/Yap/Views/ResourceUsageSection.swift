import SwiftUI
import YapCore
import YapTelemetry

/// Settings → Privacy & Data → Resource Usage: what Yap has cost this iPhone today, and
/// when the paired Mac was last sent it.
///
/// The numbers are only worked out while this is on screen. The monitor is told when the
/// first row appears and when it goes, and publishes nothing in between times.
struct YapResourceUsageSection: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @ObservedObject private var monitor = YapResourceMonitor.shared

    /// "Sync Diagnostic Logs to Mac", the switch just above: it is what lets the samples
    /// leave this iPhone. Read from the model, so the row follows the switch at once.
    private var sendsToMac: Bool {
        model.settings.syncDiagnosticLogsToMac
    }

    private var summary: YapResourceUsageSummary {
        monitor.summary
    }

    private var hasSamples: Bool {
        summary.sampleCount > 0
    }

    var body: some View {
        Section {
            LabeledContent("Memory", value: memoryText)
                .onAppear { monitor.beginUIObserving() }
                .onDisappear { monitor.endUIObserving() }
                .accessibilityIdentifier("resource_usage_memory")
            LabeledContent("CPU", value: cpuText)
                .accessibilityIdentifier("resource_usage_cpu")
            LabeledContent("Thermal State", value: thermalText)
                .accessibilityIdentifier("resource_usage_thermal")
            LabeledContent("Samples Today", value: hasSamples ? "\(summary.sampleCount)" : "—")
                .accessibilityIdentifier("resource_usage_samples")
            if sync.isPaired {
                syncRow
            }
        } header: {
            Text("Resource Usage")
        } footer: {
            Text(footerText)
        }
        .monospacedDigit()
    }

    // MARK: - Sync

    /// Status and the button that changes it, in one row, as in Mac Sync.
    private var syncRow: some View {
        Button {
            Task {
                await sync.flushResourceTelemetry(reason: .manual)
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync Now")
                    YapTicker(interval: 20) { now in
                        Text(syncStatusText(now: now))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if sync.telemetrySync.isSyncing {
                    ProgressView()
                        .tint(YapTheme.textSecondary)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(sync.telemetrySync.isSyncing || !sendsToMac)
        .accessibilityIdentifier("resource_usage_sync_now")
    }

    private func syncStatusText(now: Date) -> String {
        let status = sync.telemetrySync
        if status.isSyncing { return "Syncing…" }
        if !sendsToMac { return "Sync Diagnostic Logs to Mac is off" }
        if let failure = status.lastFailure { return failure }
        guard let lastSyncedAt = status.lastSyncedAt else { return "Not synced to your Mac yet" }
        let mac = sync.primaryMac?.macName ?? "your Mac"
        return "Synced to \(mac) · "
            + YapSyncStatusFormatter.relative(seconds: now.timeIntervalSince(lastSyncedAt))
    }

    // MARK: - Text

    private var memoryText: String {
        guard hasSamples else { return "—" }
        return "\(Self.memory(summary.currentMemoryMB)) · Peak \(Self.memory(summary.peakMemoryMB))"
    }

    private var cpuText: String {
        guard hasSamples else { return "—" }
        return "\(Self.cpu(summary.currentCPUPercent)) · Peak \(Self.cpu(summary.peakCPUPercent))"
    }

    private var thermalText: String {
        guard let current = summary.currentThermalState else { return "—" }
        guard let peak = summary.peakThermalState, peak > current else { return current.displayName }
        return "\(current.displayName) · Peak \(peak.displayName)"
    }

    private var footerText: String {
        let kept = "Yap measures its own memory, CPU, heat and battery a few times a minute, and keeps a week of it on this iPhone. Numbers only: never what you said."
        guard sync.isPaired else { return kept }
        guard sendsToMac else { return kept + " Nothing is sent to your Mac while Sync Diagnostic Logs to Mac is off." }
        return kept + " They go to your Mac along with the diagnostic log, to Settings → Resources there."
    }

    private static func memory(_ megabytes: Double) -> String {
        megabytes >= 1024
            ? String(format: "%.2f GB", megabytes / 1024)
            : "\(Int(megabytes.rounded())) MB"
    }

    private static func cpu(_ percent: Double) -> String {
        percent < 10 ? String(format: "%.1f%%", percent) : "\(Int(percent.rounded()))%"
    }
}
