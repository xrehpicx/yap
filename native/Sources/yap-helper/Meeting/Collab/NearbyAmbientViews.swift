import AppKit
import SwiftUI

// MARK: - Formatting Helpers

enum NearbyAmbientCopy {
    static func scopeLabel(_ scope: AmbientMuteScope?) -> String {
        switch scope ?? .session {
        case .session: return "this session"
        case .oneHour: return "1 hour"
        case .today: return "rest of today"
        case .always: return "until you unmute"
        }
    }

    static func shortTime(_ date: Date) -> String {
        AmbientFormat.time.string(from: date)
    }

    static func menuStatus(_ listener: NearbyAmbientListener) -> String {
        if let error = listener.lastMuteError { return error }
        if listener.isPendingMute { return "Muting…" }
        if listener.isConfirmedMuted { return "Muted · \(scopeLabel(listener.muteScope))" }
        return "Listening since \(shortTime(listener.firstSeenAt))"
    }

    static func duration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let m = s / 60
        let rem = s % 60
        if m < 60 { return rem == 0 ? "\(m)m" : "\(m)m \(rem)s" }
        let h = m / 60
        let remM = m % 60
        return remM == 0 ? "\(h)h" : "\(h)h \(remM)m"
    }

    static func emerald(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.20, green: 0.84, blue: 0.29)
            : Color(red: 0.11, green: 0.60, blue: 0.25)
    }
}

// MARK: - 1. Main Window Option C Status Rail

