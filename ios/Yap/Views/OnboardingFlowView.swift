import AVFoundation
import Speech
import SwiftUI
import UIKit
import YapCore

/// The setup guide: five short steps from a fresh install to a first dictation. Shown at
/// launch until it has been answered, and any time from Settings → Run Setup Guide.
///
/// It is answered in one of two ways, and both are recorded: going through to "Start Using
/// Yap", or tapping Skip in the top bar. Someone who updated from a build that had no guide
/// sees it once as well; Skip is how they say they do not need it, and it is then never
/// shown at launch again.
///
///   1. Welcome            what Yap is
///   2. Permissions        microphone, speech recognition, notifications
///   3. Your Mac           pairing, and where voice is processed
///   4. Your Yapper ID     a name and a card, or "Skip for Now". Left out while Privacy Lock is on
///   5. Instant Triggers   Lock Screen control, Action Button, Yap Keyboard
struct OnboardingFlowView: View {
    /// Opened from Settings: Close takes the place of Skip, and closing it records nothing.
    var isRerun = false

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss

    @StateObject private var permissions = OnboardingPermissions()
    @State private var step: Step = .welcome
    @State private var isMovingForward = true
    /// What was tapped in the Compute Mode picker of the "Pair your Mac" step, if anything.
    /// Kept here so it is still known after going back a step and forward again.
    @State private var computeChoice: YapComputeMode.Kind?
    /// The first Mac was paired on that step, in this run of the guide.
    @State private var pairedFirstMacInGuide = false
    /// Yap was in use before this guide was ever answered: an update, not a fresh install.
    @State private var isUpgrade = false
    /// What was typed and picked on the Yapper ID step. Kept here so it is still there after going back.
    @State private var yapperName = ""
    @State private var yapperColor = 0
    @State private var yapperPhotoWork: Task<Void, Never>?
    @State private var isMakingYapper = false
    /// The Yapper ID step is left out: Privacy Lock is on, and nothing of the vault is read or shown.
    @State private var hidesYapper = true

    enum Step: Int, CaseIterable {
        case welcome
        case permissions
        case mac
        case yapper
        case triggers
    }

    /// The steps of this run, in their order.
    private var steps: [Step] { Step.allCases.filter { $0 != .yapper || !hidesYapper } }

