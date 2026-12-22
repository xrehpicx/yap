import SwiftUI

// The one light on every deck, as `HardwareStatusLEDEngine` decides it: which colour, whether it
// breathes, and what VoiceOver says. The decks only say what is going on.

extension AmbientDeckContent {
    var ledInput: HardwareLEDInput {
        HardwareLEDInput(
            isRecording: status == .meeting || isRecordingMeeting, isAmbientListening: isLive,
            // Asleep or folded shut, nothing is heard, which is what the light has to say.
            isMicrophoneMuted: status == .paused,
            // The Mac has no Privacy Lock of its own: the vault is what withholds here.
            gate: HardwareLEDGate(privacyLockEnabled: false, vaultLocked: vaultLocked, privacyMuted: status == .muted))
    }
}

extension MeetingDeckContent {
    /// A paused meeting takes nothing in, so its light holds the way a muted one does.
    var ledInput: HardwareLEDInput { HardwareLEDInput(isRecording: true, isMicrophoneMuted: isPaused || isMicMuted, gate: .open) }
}

extension HardwareLEDColor {
    var swiftUI: Color { Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255) }
}

struct DeckStatusLight: View {
    let deck: DeckTheme
    var input: HardwareLEDInput
    var size: CGFloat = 5
    /// A fixed clock for an off-screen render, which then draws the light at its brightest.
    var previewNow: Date?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func indicator(_ input: HardwareLEDInput, reducesMotion: Bool) -> HardwareLEDIndicator {
        var input = input
        input.thermal = HardwareLEDInput.Thermal(rawValue: ProcessInfo.processInfo.thermalState.rawValue) ?? .nominal
        input.reducesMotion = reducesMotion
        return HardwareStatusLEDEngine.indicator(input)
    }

    var body: some View {
        let light = Self.indicator(input, reducesMotion: reduceMotion || previewNow != nil)
        Group {
            if case .breathing = light.pattern {
                TabVisibilityReader { active, onScreen in
                    // Ten steps a second is smooth over two seconds and more, and costs little.
                    TimelineView(.animation(minimumInterval: 0.1, paused: !(active && onScreen))) { context in
                        lamp(light, level: light.level(at: context.date.timeIntervalSinceReferenceDate))
                    }
                }
                .frame(width: size, height: size)
            } else {
                lamp(light, level: light.level(at: 0))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(light.accessibilityLabel)
    }

    private func lamp(_ light: HardwareLEDIndicator, level: Double) -> some View {
        DeckLED(deck: deck, color: light.color?.swiftUI ?? DeckLamp.orange, on: light.color != nil, size: size)
            .opacity(light.color == nil ? 1 : level)
    }
}
