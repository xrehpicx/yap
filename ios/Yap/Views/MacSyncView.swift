import SwiftUI
import YapCore

/// Settings → Paired Computers & Sync: every paired Mac, which one is the Primary Sync & Auto-Paste Mac,
/// and pairing another. With no Mac paired it finds one nearby or by Tailscale host.
struct MacSyncView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    @State private var pairingTarget: MacPairingTarget?
    @State private var isPairingAnother = false

    var body: some View {
        Form {
            if sync.isPaired {
                pairedSections
            } else {
                unpairedSections
            }
        }
        .navigationTitle("Paired Computers & Sync")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            if sync.isPaired {
                await sync.syncNow(full: true)
                await sync.checkCompute()
            } else {
                // Look again for Macs nearby.
                sync.stopBrowsing()
                sync.startBrowsing()
            }
        }
        .onAppear {
            if sync.isPaired {
                sync.checkComputeIfStale()
            } else {
                sync.startBrowsing()
            }
        }
        .onDisappear {
            if !isPairingAnother {
                sync.stopBrowsing()
            }
        }
        .onChange(of: sync.isPaired) { _, paired in
            if paired {
                sync.stopBrowsing()
            } else {
                sync.startBrowsing()
            }
        }
        .sheet(item: $pairingTarget) { target in
            MacPinSheet(target: target)
                .environmentObject(sync)
                // Medium leaves the Mac's PIN prompt in mind; large is there for big text.
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isPairingAnother) {
            PairMacSheet()
                .environmentObject(sync)
        }
    }

    // MARK: - Paired

    /// While a paired Mac is listening or recording: which one, and the way to its card.
    @ViewBuilder
    private var liveSessionSection: some View {
        if let remote = model.remoteMacSession {
            Section {
                Button {
                    model.selectedTab = .ambient
                } label: {
                    LabeledContent {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(YapElapsedFormat.clock(remote.elapsed(at: context.date)))
                                .monospacedDigit()
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(remote.macName)
                                    .foregroundStyle(YapTheme.textPrimary)
                                Text([remote.activityLabel, model.remoteMacTransport?.label]
                                    .compactMap { $0 }
                                    .joined(separator: " · "))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: remote.resolvedIconSymbolName)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityHint("Opens the Ambient tab")
                .accessibilityIdentifier("mac_sync_live_session")
            } header: {
                Text("Live Session")
            }
        }
    }

    @ViewBuilder
    private var pairedSections: some View {
        liveSessionSection

        if let requirement = sync.peerUpdateRequirement {
            Section {
                MacUpdateBanner(requirement: requirement, macName: sync.primaryMac?.macName ?? "Your Mac")
            }
        }

        Section {
            ForEach(sync.pairedMacs) { mac in
                NavigationLink {
                    PairedMacDetailView(macID: mac.id)
                } label: {
                    PairedMacRow(mac: mac, probe: sync.computeProbes[mac.id])
                }
                .accessibilityIdentifier("mac_sync_mac_\(mac.macName)")
            }

            Button {
                isPairingAnother = true
            } label: {
                Label("Pair Another Mac", systemImage: "plus")
            }
            .accessibilityIdentifier("mac_sync_pair_another")
        } header: {
            Text("Paired Macs")
        } footer: {
            Text(pairedFooter)
        }

        Section {
            // Status and the button that changes it, in one row.
            Button {
                Task {
                    await sync.syncNow(full: true)
                }
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sync Now")
                        TimelineView(.periodic(from: .now, by: 20)) { context in
                            Text(statusText(now: context.date))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if sync.activity == .syncing {
                        ProgressView()
                            .tint(YapTheme.textSecondary)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(sync.activity == .syncing)
            .accessibilityIdentifier("mac_sync_now")
            NavigationLink { YapSyncHistoryView(people: model.people) } label: { Text("Sync History") }
                .accessibilityIdentifier("mac_sync_history")
        } footer: {
            if case .failed(let message) = sync.activity {
                Text(message)
            }
        }

        if sync.peerUpdateRequirement == nil {
            Section {
                MacUpdateCheckRow()
            } footer: {
                Text("Your Mac looks for a new version of Yap and installs it. It finishes a dictation or meeting first.")
            }
        }

        Section {
            Toggle("Sync Automatically", isOn: Binding(
                get: { model.settings.autoSyncEnabled },
                set: { model.settings.autoSyncEnabled = $0; model.saveSettings() }
            ))
        } footer: {
            Text("Dictations, vocabulary and snippets sync after each dictation, after edits, and when you open Yap. Ambient and meeting turns sync one way: this iPhone gets the last 30 minutes from your Mac. Data goes straight to your Mac over your own network.")
        }

        Section {
            Toggle("Sync Diagnostic Logs", isOn: Binding(
                get: { model.settings.syncDiagnosticLogsToMac },
                set: { model.settings.syncDiagnosticLogsToMac = $0; model.saveSettings() }
            ))
            .accessibilityIdentifier("mac_sync_diagnostic_logs")
        } footer: {
            Text("Sends diagnostic events (no transcripts) to ~/Library/Logs/yap/iphone.log on your Mac, and Yap’s memory, CPU, thermal and battery readings to Settings → Resources there.")
        }

        Section {
            if sync.offersMacCompute {
                MacComputeOfferRow {
                    withAnimation {
                        sync.dismissMacComputeOffer()
                    }
                }
            }
            NavigationLink {
                ComputeSettingsView()
            } label: {
                LabeledContent {
                    Text(sync.computeBadge)
                } label: {
                    YapRowLabel("Compute & Streaming", systemImage: "bolt")
                }
            }
            .accessibilityIdentifier("mac_sync_compute")
        } footer: {
            Text(sync.computePreference.mode == .thisDeviceOnly
                ? "A paired Mac can also transcribe and clean up what you dictate, with its own models. It is off: audio stays on this iPhone."
                : "A paired Mac can also transcribe and clean up what you dictate, with its own models.")
        }
    }

    private var pairedFooter: String {
        let primary = sync.primaryMac?.macName ?? "your Mac"
        guard sync.pairedMacs.count > 1 else {
            return "History, vocabulary, Vibes and Auto-Paste go to \(primary)."
        }
        return "History, vocabulary, Vibes and Auto-Paste go to \(primary), the primary. Tap a Mac to make it the primary, set its Tailscale address, or unpair it."
    }

    private func statusText(now: Date) -> String {
        switch sync.activity {
        case .syncing:
            return "Syncing…"
        case .failed:
            return sync.state.lastSyncedAt == nil
                ? "Not synced yet"
                : YapSyncStatusFormatter.syncedLabel(lastSyncedAt: sync.state.lastSyncedAt, now: now)
        case .updateRequired:
            return "Paused until Yap is updated"
        case .idle:
            return YapSyncStatusFormatter.syncedLabel(lastSyncedAt: sync.state.lastSyncedAt, now: now)
        }
    }

    // MARK: - Not Paired

    @ViewBuilder
    private var unpairedSections: some View {
        MacDiscoverySections { target in
            pairingTarget = target
        }

        if let message = sync.state.lastErrorMessage {
            Section {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Updating

/// Nothing is synced until the Mac or this iPhone is updated: which one, and the way there.
private struct MacUpdateBanner: View {
    let requirement: YapPeerUpdateRequirement
    let macName: String
    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(requirement.title, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.subheadline.weight(.semibold))
            Text(requirement.detail(macName: macName))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mac_sync_update_required")
        action
    }

    @ViewBuilder
    private var action: some View {
        if requirement.side == .iPhone {
            Link(destination: YapPeerUpdateRequirement.testFlight) {
                Label("Open TestFlight", systemImage: "arrow.up.right.square")
            }
            .accessibilityIdentifier("mac_sync_open_testflight")
        } else if requirement.canTriggerRemoteUpdate {
            MacUpdateButton(title: "Update Mac Now")
        } else {
            Text(YapPeerUpdateRequirement.macInstruction)
                .font(.footnote.weight(.medium))
                .accessibilityIdentifier("mac_sync_update_on_mac")
        }
    }
}

/// "Check Mac for Updates", when the two sync as they are.
private struct MacUpdateCheckRow: View {
    var body: some View {
        MacUpdateButton(title: "Check Mac for Updates")
    }
}

/// Starts an update of the Mac, and says how it is going.
private struct MacUpdateButton: View {
    let title: String
    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        Button {
            sync.updateMac()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let label = sync.remoteMacUpdateState.label {
                        Text(label)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if sync.remoteMacUpdateState.isWorking {
                    ProgressView()
                        .tint(YapTheme.textSecondary)
                } else {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(sync.remoteMacUpdateState.isWorking)
        .accessibilityIdentifier("mac_sync_update_mac")
    }
}

// MARK: - Mac Compute Is There to Be Turned On

/// Shown in Mac Sync after a Mac is paired while Yap is on This iPhone Only. Pairing did not
/// switch anything on: this says what could be, and where. It goes when a mode is chosen
/// in Compute, or when it is sent away.
private struct MacComputeOfferRow: View {
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "bolt")
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mac Compute available")
                    .font(.subheadline.weight(.semibold))
                Text("Enable Automatic in Settings → Compute & Streaming to let your Mac transcribe what you dictate. Until you do, audio stays on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("mac_sync_compute_offer_dismiss")
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("mac_sync_compute_offer")
    }
}

// MARK: - One Paired Mac in a List

/// A paired Mac as Mac Sync lists it: its name, what it is for, and whether it answers.
struct PairedMacRow: View {
    let mac: YapPairedMac
    let probe: YapMacComputeProbeResult?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: mac.resolvedIconSymbolName)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 30)
                .accessibilityHidden(true)
            // Name, what it is for, then whether it answers: each on a line of its own, so
            // a long name is never squeezed by the status beside it.
            VStack(alignment: .leading, spacing: 3) {
                Text(mac.macName)
                Text(role)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let probe {
                    YapMacStatusPills(probe: probe)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var role: String {
        switch (mac.isPrimarySync, mac.computeEnabled) {
        case (true, true): return "Primary Sync & Auto-Paste · Compute"
        case (true, false): return "Primary Sync & Auto-Paste"
        case (false, true): return "Compute"
        case (false, false): return "Paired"
        }
    }
}

/// A dot and a few words: "Wi-Fi · 18 ms", "Tailscale · 44 ms", "Offline".
struct YapReachabilityPill: View {
    let probe: YapMacComputeProbeResult

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(probe.isReachable ? YapTheme.success : YapTheme.textTertiary)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(probe.pill)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(probe.pill)
    }
}

/// How a Mac is reached, and beside it "Busy" when it said it is in the middle of
/// something: it is there and switched on, and it is not claimed to be ready.
struct YapMacStatusPills: View {
    let probe: YapMacComputeProbeResult

    var body: some View {
        HStack(spacing: 6) {
            YapReachabilityPill(probe: probe)
            if let state = probe.statePill {
                HStack(spacing: 5) {
                    Circle()
                        .fill(YapTheme.warning)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(state)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                .accessibilityElement(children: .combine)
                .accessibilityLabel(state)
                .accessibilityIdentifier("mac_state_pill")
            }
        }
    }
}

// MARK: - One Paired Mac

/// Mac Sync → a Mac: whether it is the primary, whether it is used for compute, its
/// Tailscale address, and unpairing it.
struct PairedMacDetailView: View {
    let macID: UUID

    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss

    @State private var awayHost: String = ""
    @State private var awayHostSave: Task<Void, Never>?
    @State private var isConfirmingUnpair = false

    private var mac: YapPairedMac? {
        sync.pairedMacs.first { $0.id == macID }
    }

    var body: some View {
        Form {
            if let mac {
                sections(for: mac)
            }
        }
        .navigationTitle(mac?.macName ?? "Mac")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let mac, awayHost.isEmpty {
                awayHost = sync.awayHostText(for: mac)
            }
        }
        .onDisappear {
            // Leaving the screen keeps what was typed, without a Done on the keyboard.
            awayHostSave?.cancel()
            saveAwayHost(isFinal: true)
        }
        .onChange(of: mac?.manualHost) { old, _ in
            // The Mac reported its Tailscale address and Yap filled it in. Show it, unless
            // something else is being typed into the field right now.
            guard let mac else { return }
            if awayHost.isEmpty || awayHost == (old ?? "") {
                awayHost = sync.awayHostText(for: mac)
            }
        }
        .task {
            await sync.checkCompute(macID: macID)
        }
    }

    @ViewBuilder
    private func sections(for mac: YapPairedMac) -> some View {
        Section {
            LabeledContent("Status") {
                if let probe = sync.computeProbes[mac.id] {
                    Text([probe.pill, probe.statePill].compactMap { $0 }.joined(separator: " · "))
                        .monospacedDigit()
                } else {
                    ProgressView()
                        .tint(YapTheme.textSecondary)
                }
            }
            if let models = mac.capabilities?.modelSummary, !models.isEmpty {
                LabeledContent("Models", value: models)
            }
            if mac.pairedAt.timeIntervalSince1970 > 0 {
                LabeledContent("Paired", value: mac.pairedAt.formatted(date: .abbreviated, time: .omitted))
            }
        }

        Section {
            PairedMacIconPicker(selection: mac.resolvedIconSymbolName) { icon in
                guard icon.symbolName != mac.resolvedIconSymbolName || mac.iconSymbolName == nil else { return }
                sync.setIcon(icon.symbolName, for: mac.id)
                YapHaptics.light()
            }
        } header: {
            Text("Icon")
        } footer: {
            Text("Shown wherever this Mac appears in Yap and on its Live Activity. In the Dynamic Island the icon stands for this Mac by itself.")
        }

        Section {
            if mac.isPrimarySync {
                LabeledContent("Primary Sync & Auto-Paste") {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(YapTheme.accent)
                }
                .accessibilityIdentifier("mac_detail_is_primary")
            } else {
                Button("Make Primary Sync & Auto-Paste Mac") {
                    sync.setPrimarySyncMac(mac.id)
                    YapHaptics.success()
                }
                .accessibilityIdentifier("mac_detail_make_primary")
            }
        } footer: {
            Text(mac.isPrimarySync
                ? "History, vocabulary, snippets, learned corrections, Vibes and Auto-Paste go to this Mac."
                : "History, vocabulary, Vibes and Auto-Paste move to this Mac, and it is synced in full. Your other Macs stay paired for compute.")
        }

        Section {
            Toggle("Use for Compute", isOn: Binding(
                get: { mac.computeEnabled },
                set: { sync.setComputeEnabled($0, for: mac.id) }
            ))
            .accessibilityIdentifier("mac_detail_compute")
        } footer: {
            Text("When on, Yap may send what you dictate to this Mac to be transcribed and cleaned up by its models.")
        }

        Section {
            TextField("mac-studio.tailnet.ts.net", text: $awayHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .onSubmit {
                    awayHostSave?.cancel()
                    saveAwayHost(isFinal: true)
                }
                .onChange(of: awayHost) { _, _ in
                    scheduleAwayHostSave()
                }
                .accessibilityIdentifier("mac_sync_extra_host_field")
        } header: {
            Text("Away From This Wi-Fi")
        } footer: {
            if isAwayHostDraftInvalid {
                let saved = sync.awayHostText(for: mac)
                Text("That doesn't look like an address yet. \(saved.isEmpty ? "Nothing is saved." : "Still using \(saved).")")
            } else {
                Text("Optional. This Mac's Tailscale name or address, used when it can't be found on the local network. Yap fills this in when the Mac is on Tailscale.")
            }
        }

        Section {
            Button("Unpair This Mac", role: .destructive) {
                isConfirmingUnpair = true
            }
            .accessibilityIdentifier("mac_detail_unpair")
            .confirmationDialog(
                "Unpair \(mac.macName)?",
                isPresented: $isConfirmingUnpair,
                titleVisibility: .visible
            ) {
                Button("Unpair", role: .destructive) {
                    awayHostSave?.cancel()
                    sync.unpair(macID: mac.id)
                    dismiss()
                }
            } message: {
                Text("Nothing already synced is deleted from either device.")
            }
        }
    }

    // MARK: Away From This Wi-Fi

    /// Something is typed that is not an address. It is not saved, and nothing is cleared.
    private var isAwayHostDraftInvalid: Bool {
        let draft = awayHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return !draft.isEmpty && YapSyncEndpoint.parse(draft) == nil
    }

    /// Saves a moment after typing stops, so there is no Save button to forget.
    private func scheduleAwayHostSave() {
        awayHostSave?.cancel()
        awayHostSave = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            saveAwayHost(isFinal: false)
        }
    }

    /// - Parameter isFinal: the field was submitted or the screen was left. Only then does
    ///   an emptied field clear the saved host, and only then is the new address tried.
    private func saveAwayHost(isFinal: Bool) {
        guard let mac else { return }
        let resolution = YapExtraHostDraft.resolve(
            draft: awayHost,
            savedHost: mac.manualHost ?? "",
            savedPort: mac.manualPort ?? mac.port,
            isFinal: isFinal
        )
        switch resolution {
        case .keep:
            return
        case .clear:
            sync.setAwayHost(nil, for: mac.id)
        case .save(let host, let port):
            sync.setAwayHost(YapSyncEndpoint(host: host, port: port), for: mac.id)
            if isFinal {
                let isPrimary = mac.isPrimarySync
                Task {
                    if isPrimary {
                        await sync.syncNow(full: false)
                    }
                    await sync.checkCompute(macID: mac.id)
                }
            }
        }
    }
}

// MARK: - A Mac's Icon

/// The icons a paired Mac can go by, to pick one from: four across, each with what it is
/// called under it. The one in use is filled in.
struct PairedMacIconPicker: View {
    /// `YapPairedMac.resolvedIconSymbolName`: the one chosen, or the one the name suggests.
    let selection: String
    let onPick: (YapDeviceIcon) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 4)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(YapDeviceIconCatalog.all) { icon in
                let isSelected = icon.symbolName == selection
                Button {
                    onPick(icon)
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: icon.symbolName)
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : YapTheme.textPrimary)
                            .frame(width: 50, height: 50)
                            .background(
                                isSelected ? YapTheme.control : Color(uiColor: .tertiarySystemFill),
                                in: Circle()
                            )
                        Text(icon.label)
                            .font(.caption2)
                            .fontWeight(isSelected ? .semibold : .regular)
                            .foregroundStyle(isSelected ? YapTheme.textPrimary : YapTheme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                // Each icon is a button of its own: a row of a form is one otherwise.
                .buttonStyle(.plain)
                .accessibilityLabel(icon.label)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("mac_detail_icon_\(icon.symbolName)")
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac_detail_icon_picker")
    }
}

// MARK: - Finding a Mac

/// A Mac that answered and can be paired with a PIN.
struct MacPairingTarget: Identifiable {
    let endpoint: YapSyncEndpoint
    let macName: String
    let pairingActive: Bool

    var id: String { endpoint.displayName }
}

/// The two ways to find a Mac, as form sections: the ones nearby, and a Tailscale
/// name or an address. Whichever answers is handed to `onFound` to be paired with its PIN.
struct MacDiscoverySections: View {
    let onFound: (MacPairingTarget) -> Void

    @EnvironmentObject private var sync: YapSyncManager

    @State private var manualHost: String = ""
    @State private var isChecking = false
    @State private var connectError: String?

    var body: some View {
        Section {
            if sync.discovered.isEmpty {
                HStack(spacing: 10) {
                    if sync.browseError == nil {
                        ProgressView()
                            .tint(YapTheme.textSecondary)
                    }
                    Text(sync.browseError ?? "Looking for Macs running Yap…")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(sync.discovered) { mac in
                    let known = pairing(with: mac)
                    // One from before pairings were encrypted from the start is worth making again.
                    let isPaired = known.map(YapperHandoffClient.canHandOff) ?? false
                    Button {
                        connect(to: mac.endpoint)
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mac.name)
                                    if sync.isTooOld(mac) {
                                        Text("Needs a newer Yap to sync")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } icon: {
                                Image(systemName: YapDeviceIconCatalog.inferredSymbolName(forName: mac.name))
                            }
                            .foregroundStyle(YapTheme.textPrimary)
                            Spacer()
                            Text(isPaired ? "Paired" : known == nil ? "Pair" : "Pair Again")
                                .fontWeight(isPaired ? .regular : .medium)
                                .foregroundStyle(isPaired ? YapTheme.textSecondary : YapTheme.textPrimary)
                        }
                    }
                    .disabled(isChecking || isPaired)
                    .accessibilityIdentifier("mac_sync_discovered_\(mac.name)")
                }
            }
        } header: {
            Text("Nearby")
        } footer: {
            Text("On your Mac, open Yap → Settings → iPhone Sync and choose Pair iPhone to show a 6-digit PIN. Your Mac doesn't have to be on the same Wi-Fi: close by, with Wi-Fi and Bluetooth on, is enough.")
        }

        Section {
            TextField("mac-studio.tailnet.ts.net", text: $manualHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit(connectManually)
                .accessibilityIdentifier("mac_sync_host_field")

            Button {
                connectManually()
            } label: {
                HStack {
                    Label("Connect", systemImage: "link")
                    if isChecking {
                        Spacer()
                        ProgressView()
                            .tint(YapTheme.textSecondary)
                    }
                }
            }
            .disabled(isChecking || YapSyncEndpoint.parse(manualHost) == nil)
            .accessibilityIdentifier("mac_sync_connect")
        } header: {
            Text("Tailscale or IP Address")
        } footer: {
            if let connectError {
                Text(connectError)
                    .foregroundStyle(YapTheme.danger)
            } else {
                Text("Use this when your Mac isn't nearby. Port \(String(YapPeerSyncConstants.defaultPort)) is used unless you add one, like host:5000.")
            }
        }
    }

    private func pairing(with mac: YapDiscoveredMac) -> YapPairedMac? {
        sync.state.macs.first { $0.bonjourServiceName?.caseInsensitiveCompare(mac.name) == .orderedSame }
    }

    private func connectManually() {
        guard let endpoint = YapSyncEndpoint.parse(manualHost) else {
            connectError = YapPeerSyncError.invalidEndpoint.errorDescription
            return
        }
        connect(to: endpoint)
    }

    private func connect(to endpoint: YapSyncEndpoint) {
        guard !isChecking else { return }
        isChecking = true
        connectError = nil
        Task {
            defer { isChecking = false }
            do {
                let ping = try await sync.probe(endpoint)
                guard ping.kind == .mac else {
                    connectError = "That is a Linux server. Add it under Compute & Streaming."
                    return
                }
                onFound(MacPairingTarget(
                    endpoint: endpoint,
                    macName: ping.macName,
                    pairingActive: ping.pairingActive
                ))
            } catch let error as YapPeerSyncError {
                connectError = error.errorDescription
            } catch {
                connectError = "Couldn't reach that Mac."
            }
        }
    }
}

/// "Pair Another Mac": the same two ways to find a Mac, in a sheet, then its PIN.
struct PairMacSheet: View {
    /// Called with the Mac's id once it is paired, just before the sheet goes away.
    var onPaired: ((UUID) -> Void)?

    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss
    @State private var pairingTarget: MacPairingTarget?

    var body: some View {
        NavigationStack {
            Form {
                MacDiscoverySections { target in
                    pairingTarget = target
                }
            }
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .navigationDestination(item: $pairingTarget) { target in
                MacPinForm(target: target) { macID in
                    onPaired?(macID)
                    dismiss()
                }
            }
        }
        .tint(YapTheme.control)
        .onAppear {
            sync.startBrowsing()
        }
        .onDisappear {
            sync.stopBrowsing()
        }
    }
}

extension MacPairingTarget: Hashable {
    static func == (lhs: MacPairingTarget, rhs: MacPairingTarget) -> Bool {
        lhs.endpoint == rhs.endpoint && lhs.macName == rhs.macName
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(endpoint)
        hasher.combine(macName)
    }
}

// MARK: - PIN Pairing

/// The 6-digit PIN for one Mac, in a sheet of its own.
struct MacPinSheet: View {
    let target: MacPairingTarget
    var onPaired: ((UUID) -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MacPinForm(target: target, showsCancel: true) { macID in
                onPaired?(macID)
                dismiss()
            }
        }
        .tint(YapTheme.control)
    }
}

/// The PIN field and its Pair button. Used in a sheet of its own and pushed inside
/// "Pair Another Mac", and by the setup guide.
///
/// The sixth digit, typed or pasted, starts the pairing: there is nothing to tap. A PIN that
/// did not match is shaken out of the field with an error haptic, and the number pad is
/// still up for the next try.
struct MacPinForm: View {
    let target: MacPairingTarget
    var showsCancel = false
    let onPaired: (UUID) -> Void

    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isPinFocused: Bool
    @State private var pin: String = ""
    @State private var isPairing = false
    /// The number was the same here; the Mac may still be waiting for its own yes.
    @State private var saysCodesMatch = false
    @State private var errorMessage: String?
    /// Counts the PINs that were refused; each one shakes the field once.
    @State private var refusals = 0

    private var isPinComplete: Bool {
        pin.count == YapPairingPIN.length
    }

    var body: some View {
        Form {
            if isPairing, let code = sync.pairingMatchCode {
                matchSection(code)
            }
            Section {
                TextField("000000", text: $pin)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .focused($isPinFocused)
                    .modifier(YapShakeEffect(shakes: CGFloat(refusals)))
                    .onChange(of: pin) { _, value in
                        let digits = YapPairingPIN.digits(in: value)
                        guard digits == value else {
                            // Spaces, a dash or extra digits from a paste: this runs again
                            // with what is left.
                            pin = digits
                            return
                        }
                        guard !value.isEmpty else { return }
                        // A new digit: the last try is behind us.
                        errorMessage = nil
                        if YapPairingPIN.submitsAutomatically(value, isPairing: isPairing) {
                            pair()
                        }
                    }
                    .accessibilityIdentifier("mac_sync_pin_field")
            } header: {
                Text("PIN shown on \(target.macName)")
            } footer: {
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(YapTheme.danger)
                        .accessibilityIdentifier("mac_sync_pin_error")
                } else if isPairing {
                    Text(
                        saysCodesMatch
                            ? "Choose Pair on \(target.macName) to finish." : "Pairing with \(target.macName)…")
                } else if !target.pairingActive {
                    Text("On your Mac, open Yap → Settings → iPhone Sync and choose Pair iPhone to show the PIN.")
                } else {
                    Text("Enter the 6-digit PIN from Yap on your Mac.")
                }
            }
        }
        .navigationTitle("Pair with Mac")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCancel {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isPairing {
                    ProgressView()
                        .tint(YapTheme.textSecondary)
                } else {
                    // Not needed after the sixth digit; here to try the same PIN again when
                    // the Mac could not be reached.
                    Button("Pair") { pair() }
                        .disabled(!isPinComplete)
                        .accessibilityIdentifier("mac_sync_pair_button")
                }
            }
        }
        .onAppear {
            // Bring the number pad up only when the Mac is showing a PIN to type in.
            // Otherwise the instructions under the field are what needs reading first.
            isPinFocused = target.pairingActive
        }
        .onChange(of: sync.pairingMatchCode) { _, code in
            guard isPairing, let code else { return }
            // The number is what needs looking at now, not the number pad.
            isPinFocused = false
            AccessibilityNotification.Announcement(
                "Does \(target.macName) show \(code.map(String.init).joined(separator: " "))?").post()
        }
        .onDisappear {
            // Left with the question open: that is not a yes.
            sync.answerPairingMatch(false)
        }
    }

    /// The Mac shows the same four digits, unless somebody between the two is passing them on.
    private func matchSection(_ code: String) -> some View {
        Section {
            Text(code)
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
                .accessibilityIdentifier("mac_sync_match_code")
            Button("Same Number") {
                saysCodesMatch = true
                sync.answerPairingMatch(true)
            }
            .accessibilityIdentifier("mac_sync_match_yes")
            Button("Different", role: .destructive) { sync.answerPairingMatch(false) }
                .accessibilityIdentifier("mac_sync_match_no")
        } header: {
            Text("Does \(target.macName) show this number?")
        } footer: {
            Text("If it shows another number, or none, somebody nearby may be pretending to be your Mac.")
        }
    }

    private func pair() {
        guard isPinComplete, !isPairing else { return }
        isPairing = true
        saysCodesMatch = false
        errorMessage = nil
        let submitted = pin
        Task {
            defer { isPairing = false }
            do {
                let macID = try await sync.pair(with: target.endpoint, pin: submitted)
                YapHaptics.success()
                onPaired(macID)
            } catch let error as YapPeerSyncError {
                let wasRefused = error == .unauthorized
                failed(
                    wasRefused
                        ? "That PIN didn't match or has expired. Check it on your Mac, or choose Pair iPhone there for a new one."
                        : (error.errorDescription ?? "Pairing failed. Try again."),
                    clearsPin: wasRefused
                )
            } catch {
                failed("Pairing failed. Try again.", clearsPin: false)
            }
        }
    }

    /// Says what went wrong, with an error haptic and a short shake of the field.
    ///
    /// - Parameter clearsPin: the PIN itself was wrong or has expired. It is cleared and the
    ///   number pad stays up, so the next one can be typed at once. A PIN that never got an
    ///   answer (the Mac was out of reach) is kept, and Pair tries it again.
    private func failed(_ message: String, clearsPin: Bool) {
        YapHaptics.error()
        if reduceMotion {
            refusals += 1
        } else {
            withAnimation(.linear(duration: 0.36)) {
                refusals += 1
            }
        }
        if clearsPin {
            pin = ""
        }
        errorMessage = message
        isPinFocused = true
        AccessibilityNotification.Announcement(message).post()
    }
}

/// A short horizontal shake: three quick swings that settle back where they started. With
/// Reduce Motion on the change is not animated, so nothing moves.
struct YapShakeEffect: GeometryEffect {
    /// Each whole number is one shake.
    var shakes: CGFloat
    var travel: CGFloat = 9
    var swings: CGFloat = 3

    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(
            translationX: travel * sin(shakes * .pi * 2 * swings),
            y: 0
        ))
    }
}
