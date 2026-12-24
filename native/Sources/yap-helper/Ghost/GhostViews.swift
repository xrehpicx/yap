import SwiftUI

/// "Ghost Mode" in Privacy & Data. Only there when this Mac has a radio for it.
struct GhostSettingsRow: View {
    @ObservedObject var ghost: GhostService
    @AppStorage("ghostModeDuration") private var duration = GhostDuration.oneHour

    var body: some View {
        if ghost.isOffered {
            Toggle(isOn: Binding(get: { ghost.isOn || ghost.isTurningOn }, set: { ghost.set($0, for: duration) })) {
                Text(GhostCopy.title)
                Text(ghost.status ?? GhostCopy.explanation)
                if let obstacle = GhostCopy.obstacle(ghost.reach) { Text(obstacle) }
            }
            .disabled(!ghost.canSwitch)
            if ghost.reach == .denied {
                Button("Allow Bluetooth in System Settings") {
                    let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"
                    if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
                }
            }
            Picker("Turn off after", selection: Binding(get: { duration }, set: { next in
                duration = next
                // On already, it counts from here.
                if ghost.isOn { ghost.set(true, for: next) }
            })) {
                ForEach(GhostDuration.allCases) { Text($0.label).tag($0) }
            }
            .disabled(!ghost.canSwitch)
        }
    }
}

extension GhostService {
    /// Nil when it is off, and nothing needs to be said.
    var status: String? {
        if isTurningOn { return GhostCopy.waiting }
        guard isOn else { return nil }
        return GhostCopy.status(state, reach: reach, at: Date()) { $0.formatted(date: .omitted, time: .shortened) }
    }
}

/// Why nothing is being recorded right now. Live: it says neither who nor how many, and goes with
/// the reason for it.
struct GhostPausedBanner: View {
    @ObservedObject var ghost: GhostService

    var body: some View {
        if ghost.isPausedNearby {
            Label(ghost.isMeetingPaused ? GhostCopy.meetingPaused : GhostCopy.ambientPaused, systemImage: "eye.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("ghost-paused-banner")
        }
    }
}