    private func step(_ offset: Int) -> Step? {
        guard let index = steps.firstIndex(of: step), steps.indices.contains(index + offset) else { return nil }
        return steps[index + offset]
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            ScrollView {
                Group {
                    switch step {
                    case .welcome:
                        OnboardingWelcomeStep(isUpgrade: isUpgrade)
                    case .permissions:
                        OnboardingPermissionsStep(permissions: permissions)
                    case .mac:
                        OnboardingMacStep(
                            selection: computeSelection,
                            choice: $computeChoice,
                            pairedFirstMacInGuide: $pairedFirstMacInGuide
                        )
                    case .yapper:
                        OnboardingYapperStep(
                            yapper: model.yapper, name: $yapperName, color: $yapperColor, photoWork: $yapperPhotoWork)
                    case .triggers:
                        OnboardingTriggersStep()
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
                .id(step)
                .transition(.asymmetric(
                    insertion: .move(edge: isMovingForward ? .trailing : .leading).combined(with: .opacity),
                    removal: .opacity
                ))
            }
            .scrollBounceBehavior(.basedOnSize)

            bottomBar
        }
        .background(YapTheme.background.ignoresSafeArea())
        .tint(YapTheme.control)
        .toggleStyle(YapSwitchStyle())
        .interactiveDismissDisabled(!isRerun)
        // Privacy Lock came on while the guide was open: the step goes, with what was typed on it.
        .onChange(of: model.settings.privacyLockEnabled) { _, locked in
            hidesYapper = locked || model.yapperLock.isLocked
            guard locked else { return }
            yapperName = ""
            yapperPhotoWork?.cancel()
            if step == .yapper { step = .triggers }
        }
        .onDisappear {
            yapperPhotoWork?.cancel()
            // A photo that was picked and never saved is not kept for the next page that edits the card.
            model.yapper.dropDraft()
        }
        .onAppear {
            isUpgrade = !isRerun && model.store.isExistingUserForOnboarding
            hidesYapper = model.yapperLock.isLocked || model.settings.privacyLockEnabled
            yapLog(.app, "onboarding.shown", ["rerun": isRerun, "upgrade": isUpgrade])
        }
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack {
            Button {
                move(to: step(-1) ?? .welcome)
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .opacity(step == .welcome ? 0 : 1)
            .disabled(step == .welcome)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("onboarding_back")

            Spacer()

            // Where in the guide this is: a short bar for each step, the ones behind you filled in.
            HStack(spacing: 6) {
                ForEach(steps, id: \.self) { item in
                    Capsule()
                        .fill(item.rawValue <= step.rawValue ? YapTheme.textPrimary : YapTheme.textTertiary.opacity(0.5))
                        .frame(width: item == step ? 22 : 8, height: 4)
                }
            }
            .animation(.snappy(duration: 0.25), value: step)
            .accessibilityElement()
            .accessibilityLabel("Step \((steps.firstIndex(of: step) ?? 0) + 1) of \(steps.count)")

            Spacer()

            // Opened from Settings it is closed; at launch it is skipped, which is recorded
            // as a choice. Either way there is always a way out, on every step.
            if isRerun {
                Button("Close") {
                    dismiss()
                }
                .font(.body)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("onboarding_close")
            } else {
                Button("Skip") {
                    skip()
                }
                .font(.body)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityHint("Closes the setup guide. You can run it later from Settings.")
                .accessibilityIdentifier("onboarding_skip")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            Button(primaryTitle) {
                advance()
            }
            .buttonStyle(YapPrimaryButtonStyle())
            .disabled(isMakingYapper)
            .accessibilityIdentifier("onboarding_primary")
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var primaryTitle: String {
        switch step {
        case .welcome, .permissions:
            return "Continue"
        case .mac:
            return sync.pairedMacs.isEmpty ? "Skip for Now" : "Continue"
        case .yapper:
            // Somebody who has one, or typed a name, goes on. Anybody else says so by skipping.
            return model.yapper.snapshot.card != nil || !YapperName.name(yapperName).isEmpty ? "Continue" : "Skip for Now"
        case .triggers:
            return "Start Using Yap"
        }
    }

    /// What the Compute Mode picker shows: This iPhone Only until a Mac is paired, then
    /// Automatic for a first Mac paired here, and whatever is tapped after that.
    private var computeSelection: YapComputeMode.Kind {
        YapOnboardingPolicy.computeSelection(
            saved: sync.computePreference.mode,
            hasPairedMac: !sync.pairedMacs.isEmpty,
            choice: computeChoice,
            pairedFirstMacInGuide: pairedFirstMacInGuide
        )
    }

    private func advance() {
        if step == .mac {
            // "Continue" or "Skip for Now": what the picker shows is saved as a choice.
            // Skipping with no Mac paired saves This iPhone Only, so a Mac paired later is
            // not sent any audio until that is asked for.
            sync.settleOnboardingCompute(selection: computeSelection)
        }
        if step == .yapper, makeYapperIfAsked() { return }
        guard let next = step(1) else {
            finish()
            return
        }
        move(to: next)
    }

    /// "Continue" with a name typed makes the ID, and the guide goes on once it is there. Whether it is being
    /// made: with no name, with one already, or under Privacy Lock there is nothing to wait for.
    private func makeYapperIfAsked() -> Bool {
        let yapper = model.yapper
        guard !model.yapperLock.isLocked, yapper.isRead, yapper.snapshot.card == nil, !YapperName.name(yapperName).isEmpty
        else { return false }
        isMakingYapper = true
        Task {
            let made = await yapper.setUp(name: yapperName, color: yapperColor)
            isMakingYapper = false
            // What went wrong is said on the step, and "Skip for Now" is still there.
            guard made else { return }
            yapperName = ""
            move(to: step(1) ?? .triggers)
        }
        return true
    }

    private func move(to next: Step) {
        guard next != step else { return }
        isMovingForward = next.rawValue > step.rawValue
        withAnimation(.snappy(duration: 0.3)) {
            step = next
        }
    }

    /// Skip in the top bar. Recorded as the user's own choice, so the guide is not put in
    /// front of them again; nothing else is changed, the Compute mode included.
    private func skip() {
        model.store.markOnboardingCompleted(skipped: true)
        yapLog(.app, "onboarding.skipped", [
            "step": step.rawValue,
            "upgrade": isUpgrade
        ])
        dismiss()
    }

    private func finish() {
        model.store.markOnboardingCompleted(skipped: false)
        yapLog(.app, "onboarding.finished", [
            "rerun": isRerun,
            "macs": sync.pairedMacs.count,
            "compute": sync.computePreference.mode.kind.rawValue,
            "keyboard": model.keyboardSetup.isReady
        ])
        YapHaptics.success()
        dismiss()
    }
}

// MARK: - Shared Pieces

/// The large title and the line under it that every step opens with.
private struct OnboardingHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.largeTitle.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A grouped card, like a section of a settings list.
private struct OnboardingCard<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title.uppercased())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            VStack(spacing: 0) {
                content
            }
            .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }
}

/// A hairline between two rows of a card, inset like a list separator.
private struct OnboardingDivider: View {
    var inset: CGFloat = 58

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(YapTheme.border)
            .frame(height: 1 / max(1, displayScale))
            .padding(.leading, inset)
    }
}

/// A neutral symbol in a soft rounded square: the icon of an onboarding row.
private struct OnboardingSymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(YapTheme.textPrimary)
            .frame(width: 30, height: 30)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - Step 4: Your Yapper ID

/// A name and a colour make the card. Nothing is made until "Continue", and nothing at all with no name.
private struct OnboardingYapperStep: View {
    @ObservedObject var yapper: YapperModel
    @Binding var name: String
    @Binding var color: Int
    @Binding var photoWork: Task<Void, Never>?
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let card = yapper.snapshot.card {
                OnboardingHeader(
                    title: "Your Yapper ID",
                    subtitle: "You’re set. This is the card you hand to people you meet.")
                YapYapperHero(yapper: yapper, card: card)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else {
                OnboardingHeader(
                    title: "Your Yapper ID",
                    subtitle: "A card you hand to people you meet, so you can chat when you’re near each other. No account and no server: it is made on this iPhone.")
                YapYapperSetupFields(
                    yapper: yapper, name: $name, color: $color, photoWork: $photoWork,
                    isLocked: { model.yapperLock.isLocked }, surface: YapTheme.surface)
                if let problem = yapper.problem { YapPeopleProblem(text: problem) }
                Text("Have one on your Mac? It comes here by itself once the two are paired.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            // Asked again: when the lock went off, saving that may have taken a second try.
            model.setYapperLocked(model.settings.privacyLockEnabled)
            yapper.reload()
        }
    }
}

// MARK: - Step 1: Welcome

private struct OnboardingWelcomeStep: View {
    /// Yap was already in use: the guide is new to them, the app is not.
    var isUpgrade = false

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 20) {
                YapAppIconView()
                    .frame(width: 84, height: 84)
                OnboardingHeader(
                    title: "Private voice, everywhere",
                    subtitle: isUpgrade
                        ? "Yap has a setup guide now. It takes a minute, and you can tap Skip if you don’t need it."
                        : "Dictate into any app, and catch up on what was said. It runs on your own devices."
                )
            }
            .padding(.top, 12)

