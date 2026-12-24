import SwiftUI
import YapCore

// Ghost Mode on screen: the switch in Privacy & Data, the pill on the Ambient tab, and the line
// that says why nothing is being recorded. That line is live, says neither who nor how many, and
// is gone with the reason for it. None of it is private, so Privacy Lock changes none of it.

/// "Ghost Mode" in Settings → Privacy & Data. Only there when somebody could hear it.
struct YapGhostSettingsSection: View {
    @ObservedObject var ghost: YapGhostService
    @AppStorage("yap.ghost.duration") private var duration = YapGhostDuration.oneHour

    var body: some View {
        if ghost.isAvailable {
            Section {
                Toggle(isOn: Binding(get: { ghost.isOn }, set: { ghost.set($0, for: duration) })) {
                    Text(YapGhostCopy.title)
                    if ghost.isOn {
                        Text(YapGhostCopy.status(ghost.state, at: Date()) { $0.formatted(date: .omitted, time: .shortened) })
                    }
                }
                .yapSettingRow("settings_ghost_mode")

                Picker("Turn Off After", selection: Binding(get: { duration }, set: { next in
                    duration = next
                    // On already, it counts from here.
                    if ghost.isOn { ghost.set(true, for: next) }
                })) {
                    ForEach(YapGhostDuration.allCases) { Text($0.label).tag($0) }
                }
                .yapSettingRow("settings_ghost_duration")
            } header: {
                Text(YapGhostCopy.title)
            } footer: {
                Text("\(YapGhostCopy.explanation) \(YapGhostCopy.lockedReach)")
            }
        }
    }
}

/// On the Ambient tab: that Ghost Mode is on, and until when. A tap offers to change that.
struct YapGhostPill: View {
    @ObservedObject var ghost: YapGhostService

    var body: some View {
        if ghost.isAvailable {
            Menu {
                ForEach(YapGhostDuration.allCases) { duration in
                    Button(duration.label) { set(true, for: duration) }
                }
                if ghost.isOn {
                    Button("Turn Off Ghost Mode", role: .destructive) { set(false) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: ghost.isOn ? "eye.slash.fill" : "eye.slash")
                        .accessibilityHidden(true)
                    Text(label)
                        .lineLimit(1)
                }
                .font(.yap(13, .medium, relativeTo: .footnote, limit: 1.4))
                .foregroundStyle(ghost.isOn ? YapEditorialPalette.accent : YapEditorialPalette.ink)
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background(Capsule().strokeBorder(YapEditorialPalette.hairline))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(YapGhostCopy.title)
            .accessibilityValue(ghost.isOn ? YapGhostCopy.status(ghost.state, at: Date(), time: Self.time) : "Off")
            .accessibilityIdentifier("ambient_ghost_pill")
        }
    }

    private var label: String {
        guard ghost.isOn else { return YapGhostCopy.title }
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
