import AppKit
import SwiftUI

/// Shortcuts → Foot Pedals & Controllers: what is bound, and choosing one by pressing it.
struct HardwareTriggerSettings: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var triggers = HardwareTriggers.shared
    @State private var keyMonitor: Any?
    @State private var isKeyRefused = false
    @Environment(\.controlActiveState) private var activeState

    private var settings: MacCaptureHardwareConfig { store.config.system.captureHardware }
    private var isWaitingForKey: Bool { keyMonitor != nil }

    var body: some View {
        Section {
            ForEach(settings.triggers) { binding in row(binding) }
            LabeledContent {
                if isWaitingForKey || triggers.learning != nil {
                    HStack(spacing: 8) {
                        Text(prompt).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        Button("Cancel") { cancel() }.buttonStyle(MatteButtonStyle())
                    }
                } else {
                    Menu("Add…") {
                        Button("One that types a key") { waitForKey() }
                        Button("A USB pedal, dial or deck") { learn(.hid) }.disabled(!settings.hidDevices)
                        Button("A MIDI controller") { learn(.midi) }
                    }
                    .fixedSize()
                }
            } label: {
                Text("Foot pedals, clickers & MIDI")
                Text("Hold to talk, start a meeting or bookmark a moment from hardware. For a Stream Deck, add a Hotkey action in its own app, such as F13, and choose “One that types a key”.")
            }
            Toggle(isOn: hidBinding) {
                Text("Listen to USB pedals and dials")
                Text("For those that are not keyboards. Yap opens only the ones you add, beside the apps that use them already.")
            }
            if settings.hidDevices {
                Toggle(isOn: keyboardBinding) {
                    Text("Also tell keyboards and keypads apart")
                    Text("To bind a key on one device only. macOS asks for Input Monitoring for this, and for nothing else here.")
                }
            }
        } header: {
            Text("Foot Pedals & Controllers")
        } footer: {
            Text("What you press is never logged or saved. Hardware can turn Privacy Mute on; you turn it off in Yap.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear { cancel() }
        // Leaving the window must not leave the shortcuts switched off.
        .onChange(of: activeState) { _, state in
            if state != .key, isWaitingForKey { cancel() }
        }
    }

    private var prompt: String {
        if isWaitingForKey { return isKeyRefused ? "Use F1 to F20, or a key with ⌃, ⌥ or ⌘" : "Press the pedal or button" }
        return "Press and let go, or turn the dial"
    }

    private func row(_ binding: TriggerBinding) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Picker("Does", selection: actionBinding(binding.id)) {
                    ForEach(Self.actions(for: binding.control)) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Button { edit { $0.triggers.removeAll { $0.id == binding.id } } } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove")
                .accessibilityLabel("Remove \(Self.name(binding.control))")
            }
        } label: {
            Text(Self.name(binding.control))
            Text(Self.isOff(binding.control, settings) ? "Off: listening to USB pedals and dials is switched off" : binding.device)
        }
    }

    static func isOff(_ control: TriggerControl, _ settings: MacCaptureHardwareConfig) -> Bool {
        if case .hid = control { return !settings.hidDevices }
        return false
    }

    static func name(_ control: TriggerControl) -> String {
        switch control {
        case .key(let spec): return (try? HotkeySpec.parse(spec))?.displayName ?? spec
        case .hid(let hid): return "Control \(hid.usage)"
        case .midi(let midi): return (midi.kind == .note ? "Note" : "Control") + " \(midi.number), channel \(midi.channel + 1)"
        }
    }

    /// Only what turns can scrub.
    static func actions(for control: TriggerControl) -> [TriggerAction] {
        let turns: Bool
        switch control {
        case .key: turns = false
        case .hid: turns = true
        case .midi(let midi): turns = midi.kind == .control
        }
        return TriggerAction.allCases.filter { turns || $0.reading == .press }
    }

    // MARK: Changes

    private func edit(_ change: (inout MacCaptureHardwareConfig) -> Void) {
        store.updateConfig { change(&$0.system.captureHardware) }
    }

    private func actionBinding(_ id: String) -> Binding<TriggerAction> {
        Binding(
            get: { settings.triggers.first { $0.id == id }?.action ?? .mark },
            set: { action in
                edit { hardware in
                    guard let index = hardware.triggers.firstIndex(where: { $0.id == id }) else { return }
                    hardware.triggers[index].action = action
                }
            })
    }

    private var hidBinding: Binding<Bool> {
        Binding(get: { settings.hidDevices }, set: { on in
            edit {
                $0.hidDevices = on
                if !on { $0.hidKeyboards = false }
            }
        })
    }

    private var keyboardBinding: Binding<Bool> {
        Binding(get: { settings.hidKeyboards }, set: { on in
            edit { $0.hidKeyboards = on }
            if on, !HIDTriggerSource.mayReadKeyboards { HIDTriggerSource.askToReadKeyboards() }
        })
    }

    private func add(_ control: TriggerControl, device: String) {
        edit { hardware in
            guard !hardware.triggers.contains(where: { $0.control == control }) else { return }
            hardware.triggers.append(TriggerBinding(control: control, action: .mark, device: device))
        }
    }

    private func learn(_ kind: HardwareTriggers.Kind) {
        triggers.learn(kind) { control, device in add(control, device: device) }
    }

    // MARK: A key

    private func waitForKey() {
        guard keyMonitor == nil else { return }
        isKeyRefused = false
        store.onSuspendHotkey?(true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                cancel()
            } else if let spec = Self.spec(of: event) {
                cancel()
                add(.key(spec: spec), device: "Types a key")
            } else {
                isKeyRefused = true
            }
            return nil
        }
    }

    static func spec(of event: NSEvent) -> String? {
        guard let token = HotkeySpec.keyToken(for: event.keyCode) else { return nil }
        let named: [(NSEvent.ModifierFlags, String)] = [(.control, "ctrl"), (.option, "opt"), (.command, "cmd"), (.shift, "shift")]
        let held = named.filter { event.modifierFlags.contains($0.0) }.map(\.1)
        let spec = (held + [token]).joined(separator: "+")
        return TriggerControl.usableKey(spec) == nil ? nil : spec
    }

    private func cancel() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
            store.onSuspendHotkey?(false)
        }
        if triggers.learning != nil { triggers.endLearning() }
    }
}
