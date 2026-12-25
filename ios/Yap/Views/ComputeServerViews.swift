import SwiftUI
import YapCore

// Compute & Streaming → Linux Servers: the row, the page of one server, and adding one.

/// A paired Linux server: its name, whether it answers and how fast, and what it runs.
struct ComputeServerRow: View {
    let server: YapPairedMac
    let probe: YapMacComputeProbeResult?
    /// Privacy Lock is off, or lets this one through.
    let isAllowed: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: server.resolvedIconSymbolName)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(server.macName)
                if let probe {
                    YapMacStatusPills(probe: probe)
                }
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        if !server.computeEnabled { return "Not used" }
        if !isAllowed { return YapComputeFailure.privacyLocked.summary }
        if let probe, probe.isReachable, let reason = probe.reason, reason != .busy { return reason.summary(for: .linuxServer) }
        let parts = [server.capabilities?.macModel, server.capabilities?.modelSummary].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Its models show once it is in reach" : parts.joined(separator: " · ")
    }
}

/// One Linux server: what it is, whether Yap may use it, and unpairing it.
struct ComputeServerDetailView: View {
    let serverID: UUID

    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss
    @State private var isConfirmingUnpair = false

    private var server: YapPairedMac? { sync.computeServers.first { $0.id == serverID } }

    var body: some View {
        Form {
            if let server { sections(for: server) }
        }
        .yapSettingsPage()
        .navigationTitle(server?.macName ?? "Linux Server")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await sync.checkCompute(macID: serverID) }
        .task { await sync.checkCompute(macID: serverID) }
    }

    @ViewBuilder
    private func sections(for server: YapPairedMac) -> some View {
        let probe = sync.computeProbes[server.id]
        Section {
            LabeledContent("Status") {
                if let probe {
                    Text(probe.isReachable && probe.reason != nil && probe.reason != .busy
                        ? probe.reason?.summary(for: .linuxServer) ?? "" : [probe.pill, probe.statePill].compactMap { $0 }.joined(separator: " · "))
                        .monospacedDigit()
                } else {
                    ProgressView().tint(YapTheme.textSecondary)
                }
            }
            row("Hardware", server.capabilities?.macModel)
            row("Speech", server.capabilities?.asrModel)
            row("Language", server.capabilities?.polishModel)
            row("Address", server.localEndpoint?.displayName)
            row("Tailscale", server.awayEndpoint?.displayName)
        } footer: {
            Text("Sealed end to end since you paired it. Your vocabulary and corrections stay here: this iPhone applies them to what the server heard.")
        }

        Section {
            Toggle("Use for Compute", isOn: Binding(
                get: { server.computeEnabled },
                set: { sync.setComputeEnabled($0, for: server.id) }
            ))
            .accessibilityIdentifier("server_detail_compute")
        } footer: {
            Text(sync.shownComputeGate.allows(server)
                ? "Yap may send what you dictate to this server, an excerpt of a meeting to give it a title, and, when you ask Makima something, the lines that fit your question. It keeps none of it. Recordings, photos, and your history never go there."
                : "Privacy Lock is on, and nothing is sent here while it is. Privacy Lock Details, in Privacy & Data, can change that.")
        }

        Section {
            Button("Unpair This Server", role: .destructive) { isConfirmingUnpair = true }
                .accessibilityIdentifier("server_detail_unpair")
                .confirmationDialog("Unpair \(server.macName)?", isPresented: $isConfirmingUnpair, titleVisibility: .visible) {
                    Button("Unpair", role: .destructive) {
                        sync.removeComputeServer(server.id)
                        dismiss()
                    }
                } message: {
                    Text("It keeps nothing of yours. Pair it again with a new code.")
                }
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { LabeledContent(title, value: value) }
    }
}

// MARK: - Adding One

/// "Add Linux Server": the address and the code that `yap server pair` shows, typed in or from its
/// QR code. Nothing is contacted before Pair is tapped.
struct AddLinuxServerSheet: View {
    var link: YapServerPairingLink?

    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var isPairing = false
    /// Shown until the pairing is over, also once it was said to be the same here.
    @State private var matchCode: String?
    @State private var saysCodesMatch = false
    @State private var problem: String?
    @State private var pairing: Task<Void, Never>?

    private var typed: YapSyncEndpoint? { YapSyncEndpoint.parse(address) }
    private var isComplete: Bool { link != nil || (typed != nil && YapPairingPIN.isComplete(code)) }

