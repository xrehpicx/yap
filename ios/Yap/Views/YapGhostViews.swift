import SwiftUI
import YapCore

// Ghost Mode on screen: the switch in Privacy & Data, the pill on the Ambient tab, and the line
// that says why nothing is being recorded. That line is live, says neither who nor how many, and
// is gone with the reason for it. None of it is private, so Privacy Lock changes none of it.

/// "Ghost Mode" in Settings → Privacy & Data. Only there when this iPhone has a radio for it.
struct YapGhostSettingsSection: View {
    @ObservedObject var ghost: YapGhostService
    @AppStorage("yap.ghost.duration") private var duration = YapGhostDuration.oneHour

    var body: some View {
        if ghost.isOffered {
            Section {
                Toggle(isOn: Binding(get: { ghost.isOn || ghost.isTurningOn }, set: { ghost.set($0, for: duration) })) {
                    Text(YapGhostCopy.title)
                    if let status = ghost.status { Text(status) }
                }
                .disabled(!ghost.canSwitch)
                .yapSettingRow("settings_ghost_mode")

                if ghost.reach == .denied {
                    Button("Allow Bluetooth in Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .accessibilityIdentifier("settings_ghost_allow_bluetooth")
                }

                Picker("Turn Off After", selection: Binding(get: { duration }, set: { next in
                    duration = next
                    // On already, it counts from here.
                    if ghost.isOn { ghost.set(true, for: next) }
                })) {
                    ForEach(YapGhostDuration.allCases) { Text($0.label).tag($0) }
                }
                .disabled(!ghost.canSwitch)
                .yapSettingRow("settings_ghost_duration")
            } header: {
                Text(YapGhostCopy.title)
            } footer: {
                Text(YapGhostCopy.obstacle(ghost.reach) ?? "\(YapGhostCopy.explanation) \(YapGhostCopy.lockedReach)")
            }
        }
    }
}

extension YapGhostService {
    /// Nil when it is off, and nothing needs to be said.
    var status: String? {
        if isTurningOn { return YapGhostCopy.waiting }
        guard isOn else { return nil }
        return YapGhostCopy.status(state, reach: reach, at: Date()) { $0.formatted(date: .omitted, time: .shortened) }
    }
}

/// On the Ambient tab, while Ghost Mode is on: until when, or that Bluetooth is in the way. A tap
/// offers to change that. It is turned on in Settings, or with its control.
struct YapGhostPill: View {
    @ObservedObject var ghost: YapGhostService

    var body: some View {
        if ghost.isOffered, ghost.isOn || ghost.isTurningOn {
            Menu {
                ForEach(YapGhostDuration.allCases) { duration in
                    Button(duration.label) { set(true, for: duration) }
                }
                Button("Turn Off Ghost Mode", role: .destructive) { set(false) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isAnnouncing ? "eye.slash.fill" : "eye.slash")
                        .foregroundStyle(isAnnouncing ? YapEditorialPalette.accent : YapEditorialPalette.ink)
                        .accessibilityHidden(true)
                    Text(label)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .font(.yap(13, .medium, relativeTo: .footnote, limit: 1.4))
                // The words are not orange: on paper that is too faint to read.
                .foregroundStyle(YapEditorialPalette.ink)
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background(Capsule().strokeBorder(YapEditorialPalette.hairline))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .padding(.top, 8)
            .accessibilityLabel(YapGhostCopy.title)
            .accessibilityValue(ghost.status ?? "")
            .accessibilityIdentifier("ambient_ghost_pill")
        }
    }

    private var isAnnouncing: Bool { ghost.isOn && ghost.reach == .ready }

    private var label: String {
        // The same words as in Settings: it only waits while Bluetooth has yet to answer.
        guard isAnnouncing else { return "\(YapGhostCopy.title): \(ghost.status ?? YapGhostCopy.waiting)" }
        return ghost.state.expiresAt.map { "\(YapGhostCopy.title) until \(Self.time($0))" } ?? "\(YapGhostCopy.title) on"
    }

    private static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    private func set(_ isOn: Bool, for duration: YapGhostDuration = .oneHour) {
        YapHaptics.light()
        ghost.set(isOn, for: duration)
    }
}

/// Why nothing is being recorded right now.
struct YapGhostPausedBanner: View {
    let isMeeting: Bool

    var body: some View {
        Label(isMeeting ? YapGhostCopy.meetingPaused : YapGhostCopy.ambientPaused, systemImage: "eye.slash")
            .font(.yap(13, .medium, relativeTo: .footnote))
            .foregroundStyle(YapEditorialPalette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("ghost_paused_banner")
    }
}
