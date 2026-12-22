import SwiftUI
import YapCore

/// The one light on every deck, as `YapHardwareStatusLEDEngine` decides it: which colour,
/// whether it breathes, and what VoiceOver says. A deck only says what is going on. With
/// Reduce Motion it holds still, and under Privacy Lock it says nothing of a paired Mac.
struct YapDeckStatusLight: View {
    let deck: YapDeck
    var isRecording = false
    var isListening = false
    /// Paused, or the microphone is in use elsewhere: nothing is being heard.
    var isHeld = false
    var isOnMac = false
    var size: CGFloat = 5

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func indicator(gate: YapPY2Gate, reducesMotion: Bool) -> YapHardwareLEDIndicator {
        YapHardwareStatusLEDEngine.indicator(YapHardwareLEDInput(
            isRecording: isRecording, isAmbientListening: isListening, isMicrophoneMuted: isHeld,
            gate: gate, isPairedMacActive: isOnMac,
            thermal: YapHardwareLEDInput.Thermal(rawValue: ProcessInfo.processInfo.thermalState.rawValue) ?? .nominal,
            reducesMotion: reducesMotion
        ))
    }

    var body: some View {
        let light = indicator(gate: model.pureYapGate, reducesMotion: reduceMotion)
        Group {
            if case .breathing = light.pattern {
                // Ten steps a second is smooth over two seconds and more, and costs little.
                TimelineView(.animation(minimumInterval: 0.1)) { context in
                    lamp(light, level: light.level(at: context.date.timeIntervalSinceReferenceDate))
                }
            } else {
                lamp(light, level: light.level(at: 0))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(light.accessibilityLabel)
        .accessibilityIdentifier("deck_status_light")
    }

    private func lamp(_ light: YapHardwareLEDIndicator, level: Double) -> some View {
        YapDeckLED(deck: deck, color: light.color?.swiftUI ?? YapDeckInk.orange, on: light.color != nil, size: size)
            .opacity(light.color == nil ? 1 : level)
    }
}

extension YapHardwareLEDColor {
    var swiftUI: Color {
        Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
    }
}

extension YapAppModel {
    /// The locks, as the Pure Yap engines ask for them. An iPhone has no vault and no Privacy
    /// Mute of its own.
    var pureYapGate: YapPY2Gate {
        YapPY2Gate(privacyLockEnabled: settings.privacyLockEnabled, vaultLocked: false, privacyMuted: false)
    }
}