/// Calm `30 pt` full-width status rail directly below `TopBar` on Home and Ambient whenever
/// one or more nearby Yappers have Always-On Ambient active (or a listener just stopped).
/// Keeps `Mute myself` plain/matte so `Record` remains the only orange button on Home.
struct NearbyAmbientStatusRail: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    private var listeners: [NearbyAmbientListener] { store.nearbyAmbientListeners }
    private var stoppedNotice: NearbyAmbientStoppedNotice? { store.recentlyStoppedAmbientListener }

    private var isVisible: Bool {
        guard !store.nearbyAmbientRailHidden else { return false }
        return !listeners.isEmpty || stoppedNotice != nil
    }

    private var unmutedListeners: [NearbyAmbientListener] {
        listeners.filter { !$0.isConfirmedMuted && !$0.isPendingMute }
    }

    private var pendingListeners: [NearbyAmbientListener] {
        listeners.filter(\.isPendingMute)
    }

    private var errorListeners: [NearbyAmbientListener] {
        listeners.filter { $0.lastMuteError != nil }
    }

    private var allConfirmedMuted: Bool {
        !listeners.isEmpty && listeners.allSatisfy(\.isConfirmedMuted)
    }

    var body: some View {
        if isVisible {
            VStack(spacing: 0) {
                mainRow
                    .frame(height: 30)
                    .padding(.leading, 13)
                    .padding(.trailing, 10)

                if expanded && listeners.count >= 2 {
                    ForEach(listeners) { listener in
                        Rectangle()
                            .fill(Surface.faintHairline(scheme))
                            .frame(height: 0.5)
                            .padding(.leading, 28)
                        perListenerRow(listener)
                            .frame(height: 26)
                            .padding(.leading, 28)
                            .padding(.trailing, 10)
                    }
                }
            }
            .background(scheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.46))
            .overlay(alignment: .top) {
                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder
    private var mainRow: some View {
        if listeners.isEmpty, let stopped = stoppedNotice {
            HStack(spacing: 8) {
                hollowRingMark
                Text("\(stopped.displayName) stopped Ambient")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                hideButton
            }
        } else if listeners.count == 1, let single = listeners.first {
            singleListenerMainRow(single)
        } else {
            multiListenerMainRow
        }
    }

    @ViewBuilder
    private func singleListenerMainRow(_ listener: NearbyAmbientListener) -> some View {
        HStack(spacing: 8) {
            if let error = listener.lastMuteError {
                hollowRingMark
                Text(error)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("· not muted yet")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                railAction("Try again") {
                    store.requestMuteSelfFromAmbient(
                        peerIds: [listener.peerId],
                        scope: listener.muteScope ?? .always
                    )
                }
                if listener.muteScope == .always {
                    railAction("Cancel mute") { store.onUnmuteSelfFromAmbient?(listener.peerId) }
                }
                railAction("Mute while I talk") {
                    store.onSetAmbientTalkMute?([listener.peerId], true, .session)
                }
                hideButton
            } else if listener.isPendingMute {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.62)
                    .frame(width: 12, height: 12)
                Text("Muting you on \(listener.displayName)’s Mac…")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                hideButton
            } else if listener.isTalkMuteActive && listener.isConfirmedMuted {
                shieldMark
                Text("Muting you while you talk")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("· \(listener.displayName)’s Mac · mic open")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                railAction("Stop") {
                    store.onSetAmbientTalkMute?([listener.peerId], false, .session)
                }
                hideButton
            } else if listener.isConfirmedMuted {
                shieldMark
                Text("Muted from \(listener.displayName)’s Ambient")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("· \(NearbyAmbientCopy.scopeLabel(listener.muteScope))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                erase5mAction(for: listener)
                railAction("Unmute") {
                    store.onUnmuteSelfFromAmbient?(listener.peerId)
                }
                hideButton
            } else {
                orangeCaretMark
                Text("\(listener.displayName) is listening in Ambient nearby")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("· since \(NearbyAmbientCopy.shortTime(listener.firstSeenAt))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                muteControl(label: "Mute myself", peerIds: [listener.peerId])
                hideButton
            }
        }
    }

    private var multiListenerMainRow: some View {
        let stillListening = unmutedListeners
        let firstUnmuted = stillListening.first
        return HStack(spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    if !pendingListeners.isEmpty && stillListening.isEmpty {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.62)
                            .frame(width: 12, height: 12)
                    } else if allConfirmedMuted {
                        shieldMark
                    } else if !errorListeners.isEmpty && stillListening.isEmpty {
                        hollowRingMark
                    } else {
                        orangeCaretMark
                    }
                    if allConfirmedMuted {
                        Text("Muted from \(listeners.count) nearby Macs")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("· \(listeners.map(\.displayName).joined(separator: ", "))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if let first = firstUnmuted {
                        let others = listeners.count - 1
                        Text("\(first.displayName) is listening in Ambient nearby")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("· +\(others) more")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let pending = pendingListeners.first {
                        Text("Muting you on \(pending.displayName)’s Mac…")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            if allConfirmedMuted {
                railAction("Erase last 5m") {
                    for l in listeners { store.onEraseLastAmbientMinutes?(l.peerId, 5) }
                }
                railAction("Unmute all") {
                    store.onUnmuteSelfFromAllAmbient?()
                }
            } else if !stillListening.isEmpty {
                muteControl(label: "Mute me on all", peerIds: stillListening.map(\.peerId))
            }
            hideButton
        }
    }

    private func perListenerRow(_ listener: NearbyAmbientListener) -> some View {
        HStack(spacing: 8) {
            if listener.isPendingMute {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.58)
                    .frame(width: 12, height: 12)
            } else if listener.lastMuteError != nil {
                hollowRingMark
            } else if listener.isConfirmedMuted {
                shieldMark
            } else {
                orangeCaretMark
            }

            Text(listener.displayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let err = listener.lastMuteError {
                Text("· \(err)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if listener.isPendingMute {
                Text("· muting…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else if listener.isConfirmedMuted {
                Text("· muted · \(NearbyAmbientCopy.scopeLabel(listener.muteScope))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                Text("· listening since \(NearbyAmbientCopy.shortTime(listener.firstSeenAt))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if listener.lastMuteError != nil {
                railAction("Try again") {
                    store.requestMuteSelfFromAmbient(peerIds: [listener.peerId], scope: listener.muteScope ?? .always)
                }
                if listener.muteScope == .always {
                    railAction("Cancel mute") { store.onUnmuteSelfFromAmbient?(listener.peerId) }
                }
            } else if listener.isConfirmedMuted {
                erase5mAction(for: listener)
                railAction("Unmute") {
                    store.onUnmuteSelfFromAmbient?(listener.peerId)
                }
            } else if !listener.isPendingMute {
                muteControl(label: "Mute", peerIds: [listener.peerId])
            }
        }
    }

    @ViewBuilder
    private func erase5mAction(for listener: NearbyAmbientListener) -> some View {
        if let ackAt = listener.eraseAckAt, Date().timeIntervalSince(ackAt) < 12 {
            HStack(spacing: 3) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                Text("Erased 5m")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
        } else {
            railAction("Erase last 5m") {
                store.onEraseLastAmbientMinutes?(listener.peerId, 5)
            }
            .help("Immediately erase the last 5 minutes of your speech on \(listener.displayName)’s Mac")
        }
    }

    /// Plain matte/text `Mute myself` + scope dropdown (never orange on Home, so Record stays unique).
    private func muteControl(label: String, peerIds: [String]) -> some View {
        HStack(spacing: 0) {
            Button {
                store.requestMuteSelfFromAmbient(peerIds: peerIds)
            } label: {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 21)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Stay muted on these Macs until you unmute")

            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: 0.5, height: 12)

            Menu {
                Button("This session") {
                    store.requestMuteSelfFromAmbient(peerIds: peerIds, scope: .session)
                }
                Button("1 hour") {
                    store.requestMuteSelfFromAmbient(peerIds: peerIds, scope: .oneHour)
                }
                Button("Rest of today") {
                    store.requestMuteSelfFromAmbient(peerIds: peerIds, scope: .today)
                }
                Button("Always") {
                    store.requestMuteSelfFromAmbient(peerIds: peerIds, scope: .always)
                }
                Divider()
                Button("Also erase my last 5 min") {
                    store.requestMuteSelfFromAmbient(peerIds: peerIds, scope: .session, eraseLastSeconds: 300)
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundColor(Color.secondary)
                    .frame(width: 19, height: 21)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
            .help("Choose how long to stay muted")
        }
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Surface.control(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
        )
    }

    private func railAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .frame(height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(NearbyRailTextButtonStyle())
    }

    private var hideButton: some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                store.dismissNearbyAmbientRail()
            }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(listeners.isEmpty ? "Dismiss notice" : "Hide rail into title bar")
        .accessibilityLabel(listeners.isEmpty ? "Dismiss notice" : "Hide nearby ambient rail")
    }

    private var orangeCaretMark: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(Palette.accent)
            .frame(width: 2, height: 12)
            .frame(width: 12, alignment: .center)
    }

    private var shieldMark: some View {
        Image(systemName: "checkmark.shield")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
            .frame(width: 12, alignment: .center)
    }

    private var hollowRingMark: some View {
        Circle()
            .strokeBorder(Color.secondary.opacity(0.75), lineWidth: 1.2)
            .frame(width: 7, height: 7)
            .frame(width: 12, alignment: .center)
    }
}

private struct NearbyRailTextButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .opacity(configuration.isPressed ? 0.65 : 1)
            .onHover { hovering = $0 }
    }
}

// MARK: - 2. Title-Bar Folded Chip (Resting Option B after Hide)

/// Compact title-bar chip shown in `TopBar` when the user hid the Option C status rail while
/// nearby Ambient listeners are still active. Clicking restores the full status rail.
struct NearbyAmbientTitleBarChip: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var listeners: [NearbyAmbientListener] { store.nearbyAmbientListeners }
    private var allMuted: Bool { !listeners.isEmpty && listeners.allSatisfy(\.isConfirmedMuted) }

    var body: some View {
        if store.nearbyAmbientRailHidden, !listeners.isEmpty {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    store.revealNearbyAmbientRail()
                }
            } label: {
                HStack(spacing: 5) {
                    if allMuted {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                    } else {
                        Circle()
                            .fill(Palette.accent)
                            .frame(width: 5.5, height: 5.5)
                    }
                    Text(label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(hovering ? 1 : 0.85))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    Capsule(style: .continuous)
                        .fill(Surface.control(scheme).opacity(hovering ? 1 : 0.85))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Click to show Nearby Ambient controls")
            .accessibilityLabel("Show nearby ambient status rail")
        }
    }

    private var label: String {
        if listeners.count == 1, let only = listeners.first {
            return allMuted ? "Muted · \(only.displayName)" : "\(only.displayName) listening"
        }
        return allMuted ? "Muted · \(listeners.count)" : "\(listeners.count) listening"
    }
}

// MARK: - 3. No Voice ID Quick-Setup Sheet

/// Lightweight inline sheet shown when the user clicks `Mute myself` without an enrolled self
/// Voice ID. Defaults to a live 5-second voice check, with a secondary "Mute while I talk right now"
/// local VAD fallback.
struct NearbyAmbientVoiceCheckSheet: View {
    @ObservedObject var store: AppStore
    let request: NearbyAmbientVoiceCheckRequest

    @Environment(\.colorScheme) private var scheme

    static let promptWords = ["I’d", "rather", "stay", "out", "of", "this", "one", "for", "now,", "thanks."]
    static let recordingDuration: TimeInterval = 5.0

    var body: some View {
        ObservedLeaf(store.live.voiceCheck) { check in sheet(check.state) }
    }

    private func sheet(_ state: NearbyAmbientQuickVoiceCheckState) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch state {
            case .choose:
                chooseBody
            case .recording(let startedAt, let duration, let level):
                recordingBody(startedAt: startedAt, duration: duration, level: level)
            case .processing:
                processingBody
            case .enrolled:
                switch request.deliveryStatus(in: store.nearbyAmbientListeners) {
                case .confirmed:
                    succeededBody(listenerName: request.primaryDisplayName, scope: request.scope)
                case .pending:
                    processingBody
                case .unconfirmed:
                    Text("Voice ID saved. Couldn’t confirm the mute on every requested Mac.")
                    Button("Done") { dismiss() }
                }
            case .failed(let message):
                failedBody(message: message)
            }
        }
        .padding(18)
        .frame(width: 344)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var chooseBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("One thing first")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Text("\(request.primaryDisplayName)’s Mac can only leave you out if it knows which voice is yours.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Primary option: 5-second voice check
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                    Text("5-second voice check")
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Text("Recommended")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Palette.accent)
                }
                Text("Read one short sentence aloud. Your Mac learns your voice locally and mutes you on \(request.primaryDisplayName)’s Mac right away.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    store.onStartQuickVoiceCheck?(request)
                } label: {
                    Text("Start 5-second voice check")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.accent))
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Surface.card(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))

            // Secondary option: Mute while I talk right now (local VAD pulsing)
            Button {
                store.onSetAmbientTalkMute?(request.peerIds, true, request.scope)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.slash")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("Mute while I talk right now")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Text("No Voice ID needed. Keeps your mic open while active so \(request.primaryDisplayName)’s Mac drops audio whenever you speak — nothing is recorded here.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Surface.control(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
            }
            .buttonStyle(.plain)

            Text("Your voice sample stays on this Mac and the Macs you mute from.")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func recordingBody(startedAt: Date, duration: TimeInterval, level: Double) -> some View {
        TimelineView(.periodic(from: startedAt, by: 0.08)) { ctx in
            let elapsed = max(0, min(duration, ctx.date.timeIntervalSince(startedAt)))
            let fraction = duration > 0 ? elapsed / duration : 0
            let remaining = max(0, Int((duration - elapsed).rounded(.up)))
            let litWords = Int((fraction * Double(Self.promptWords.count)).rounded(.down))

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(Palette.accent)
                        .frame(width: 2.5, height: 13)
                    Text("Read this aloud")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("0:0\(remaining)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                // Prompt sentence with progressive word highlighting
                Self.promptText(litCount: litWords)
                    .font(.system(size: 17, weight: .regular, design: .serif))
                    .italic()
                    .lineSpacing(4)
                    .padding(.vertical, 6)

                // Progress + live audio activity bar
                VStack(spacing: 6) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Surface.hairline(scheme))
                            Capsule()
                                .fill(Palette.accent)
                                .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                        }
                    }
                    .frame(height: 4)

                    HStack(spacing: 3) {
                        ForEach(0..<14, id: \.self) { idx in
                            let threshold = Double(idx + 1) / 14.0
                            let active = level * 1.4 >= threshold * 0.45
                            Capsule()
                                .fill(active ? Palette.accent.opacity(0.85) : Surface.hairline(scheme))
                                .frame(width: 3, height: active ? 9 : 4)
                        }
                        Spacer()
                        Button("Cancel") {
                            store.onCancelQuickVoiceCheck?()
                            store.nearbyAmbientQuickVoiceCheckState = .choose
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                    .frame(height: 14)
                }
            }
        }
    }

    private static func promptText(litCount: Int) -> Text {
        var result = Text("")
        for (idx, word) in promptWords.enumerated() {
            let piece = Text((idx == 0 ? "“" : " ") + word + (idx == promptWords.count - 1 ? "”" : ""))
                .foregroundColor(idx <= litCount ? .primary : .secondary.opacity(0.45))
            result = result + piece
        }
        return result
    }

    private var processingBody: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.nearbyAmbientQuickVoiceCheckState == .enrolled ? "Waiting for mute confirmation…" : "Saving Voice ID…")
                    .font(.system(size: 13, weight: .semibold))
                Text("Muting you on \(request.primaryDisplayName)’s Mac right away.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 12)
    }

    private func succeededBody(listenerName: String, scope: AmbientMuteScope) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                Text("Muted from \(listenerName)’s Ambient")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            Text("Your Voice ID is saved locally. \(listenerName)’s Mac is dropping your voice \(scope == .always ? "" : "for ")\(NearbyAmbientCopy.scopeLabel(scope)).")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failedBody(message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Couldn’t finish voice check")
                .font(.system(size: 13.5, weight: .semibold))
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Mute while I talk") {
                    store.onSetAmbientTalkMute?(request.peerIds, true, request.scope)
                    dismiss()
                }
                Spacer()
                Button("Try again") {
                    store.onStartQuickVoiceCheck?(request)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func dismiss() {
        store.nearbyAmbientVoiceCheckTarget = nil
    }
}

