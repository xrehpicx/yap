import SwiftUI

// MARK: - Shared Bits

/// A thin orange progress line on a hairline track.
private struct CollabProgressLine: View {
    let fraction: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Surface.hairline(scheme))
                Capsule().fill(Palette.accent).frame(width: max(3, geo.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 3)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}

private struct CollabCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Surface.card(scheme)))
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}

private struct CollabNote: View {
    let symbol: String
    let text: String
    var tint: Color = .secondary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium)).foregroundStyle(tint)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The four digits, spaced like a code on a card.
private struct CollabCodeDigits: View {
    let code: String

    var body: some View {
        HStack(spacing: 10) {
            ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                Text(String(digit))
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
    }
}

// MARK: - Host Approval Panel

/// The room-check badge on a pairing request: heard / code matched / trusted / not verified.
struct CollabRoomBadge: View {
    let verification: CollabRoomVerification
    var listening = false

    var body: some View {
        HStack(spacing: 5) {
            switch verification {
            case .unverified where listening:
                ProgressView().controlSize(.mini)
                Text("Listening for their Yap chime…").foregroundStyle(.secondary)
            case .unverified:
                Text(verification.badge).foregroundStyle(.orange)
            case .trustedMac:
                Image(systemName: "checkmark.seal.fill").foregroundStyle(Palette.accent)
                Text(verification.badge).foregroundStyle(.secondary)
            default:
                Text(verification.badge).foregroundStyle(.green)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .accessibilityElement(children: .combine)
    }
}

/// Content of the floating "<Mac> wants to connect" panel on the host. Several Macs can wait at
/// once; a chip row switches between them and every room check binds to its own request.
struct CollabPairingPromptView: View {
    @ObservedObject var store: AppStore
    @State private var trust = true
    @State private var selectedId: String?
    @State private var code = ""
    @Environment(\.colorScheme) private var scheme

    static let size = CGSize(width: 340, height: 244)

    private var requests: [CollabPairingRequest] { store.pendingPairingRequests }

    private var selected: CollabPairingRequest? {
        requests.first { $0.id == selectedId } ?? requests.first
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            if requests.count > 1 { switcher }
            if let request = selected { card(request) }
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(shape.fill(Palette.paper(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .clipShape(shape)
        .onChange(of: selected?.id) { _, _ in code = "" }
    }

    private var switcher: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(requests.count) \(requests.count == 1 ? "Mac" : "Macs") asking to join")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(requests) { request in
                        Button {
                            selectedId = request.id
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(request.verification.isVerified ? Color.green : Color.secondary.opacity(0.45))
                                    .frame(width: 5, height: 5)
                                Text(request.peerName).lineLimit(1)
                            }
                        }
                        .buttonStyle(ChipButtonStyle(selected: request.id == selected?.id))
                        .accessibilityLabel("\(request.peerName), \(request.verification.badge)")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func card(_ request: CollabPairingRequest) -> some View {
        let requireSameRoom = store.config.collabRequireSameRoom
        HStack(spacing: 8) {
            Image(systemName: "laptopcomputer.and.arrow.down")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(request.peerName) wants to \(request.intent == .joinRoom ? "join your room" : "sync Voice IDs")")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text(request.isTrusted ? "Trusted Mac · \(request.fingerprint)" : "Mac \(request.fingerprint)")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }

        VStack(alignment: .leading, spacing: 3) {
            CollabRoomBadge(verification: request.verification, listening: request.hostListening && !request.lockedOut)
            if let hint = request.voiceHint {
                Text("🎙 Sounds like \(hint)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help("A guess from Voice ID. It never lets anyone in by itself.")
            }
        }

        if request.lockedOut {
            CollabNote(symbol: "lock", text: "Too many wrong codes. Try again in a few minutes.", tint: .orange)
        } else if !request.isTrusted && !request.verification.isVerified {
            codeEntry(request)
        } else {
            Text(request.isTrusted
                ? "You trusted this Mac before. Nothing leaves this Mac until you allow it."
                : "Allow to let it \(request.intent == .joinRoom ? "add its mic to this meeting" : "see and send speaker profiles"). Notes stay private.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Spacer(minLength: 0)
        HStack(spacing: 8) {
            if !request.isTrusted {
                Toggle("Trust this Mac", isOn: $trust)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .help("Next time it connects without a room check")
            }
            Spacer()
            Button("Deny") {
                store.onRespondToPairingRequest?(request.id, false, false)
            }
            .buttonStyle(MatteButtonStyle())
            if !request.lockedOut && !request.isTrusted && !request.verification.isVerified && !requireSameRoom {
                Button("Allow Without Room Check") {
                    store.onRespondToPairingRequest?(request.id, true, trust)
                }
                .buttonStyle(MatteButtonStyle())
                .help("⚠️ Not verified in this room")
            } else {
                Button("Allow") {
                    store.onRespondToPairingRequest?(request.id, true, request.isTrusted || trust)
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(!request.canAllow(requireSameRoom: requireSameRoom))
                .help(request.canAllow(requireSameRoom: requireSameRoom) ? "" : "Waiting to confirm this Mac is in your room")
            }
        }
    }

    private func codeEntry(_ request: CollabPairingRequest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(request.hostListening ? "Or type the code on their screen" : "Type the code on their screen")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                TextField("0000", text: Binding(get: { code }, set: { code = CollabPairingCode.normalize($0) }))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .frame(width: 58)
                    .onSubmit { submit(request) }
                    .accessibilityLabel("Code shown on \(request.peerName)")
                Button("Check") { submit(request) }
                    .buttonStyle(MatteButtonStyle())
                    .disabled(code.count != CollabPairingCode.digits)
            }
            if let notice = request.pinNotice {
                Text(notice).font(.system(size: 10.5)).foregroundStyle(.orange)
            }
        }
    }

    private func submit(_ request: CollabPairingRequest) {
        guard code.count == CollabPairingCode.digits else { return }
        store.onSubmitHostPairingCode?(request.id, code)
        code = ""
    }
}

// MARK: - Joining Mac room check

/// The two words (and the fallback code) on the joining Mac.
struct CollabGuestRoomCheckView: View {
    let check: CollabGuestRoomCheck
    var onReplay: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if check.verification.isVerified {
                CollabNote(symbol: "checkmark.circle.fill", text: "\(check.verification.badge) Waiting for \(check.peerName) to allow…", tint: .green)
            } else {
                switch check.stage {
                case .chiming:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Playing the Yap chime so \(check.peerName)’s Mac can hear you’re in the room…")
                            .font(.system(size: 12.5, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .sayWords:
                    Text("Say these two words out loud:")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(check.words)
                        .font(.system(size: 24, weight: .semibold))
                        .textSelection(.enabled)
                        .accessibilityLabel("Say: \(check.evenWord), \(check.oddWord)")
                    if let onReplay {
                        Button("Play the Chime Again", action: onReplay).buttonStyle(QuietButtonStyle())
                    }
                case .readCode:
                    Text("Read this code to \(check.peerName):")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    CollabCodeDigits(code: check.pin)
                }
                if check.stage != .readCode {
                    CollabNote(symbol: "number", text: "Can’t be heard? \(check.peerName) can type \(check.pin) instead.")
                }
            }
            CollabNote(symbol: "lock", text: "These are made for this encrypted connection only, so a Mac outside the room can’t reuse them.")
        }
    }
}

// MARK: - Your Voice ID

/// The top card on Speaker Profiles: record ten seconds of your own voice so Yap can label you in
/// room meetings and on Macs you sync with.
struct YourVoiceIDCard: View {
    @ObservedObject var store: AppStore

    var body: some View {
        let profile = store.selfVoiceProfile
        CollabCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: profile?.hasVoiceprint == true ? "person.wave.2.fill" : "person.wave.2")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(profile?.hasVoiceprint == true ? Palette.accent : .secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Your Voice ID").font(.system(size: 12.5, weight: .semibold))
                            if let profile, profile.hasVoiceprint {
                                Text(profile.sampleCount == 1 ? "\(profile.name) · 1 sample" : "\(profile.name) · \(profile.sampleCount) samples")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(profile?.hasVoiceprint == true
                            ? "Yap labels you as you in meetings and on Macs you sync with."
                            : "Read one sentence for 10 seconds so Yap knows it’s you, here and with other Yappers.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                    idleActions(hasVoice: profile?.hasVoiceprint == true)
                }
                SelfVoiceEnrollmentStatus(store: store)
            }
        }
    }

    @ViewBuilder
    private func idleActions(hasVoice: Bool) -> some View {
        switch store.selfVoiceEnrollment {
        case .recording, .processing:
            EmptyView()
        default:
            Button(hasVoice ? "Add Sample" : "Enroll My Voice ID") {
                store.onEnrollSelfVoiceID?()
            }
            .buttonStyle(MatteButtonStyle(prominent: !hasVoice))
            .disabled(store.isRecordingMeeting || store.isRecordingVoiceSample)
            .help(store.isRecordingMeeting ? "Stop the meeting first" : "Record 10 seconds of your voice")
        }
    }

}

/// The sentence to read, the ten seconds, and how it went. On every page that can start it.
struct SelfVoiceEnrollmentStatus: View {
    @ObservedObject var store: AppStore

    @ViewBuilder var body: some View {
        switch store.selfVoiceEnrollment {
        case .idle:
            if store.isRecordingMeeting {
                CollabNote(symbol: "info.circle", text: "Voice ID can be recorded once the meeting ends.")
            }
        case .recording(let startedAt):
            VStack(alignment: .leading, spacing: 8) {
                Text("Read aloud:")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(SelfVoiceEnrollment.sampleSentence)
                    .font(.system(size: 13.5, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.periodic(from: startedAt, by: 0.1)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                    let total = SelfVoiceEnrollment.recordingSeconds
                    HStack(spacing: 8) {
                        Circle().fill(Color.red).frame(width: 6.5, height: 6.5)
                        CollabProgressLine(fraction: elapsed / total)
                        Text("\(Int(min(elapsed, total).rounded(.down))) / \(Int(total)) s")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                        Button("Done") { store.onFinishSelfVoiceID?() }
                            .buttonStyle(MatteButtonStyle())
                            .disabled(elapsed < SelfVoiceEnrollment.minimumSeconds)
                        Button("Cancel") { store.onCancelSelfVoiceID?() }
                            .buttonStyle(QuietButtonStyle())
                    }
                }
            }
        case .processing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Saving your Voice ID…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        case .succeeded(let count):
            CollabNote(
                symbol: "checkmark.circle.fill",
                text: count > 1 ? "Saved. \(count) samples make your Voice ID steadier across rooms and mics." : "Saved. Add another sample in a different room for better accuracy.",
                tint: .green)
        case .failed(let message):
            HStack(spacing: 8) {
                CollabNote(symbol: "exclamationmark.circle", text: message, tint: .orange)
                Spacer(minLength: 4)
                Button("Try Again") { store.onEnrollSelfVoiceID?() }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(store.isRecordingMeeting)
            }
        }
    }
}

// MARK: - Sync with Nearby Mac

struct VoiceprintSyncSheet: View {
    @ObservedObject var store: AppStore
    var onClose: () -> Void
    @State private var pullIds: Set<String> = []
    @State private var pushIds: Set<String> = []
    @State private var reviewSeeded = false
    @ObservedObject private var gate: PeoplePrivacyGate
    @Environment(\.colorScheme) private var scheme

    init(store: AppStore, onClose: @escaping () -> Void) {
        self.store = store
        self.onClose = onClose
        gate = store.peopleVoices.gate
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync with Nearby Yapper").font(.system(size: 14, weight: .semibold))
                    Text("Share speaker profiles with other Yappers nearby.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    close()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            if gate.isShut {
                PeopleLockedView(gate: gate)
            } else {
                content
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onChange(of: gate.isShut) { _, shut in
            guard shut else { return }
            (pullIds, pushIds) = ([], [])
            store.onCancelVoiceprintSync?()
        }
        .frame(width: 460, height: 470)
        .background(Palette.paper(scheme))
        .onAppear { store.onSetNearbyDemand?("sync-sheet", true) }
        .onDisappear {
            store.onSetNearbyDemand?("sync-sheet", false)
            if store.voiceprintSyncPhase != .idle { store.onCancelVoiceprintSync?() }
        }
        .onChange(of: store.voiceprintSyncPhase) { _, phase in
            if case .review = phase {} else { reviewSeeded = false }
        }
    }

    private func close() {
        store.onCancelVoiceprintSync?()
        onClose()
    }

    @ViewBuilder
    private var content: some View {
        switch store.voiceprintSyncPhase {
        case .idle:
            pickPeer
        case .connecting:
            busy("Connecting securely…")
        case .roomCheck(let check):
            VStack(alignment: .leading, spacing: 12) {
                CollabGuestRoomCheckView(check: check, onReplay: { store.onReplayRoomChime?() })
                Spacer()
                HStack {
                    Spacer()
                    Button("Cancel") { store.onCancelVoiceprintSync?() }.buttonStyle(MatteButtonStyle())
                }
            }
        case .waitingForApproval(let name):
            busy("Waiting for \(name) to allow…", detail: "Click Allow on the other Mac.")
        case .review(let review):
            reviewList(review)
        case .applying:
            busy("Syncing…")
        case .done(let summary):
            VStack(alignment: .leading, spacing: 12) {
                CollabNote(symbol: "checkmark.circle.fill", text: summary, tint: .green)
                Spacer()
                HStack {
                    Spacer()
                    Button("Done") { close() }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 12) {
                CollabNote(symbol: "exclamationmark.circle", text: message, tint: .orange)
                Spacer()
                HStack {
                    Spacer()
                    Button("Close") { close() }.buttonStyle(MatteButtonStyle())
                    Button("Try Again") { store.voiceprintSyncPhase = .idle }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                }
            }
        }
    }

    private func busy(_ title: String, detail: String? = nil) -> some View {
        VStack(spacing: 8) {
            Spacer()
            ProgressView().controlSize(.small)
            Text(title).font(.system(size: 12.5, weight: .medium))
            if let detail {
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            HStack {
                Spacer()
                Button("Cancel") { store.onCancelVoiceprintSync?() }.buttonStyle(MatteButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var pickPeer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !store.config.collabEnabled {
                CollabCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Nearby is off").font(.system(size: 12.5, weight: .semibold))
                        Text("Turn it on to find other Yappers on this network. macOS will ask to allow Local Network access.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Turn On Nearby") {
                            store.updateConfig { $0.collabEnabled = true }
                            store.markNearbyIntroSeen()
                        }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                    }
                }
            } else if store.nearbySnapshot.permissionDenied {
                LocalNetworkDeniedCard(store: store)
            } else {
                let peers = store.nearbySnapshot.peers
                if peers.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking for Macs running Yap…").font(.system(size: 12))
                    }
                    CollabNote(symbol: "info.circle", text: "Open Yap on the other Mac with Nearby on. Works over the same Wi-Fi or directly nearby (Wi-Fi & Bluetooth on).")
                } else {
                    Text("Nearby Macs")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(Array(peers.enumerated()), id: \.element.id) { index, peer in
                        NearbyPeerRow(index: index, peer: peer) {
                            store.onSyncVoiceprintsWithPeer?(peer.id)
                        }
                    }
                    CollabNote(symbol: "lock", text: "The connection is end-to-end encrypted. The other Mac checks you’re in the same room with a short chime, unless you trusted it before.")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func reviewList(_ review: VoiceprintSyncReview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    section(title: "From \(review.peerName)") {
                        if review.incoming.isEmpty {
                            Text("No speaker profiles with a voice on that Mac yet.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        ForEach(review.incoming) { item in
                            SyncChecklistRow(
                                title: item.card.name,
                                subtitle: item.detail ?? item.card.role,
                                badge: item.label,
                                badgeTint: badgeTint(item.kind),
                                enabled: item.isSelectable,
                                isOn: Binding(
                                    get: { pullIds.contains(item.id) },
                                    set: { on in if on { pullIds.insert(item.id) } else { pullIds.remove(item.id) } }))
                        }
                    }
                    section(title: "Send to \(review.peerName)") {
                        if review.outgoing.isEmpty {
                            Text("No speaker profiles with a voice on this Mac yet.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        ForEach(review.outgoing) { card in
                            SyncChecklistRow(
                                title: card.name,
                                subtitle: card.id == review.selfProfileId ? "Your Voice ID" : card.role,
                                badge: nil,
                                badgeTint: .secondary,
                                enabled: true,
                                isOn: Binding(
                                    get: { pushIds.contains(card.id) },
                                    set: { on in if on { pushIds.insert(card.id) } else { pushIds.remove(card.id) } }))
                        }
                    }
                }
            }
            CollabNote(symbol: "lock", text: "Notes stay private on this Mac. Only names, roles, colors and voice fingerprints are shared.")
            HStack {
                Spacer()
                Button("Cancel") { store.onCancelVoiceprintSync?() }.buttonStyle(MatteButtonStyle())
                Button("Sync") { store.onApplyVoiceprintSync?(pullIds, pushIds) }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(pullIds.isEmpty && pushIds.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { seed(review) }
    }

    private func seed(_ review: VoiceprintSyncReview) {
        guard !reviewSeeded else { return }
        reviewSeeded = true
        pullIds = Set(review.incoming.filter(\.isSelectable).map(\.id))
        pushIds = review.selfProfileId.map { [$0] } ?? []
    }

    private func badgeTint(_ kind: VoiceprintSyncDiffKind) -> Color {
        switch kind {
        case .new: return Palette.accent
        case .addsSample: return .green
        case .nameConflict: return .orange
        case .upToDate, .incompatible: return .secondary
        }
    }

    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

private struct NearbyPeerRow: View {
    let index: Int
    let peer: NearbyPeer
    let onConnect: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(peer.displayName ?? "Yapper \(index + 1)").font(.system(size: 12.5, weight: .medium))
                Text(statusText).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Connect", action: onConnect)
                .buttonStyle(MatteButtonStyle())
                .disabled(!peer.isCompatible)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private var statusText: String {
        guard peer.isCompatible else { return "Needs a newer Yap" }
        let base: String
        switch peer.status {
        case .idle:
            base = peer.displayName == nil ? "Available · name appears after connecting" : "Available"
        case .room:
            base = "In a room meeting"
        case .sync:
            base = "Syncing with another Mac"
        case .solo:
            base = "Recording a meeting"
        }
        return peer.isTrusted ? "Trusted Mac · \(base)" : base
    }
}

private struct SyncChecklistRow: View {
    let title: String
    let subtitle: String?
    let badge: String?
    let badgeTint: Color
    let enabled: Bool
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: $isOn)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!enabled)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let badge {
                Text(badge)
                    .onOneLine()
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(badgeTint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(badgeTint.opacity(0.12)))
            }
        }
        .padding(.vertical, 3)
        .opacity(enabled ? 1 : 0.7)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Settings ▸ iPhone & Nearby ▸ Nearby

struct LocalNetworkDeniedCard: View {
    @ObservedObject var store: AppStore

    var body: some View {
        CollabCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                    Text("Local Network access is off").font(.system(size: 12.5, weight: .semibold))
                }
                Text("Yap can’t see other Yappers. Turn on Yap in System Settings ▸ Privacy & Security ▸ Local Network.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings") { store.onOpenSystemSettings?("Privacy_LocalNetwork") }
                    .buttonStyle(MatteButtonStyle())
            }
        }
    }
}

/// The Nearby group in Settings ▸ iPhone & Nearby.
struct NearbySettingsSection: View {
    @ObservedObject var store: AppStore
    @State private var draftName: String?
    @State private var confirmRemove: TrustedPeer?

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { store.config.collabEnabled },
                set: { on in
                    store.updateConfig { $0.collabEnabled = on }
                    if on { store.markNearbyIntroSeen() }
                }
            )) {
                Text("Find other Yappers")
                Text("Sync Voice IDs with other Yappers nearby, end-to-end encrypted on your network.")
            }

            if store.config.collabEnabled && store.nearbySnapshot.permissionDenied {
                LocalNetworkDeniedCard(store: store)
                    .listRowBackground(Color.clear)
            }

            Toggle(isOn: Binding(
                get: { store.config.collabVisible },
                set: { on in store.updateConfig { $0.collabVisible = on } }
            )) {
                Text("Visible to other Yappers")
                Text(store.yapper.broadcast(isAmbientRecording: false) == nil
                    ? "Other Yappers on this network can see your name and connect."
                    : "Other Yappers on this network can connect. My Yapper ID in People decides whether they see your name.")
            }
            .disabled(!store.config.collabEnabled)

            LabeledContent {
                TextField("", text: Binding(
                    get: { draftName ?? store.config.collabDisplayName },
                    set: { draftName = $0 }
                ), prompt: Text(CollabNames.defaultDisplayName))
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
                .onSubmit(commitName)
                .onDisappear(perform: commitName)
            } label: {
                Text("Your name to other Yappers")
                Text("Shown to nearby Yappers and in shared rooms.")
            }
            .disabled(!store.config.collabEnabled)

            Toggle(isOn: Binding(
                get: { store.config.collabRequireSameRoom },
                set: { on in store.updateConfig { $0.collabRequireSameRoom = on } }
            )) {
                Text("Require same room to join")
                Text("Your Mac must hear the other Mac’s chime or spoken words, or you type the code on its screen.")
            }
            .disabled(!store.config.collabEnabled)

            Toggle(isOn: Binding(
                get: { store.config.collabAutoAcceptTrusted },
                set: { on in store.updateConfig { $0.collabAutoAcceptTrusted = on } }
            )) {
                Text("Connect Trusted Macs without asking")
                Text("Off: you click Allow every time, even for a Trusted Mac.")
            }
            .disabled(!store.config.collabEnabled)

            Toggle(isOn: Binding(
                get: { store.config.collabAutoSyncRoomSpeakers },
                set: { on in store.updateConfig { $0.collabAutoSyncRoomSpeakers = on } }
            )) {
                Text("Auto-sync speakers in shared rooms")
                Text("Shares names and voices only for people who spoke in that room.")
            }
            .disabled(!store.config.collabEnabled)

            if store.trustedPeers.isEmpty {
                LabeledContent("Trusted Macs") {
                    Text("None yet").foregroundStyle(.secondary)
                }
            } else {
                ForEach(store.trustedPeers) { peer in
                    LabeledContent {
                        Button("Remove") { confirmRemove = peer }
                            .buttonStyle(MatteButtonStyle())
                    } label: {
                        Text(peer.displayName)
                        Text("Trusted Mac · \(peer.fingerprint)")
                    }
                }
            }
        } header: {
            Text("Nearby")
        } footer: {
            Text(footerText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(
            "Remove Trusted Mac?",
            isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
            presenting: confirmRemove
        ) { peer in
            Button("Cancel", role: .cancel) { confirmRemove = nil }
            Button("Remove", role: .destructive) {
                store.onRemoveTrustedPeer?(peer.deviceId)
                confirmRemove = nil
            }
        } message: { peer in
            Text("\(peer.displayName) will need a 4-digit code to connect again.")
        }
    }

    private var footerText: String {
        guard store.config.collabEnabled else {
            return "Off. Yap doesn’t look for or announce itself to other Yappers."
        }
        let count = store.nearbySnapshot.peers.count
        if !store.nearbySnapshot.isBrowsing { return "Nearby turns on after the walkthrough." }
        switch count {
        case 0: return "Looking for Macs running Yap on this network."
        case 1: return "1 Yapper nearby."
        default: return "\(count) Macs running Yap nearby."
        }
    }

    private func commitName() {
        guard let draft = draftName else { return }
        let clean = String(CollabNames.sanitize(draft).prefix(48))
        draftName = nil
        guard clean != store.config.collabDisplayName else { return }
        store.updateConfig { $0.collabDisplayName = clean }
    }
}

// MARK: - Walkthrough

/// The walkthrough's Nearby step: what it is, what it's for, and the switch.
struct NearbyIntroStage: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                macTile(name: "This Mac", detail: "Your Voice ID")
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                macTile(name: "Other Mac", detail: "Code 4821")
            }
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 7) {
                point("person.wave.2", "Share Voice IDs so every Mac knows who’s speaking.")
                point("mic", "Put several Macs’ mics into one shared room meeting.")
                point("lock", "End-to-end encrypted, never leaves your network.")
                point("wifi", "macOS will ask to allow Local Network access.")
            }

            Spacer(minLength: 0)

            Toggle(isOn: Binding(
                get: { store.config.collabEnabled },
                set: { on in store.updateConfig { $0.collabEnabled = on } }
            )) {
                Text("Find other Yappers").font(.system(size: 12, weight: .medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Text("Change it any time in Settings ▸ iPhone & Nearby.")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .onAppear { store.markNearbyIntroSeen() }
    }

    private func macTile(name: String, detail: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(spacing: 4) {
            Image(systemName: "laptopcomputer").font(.system(size: 18, weight: .regular))
            Text(name).font(.system(size: 11, weight: .semibold))
            Text(detail).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(width: 96, height: 72)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            Text(text).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
        }
    }
}