            VStack(alignment: .leading, spacing: 22) {
                bullet(
                    symbol: "mic",
                    title: "On-device dictation & Mac-grade correction",
                    detail: "Speech recognition and cleanup run on this iPhone. Fillers and restarts are gone before you see the text."
                )
                bullet(
                    symbol: "waveform",
                    title: "Ambient & Quick Catch-Up",
                    detail: "Follow a conversation and get the last 5, 10 or 15 minutes at a glance."
                )
                bullet(
                    symbol: "macbook.and.iphone",
                    title: "Optional Mac Compute & Sync",
                    detail: "Pair your Mac to share history and vocabulary, and to borrow its bigger models."
                )
            }
        }
    }

    private func bullet(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(YapTheme.textPrimary)
                .frame(width: 36)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Yap's own app icon, as it is on the Home Screen. Without one in the bundle (a build
/// with a different icon format), a plain microphone tile stands in.
struct YapAppIconView: View {
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let shape = RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
            Group {
                if let icon = Self.icon {
                    Image(uiImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                } else {
                    ZStack {
                        Color(uiColor: .label)
                        Image(systemName: "mic.fill")
                            .font(.system(size: side * 0.44, weight: .medium))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                    }
                }
            }
            .frame(width: side, height: side)
            .clipShape(shape)
            .overlay(shape.strokeBorder(YapTheme.border.opacity(0.6), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    /// The largest icon file the bundle names for the Home Screen.
    private static let icon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] else { return nil }
        let files = primary["CFBundleIconFiles"] as? [String] ?? []
        let named = (primary["CFBundleIconName"] as? String).map { [$0] } ?? []
        for name in files.reversed() + named {
            if let image = UIImage(named: name) {
                return image
            }
        }
        return nil
    }()
}

// MARK: - Step 2: Permissions

/// What iOS has been asked for and what it said, for the three rows of the Permissions step.
@MainActor
final class OnboardingPermissions: ObservableObject {
    enum Status: Equatable {
        case notAsked
        case granted
        case denied
    }

    @Published private(set) var microphone: Status = .notAsked
    @Published private(set) var speech: Status = .notAsked
    @Published private(set) var notifications: Status = .notAsked

    func refresh() async {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: microphone = .granted
        case .denied: microphone = .denied
        case .undetermined: microphone = .notAsked
        @unknown default: microphone = .notAsked
        }
        speech = Self.speechStatus()
        await YapLocalNotifier.shared.refresh()
        notifications = Self.status(for: YapLocalNotifier.shared.permission)
    }

    func requestMicrophone() async {
        let granted = await AVAudioApplication.requestRecordPermission()
        microphone = granted ? .granted : .denied
        yapLog(.app, "onboarding.permission", ["kind": "microphone", "granted": granted])
    }

    func requestSpeech() async {
        let granted = await Self.requestSpeechAuthorization()
        speech = granted ? .granted : .denied
        yapLog(.app, "onboarding.permission", ["kind": "speech", "granted": granted])
    }

    func requestNotifications() async {
        let granted = await YapLocalNotifier.shared.requestPermission()
        notifications = granted ? .granted : .denied
        yapLog(.app, "onboarding.permission", ["kind": "notifications", "granted": granted])
    }

    private static func speechStatus() -> Status {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .granted
        case .notDetermined: return .notAsked
        case .denied, .restricted: return .denied
        @unknown default: return .notAsked
        }
    }

    private static func status(for permission: YapLocalNotifier.Permission) -> Status {
        switch permission {
        case .allowed: return .granted
        case .denied: return .denied
        case .notDetermined, .unknown: return .notAsked
        }
    }

    /// Off the main actor: iOS answers this one on a queue of its own.
    private nonisolated static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}