// MARK: - 4. First-Sighting Floating Toast (Non-Activating NSPanel)

/// State driving the top-right non-activating floating toast shown at most once per listening
/// Mac per day when Yap's main window is closed.
final class NearbyAmbientToastModel: ObservableObject {
    enum Stage: Equatable {
        case prompt(peerId: String, displayName: String)
        case pending(peerId: String, displayName: String)
        case confirmed(peerId: String, displayName: String, scope: AmbientMuteScope, erased: Bool)

        func isCurrent(in listeners: [NearbyAmbientListener]) -> Bool {
            switch self {
            case .prompt(let id, _):
                return listeners.contains { $0.peerId == id && $0.canPromptForMute }
            case .pending(let id, _):
                // The listener update arrives just before the acknowledgment callback.
                return listeners.contains { $0.peerId == id && ($0.isPendingMute || $0.isConfirmedMuted) }
            case .confirmed(let id, _, let scope, _):
                return listeners.contains { $0.peerId == id && ($0.isPendingMute || ($0.isConfirmedMuted && $0.muteScope == scope)) }
            }
        }
    }

    @Published var stage: Stage? = nil
}

struct NearbyAmbientToastView: View {
    static let size = CGSize(width: 340, height: 92)

    @ObservedObject var model: NearbyAmbientToastModel
    let onMute: (_ peerId: String) -> Void
    let onErase5m: (_ peerId: String) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Group {
            switch model.stage {
            case .prompt(let peerId, let displayName):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 9) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(Palette.accent)
                            .frame(width: 2.5, height: 28)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(displayName) is listening in Ambient nearby")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("Their Mac’s Always-On Ambient is on.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }

