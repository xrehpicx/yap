import SwiftUI

// MARK: - Shared pieces

/// Yap's caret: a thin orange bar. Marks the mic the live captions come from.
private struct RoomCaret: View {
    var height: CGFloat = 11

    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(Palette.accent)
            .frame(width: 2, height: height)
    }
}

/// A quiet one-line card used by every room banner: hairline, paper card, no gradients.
private struct RoomBannerCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(spacing: 9) { content }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(shape.fill(Surface.card(scheme)))
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}

private struct RoomBannerText: View {
    let title: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Nearby Room Banner (Meetings landing)

/// "Raj is hosting a room nearby — Join / Record Solo". Shown above Record while this Mac is idle.
struct NearbyRoomBanner: View {
    @ObservedObject var store: AppStore

    private var room: NearbyRoomAnnouncement? {
        if let id = store.roomJoinPhase.peerId, let joining = store.nearbyRooms.first(where: { $0.id == id }) {
            return joining
        }
        return store.nearbyRooms
            .filter { !store.dismissedNearbyRoomIds.contains($0.id) }
            .sorted { ($0.isHostingRoom ? 0 : 1, $0.hostName == nil ? 1 : 0) < ($1.isHostingRoom ? 0 : 1, $1.hostName == nil ? 1 : 0) }
            .first
    }

    var body: some View {
        if case .failed(let message) = store.roomJoinPhase {
            RoomBannerCard {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange)
                RoomBannerText(title: "Couldn’t join the room", detail: message)
                Spacer(minLength: 6)
                Button("OK") { store.onCancelRoomJoin?() }
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
        } else if let room {
            RoomBannerCard {
                RoomCaret(height: 22)
                content(for: room)
            }
        }
    }

    @ViewBuilder
    private func content(for room: NearbyRoomAnnouncement) -> some View {
        let name = room.hostName ?? "A Yapper nearby"
        switch store.roomJoinPhase {
        case .connecting(let id) where id == room.id:
            RoomBannerText(title: "Joining \(room.hostName.map { "\($0)’s" } ?? "the") room…", detail: "Setting up a private connection")
            Spacer(minLength: 6)
            ProgressView().controlSize(.small)
            Button("Cancel") { store.onCancelRoomJoin?() }
                .buttonStyle(QuietButtonStyle())
        case .roomCheck(let id, let check) where id == room.id:
            roomCheck(check)
        case .waitingForApproval(let id, let peerName) where id == room.id:
            RoomBannerText(title: "Waiting for \(peerName) to let you in…", detail: "They’ll see your name on their Mac")
            Spacer(minLength: 6)
            ProgressView().controlSize(.small)
            Button("Cancel") { store.onCancelRoomJoin?() }
                .buttonStyle(QuietButtonStyle())
        default:
            RoomBannerText(
                title: room.isHostingRoom ? "\(name) is hosting a room" : "\(name) is recording a meeting",
                detail: room.isTrusted ? "Join to add your mic · one click" : "Join to add your mic to one shared transcript")
            Spacer(minLength: 6)
            Button("Record Solo") {
                store.dismissedNearbyRoomIds.insert(room.id)
                store.onStartMeeting?(nil)
            }
            .buttonStyle(QuietButtonStyle())
            .help("Record on this Mac only")
            Button("Join") {
                store.onJoinNearbyRoom?(room.id)
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
            .help(room.isTrusted ? "Join right away (Trusted Mac)" : "Your Mac plays a short chime so theirs knows you’re in the room")
        }
    }

    /// Chime → two spoken words → code, inline in the banner.
    @ViewBuilder
    private func roomCheck(_ check: CollabGuestRoomCheck) -> some View {
        if check.verification.isVerified {
            RoomBannerText(title: "\(check.verification.badge)", detail: "Waiting for \(check.peerName) to let you in…")
            Spacer(minLength: 6)
            ProgressView().controlSize(.small)
        } else {
            switch check.stage {
            case .chiming:
                RoomBannerText(title: "Playing the Yap chime…", detail: "So \(check.peerName)’s Mac can hear you’re in the room")
                Spacer(minLength: 6)
                ProgressView().controlSize(.small)
            case .sayWords:
                RoomBannerText(title: "Say out loud: \(check.words)", detail: "Or read \(check.peerName) the code \(check.pin)")
                Spacer(minLength: 6)
                Button {
                    store.onReplayRoomChime?()
                } label: {
                    Image(systemName: "speaker.wave.2")
                }
                .buttonStyle(QuietButtonStyle())
                .help("Play the chime again")
                .accessibilityLabel("Play the chime again")
            case .readCode:
                RoomBannerText(title: "Read this code to \(check.peerName): \(check.pin)", detail: "They type it on their Mac")
                Spacer(minLength: 6)
            }
        }
        Button("Cancel") { store.onCancelRoomJoin?() }
            .buttonStyle(QuietButtonStyle())
    }
}

// MARK: - Smart Merge Banner (solo live meeting)

/// "Same room detected — Merge with Alex's recording?" Both Macs must agree.
struct SmartMergeBanner: View {
    @ObservedObject var store: AppStore

