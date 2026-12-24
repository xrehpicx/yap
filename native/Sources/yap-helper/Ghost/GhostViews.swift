import SwiftUI

/// "Ghost Mode" in Privacy & Data. Only there when somebody could hear it.
struct GhostSettingsRow: View {
    @ObservedObject var ghost: GhostService
    @AppStorage("ghostModeDuration") private var duration = GhostDuration.oneHour

    var body: some View {
        if ghost.isAvailable {
            Toggle(isOn: Binding(get: { ghost.isOn }, set: { ghost.set($0, for: duration) })) {
                Text(GhostCopy.title)
                Text(ghost.isOn ? Self.status(ghost.state) : GhostCopy.explanation)
            }
            Picker("Turn off after", selection: Binding(get: { duration }, set: { next in
                duration = next
                // On already, it counts from here.
                if ghost.isOn { ghost.set(true, for: next) }
            })) {
                ForEach(GhostDuration.allCases) { Text($0.label).tag($0) }
            }
        }
    }

    static func status(_ state: GhostState) -> String {
        GhostCopy.status(state, at: Date()) { $0.formatted(date: .omitted, time: .shortened) }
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