                    HStack(spacing: 8) {
                        // The ONLY orange "Mute myself" button in Yap (inside the floating toast).
                        Button {
                            onMute(peerId)
                        } label: {
                            Text("Mute myself")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 24)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.accent))
                        }
                        .buttonStyle(.plain)

                        Button {
                            onDismiss()
                        } label: {
                            Text("OK")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.control(scheme)))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)

                        Spacer()
                    }
                    .padding(.leading, 11)
                }

            case .pending(_, let displayName):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Muting you on \(displayName)’s Mac…")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Sending your voice exclusion privately.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 8)

            case .confirmed(let peerId, let displayName, let scope, let erased):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Muted from \(displayName)’s Ambient")
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                            Text("\(displayName)’s Mac is dropping your voice · \(NearbyAmbientCopy.scopeLabel(scope))")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }

                    HStack(spacing: 8) {
                        if erased {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("Erased last 5m")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                        } else {
                            Button {
                                onErase5m(peerId)
                            } label: {
                                Text("Erase last 5m")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .frame(height: 24)
                                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.control(scheme)))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            onDismiss()
                        } label: {
                            Text("Done")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                        }
                        .buttonStyle(.plain)

                        Spacer()
                    }
                    .padding(.leading, 23)
                }

            case nil:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .leading)
        .background(
            ZStack {
                VisualEffectBackdrop(material: .hudWindow)
                Surface.windowTint(scheme)
            }
            .clipShape(shape)
        )
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.75))
    }
}