private struct OnboardingPermissionsStep: View {
    @ObservedObject var permissions: OnboardingPermissions
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            OnboardingHeader(
                title: "Permissions",
                subtitle: "Yap asks for what it needs and nothing else. Audio is processed on your devices and never uploaded."
            )

            OnboardingCard {
                PermissionRow(
                    symbol: "mic",
                    title: "Microphone",
                    tag: "Required",
                    detail: "To hear what you dictate.",
                    status: permissions.microphone,
                    identifier: "onboarding_permission_microphone"
                ) {
                    await permissions.requestMicrophone()
                }
                OnboardingDivider()
                PermissionRow(
                    symbol: "text.bubble",
                    title: "Speech Recognition",
                    tag: "On-device fallback",
                    detail: "Lets iOS transcribe on this iPhone when Yap's own model isn't installed.",
                    status: permissions.speech,
                    identifier: "onboarding_permission_speech"
                ) {
                    await permissions.requestSpeech()
                }
                OnboardingDivider()
                PermissionRow(
                    symbol: "bell",
                    title: "Notifications",
                    tag: "Optional",
                    detail: "For Ambient alerts, when your name or a sound like the doorbell is heard.",
                    status: permissions.notifications,
                    identifier: "onboarding_permission_notifications"
                ) {
                    await permissions.requestNotifications()
                }
            }

