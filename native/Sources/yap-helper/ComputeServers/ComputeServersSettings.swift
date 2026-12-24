import SwiftUI

/// Settings ▸ iPhone & Nearby ▸ Compute Servers.
struct ComputeServersSettingsSection: View {
    @ObservedObject var model = ComputeServers.shared
    @State private var isAdding = false
    @State private var removing: ComputeServer?

    var body: some View {
        Section {
            ForEach(model.servers) { server in
                LabeledContent {
                    HStack(spacing: 8) {
                        Toggle("Use \(server.name)", isOn: Binding(
                            get: { server.isEnabled }, set: { model.setEnabled($0, server.id) }))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        Button("Unpair") { removing = server }.buttonStyle(MatteButtonStyle())
                    }
                } label: {
                    Label(server.name, systemImage: "server.rack")
                    Text(Self.detail(model.statuses[server.id]))
                }
            }
            if isAdding {
                ComputeServerPairingForm(model: model) { isAdding = false }
            } else {
                LabeledContent {
                    Button(model.servers.isEmpty ? "Add…" : "Add Another…") { isAdding = true }
                        .buttonStyle(MatteButtonStyle(prominent: model.servers.isEmpty))
                } label: {
                    Text("Add a Linux server")
                    Text("Run “yap server pair” on it, and type the address and code it shows.")
                }
            }
        } header: {
            Text("Compute Servers")
        } footer: {
            Text("Your own Linux machine can write the titles and briefs of your meetings with a larger model. It gets the transcript to do that and keeps nothing. Dictation, Ambient, history, and photos are never sent to it.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { await model.check() }
        .alert(
            "Unpair Server?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { server in
            Button("Cancel", role: .cancel) {}
            Button("Unpair", role: .destructive) { model.remove(server.id) }
        } message: { server in
            Text("\(server.name) keeps nothing of yours. Pair it again with a new code.")
        }
    }

    static func detail(_ status: Result<ComputeServerStatus, ComputeServerFailure>?) -> String {
        switch status {
        case nil: return "Checking…"
        case .failure(let failure): return failure == .unreachable ? "Out of reach" : failure.message
        case .success(let status):
            guard status.llmModel != nil else { return "Has no language model, so this Mac doesn’t use it" }
            guard status.llmRunning == true else { return "Its language model isn’t answering" }
            return [status.macModel, status.llmModel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
}

private struct ComputeServerPairingForm: View {
    let model: ComputeServers
    let onDone: () -> Void

    @State private var address = ""
    @State private var code = ""
    @State private var problem: String?
    @State private var question: Question?
    @State private var saidSame = false
    @State private var pairing: Task<Void, Never>?

    /// The number to compare, and whoever waits for the answer. Answered once.
    private final class Question: @unchecked Sendable {
        let matchCode: String
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ matchCode: String, _ continuation: CheckedContinuation<Bool, Never>) {
            self.matchCode = matchCode
            self.continuation = continuation
        }
        func answer(_ same: Bool) {
            let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: same)
        }
    }

    var body: some View {
        Group {
            if let question {
                LabeledContent {
                    Button("Different") { question.answer(false) }.buttonStyle(MatteButtonStyle())
                    Button("Same Number") {
                        question.answer(true)
                        saidSame = true
                        self.question = nil
                    }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                } label: {
                    Text(question.matchCode).font(.system(size: 28, weight: .semibold, design: .monospaced))
                    Text("Does the server’s terminal show this number? Then type y there too.")
                }
            } else {
                TextField("Address", text: $address, prompt: Text("192.168.1.20"))
                TextField("Code", text: $code, prompt: Text("Six digits"))
                LabeledContent {
                    Button("Cancel") { stop() }.buttonStyle(MatteButtonStyle())
                    Button("Pair", action: pair).buttonStyle(MatteButtonStyle(prominent: true)).disabled(pairing != nil || digits.count != 6)
                } label: {
                    if pairing != nil {
                        Text(saidSame ? "Now type y on the server." : "Pairing…").foregroundStyle(.secondary)
                    } else if let problem {
                        Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onDisappear {
            pairing?.cancel()
            question?.answer(false)
        }
    }

    private var digits: String { String(code.filter { $0.isASCII && $0.isNumber }) }

    private func stop() {
        pairing?.cancel()
        onDone()
    }

    private func pair() {
        guard let target = ComputeServerAddress(address) else {
            problem = ComputeServerFailure.invalidAddress.message
            return
        }
        problem = nil
        saidSame = false
        let code = digits
        pairing = Task { @MainActor in
            do {
                try await model.pair(target, code: code) { match in
                    await withCheckedContinuation { continuation in
                        let asked = Question(match, continuation)
                        Task { @MainActor in question = asked }
                    }
                }
                onDone()
            } catch {
                problem = (error as? ComputeServerFailure ?? .unreachable).message
            }
            question?.answer(false)
            question = nil
            pairing = nil
        }
    }
}

/// Settings ▸ General ▸ Privacy Lock: what it is on a Mac, what it holds back, and the one thing that
/// can be let through.
struct PrivacyLockSettingsSection: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text("When it’s on")
                Text("While Ambient is on Privacy Mute, the Ambient Vault is on, or this Mac is locked.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("What it holds back")
                Text("Apple Intelligence, your Personal Voice, and anything a Linux server would be sent.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle(isOn: Binding(
                get: { store.config.computeServersWhileLocked },
                set: { on in store.updateConfig { $0.computeServersWhileLocked = on } }
            )) {
                Text("Allow Linux servers while locked")
                Text("For the titles and briefs of meetings. Off, this Mac writes them itself. If Yap can’t read its settings, this is off.")
            }
        } header: {
            Text("Privacy Lock")
        }
    }
}