private struct VisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
    }
}

/// Manages the non-activating top-right floating first-sighting toast panel, once-per-Mac-per-day
/// gating, dictation deferral, and 8 s / 6 s auto-dismiss timers.
final class NearbyAmbientToastController {
    static let seenDayDefaultsKey = "yap.nearbyAmbientToastSeenDayByKey"
    static let promptDuration: TimeInterval = 8.0
    static let confirmedDuration: TimeInterval = 6.0

    private let model = NearbyAmbientToastModel()
    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?
    private var deferredListener: NearbyAmbientListener?

    var onMute: ((_ peerId: String) -> Void)?
    var onErase5m: ((_ peerId: String) -> Void)?

    /// Evaluates whether a newly sighted nearby Ambient listener should trigger the once-per-day
    /// floating toast. Skipped if main window is open, already muted (including `"Always"`), or
    /// already seen today. Deferred until dictation finishes if currently dictating.
    func consider(
        listeners: [NearbyAmbientListener],
        isMainWindowVisible: Bool,
        isDictating: Bool,
        now: Date = Date()
    ) {
        if isMainWindowVisible || model.stage?.isCurrent(in: listeners) == false { dismiss() }
        deferredListener = nil
        guard !isMainWindowVisible, model.stage == nil else { return }
        let dayKey = Self.dayKey(for: now)
        let seen = seenDayMap()
        guard let candidate = listeners.first(where: { listener in
            guard listener.canPromptForMute else { return false }
            let key = Self.storageKey(for: listener)
            return seen[key] != dayKey
        }) else {
            return
        }
        if isDictating {
            deferredListener = candidate
            return
        }
        presentPrompt(for: candidate, now: now)
    }