            Text("You can change any of these later in Settings → Yap.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
        .task {
            await permissions.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from the Settings app: what was changed there shows here.
            if phase == .active {
                Task { await permissions.refresh() }
            }
        }
    }
}

private struct PermissionRow: View {
    let symbol: String
    let title: String
    let tag: String
    let detail: String
    let status: OnboardingPermissions.Status
    let identifier: String
    let request: () async -> Void

    @State private var isAsking = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            OnboardingSymbol(name: symbol)
            VStack(alignment: .leading, spacing: 2) {
                // Side by side when there is room; the tag drops under a long title.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        titleText
                        tagText
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        titleText
                        tagText
                    }
                }
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private var titleText: some View {
        Text(title)
            .font(.body.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var tagText: some View {
        Text(tag)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    }

    @ViewBuilder
    private var trailing: some View {
        switch status {
        case .granted:
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(YapTheme.success)
                .transition(.scale.combined(with: .opacity))
                .accessibilityLabel("Allowed")
        case .denied:
            Button("Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
        case .notAsked:
            Button("Allow") {
                guard !isAsking else { return }
                isAsking = true
                Task {
                    await request()
                    isAsking = false
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(isAsking)
            .accessibilityIdentifier("\(identifier)_allow")
        }
    }
}

// MARK: - Step 3: Pair Your Mac & Compute

private struct OnboardingMacStep: View {
    /// What the Compute Mode picker shows.
    let selection: YapComputeMode.Kind
    /// What was tapped in it, if anything.
    @Binding var choice: YapComputeMode.Kind?
    @Binding var pairedFirstMacInGuide: Bool

    @EnvironmentObject private var sync: YapSyncManager

    @State private var pairingTarget: MacPairingTarget?
    @State private var isPairingByAddress = false
    @State private var isChecking = false
    @State private var connectError: String?

    private var macs: [YapPairedMac] {
        sync.pairedMacs
    }

    /// Macs nearby that are not paired yet.
    private var unpairedNearby: [YapDiscoveredMac] {
        sync.discovered.filter { found in
            !sync.state.macs.contains { $0.bonjourServiceName?.caseInsensitiveCompare(found.name) == .orderedSame }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            OnboardingHeader(
                title: "Pair your Mac",
                subtitle: "Pair your MacBook or Mac Studio to sync history, vocabulary, Vibes, and optionally use your Mac’s Apple Silicon models for faster, higher-accuracy dictation."
            )

            if !macs.isEmpty {
                pairedCard
            }
            nearbyCard
            computeCard
        }
        .onAppear {
            sync.startBrowsing()
        }
        .onDisappear {
            sync.stopBrowsing()
        }
        .onChange(of: macs.count) { old, new in
            if old == 0, new > 0 {
                // The first Mac paired here moves the picker below to Automatic, where it
                // can be seen and moved straight back. It is saved by Continue.
                withAnimation(.snappy(duration: 0.25)) {
                    choice = nil
                    pairedFirstMacInGuide = true
                }
            } else if new == 0 {
                pairedFirstMacInGuide = false
                choice = nil
            }
        }
        .sheet(item: $pairingTarget) { target in
            MacPinSheet(target: target)
                .environmentObject(sync)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isPairingByAddress, onDismiss: { sync.startBrowsing() }) {
            PairMacSheet()
                .environmentObject(sync)
        }
    }

    private var pairedCard: some View {
        OnboardingCard(title: "Paired") {
            ForEach(Array(macs.enumerated()), id: \.element.id) { index, mac in
                if index > 0 {
                    OnboardingDivider()
                }
                HStack(spacing: 12) {
                    OnboardingSymbol(name: mac.resolvedIconSymbolName)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mac.macName)
                            .font(.body.weight(.medium))
                        Text(mac.isPrimarySync ? "Primary Sync & Auto-Paste" : "Compute")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(YapTheme.success)
                        .accessibilityLabel("Paired")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("onboarding_paired_\(mac.macName)")
            }
        }
    }

    private var nearbyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            OnboardingCard(title: macs.isEmpty ? "Nearby" : "Pair Another Mac") {
                if unpairedNearby.isEmpty {
                    HStack(spacing: 12) {
                        if sync.browseError == nil {
                            ProgressView()
                                .tint(YapTheme.textSecondary)
                                .frame(width: 30)
                        }
                        Text(sync.browseError ?? (macs.isEmpty ? "Looking for Macs running Yap…" : "Looking for more Macs running Yap…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                } else {
                    ForEach(Array(unpairedNearby.enumerated()), id: \.element.id) { index, mac in
                        if index > 0 {
                            OnboardingDivider()
                        }
                        Button {
                            connect(to: mac.endpoint)
                        } label: {
                            HStack(spacing: 12) {
                                OnboardingSymbol(name: YapDeviceIconCatalog.inferredSymbolName(forName: mac.name))
                                Text(mac.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(YapTheme.textPrimary)
                                Spacer(minLength: 8)
                                Text("Pair")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(YapTheme.textPrimary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isChecking)
                        .accessibilityIdentifier("onboarding_discovered_\(mac.name)")
                    }
                }
                OnboardingDivider(inset: 16)
                Button {
                    sync.stopBrowsing()
                    isPairingByAddress = true
                } label: {
                    HStack(spacing: 12) {
                        OnboardingSymbol(name: "link")
                        Text("Pair via Tailscale / IP")
                            .foregroundStyle(YapTheme.textPrimary)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(YapTheme.textTertiary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding_pair_by_address")
            }

            Text(connectError ?? "On your Mac, open Yap → Settings → iPhone Sync and choose Pair iPhone to show a 6-digit PIN.")
                .font(.footnote)
                .foregroundStyle(connectError == nil ? YapTheme.textSecondary : YapTheme.danger)
                .padding(.horizontal, 16)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var computeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            OnboardingCard(title: "Compute Mode") {
                OnboardingChoiceRow(
                    title: "Automatic · Mac + iPhone",
                    detail: macs.isEmpty
                        ? "Uses your Mac when it's in reach, once one is paired."
                        : "Uses your Mac when it's in reach, and this iPhone when it isn't.",
                    isSelected: selection == .automatic,
                    isEnabled: !macs.isEmpty
                ) {
                    choose(.automatic)
                }
                .accessibilityIdentifier("onboarding_compute_automatic")

                if case .specificMac(let id) = sync.computePreference.mode, let mac = macs.first(where: { $0.id == id }) {
                    OnboardingDivider(inset: 16)
                    OnboardingChoiceRow(
                        title: "Specific Mac · \(mac.macName)",
                        detail: "Always prefers this Mac. Change it in Settings → Compute.",
                        isSelected: selection == .specificMac,
                        isEnabled: true
                    ) {}
                }

                OnboardingDivider(inset: 16)
                OnboardingChoiceRow(
                    title: "This iPhone Only",
                    detail: "Always on-device. Audio never leaves this iPhone.",
                    isSelected: selection == .thisDeviceOnly,
                    isEnabled: true
                ) {
                    choose(.thisDeviceOnly)
                }
                .accessibilityIdentifier("onboarding_compute_device")
            }

            Text(computeFootnote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Where audio goes with what is selected, in a line.
    private var computeFootnote: String {
        switch selection {
        case .thisDeviceOnly:
            return macs.isEmpty
                ? "With no Mac paired, everything runs on this iPhone. You can change this any time in Settings → Compute."
                : "Your Mac is paired for sync only. You can change this any time in Settings → Compute."
        case .automatic, .specificMac:
            return "What you dictate is sent as audio to your own Mac over your private network, never to third-party servers. You can change this any time in Settings → Compute."
        }
    }

    /// A row of the picker was tapped. That is a choice, and it is saved as one at once;
    /// only the move to Automatic that pairing makes waits for Continue.
    private func choose(_ kind: YapComputeMode.Kind) {
        // With no Mac paired there is only one thing it can be, and nothing to choose.
        guard !macs.isEmpty else { return }
        choice = kind
        sync.setComputeMode(kind == .thisDeviceOnly ? .thisDeviceOnly : .automatic)
    }

    private func connect(to endpoint: YapSyncEndpoint) {
        guard !isChecking else { return }
        isChecking = true
        connectError = nil
        Task {
            defer { isChecking = false }
            do {
                let ping = try await sync.probe(endpoint)
                pairingTarget = MacPairingTarget(
                    endpoint: endpoint,
                    macName: ping.macName,
                    pairingActive: ping.pairingActive
                )
            } catch let error as YapPeerSyncError {
                connectError = error.errorDescription
            } catch {
                connectError = "Couldn't reach that Mac."
            }
        }
    }
}

/// A selectable row of an onboarding card, with the mark of the one in use.
private struct OnboardingChoiceRow: View {
    let title: String
    let detail: String
    let isSelected: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(isEnabled ? YapTheme.textPrimary : YapTheme.textTertiary)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(YapTheme.accent)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Step 4: Instant Triggers

private struct OnboardingTriggersStep: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            OnboardingHeader(
                title: "You’re ready",
                subtitle: "Three ways to start dictating in under a second, from anywhere."
            )

            OnboardingCard {
                TriggerRow(
                    number: 1,
                    symbol: "lock.iphone",
                    title: "Lock Screen Shortcut",
                    detail: "Touch and hold the Lock Screen, tap Customize, and search for Yap, and put Dictate or Record Meeting in a corner. Each toggles like Flashlight."
                )
                OnboardingDivider()
                TriggerRow(
                    number: 2,
                    symbol: "button.horizontal.top.press",
                    title: "Action Button",
                    detail: "In Settings → Action Button, swipe to Controls, search for Yap and choose Dictate. Press to talk, press again to finish."
                )
                OnboardingDivider()
                TriggerRow(
                    number: 3,
                    symbol: "keyboard",
                    title: "Yap Keyboard",
                    detail: keyboardDetail
                ) {
                    keyboardStatus
                }
            }

            Text("Dictate and Record Meeting are also in Control Center, with Snap Whiteboard for the camera. The big microphone is always there too: open the Meetings tab and switch to Dictation at the top.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            model.refreshKeyboardSetup()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.refreshKeyboardSetup()
            }
        }
    }

    private var keyboardDetail: String {
        switch model.keyboardSetup {
        case .ready:
            return "Switch to Yap with the globe key in any app, then tap the microphone."
        case .needsFullAccess:
            return "Almost there: in Settings → Keyboards → Yap, turn on Allow Full Access so it can reach Yap's microphone."
        case .notAdded:
            return "In Settings → Keyboards, add Yap and turn on Allow Full Access. Then it dictates in any app."
        }
    }

    @ViewBuilder
    private var keyboardStatus: some View {
        if model.keyboardSetup.isReady {
            Label("Ready", systemImage: "checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(YapTheme.success)
                .accessibilityIdentifier("onboarding_keyboard_ready")
        } else {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .accessibilityIdentifier("onboarding_keyboard_open_settings")
        }
    }
}

private struct TriggerRow<Accessory: View>: View {
    let number: Int
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            OnboardingSymbol(name: symbol)
            VStack(alignment: .leading, spacing: 6) {
                Text("\(number). \(title)")
                    .font(.body.weight(.medium))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                accessory
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
    }
}

private extension TriggerRow where Accessory == EmptyView {
    init(number: Int, symbol: String, title: String, detail: String) {
        self.init(number: number, symbol: symbol, title: title, detail: detail) {
            EmptyView()
        }
    }
}