    var body: some View {
        NavigationStack {
            Form {
                if isPairing, let matchCode {
                    matchSection(matchCode)
                } else if let link {
                    linkSection(link)
                } else {
                    typedSections
                }
                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.circle")
                            .foregroundStyle(YapTheme.danger)
                            .accessibilityIdentifier("server_pair_error")
                    }
                }
            }
            .navigationTitle("Add Linux Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isPairing {
                        ProgressView().tint(YapTheme.textSecondary)
                    } else {
                        Button("Pair", action: pair)
                            .disabled(!isComplete)
                            .accessibilityIdentifier("server_pair_button")
                    }
                }
            }
        }
        .tint(YapTheme.control)
        .onChange(of: sync.pairingMatchCode) { _, match in
            guard isPairing, let match else { return }
            matchCode = match
            AccessibilityNotification.Announcement(
                "Does your server show \(match.map(String.init).joined(separator: " "))?").post()
        }
        .onDisappear {
            // Left with the question open: that is not a yes.
            pairing?.cancel()
            sync.answerPairingMatch(false)
        }
    }

    @ViewBuilder
    private var typedSections: some View {
        Section {
            TextField("192.168.1.20", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .accessibilityLabel("Address")
                .accessibilityIdentifier("server_address_field")
            TextField("Six-digit code", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .monospacedDigit()
                .onChange(of: code) { _, value in
                    let digits = YapPairingPIN.digits(in: value)
                    if digits != value { code = digits }
                }
                .accessibilityIdentifier("server_code_field")
        } header: {
            Text("From Your Server")
        } footer: {
            Text("Run “yap server pair” on your Linux machine. It shows both, and a QR code: point the iPhone’s Camera app at that instead and there is nothing to type.")
        }
    }

    private func linkSection(_ link: YapServerPairingLink) -> some View {
        Section {
            LabeledContent("Server", value: link.name)
            ForEach(link.endpoints, id: \.self) { endpoint in
                LabeledContent(
                    YapComputeTransport.classify(endpoint) == .tailscale ? "Tailscale" : "Address", value: endpoint.displayName)
            }
        } header: {
            Text("From the QR Code")
        } footer: {
            Text("Tap Pair only if this is a server of yours. It will transcribe what you dictate, can give your meetings a title, and can write Makima’s answers from the lines that fit your question. It keeps none of it, and never gets your photos or your history.")
        }
    }

    private func matchSection(_ match: String) -> some View {
        Section {
            Text(match)
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .accessibilityLabel(match.map(String.init).joined(separator: " "))
                .accessibilityIdentifier("server_match_code")
            if saysCodesMatch {
                Text("Now type y on your server.")
                    .accessibilityIdentifier("server_match_waiting")
            } else {
                Button("Same Number") {
                    saysCodesMatch = true
                    sync.answerPairingMatch(true)
                }
                .accessibilityIdentifier("server_match_yes")
                Button("Different", role: .destructive) { sync.answerPairingMatch(false) }
                    .accessibilityIdentifier("server_match_no")
            }
        } header: {
            Text("Does your server show this number?")
        } footer: {
            Text("If it shows another number, or none, somebody nearby may be pretending to be your server.")
        }
    }

    private func pair() {
        guard isComplete, !isPairing else { return }
        isPairing = true
        matchCode = nil
        saysCodesMatch = false
        problem = nil
        let endpoints = link?.endpoints ?? [typed].compactMap { $0 }
        let submitted = link?.code ?? code
        pairing = Task {
            defer { isPairing = false }
            do {
                let endpoint = try await reachable(endpoints)
                _ = try await sync.pair(with: endpoint, pin: submitted, serverOnly: true, serverKey: link?.key)
                YapHaptics.success()
                dismiss()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                YapHaptics.error()
                problem = Self.message(for: error)
                AccessibilityNotification.Announcement(problem ?? "").post()
            }
        }
    }

    /// The first address that answers: at home the one on the network, away from it Tailscale's.
    private func reachable(_ endpoints: [YapSyncEndpoint]) async throws -> YapSyncEndpoint {
        var last: Error = YapPeerSyncError.invalidEndpoint
        for endpoint in endpoints {
            do {
                // Anybody can say this. It spares a Mac being asked, and the sealed pairing settles it.
                guard try await sync.probe(endpoint).kind == .linuxServer else { throw YapSyncManager.notAServer }
                return endpoint
            } catch {
                last = error
            }
        }
        throw last
    }

    /// What went wrong, without calling a server a Mac.
    private static func message(for error: Error) -> String {
        guard let error = error as? YapPeerSyncError else { return "Pairing failed. Try again." }
        switch error {
        case .unauthorized, .pairingNotActive:
            return "That code didn’t match or has expired. Run “yap server pair” again for a new one."
        case .unreachable, .timedOut:
            return "Couldn’t reach your server. Check the address, that yap server is running, and that its firewall lets this port in."
        case .notYap, .badResponse:
            return "Yap Server isn’t running at that address."
        case .unauthenticatedRefusal:
            return "What answered isn’t the server that showed this QR code. Nothing was paired."
        case .server(403, _):
            return "The pairing wasn’t approved on your server. Run “yap server pair” there to try again."
        case .server(0, let message?) where message.hasPrefix("Not paired"):
            return "Not paired. The number has to be the same on your iPhone and your server."
        default:
            return error.errorDescription ?? "Pairing failed. Try again."
        }
    }
}