    /// Called when dictation returns to idle so a deferred first-sighting toast can appear cleanly.
    func flushDeferredIfEligible(
        listeners: [NearbyAmbientListener],
        isMainWindowVisible: Bool,
        isDictating: Bool,
        now: Date = Date()
    ) {
        guard !isDictating, let deferred = deferredListener else { return }
        deferredListener = nil
        guard !isMainWindowVisible, model.stage == nil else { return }
        if let fresh = listeners.first(where: {
            $0.peerId == deferred.peerId && $0.sessionToken == deferred.sessionToken && $0.canPromptForMute
        }) {
            presentPrompt(for: fresh, now: now)
        }
    }

    func markPending(peerId: String, displayName: String) {
        model.stage = .pending(peerId: peerId, displayName: displayName)
        scheduleDismiss(after: Self.promptDuration)
        showPanel()
    }

    func handleMuteAck(peerId: String, displayName: String, scope: AmbientMuteScope, erasedCount: Int?) {
        guard let current = model.stage else { return }
        let matches: Bool
        switch current {
        case .prompt(let id, _), .pending(let id, _), .confirmed(let id, _, _, _):
            matches = (id == peerId)
        }
        guard matches else { return }
        model.stage = .confirmed(peerId: peerId, displayName: displayName, scope: scope, erased: erasedCount != nil)
        scheduleDismiss(after: Self.confirmedDuration)
        showPanel()
    }

