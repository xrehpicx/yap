import SwiftUI
import YapCore

// The session itself is `YapRemoteMacSession` in YapCore: which Mac, what it said it is
// doing, and whether that is a moment old. `YapRemoteMacSessionService` keeps it up to date
// and `YapAppModel.remoteMacSession` is the one the card is for.

/// "14:22", "1:02:07".
enum YapElapsedFormat {
    static func clock(_ seconds: TimeInterval) -> String {
        let whole = Int(max(0, seconds))
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let secs = whole % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// The card at the top of the Ambient tab while a paired Mac is listening or recording:
/// which Mac, what it is doing, for how long, the last line it heard, and its controls.
///
///   Ambient    Meeting · Mark · Catch-Up · Stop
///   Meeting    Pause (or Resume) · Mark · Catch-Up · Stop
///
/// Each goes to that Mac as it is tapped. Under them is whether the session is also on the
/// Lock Screen as a Live Activity, and "Show Live Activity" when it was sent away.
///
/// A plain list row: no colored background. The dot is red for a meeting and the accent
/// for Ambient; nothing else on it has a color.
struct RemoteMacSessionBanner: View {
    let session: YapRemoteMacSession
    var privacyLockEnabled: Bool = false
    /// How this session stands with its Live Activity. `nil`: not known yet.
    var mirrorState: YapRemoteMacMirrorState? = nil
    /// How this iPhone is reaching the Mac, when that is known.
    var transport: YapComputeTransport? = nil
    /// The button that is on its way to the Mac: the row waits for it.
    var pendingButton: YapRemoteMacActivityButton? = nil
    /// `nil`: the session is shown and nothing can be sent to the Mac.
    var onButton: ((YapRemoteMacActivityButton) -> Void)?
    /// "Show Live Activity".
    var onShowLiveActivity: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    private var isPaused: Bool {
        session.status.isPaused
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            preview
            if onButton != nil {
                actions
            }
            mirrorRow
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("ambient_remote_mac_card")
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(session.isMeeting ? YapTheme.recording : YapTheme.accent)
                .frame(width: 8, height: 8)
                .opacity(isPaused ? 0.35 : (isPulsing ? 0.35 : 1))
                .animation(
                    isPaused || reduceMotion
                        ? nil
                        : .easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                    value: isPulsing
                )
                .onAppear { isPulsing = true }
                .accessibilityHidden(true)

            Image(systemName: session.resolvedIconSymbolName)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            // The Mac's name over what it is doing, so neither is cut short beside the clock.
            VStack(alignment: .leading, spacing: 1) {
                Text(session.macName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(YapTheme.textPrimary)
                    .lineLimit(1)
                Text(session.isStale ? "\(session.activityLabel) · Reconnecting…" : session.activityLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                // Ticks once a second, and not at all while the Mac is paused.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(YapElapsedFormat.clock(session.elapsed(at: context.date)))
                        .monospacedDigit()
                }
                if let transport {
                    Image(systemName: transport == .tailscale ? "network" : "wifi")
                        .imageScale(.small)
                        .accessibilityLabel(transport.label)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(session.title)
    }

    // MARK: - Last Line

    @ViewBuilder
    private var preview: some View {
        if privacyLockEnabled || session.status.isPrivacyRedacted {
            Label("Hidden by Privacy Lock", systemImage: "lock.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("ambient_remote_mac_locked")
        } else if session.status.vaultLocked {
            Label("Locked on \(session.macName)", systemImage: "lock.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if let line = session.previewLine(privacyLocked: privacyLockEnabled), !line.isEmpty {
            Text(line)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ambient_remote_mac_line")
        }
    }

    // MARK: - Controls

    /// The same row as the Mac's Live Activity, in the same order.
    private var buttons: [YapRemoteMacActivityButton] {
        YapRemoteMacActivityButton.row(for: session.status.mode, isPaused: isPaused, showingCatchUp: false)
    }

    private var actions: some View {
        // All four in one row where they fit. On a narrower iPhone Stop becomes its red
        // square alone, then "Start Meeting" becomes "Meeting"; only after that do they scroll.
        ViewThatFits(in: .horizontal) {
            pillRow(compactStop: false, shortTitles: false)
            pillRow(compactStop: true, shortTitles: false)
            pillRow(compactStop: true, shortTitles: true)
            ScrollView(.horizontal, showsIndicators: false) {
                pillRow(compactStop: true, shortTitles: true)
            }
        }
        .disabled(pendingButton != nil)
        .opacity(pendingButton != nil ? 0.5 : 1)
        .animation(.snappy(duration: 0.2), value: pendingButton)
    }

    private func pillRow(compactStop: Bool, shortTitles: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(buttons, id: \.self) { button in
                pill(button, iconOnly: compactStop && button == .stop, shortTitle: shortTitles)
            }
        }
    }

    private func title(for button: YapRemoteMacActivityButton, short: Bool) -> String {
        button == .startMeeting && !short ? "Start Meeting" : button.title
    }

    private func pill(_ button: YapRemoteMacActivityButton, iconOnly: Bool, shortTitle: Bool) -> some View {
        Button {
            onButton?(button)
        } label: {
            Group {
                if iconOnly {
                    Image(systemName: button.symbolName)
                } else {
                    Label(title(for: button, short: shortTitle), systemImage: button.symbolName)
                        .labelStyle(YapCompactPillLabelStyle())
                }
            }
            .font(.footnote.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(button == .stop ? YapTheme.danger : YapTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
            .contentShape(Capsule())
        }
        // Plain, so each pill takes its own tap instead of the whole row.
        .buttonStyle(.plain)
        .accessibilityLabel(button.accessibilityLabel(computerName: session.macName))
        .accessibilityIdentifier("ambient_remote_mac_\(button.rawValue)")
    }

    // MARK: - Live Activity

    /// Whether this session is on the Lock Screen too, and the way to put it back there.
    @ViewBuilder
    private var mirrorRow: some View {
        switch mirrorState {
        case .mirrored:
            Label("Showing as a Live Activity", systemImage: "platter.filled.top.iphone")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("ambient_remote_mac_mirrored")
        case .dismissed:
            if let onShowLiveActivity {
                Button {
                    onShowLiveActivity()
                } label: {
                    Label("Show Live Activity", systemImage: "platter.filled.top.iphone")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityIdentifier("ambient_remote_mac_show_activity")
            }
        case .off, .unavailable, nil:
            EmptyView()
        }
    }
}

/// A paired Mac's session as a card on the canvas, above the Ambient timeline and above
/// the Meetings library. Shown only while a paired Mac says it is listening or recording.
struct YapRemoteMacSessionCard: View {
    let session: YapRemoteMacSession

    @EnvironmentObject private var model: YapAppModel

    /// One line of it, for the Ambient timeline: the deck has the controls, a tap away.
    func compact() -> some View {
        YapRemoteMacSessionRow(session: session)
    }

    var body: some View {
        RemoteMacSessionBanner(
            session: session,
            privacyLockEnabled: model.settings.privacyLockEnabled,
            mirrorState: model.remoteMacMirrorState,
            transport: model.remoteMacTransport,
            pendingButton: model.remoteMacPendingButton,
            // The sample session of a debug build has no Mac to send anything to.
            onButton: model.canControlRemoteMac ? { model.sendRemoteMacButton($0) } : nil,
            onShowLiveActivity: model.canControlRemoteMac ? { model.showRemoteMacLiveActivity() } : nil
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .yapEditorialCard()
    }
}

/// `● MacBook Pro   Listening   24:58 ›`. It never has the Mac's words, so there is nothing on it for
/// Privacy Lock to hide.
private struct YapRemoteMacSessionRow: View {
    let session: YapRemoteMacSession

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dynamicTypeSize) private var typeSize

    /// It was swiped off the Lock Screen, and this is the way back.
    private var canShowLiveActivity: Bool {
        model.canControlRemoteMac && model.remoteMacMirrorState == .dismissed
    }

    var body: some View {
        HStack(spacing: 10) {
            YapPulsingDot(color: session.isMeeting ? YapTheme.recording : YapTheme.accent, isActive: !session.status.isPaused)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    name
                    HStack(spacing: 10) { state }
                }
                Spacer(minLength: 0)
            } else {
                name.layoutPriority(1)
                Spacer(minLength: 0)
                state
            }
            Image(systemName: "chevron.right")
                .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.4))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .ambientJournalCard()
        .contextMenu {
            if canShowLiveActivity {
                Button("Show Live Activity", systemImage: "platter.filled.top.iphone") { model.showRemoteMacLiveActivity() }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityActions {
            if canShowLiveActivity {
                Button("Show Live Activity") { model.showRemoteMacLiveActivity() }
            }
        }
        .accessibilityIdentifier("ambient_remote_mac_row")
    }

    private var name: some View {
        Text(session.macName)
            .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 2))
            .foregroundStyle(YapEditorialPalette.ink)
            .lineLimit(1)
    }

    @ViewBuilder
    private var state: some View {
        Text(session.isStale ? "Reconnecting…" : session.activityLabel)
            .font(YapJournalType.meta)
            .foregroundStyle(YapEditorialPalette.ink2)
            .lineLimit(1)
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(YapElapsedFormat.clock(session.elapsed(at: context.date)))
                .font(YapJournalType.meta)
                .foregroundStyle(YapEditorialPalette.ink2)
                .fixedSize()
        }
    }
}

/// A pill's symbol and word, closer together than a list row's label puts them.
private struct YapCompactPillLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
                .imageScale(.small)
            configuration.title
        }
    }
}
