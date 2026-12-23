import SwiftUI

/// The switch for Read Aloud in the user's Personal Voice, and the button that asks macOS for it.
/// Nothing else in Yap asks.
struct PersonalVoiceSettings: View {
    @Binding var isOn: Bool
    /// Nil until it matters: macOS is not asked while the switch is off.
    @State private var authorization: PersonalVoiceAuthorization?

    var body: some View {
        Toggle(isOn: $isOn) {
            Text("Read Aloud in my Personal Voice")
            Text("Reads what you ask for by hand in the voice you made in System Settings → Accessibility. It is only ever played on this Mac, never saved, and stays silent during calls and while Privacy Lock, the Ambient Vault or the screen lock is on.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            look()
        }
        .onChange(of: isOn, initial: true) { look() }
        if isOn, let authorization, authorization != .authorized {
            LabeledContent {
                if authorization == .notDetermined {
                    Button("Allow…") { SystemPersonalVoice.askForPermission { self.authorization = $0 } }
                        .buttonStyle(MatteButtonStyle())
                }
            } label: {
                Text("Personal Voice access")
                Text(Self.note(authorization))
            }
        }
    }

    private func look() {
        if isOn { authorization = SystemPersonalVoice().authorization }
    }

    private static func note(_ authorization: PersonalVoiceAuthorization) -> String {
        switch authorization {
        case .notDetermined: return "macOS asks once whether Yap may use your voice."
        case .denied: return "Not allowed. Turn on “Allow apps to request to use” in System Settings → Accessibility → Personal Voice, and allow Yap."
        case .unsupported: return "This Mac does not support Personal Voice."
        case .authorized: return ""
        }
    }
}