    func dismiss() {
        deferredListener = nil
        dismissWork?.cancel()
        dismissWork = nil
        model.stage = nil
        panel?.orderOut(nil)
    }

    private func presentPrompt(for listener: NearbyAmbientListener, now: Date) {
        var seen = seenDayMap()
        seen[Self.storageKey(for: listener)] = Self.dayKey(for: now)
        UserDefaults.standard.set(seen, forKey: Self.seenDayDefaultsKey)
        model.stage = .prompt(peerId: listener.peerId, displayName: listener.displayName)
        showPanel()
        scheduleDismiss(after: Self.promptDuration)
    }

    private func scheduleDismiss(after delay: TimeInterval) {
        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func showPanel() {
        let panel = panel ?? makePanel()
        self.panel = panel
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(
            x: visible.maxX - panel.frame.width - 14,
            y: visible.maxY - panel.frame.height - 10
        ))
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NearbyAmbientFloatingPanel(
            contentRect: NSRect(origin: .zero, size: NearbyAmbientToastView.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NearbyAmbientToastView(
            model: model,
            onMute: { [weak self] peerId in
                if case .prompt(_, let name)? = self?.model.stage {
                    self?.markPending(peerId: peerId, displayName: name)
                }
                self?.onMute?(peerId)
            },
            onErase5m: { [weak self] peerId in
                self?.onErase5m?(peerId)
            },
            onDismiss: { [weak self] in
                self?.dismiss()
            }
        )
        let host = NearbyAmbientFirstClickHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }

    private static func storageKey(for listener: NearbyAmbientListener) -> String {
        (listener.listenerDeviceId ?? listener.peerId).lowercased()
    }

    private static func dayKey(for date: Date) -> String {
        let cal = Calendar.current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func seenDayMap() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.seenDayDefaultsKey) as? [String: String] ?? [:]
    }
}

private final class NearbyAmbientFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class NearbyAmbientFirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 5. Menu Bar Custom Block View

/// Custom SwiftUI block placed directly under the status row in Yap's `NSMenu` when someone
/// nearby is listening in Ambient. Visually separate from `"Privacy Mute Ambient"` further down.
struct NearbyAmbientMenuBlockView: View {
    let listeners: [NearbyAmbientListener]
    let onMute: (_ peerId: String) -> Void
    let onUnmute: (_ peerId: String) -> Void
    let onErase5m: (_ peerId: String) -> Void

    @Environment(\.colorScheme) private var scheme

    static func preferredHeight(for count: Int) -> CGFloat {
        26 + CGFloat(max(1, count)) * 28 + 6
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("NEARBY AMBIENT")
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 6)

