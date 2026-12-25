import FluidAudio
import SwiftUI

struct MakimaSettingsSection: View {
    @ObservedObject var store: AppStore
    @State private var showCommands = false

    private var guidance: String {
        if !store.config.ambientEnabled { return "Turn on Ambient to use voice commands." }
        if !store.state.accessibility { return "Allow Yap in System Settings → Privacy & Security → Accessibility." }
        if !store.state.modelReady { return "Waiting for the local dictation model." }
        if !store.ambientSnapshot.isActivelyListening || !store.ambientSnapshot.activeMutedPeers.isEmpty {
            return "Voice commands are paused until Ambient can listen again."
        }
        return "Focus an empty text field and say “Hey Makima, dictate I’ll arrive in ten minutes.”"
    }

    @AppStorage(YapMakimaPriority.key) private var saved = YapMakimaPriority.standard
    private var priority: YapMakimaPriority { saved.offered(mayUseCloud: YapMakimaAppleEngine.mayUseCloud) }

    var body: some View {
        chats
        Section {
            Toggle(isOn: Binding(get: { store.config.lylaEnabled }, set: { enabled in
                store.updateConfig { $0.lylaEnabled = enabled }
            })) {
                Text("Listen for voice commands")
                Text(store.config.lylaEnabled ? guidance : "Say a custom phrase directly, or use “Hey Makima” to dictate or read aloud. Requires Ambient recording and Accessibility.")
            }
            if !store.config.ambientEnabled {
                LabeledContent {
                    HStack(spacing: 6) {
                        Button("Open Ambient…") { store.focusSettingsAnchor = MacSettingsSection.ambient.rawValue }
                            .buttonStyle(MatteButtonStyle())
                        Button("Turn On") { store.updateConfig { $0.ambientEnabled = true } }
                            .buttonStyle(MatteButtonStyle(prominent: true))
                    }
                } label: {
                    Text("Requires Ambient")
                    Text("MAKIMA hears you through Always-On Ambient Recording, which is off.")
                }
            }
            LabeledContent {
                Button("Manage Commands…") { showCommands = true }
                    .sheet(isPresented: $showCommands) { MakimaCommandSheet(store: store) }
            } label: {
                Text("Custom commands")
                let pending = store.makimaCommands.pendingHooks.count
                Text(pending > 0 ? "\(pending) awaiting approval" : "Say a whole phrase like “open Calendar”. No wake words needed.")
            }
            if store.config.lylaEnabled {
                if #available(macOS 15, *) {
                    MakimaReadingRow(screenContext: store.config.screenContext,
                                   caramel: store.config.ttsEngine == TTSEngineID.caramel.rawValue) {
                        store.focusSettingsAnchor = "tts"
                    }
                    if !store.config.screenContext {
                        Text("To read the focused window, enable “Use what’s on screen” in Dictation.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Reading aloud requires macOS 15 or later.").foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(get: { store.config.lylaAllowSend }, set: { enabled in
                    store.updateConfig { $0.lylaAllowSend = enabled }
                })) {
                    Text("Allow voice-confirmed sending")
                    Text("In supported apps, say “Hey Makima, send message” within 30 seconds of dictating. Check the recipient, then say “Hey Makima, confirm send” within 8 seconds. “Hey Makima, cancel” leaves the draft in place.")
                }
                Toggle(isOn: Binding(get: { store.config.lylaComputerControlEnabled }, set: { enabled in
                    store.updateConfig { $0.lylaComputerControlEnabled = enabled }
                })) {
                    Text("Computer Control (Beta)")
                    Text("Zero-LLM local actions: scroll, undo/copy/paste, window tiling, Shortcuts, Raycast deeplinks, and AX button clicks. Blocks password fields and gates risky actions. Press Esc Esc or say “stop” anytime.")
                }
                if store.config.lylaComputerControlEnabled {
                    Picker("Delegation mode", selection: Binding(get: { store.config.lylaComputerControlMode }, set: { mode in
                        store.updateConfig { $0.lylaComputerControlMode = mode }
                    })) {
                        ForEach([MakimaControlMode.assist, .review, .background, .drive, .guide, .dryRun]) { mode in
                            Text("\(mode.displayName) — \(mode.shortDescription)").tag(mode)
                        }
                    }
                }
            }
        } header: {
            Text("MAKIMA assistant · Beta")
        } footer: {
            Text("Commands run on this Mac. Ambient can save commands and drafts with the recording. Other voices or recordings can trigger MAKIMA.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Who writes her answers in Chats.
    private var chats: some View {
        Section {
            MakimaPriorityPicker()
            ForEach(priority.order, id: \.self) { one in
                let (name, obstacle) = Self.standing(one)
                LabeledContent(name) { Text(obstacle ?? "Ready").foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
            }
        } header: {
            Text("Makima in Chats")
        } footer: {
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func standing(_ one: YapMakimaBackend) -> (String, String?) {
        switch one {
        case .mac: return ("Yap’s Model", MakimaChatWriters.hasOwnModel ? nil : "Not downloaded. Get it in Models.")
        case .cloud: return (YapMakimaPlace.cloudName, YapMakimaAppleEngine.obstacle(.cloud))
        case .device: return ("Apple Intelligence", YapMakimaAppleEngine.obstacle(.device))
        }
    }

    private var note: String {
        "Makima asks the first one, and the next when it can’t answer. Under each answer it says who wrote it."
            + (priority.usesCloud
                ? " Private Cloud Compute is Apple’s own servers: they get your question, what was said just before, and the lines that fit. Apple says it keeps none of it."
                : " Nothing you ask leaves this Mac.")
    }
}

@available(macOS 15, *)
private struct MakimaReadingRow: View {
    let screenContext: Bool
    let caramel: Bool
    let chooseVoice: () -> Void
    @ObservedObject private var installer = CaramelInstaller.shared
    private var usesCaramel: Bool { caramel && installer.ready }
    @State private var downloading = false
    @State private var ready: Bool?
    @State private var failed = false

    var body: some View {
        LabeledContent {
            Button("Choose voice…", action: chooseVoice)
            if downloading {
                ProgressView().controlSize(.small)
            } else if !usesCaramel && ready == false {
                Button(failed ? "Retry download" : "Download voice (193 MB)") {
                    downloading = true
                    Task {
                        do {
                            _ = try await PocketTtsSmallDownloader.ensurePack(.phonon31m)
                            ready = true
                            ModelStorageManager.shared.refresh()
                        } catch { failed = true }
                        downloading = false
                    }
                }
            }
        } label: {
            Text(usesCaramel ? "Read aloud with Caramel-2" : "Read aloud with Phonon")
            if caramel && !usesCaramel {
                Text("Finish installing Caramel-2 in Read Aloud Voice. MAKIMA can use an installed Phonon voice in the meantime.")
            } else if ready == false && !usesCaramel {
                Text("Install Phonon or choose Caramel-2 for narration commands.")
            } else {
                Text(screenContext
                     ? "Use a custom phrase or say “Hey Makima, what’s going on?” to hear the focused window. Say “Hey Makima, stop” to interrupt."
                     : "Use a custom phrase to read saved text aloud. Say “Hey Makima, stop” to interrupt.")
            }
        }
        .task {
            ready = await Task.detached(priority: .utility) {
                ModelStorageInspector.isComponentInstalled(.phononTTS, roots: .live, llmChoice: .auto)
            }.value
        }
    }
}
