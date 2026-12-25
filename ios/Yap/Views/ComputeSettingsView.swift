import SwiftUI
import YapCore
import YapMesh

/// Settings → Compute & Streaming: where what you dictate is turned into text, and whether
/// Ambient Listening and meetings are streamed to a paired Mac. A Mac can do the work with
/// its own models; this iPhone always can.
struct ComputeSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    @State private var isPairingAnother = false
    @State private var isAddingServer = false
    @State private var showsTestResults = false
    @State private var editMode: EditMode = .inactive
    @AppStorage(YapLylaPriority.key) private var lylaPriority = YapLylaPriority.standard

    private var macs: [YapPairedMac] {
        sync.pairedMacs
    }

    private var servers: [YapPairedMac] {
        sync.computeServers
    }

    private var nodes: [YapPairedMac] {
        macs + servers
    }

    private var mode: YapComputeMode {
        sync.computePreference.mode
    }

    var body: some View {
        Form {
            modeSection
            lylaSection
            streamingSection
            macsSection
            serversSection
            fallbackSection
        }
        .yapSettingsPage()
        .navigationTitle("Compute & Streaming")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, $editMode)
        .toolbar {
            if macs.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editMode.isEditing ? "Done" : "Reorder") {
                        withAnimation {
                            editMode = editMode.isEditing ? .inactive : .active
                        }
                    }
                    .accessibilityIdentifier("compute_reorder")
                }
            }
        }
        .refreshable {
            await sync.checkCompute()
        }
        .task {
            await sync.checkCompute()
        }
        .sheet(isPresented: $isPairingAnother) {
            PairMacSheet()
                .environmentObject(sync)
        }
        .sheet(isPresented: $isAddingServer) {
            AddLinuxServerSheet()
                .environmentObject(sync)
        }
        .sheet(item: $model.serverPairing) { link in
            AddLinuxServerSheet(link: link)
                .environmentObject(sync)
        }
    }

    // MARK: - Where Yap Processes Voice

    private var modeSection: some View {
        Section {
            ComputeChoiceRow(
                title: "Automatic",
                badge: "Recommended",
                detail: servers.isEmpty
                    ? "Uses your highest-priority reachable paired Mac (Wi\u{2011}Fi or Tailscale), and falls back to this iPhone seamlessly."
                    : "Uses your paired Macs, then your Linux servers, and falls back to this iPhone seamlessly.",
                isSelected: mode == .automatic
            ) {
                sync.setComputeMode(.automatic)
            }
            .accessibilityIdentifier("compute_mode_automatic")

            ComputeChoiceRow(
                title: servers.isEmpty ? "Specific Paired Mac" : "Specific Mac or Server",
                detail: nodes.isEmpty ? "Pair a Mac to choose it." : "Always prefer one.",
                isSelected: mode.kind == .specificMac
            ) {
                guard mode.kind != .specificMac, let first = nodes.first else { return }
                sync.setComputeMode(.specificMac(first.id))
            }
            .disabled(nodes.isEmpty)
            .accessibilityIdentifier("compute_mode_specific")

            if case .specificMac(let chosen) = mode {
                ForEach(nodes) { mac in
                    Button {
                        sync.setComputeMode(.specificMac(mac.id))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: mac.resolvedIconSymbolName)
                                .foregroundStyle(.secondary)
                                .frame(width: 26)
                            Text(mac.macName)
                                .foregroundStyle(YapTheme.textPrimary)
                            Spacer()
                            if mac.id == chosen {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(YapTheme.accent)
                            }
                        }
                        .padding(.leading, 18)
                    }
                    .accessibilityIdentifier("compute_specific_\(mac.macName)")
                    .accessibilityAddTraits(mac.id == chosen ? .isSelected : [])
                }

                Toggle("Fall back to this iPhone if offline", isOn: Binding(
                    get: { sync.computePreference.fallbackToDeviceIfUnavailable },
                    set: { fallsBack in
                        sync.updateComputePreference { $0.fallbackToDeviceIfUnavailable = fallsBack }
                    }
                ))
                .padding(.leading, 18)
                .accessibilityIdentifier("compute_fallback_toggle")
            }

            ComputeChoiceRow(
                title: "This iPhone Only",
                detail: "Always run on-device. Audio never leaves this iPhone.",
                isSelected: mode == .thisDeviceOnly
            ) {
                sync.setComputeMode(.thisDeviceOnly)
            }
            .accessibilityIdentifier("compute_mode_device")
        } header: {
            Text("Where Yap Processes Voice")
        } footer: {
            Text(modeFooter)
        }
    }

    /// Where audio goes in the mode that is selected, and what Privacy Lock has to do with it.
    private var modeFooter: String {
        switch mode {
        case .thisDeviceOnly:
            return "Nothing you dictate is sent to a Mac. Audio never leaves this iPhone."
        case .automatic, .specificMac:
            guard !nodes.isEmpty else {
                return "With no Mac paired, everything runs on this iPhone."
            }
            var lines: [String] = []
            if mode.kind == .specificMac, !sync.computePreference.fallbackToDeviceIfUnavailable {
                lines.append("Without the fallback, a dictation made while that Mac is out of reach is not transcribed.")
            }
            lines.append("What you dictate is sent as audio straight to your own \(macs.isEmpty ? "server" : servers.isEmpty ? "paired Mac" : "Mac or server") over your private network, and is never sent to third-party servers.")
            lines.append(YapPrivacyLock.computeNote)
            return lines.joined(separator: "\n\n")
        }
    }

    // MARK: - Lyla

    /// Who writes Lyla's answers, and who when that one cannot. The same choice as in her chat.
    private var lylaSection: some View {
        Section {
            // The first of them is where a search for it leads.
            lylaChoice(.macDevice).yapSettingRow("compute_lyla")
            ForEach(YapLylaPriority.allCases.filter { $0 != .macDevice }) { lylaChoice($0).accessibilityIdentifier("compute_lyla_\($0.rawValue)") }
        } header: {
            Text("Who Answers in Lyla")
        } footer: {
            Text(lylaFooter)
        }
    }

    private func lylaChoice(_ one: YapLylaPriority) -> some View {
        ComputeChoiceRow(title: one.title, detail: lylaDetail(one), isSelected: lylaPriority == one) {
            lylaPriority = one
            model.chats.lyla.chat.priorityChanged()
        }
        .accessibilityLabel("\(one.spoken). \(lylaDetail(one))")
    }

    private func lylaDetail(_ one: YapLylaPriority) -> String {
        switch one {
        case .macDevice: return "Your Mac when it’s in reach, and this iPhone when it isn’t."
        case .macCloudDevice: return "Your Mac first, then Apple’s servers, then this iPhone."
        case .cloudMacDevice: return "Apple’s servers first, for longer answers."
        case .deviceOnly: return "Apple Intelligence on this iPhone. Nothing you ask leaves it."
        }
    }

    /// What stands in the way of the choice, and what goes to Apple with it.
    private var lylaFooter: String {
        let lyla = model.chats.lyla
        var lines = lylaPriority.order.compactMap(lyla.obstacle)
        if let next = lyla.next(lylaPriority) { lines.append("Right now Lyla answers \(next.backend == .cloud ? "with \(next.words)" : next.words.lowercasedFirst).") }
        lines = [lines.joined(separator: " ")].filter { !$0.isEmpty }
        if lylaPriority.usesCloud {
            lines.append("Apple Private Cloud is Apple’s own servers. They get your question, what was said just before, and the lines that fit. Apple says it keeps none of it.")
        }
        lines.append("Under each answer it says who wrote it.")
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Streaming Offload

    /// Whether Ambient Listening and meetings go to a Mac as a live stream. Only where the
    /// mode above allows a Mac at all: on This iPhone Only both switches are off and say why.
    private var streamingSection: some View {
        let isAllowed = mode != .thisDeviceOnly
        return Section {
            Toggle("Thin-Client Streaming Offload", isOn: Binding(
                get: { isAllowed && sync.computePreference.thinClientStreamingEnabled },
                set: { isOn in
                    sync.updateComputePreference { $0.thinClientStreamingEnabled = isOn }
                }
            ))
            .disabled(!isAllowed)
            .yapSettingRow("compute_thin_client_streaming")

            Toggle("Skip Eager iPhone Model Load", isOn: Binding(
                get: { sync.computePreference.skipsEagerLocalModelLoad },
                set: { isOn in
                    sync.updateComputePreference { $0.skipEagerLocalModelLoad = isOn }
                }
            ))
            .disabled(!sync.computePreference.allowsThinClientStreaming)
            .yapSettingRow("compute_skip_eager_load")
        } header: {
            Text("Streaming Offload")
        } footer: {
            Text(streamingFooter)
        }
    }

    private var streamingFooter: String {
        guard mode != .thisDeviceOnly else {
            return "Off in This iPhone Only: Ambient Listening and meetings are processed on this iPhone and nothing is streamed to a Mac."
        }
        guard !macs.isEmpty else {
            return "With a paired Mac, Ambient Listening and meetings can be streamed to it instead of loading speech models on this iPhone, saving memory and battery."
        }
        return "Streams Ambient Listening and meetings to your reachable paired Mac instead of loading speech models on this iPhone, saving memory and battery. If your Mac goes out of reach, Yap loads its own models and carries on."
    }

    // MARK: - Paired Macs

    private var macsSection: some View {
        Section {
            if macs.isEmpty {
                Text("No Mac is paired yet. Pair one to use its models for faster, more accurate dictation.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(macs.enumerated()), id: \.element.id) { index, mac in
                    ComputeMacRow(
                        position: macs.count > 1 ? index + 1 : nil,
                        mac: mac,
                        probe: sync.computeProbes[mac.id],
                        isChecking: sync.isCheckingCompute
                    )
                }
                .onMove { offsets, destination in
                    var order = macs.map(\.id)
                    order.move(fromOffsets: offsets, toOffset: destination)
                    sync.setComputePriority(order)
                }
            }

            Button {
                isPairingAnother = true
            } label: {
                Label(macs.isEmpty ? "Pair a Mac" : "Pair Another Mac", systemImage: "plus")
            }
            .accessibilityIdentifier("compute_pair_another")

            if !macs.isEmpty {
                Button {
                    showsTestResults = true
                    Task {
                        await sync.checkCompute()
                    }
                } label: {
                    HStack {
                        Label("Test Compute Connection", systemImage: "bolt.horizontal")
                        Spacer()
                        if sync.isCheckingCompute {
                            ProgressView()
                                .tint(YapTheme.textSecondary)
                        }
                    }
                }
                .disabled(sync.isCheckingCompute)
                .accessibilityIdentifier("compute_test")

                if showsTestResults, !sync.isCheckingCompute {
                    ForEach(macs) { mac in
                        if let probe = sync.computeProbes[mac.id] {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: probe.isReady ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundStyle(probe.isReady ? YapTheme.success : YapTheme.textSecondary)
                                    .imageScale(.small)
                                    .accessibilityHidden(true)
                                Text(probe.readout)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("compute_test_result_\(mac.macName)")
                        }
                    }
                }
            }
        } header: {
            Text(macs.count > 1 ? "Paired Macs (Compute Priority)" : "Paired Macs")
        } footer: {
            if macs.count > 1 {
                Text("Yap asks these Macs in order, top first, and moves on when one is off, busy or out of reach. Tap Reorder to change the order.")
            } else if macs.count == 1 {
                Text("Pair a second Mac, such as a Mac Studio at your desk and a MacBook on the go, and Yap uses whichever answers.")
            }
        }
    }

    // MARK: - Linux Servers

    private var serversSection: some View {
        Section {
            ForEach(servers) { server in
                NavigationLink {
                    ComputeServerDetailView(serverID: server.id)
                } label: {
                    ComputeServerRow(
                        server: server, probe: sync.computeProbes[server.id], isAllowed: sync.shownComputeGate.allows(server))
                }
                .accessibilityIdentifier("compute_server_\(server.macName)")
            }

            Button {
                isAddingServer = true
            } label: {
                Label("Add Linux Server", systemImage: "plus")
            }
            .yapSettingRow("compute_add_server")
        } header: {
            Text("Linux Servers")
        } footer: {
            Text("Your own Linux machine, running yap server, can transcribe, title meetings, and write Lyla’s answers too. For those it gets the lines that fit your question. It keeps nothing, and your photos and history are never sent to it.")
        }
    }

    // MARK: - On-Device Fallback

    private var fallbackSection: some View {
        Section {
            NavigationLink {
                SpeechModelsView(storage: model.modelStorage, showsComputeLink: false)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    YapRowLabel("On-Device Models & Storage", systemImage: "cpu")
                    Text(onDeviceSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 36)
                }
            }
            .accessibilityIdentifier("compute_speech_models")
        } header: {
            Text("On-Device Fallback")
        } footer: {
            Text("What this iPhone runs when no Mac takes a dictation, and always in This iPhone Only.")
        }
    }

    /// "Parakeet TDT v3 + YapFormatter-65M + Apple Intelligence": what is really there.
    private var onDeviceSummary: String {
        var parts: [String] = []
        switch model.effectiveSpeechEngine {
        case .parakeetLocal: parts.append("Parakeet TDT v3")
        case .appleOnDevice: parts.append("Apple Speech")
        }
        if model.settings.neuralFormattingEnabled, YapNeuralPipeline.isBundled(.formatter) {
            parts.append("YapFormatter-65M")
        }
        if model.settings.smartRewriteEnabled, YapOnDeviceRewriter.availability == .available {
            parts.append("Apple Intelligence")
        }
        return parts.joined(separator: " + ")
    }
}