            ForEach(listeners) { listener in
                HStack(spacing: 7) {
                    if listener.isConfirmedMuted {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                            .frame(width: 12)
                    } else {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(Palette.accent)
                            .frame(width: 2, height: 11)
                            .frame(width: 12)
                    }

                    VStack(alignment: .leading, spacing: 0.5) {
                        Text(listener.displayName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(NearbyAmbientCopy.menuStatus(listener))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    if listener.isConfirmedMuted {
                        Button("Erase 5m") { onErase5m(listener.peerId) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        Button("Unmute") { onUnmute(listener.peerId) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    } else {
                        Button("Mute myself") { onMute(listener.peerId) }
                            .disabled(listener.isPendingMute)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 26)
            }
        }
        .padding(.bottom, 4)
        .frame(width: 280, alignment: .leading)
    }
}

// MARK: - 6. Listener Side: Ambient Header Chip & Read-Only Popover

/// Quiet second-row header chip in the Ambient Timeline's right slot (`"Hitesh muted themselves"`
/// or `"2 nearby muted"`). Opens a calm read-only popover explaining that their voice & audio are
/// excluded and only they can unmute.
struct AmbientMutedPeersHeaderChip: View {
    let peers: [AmbientMutedPeerSummary]
    @Environment(\.colorScheme) private var scheme
    @State private var showingPopover = false
    @State private var hovering = false

    private var label: String {
        if peers.count == 1, let only = peers.first {
            return "\(only.displayName) muted themselves"
        }
        return "\(peers.count) nearby muted"
    }

    var body: some View {
        if !peers.isEmpty {
            Button {
                showingPopover.toggle()
            } label: {
                HStack(spacing: 4.5) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                    Text(label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(hovering ? Color.primary : Color.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Click to see who muted themselves from your Ambient")
            .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
                AmbientMutedPeersPopover(peers: peers)
            }
        }
    }
}

struct AmbientMutedPeersPopover: View {
    let peers: [AmbientMutedPeerSummary]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MUTED FROM YOUR AMBIENT")
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(peers) { peer in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NearbyAmbientCopy.emerald(scheme))
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(peer.displayName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text("since \(NearbyAmbientCopy.shortTime(peer.since)) · \(peer.scope == .always ? "until they unmute" : NearbyAmbientCopy.scopeLabel(peer.scope))")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            if peer.didEraseRecent {
                                Text("erased their last 5 min")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 2)
                            .help("Read-only — only \(peer.displayName) can unmute themselves")
                    }
                }
            }

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            Text("Their choice. This Mac leaves their voice out of the audio and the transcript, and only they can turn it back on.")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 286, alignment: .leading)
    }
}

// MARK: - 7. In-Transcript Peer-Muted Margin-Note Row

/// Quiet margin-note row for a peer-muted placeholder segment (`segment.isPeerMuted`).
/// Renders zero transcript text and no play button (the underlying audio is strictly silent).
struct AmbientPeerMutedRow: View {
    let timeLabel: String
    let peerName: String
    let durationSeconds: Double
    /// Aligns with `AmbientTurnRow` columns when true; uses compact meeting transcript inset when false.
    var ambientLayout: Bool = true

    private var captionDuration: String {
        NearbyAmbientCopy.duration(durationSeconds)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if ambientLayout {
                Color.clear.frame(width: AmbientTurnRow.playWidth, height: 1)
                Text(timeLabel)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: AmbientTurnRow.timeWidth, alignment: .trailing)
                Image(systemName: "mic.slash")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: AmbientTurnRow.gutterWidth + 12, alignment: .center)
            } else {
                Text(timeLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, alignment: .leading)
                Image(systemName: "mic.slash")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 6)
            }

            (
                Text(peerName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.secondary)
                + Text(" spoke · muted themselves · \(captionDuration)")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary.opacity(0.68))
            )
            .lineLimit(1)
            .truncationMode(.tail)

            Spacer(minLength: 0)
        }
        .padding(.vertical, ambientLayout ? 2 : 5)
        .padding(.horizontal, ambientLayout ? 0 : 10)
        .help("\(peerName) muted themselves from Ambient — audio and transcript were excluded")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(peerName) spoke, muted themselves, \(captionDuration)")
    }
}