    var body: some View {
        if let suggestion = store.collabRoom.mergeSuggestion {
            RoomBannerCard {
                RoomCaret(height: 22)
                if suggestion.localConsented {
                    RoomBannerText(title: "Waiting for \(suggestion.otherName)…", detail: "Merging as soon as they agree")
                    Spacer(minLength: 6)
                    ProgressView().controlSize(.small)
                } else {
                    RoomBannerText(
                        title: "Merge with \(suggestion.otherName)’s recording?",
                        detail: "Same room detected · one transcript, every mic")
                    Spacer(minLength: 6)
                    Button("Dismiss") { store.onRespondToRoomMerge?(false) }
                        .buttonStyle(QuietButtonStyle())
                    Button("Merge") { store.onRespondToRoomMerge?(true) }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                        .help("Keeps your notes private; both Macs get the full transcript")
                }
            }
        }
    }
}

// MARK: - Live Participant Bar

/// A compact row of room participants. Levels are pulled ~10× a second by a `TimelineView` from
/// the engine (never pushed through `@Published`), so the rest of the window does not redraw.
struct CollabParticipantBar: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let room = store.collabRoom
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    TabVisibilityReader { isActiveTab, windowOnScreen in
                        if windowOnScreen && isActiveTab {
                            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                                let levels = store.collabLevelsProvider?() ?? [:]
                                HStack(spacing: 5) {
                                    ForEach(room.participants) { p in
                                        ParticipantChip(
                                            participant: p, telemetry: levels[p.deviceId],
                                            isActive: !room.isRoomPaused && room.activeMicDeviceId == p.deviceId,
                                            isMuted: room.isRoomPaused || (p.isLocal ? room.isMuted : (levels[p.deviceId]?.isMuted ?? false)))
                                    }
                                }
                            }
                        } else {
                            HStack(spacing: 5) {
                                ForEach(room.participants) { p in
                                    ParticipantChip(
                                        participant: p, telemetry: nil,
                                        isActive: !room.isRoomPaused && room.activeMicDeviceId == p.deviceId,
                                        isMuted: room.isRoomPaused || (p.isLocal && room.isMuted))
                                }
                            }
                        }
                    }
                }
                Spacer(minLength: 4)
                Button {
                    store.onToggleCollabMute?()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: room.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(room.isMuted ? "Muted" : "Mute")
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: room.isMuted))
                .help(room.isMuted
                    ? "Unmute: your mic joins the room again"
                    : "Mute: your mic is silenced on this Mac and for the room")
                .accessibilityLabel(room.isMuted ? "Unmute my mic" : "Mute my mic")
            }

            if room.isRoomPaused {
                HStack(spacing: 6) {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                    let who = room.pausedByName ?? "Someone"
                    let atSuffix = room.pausedAtSessionSeconds.map { " at \(MeetingFormatting.clock($0))" } ?? ""
                    Text("Recording paused for everyone by \(who)\(atSuffix)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Resume") {
                        store.onTogglePauseMeeting?()
                    }
                    .buttonStyle(ChipButtonStyle(selected: true))
                    .help("Resume recording for everyone in the room")
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Surface.stage(scheme)))
    }
}

private struct ParticipantChip: View {
    let participant: CollabRoomParticipant
    let telemetry: AudioLevelTelemetry?
    let isActive: Bool
    let isMuted: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 5) {
            RoomCaret()
                .opacity(isActive ? 1 : 0)
            Text(participant.isLocal ? "You" : participant.displayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(isMuted ? 0.5 : 0.9))
                .lineLimit(1)
            if participant.role != .peer {
                Text(participant.role == .host ? "Host" : "Standby")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            if isMuted {
                Image(systemName: "mic.slash")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                LevelTicks(level: telemetry?.meterLevel ?? 0)
            }
            if telemetry?.isNoisy == true && !isMuted {
                Circle()
                    .fill(Color(red: 0.93, green: 0.62, blue: 0.12))
                    .frame(width: 5, height: 5)
                    .help("Noisy mic: captions prefer a cleaner one")
                    .accessibilityLabel("Noisy mic")
            }
        }
        .padding(.leading, 5)
        .padding(.trailing, 7)
        .frame(height: 22)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .help(helpText)
    }

    private var helpText: String {
        var parts = [participant.isLocal ? "You" : participant.displayName]
        if isActive { parts.append("live captions follow this mic") }
        if participant.hasVoiceID { parts.append("Voice ID shared") }
        return parts.joined(separator: " · ")
    }
}

/// Three hairline level ticks (ink, not color) — quiet next to the orange caret.
private struct LevelTicks: View {
    let level: Float

    var body: some View {
        HStack(alignment: .center, spacing: 1.5) {
            ForEach(0..<3, id: \.self) { i in
                let on = level > Float(i) * 0.25 + 0.08
                Capsule()
                    .fill(Color.primary.opacity(on ? 0.7 : 0.15))
                    .frame(width: 2, height: [5, 8, 11][i])
            }
        }
        .frame(height: 11)
        .accessibilityHidden(true)
    }
}

// MARK: - Post-Meeting Voice ID Save Prompt

/// "Save Voice IDs for Alex and Priya?" on a finished room meeting.
struct RoomVoiceIDSaveBanner: View {
    @ObservedObject var store: AppStore
    let meetingId: String

    var body: some View {
        let cards = store.selectedMeetingRoomVoiceIDs
        if !cards.isEmpty {
            RoomBannerCard {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Palette.accent)
                RoomBannerText(
                    title: "Save Voice IDs for \(Self.names(cards.map(\.name)))?",
                    detail: "Shared in this room · names and voices only, never notes")
                Spacer(minLength: 6)
                Button("Not Now") { store.onDismissRoomVoiceIDs?(meetingId) }
                    .buttonStyle(QuietButtonStyle())
                Button("Save") { store.onSaveRoomVoiceIDs?(meetingId) }
                    .buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
    }

    static func names(_ list: [String]) -> String {
        switch list.count {
        case 0: return ""
        case 1: return list[0]
        case 2: return "\(list[0]) and \(list[1])"
        default: return "\(list.prefix(list.count - 1).joined(separator: ", ")), and \(list[list.count - 1])"
        }
    }
}