// MARK: - Rows

/// One of the three places a dictation can be processed: a title, a line saying what it
/// means, and the mark that it is the one in use.
private struct ComputeChoiceRow: View {
    let title: String
    var badge: String?
    let detail: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(title)
                            .foregroundStyle(isEnabled ? YapTheme.textPrimary : YapTheme.textTertiary)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                    }
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                // The one place the accent shows on this screen: the option that is in use.
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(YapTheme.accent)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A paired Mac on the Compute screen: its name, whether it answers and how fast, the
/// models it runs, and the switch that says whether Yap may use it.
private struct ComputeMacRow: View {
    /// Its place in the order Macs are asked in; `nil` with a single Mac.
    let position: Int?
    let mac: YapPairedMac
    let probe: YapMacComputeProbeResult?
    let isChecking: Bool

    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The name, whether it answers, and its models each get a line of their own,
            // so a long name is never squeezed by the status beside it.
            HStack(spacing: 12) {
                Image(systemName: mac.resolvedIconSymbolName)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                Text(title)
                Spacer(minLength: 0)
            }
            Group {
                if let probe {
                    YapMacStatusPills(probe: probe)
                } else if isChecking {
                    ProgressView()
                        .controlSize(.small)
                        .tint(YapTheme.textSecondary)
                }
            }
            .padding(.leading, 42)
            Text(models)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 42)
            Toggle("Use for Compute", isOn: Binding(
                get: { mac.computeEnabled },
                set: { sync.setComputeEnabled($0, for: mac.id) }
            ))
            .font(.subheadline)
            .padding(.leading, 42)
            .accessibilityIdentifier("compute_use_\(mac.macName)")
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("compute_mac_\(mac.macName)")
    }

    private var title: String {
        guard let position else { return mac.macName }
        return "\(position). \(mac.macName)"
    }

    /// "Parakeet TDT v3 · Gemma 4 E2B (MLX)", "Parakeet TDT v3 · Mac AI Polish off", or
    /// why there is nothing to show. A Mac that is only busy still shows its models: the
    /// pill above says that it is busy.
    private var models: String {
        if let probe, probe.isReachable, let reason = probe.reason, reason != .busy {
            return reason.summary
        }
        if let summary = mac.capabilities?.modelSummary, !summary.isEmpty {
            return summary
        }
        if let probe, !probe.isReachable {
            return "Models show once this Mac is in reach"
        }
        return "Checking…"
    }
}

private extension String {
    /// "on Raj’s Mac", in the middle of a sentence.
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
