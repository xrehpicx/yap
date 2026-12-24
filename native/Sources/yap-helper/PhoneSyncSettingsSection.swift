import AppKit
import SwiftUI

/// The iPhone Sync group in Settings ▸ iPhone & Nearby.
struct PhoneSyncSettingsSection: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var model: PhoneSyncModel
    @State private var confirmUnpair: PhoneSyncDevice?
    @State private var showsHistory = false

    init(store: AppStore) {
        _store = ObservedObject(wrappedValue: store)
        _model = ObservedObject(wrappedValue: store.phoneSync)
    }

    private var snapshot: PhoneSyncSnapshot { model.snapshot }
    private var enabled: Bool { store.config.phoneSyncEnabled }

    var body: some View {
        Section {
            if enabled {
                PhoneSyncVersionBanners(
                    notices: PhoneSyncVersionNotice.all(in: snapshot), canUpdate: !store.updateStatus.isBusy,
                    updateHeadline: store.updateHeadline) { store.onUpdateNow?() }
            }
            Toggle(isOn: Binding(
                get: { enabled },
                set: { on in store.updateConfig { $0.phoneSyncEnabled = on } }
            )) {
                Text("Sync with Yap on iPhone")
                Text("Keeps dictations, vocabulary and snippets in step, and sends your iPhone the last 30 minutes of Ambient and meeting turns. Directly over Wi-Fi or Tailscale, never through a server.")
            }

            if enabled {
                Toggle(isOn: Binding(
                    get: { store.config.phoneSyncAutoPasteEnabled },
                    set: { on in store.updateConfig { $0.phoneSyncAutoPasteEnabled = on } }
                )) {
                    Text("Allow iPhone Action Button auto-paste")
                    Text("A dictation made with the Action Button is typed into the text field you’re in on this Mac. Never into a password field or a password manager, and never while this Mac is locked.")
                }

                Toggle(isOn: Binding(
                    get: { store.config.phoneSyncComputeEnabled },
                    set: { on in store.updateConfig { $0.phoneSyncComputeEnabled = on } }
                )) {
                    Text("Allow iPhone compute offload")
                    Text("Let paired iPhones use this Mac’s speech models and local LLM for transcription and polish.")
                }
            }

            if let request = snapshot.approval, enabled {
                PhoneSyncApprovalCard(request: request) { model.onAnswerPairing?(request.id, $0) }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            } else if let code = snapshot.pairing, enabled {
                PhoneSyncPairingCard(
                    code: code, snapshot: snapshot,
                    onCancel: { model.onCancelPairing?() },
                    onExpired: { model.onRefresh?() }
                )
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            } else {
                LabeledContent {
                    Button(snapshot.devices.isEmpty ? "Pair iPhone…" : "Pair Another…") {
                        if !enabled { store.updateConfig { $0.phoneSyncEnabled = true } }
                        model.onStartPairing?()
                    }
                    .buttonStyle(MatteButtonStyle(prominent: snapshot.devices.isEmpty))
                } label: {
                    Text("Pair an iPhone")
                    Text("Shows a 6-digit code to type into Yap on your iPhone.")
                }
            }

            if enabled, snapshot.pairing == nil, snapshot.approval == nil, snapshot.isRunning, let port = snapshot.port,
               snapshot.addresses.preferred != nil
            {
                LabeledContent {
                    PhoneSyncAddressList(addresses: snapshot.addresses, port: port, alignment: .trailing)
                } label: {
                    Text("This Mac’s address")
                    Text(Self.addressCaption(snapshot.addresses))
                }
            }

            if snapshot.devices.isEmpty {
                LabeledContent("Paired iPhones") {
                    Text("None yet").foregroundStyle(.secondary)
                }
            } else {
                ForEach(snapshot.devices) { device in
                    LabeledContent {
                        Button("Unpair") { confirmUnpair = device }
                            .buttonStyle(MatteButtonStyle())
                    } label: {
                        Label(device.deviceName, systemImage: "iphone")
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(Self.lastSynced(device, now: context.date))
                        }
                    }
                }
            }

            LabeledContent {
                Button("Show…") { showsHistory = true }.buttonStyle(MatteButtonStyle())
            } label: {
                Text("Sync History")
                Text("What your iPhone and other Macs changed here. Take it back for 30 days.")
            }
        } header: {
            Text("iPhone Sync")
        } footer: {
            Text(footerText)
                .font(.system(size: 11))
                .foregroundStyle(snapshot.error != nil && enabled ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { model.onRefresh?() }
        .sheet(isPresented: $showsHistory, onDismiss: { store.peopleVoices.gate.leave() }) {
            SyncHistorySheet(model: store.syncHistory)
        }
        .alert(
            "Unpair iPhone?",
            isPresented: Binding(get: { confirmUnpair != nil }, set: { if !$0 { confirmUnpair = nil } }),
            presenting: confirmUnpair
        ) { device in
            Button("Cancel", role: .cancel) { confirmUnpair = nil }
            Button("Unpair", role: .destructive) {
                model.onUnpair?(device.deviceId)
                confirmUnpair = nil
            }
        } message: { device in
            Text("\(device.deviceName) stops syncing right away. Pair it again with a new code to resume.")
        }
    }

    private var footerText: String {
        guard enabled else { return "Off. This Mac isn’t listening for an iPhone." }
        if let error = snapshot.error { return "Couldn’t start iPhone Sync: \(error)" }
        guard snapshot.isRunning, let port = snapshot.port else { return "Starting…" }
        var parts = ["Listening on port \(port)."]
        if !snapshot.advertising {
            parts.append("Local Network access is off, so your iPhone needs this Mac’s address to connect.")
        }
        if store.config.phoneSyncAutoPasteEnabled && !store.state.accessibility {
            parts.append("Auto-paste needs Accessibility access for Yap.")
        }
        if store.config.ambientEncryptWithSecureEnclave {
            parts.append("Recent conversation turns stay on this Mac while the Ambient Vault is on.")
        }
        return parts.joined(separator: " ")
    }

    /// What the addresses are for, under "This Mac’s address".
    static func addressCaption(_ addresses: PhoneSyncNetwork.Addresses) -> String {
        addresses.tailscale == nil
            ? "Turn on Tailscale on this Mac to sync away from this Wi-Fi."
            : "Your iPhone saves the Tailscale address to reach this Mac away from this Wi-Fi."
    }

    /// The line under the addresses while a pairing code is showing.
    static func pairingHint(_ addresses: PhoneSyncNetwork.Addresses) -> String {
        addresses.tailscale == nil
            ? "Your iPhone finds this Mac by itself on the same Wi-Fi, or close by without it."
            : "Your iPhone finds this Mac by itself on the same Wi-Fi or close by without it, and saves the Tailscale address for when you’re away."
    }

    static func lastSynced(_ device: PhoneSyncDevice, now: Date) -> String {
        guard let stamp = device.lastSyncedAt else { return "Paired · hasn’t synced yet" }
        let seconds = max(0, now.timeIntervalSince1970 - stamp)
        if seconds < 60 { return "Synced just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Synced " + formatter.localizedString(for: Date(timeIntervalSince1970: stamp), relativeTo: now)
    }
}

/// Why nothing is synced with a paired iPhone, as Settings says it.
struct PhoneSyncVersionNotice: Equatable, Identifiable {
    static let testFlight = URL(string: "https://testflight.apple.com/join/W7StHH3n")!

    /// Never a device's own identifier: the paired iPhones are rows of the same section, and two rows
    /// that go by one name are drawn as one.
    var id: String
    var title = "Update Required"
    var detail: String
    /// It is this Mac that has to be updated. Otherwise it is the phone.
    var updatesMac: Bool
    var offersTestFlight = false

    /// This Mac once, however many iPhones are ahead of it, then each phone that is behind.
    static func all(in snapshot: PhoneSyncSnapshot) -> [PhoneSyncVersionNotice] {
        var mac: PhoneSyncVersionNotice?
        var phones: [PhoneSyncVersionNotice] = []
        for device in snapshot.devices {
            switch snapshot.versionProblems[device.deviceId] {
            case .selfTooOld(_, let running, let required):
                let needs = required.map { " It needs Yap \($0) or later here." } ?? ""
                let has = running.map { " This Mac has Yap \($0)." } ?? ""
                mac = mac ?? PhoneSyncVersionNotice(
                    id: "update-mac", detail: "Yap on \(device.deviceName) is newer, so nothing syncs with it.\(needs)\(has)",
                    updatesMac: true)
            case .peerTooOld(let role, let running, let required, _):
                let has = running.map { "has Yap \($0)" } ?? "has an older Yap"
                let isAndroid = role == .android
                let needs = isAndroid ? "Update Yap on it to sync again." : "Update Yap on iPhone to \(required) or later in TestFlight."
                phones.append(PhoneSyncVersionNotice(
                    id: "update-\(device.deviceId)", detail: "\(device.deviceName) \(has), so nothing syncs with it. \(needs)",
                    updatesMac: false, offersTestFlight: !isAndroid))
            case .compatible, nil:
                break
            }
        }
        return [mac].compactMap { $0 } + phones
    }
}

private struct PhoneSyncVersionBanners: View {
    let notices: [PhoneSyncVersionNotice]
    let canUpdate: Bool
    let updateHeadline: String
    let onUpdate: () -> Void

    var body: some View {
        ForEach(notices) { notice in
            LabeledContent {
                action(notice)
            } label: {
                Label(notice.title, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                Text(notice.detail)
                if notice.updatesMac, !canUpdate { Text(updateHeadline).monospacedDigit() }
            }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private func action(_ notice: PhoneSyncVersionNotice) -> some View {
        if notice.updatesMac {
            Button("Update Yap on Mac", action: onUpdate)
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(!canUpdate)
        } else if notice.offersTestFlight {
            Button("Open TestFlight") { NSWorkspace.shared.open(PhoneSyncVersionNotice.testFlight) }
                .buttonStyle(MatteButtonStyle())
        }
    }
}

/// An iPhone that knows the PIN, and the four digits that say nobody is in between.
private struct PhoneSyncApprovalCard: View {
    let request: PhoneSyncPairingRequest
    let onAnswer: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Does \(request.deviceName) show this number?")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("If it shows another one, or you aren’t pairing an iPhone right now, choose Don’t Pair.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(request.matchCode)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(Palette.ink(scheme))
                    .accessibilityLabel("Match code \(request.matchCode.map(String.init).joined(separator: " "))")
                Spacer(minLength: 8)
                Button("Don’t Pair") { onAnswer(false) }
                    .buttonStyle(MatteButtonStyle())
                Button("Pair") { onAnswer(true) }
                    .buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}

/// The code to type on the iPhone, how long it lasts, and where this Mac can be reached.
private struct PhoneSyncPairingCard: View {
    let code: PhoneSyncPairingCode
    let snapshot: PhoneSyncSnapshot
    let onCancel: () -> Void
    let onExpired: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var digits: String {
        code.pin.count == 6 ? "\(code.pin.prefix(3)) \(code.pin.suffix(3))" : code.pin
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enter this code in Yap on your iPhone")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(snapshot.macName.isEmpty ? "This Mac" : snapshot.macName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Cancel", action: onCancel)
                    .buttonStyle(MatteButtonStyle())
            }

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(digits)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(Palette.ink(scheme))
                    .textSelection(.enabled)
                    .accessibilityLabel("Pairing code \(code.pin.map(String.init).joined(separator: " "))")
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = Int(code.expiresAt.timeIntervalSince(context.date).rounded(.up))
                    Label(Self.countdown(remaining), systemImage: "timer")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(remaining <= 30 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .onChange(of: remaining <= 0) { _, expired in
                            if expired { onExpired() }
                        }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                if let port = snapshot.port {
                    PhoneSyncAddressList(addresses: snapshot.addresses, port: port, alignment: .leading)
                    if snapshot.addresses.preferred == nil {
                        Text("This Mac isn’t on a network. Keep your iPhone close, with Wi-Fi and Bluetooth on for both.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Starting…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Text(PhoneSyncSettingsSection.pairingHint(snapshot.addresses))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }

    static func countdown(_ seconds: Int) -> String {
        guard seconds > 0 else { return "Expired" }
        return String(format: "Expires in %d:%02d", seconds / 60, seconds % 60)
    }
}

/// Where an iPhone reaches this Mac: on this Wi-Fi, and over Tailscale when that is connected.
private struct PhoneSyncAddressList: View {
    let addresses: PhoneSyncNetwork.Addresses
    let port: UInt16
    let alignment: HorizontalAlignment

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            if let lan = addresses.lan.first {
                PhoneSyncAddressChip(label: "Wi-Fi", symbol: "wifi", address: "\(lan):\(port)")
            }
            if let tailscale = addresses.tailscale {
                PhoneSyncAddressChip(label: "Tailscale", symbol: "network", address: "\(tailscale):\(port)")
            }
        }
    }
}

/// An address in monospace that copies itself when clicked.
private struct PhoneSyncAddressChip: View {
    let label: String
    let symbol: String
    let address: String
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(address, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 13)
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(address)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(copied ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.tertiary))
                    .frame(width: 12)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Surface.control(scheme, hovering: hovering)))
            .overlay(Capsule().strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Copy \(address)")
        .accessibilityLabel("\(label) address \(address)")
        .accessibilityHint("Copies the address")
    }
}
