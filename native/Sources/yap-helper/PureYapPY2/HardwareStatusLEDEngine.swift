import Foundation

// The one small light on the Recorder Deck, the Notch and the hardware decks: which state it
// shows, in which colour, and how it breathes. It never makes a sound.
//
// This is the Mac's copy of `YapHardwareStatusLEDEngine.swift` in YapCore, which yap-helper
// does not link. The tests of both packages hold the same table. A change to one belongs in
// the other.

/// Privacy Lock, the Vault and Privacy Mute, as far as they are known right now. `nil` is "not
/// known", and is treated as on.
struct HardwareLEDGate: Equatable, Sendable {
    var privacyLockEnabled: Bool?
    var vaultLocked: Bool?
    var privacyMuted: Bool?

    /// All three are known to be off.
    var isOpen: Bool { privacyLockEnabled == false && vaultLocked == false && privacyMuted == false }

    static let open = HardwareLEDGate(privacyLockEnabled: false, vaultLocked: false, privacyMuted: false)
    static let unknown = HardwareLEDGate(privacyLockEnabled: nil, vaultLocked: nil, privacyMuted: nil)
}

/// What the light can say, the most important first.
enum HardwareLEDState: String, CaseIterable, Sendable {
    /// The microphone is live although Privacy Mute is on.
    case liveDuringPrivacyMute
    case recording
    case ambientListening
    case microphoneMuted
    /// Privacy Mute is known to be on.
    case privacyMuted
    case overheating
    case lowBattery
    /// Privacy Lock or the Vault is on, or it is not known whether they or Privacy Mute are.
    case locked
    case syncing
    case pairedMacActive
    case idle
}

struct HardwareLEDColor: Equatable, Hashable, Sendable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    init(_ rgb: UInt32) {
        red = UInt8(rgb >> 16 & 0xFF)
        green = UInt8(rgb >> 8 & 0xFF)
        blue = UInt8(rgb & 0xFF)
    }
}

enum HardwareLEDPattern: Equatable, Hashable, Sendable {
    case off
    case solid
    /// Between `HardwareLEDIndicator.dimmestLevel` and full, once every so many seconds.
    case breathing(periodSeconds: Double)
}

/// What to draw.
struct HardwareLEDIndicator: Equatable, Sendable {
    /// A breath never goes darker than this, so that a glance always finds the light on.
    static let dimmestLevel = 0.45

    let state: HardwareLEDState
    /// `nil` when the light is off.
    let color: HardwareLEDColor?
    let pattern: HardwareLEDPattern
    /// An SF Symbol, different for every state: colour alone does not tell everyone apart.
    let symbolName: String
    /// Everything that is going on, not only what the light shows.
    let accessibilityLabel: String

    /// How bright the light is `seconds` after it started, from 0 to 1. The same time always
    /// gives the same answer.
    func level(at seconds: Double) -> Double {
        switch pattern {
        case .off: return 0
        case .solid: return 1
        case .breathing(let period):
            guard seconds.isFinite, period > 0 else { return 1 }
            let phase = seconds.truncatingRemainder(dividingBy: period) / period
            return Self.dimmestLevel + (1 - Self.dimmestLevel) * (1 + cos(2 * .pi * phase)) / 2
        }
    }
}

/// Everything the light depends on, at one moment.
struct HardwareLEDInput: Equatable, Sendable {
    /// As `ProcessInfo.ThermalState` counts them.
    enum Thermal: Int, CaseIterable, Sendable {
        case nominal, fair, serious, critical
    }

    var isRecording: Bool
    var isAmbientListening: Bool
    /// `nil` when it is not known. The light then shows the microphone as live.
    var isMicrophoneMuted: Bool?
    var gate: HardwareLEDGate
    var isPairedMacActive: Bool
    var isSyncing: Bool
    var thermal: Thermal
    /// 0 to 100. `nil` when there is no battery, or it is not known.
    var batteryPercent: Int?
    var isCharging: Bool
    /// Reduce Motion is on.
    var reducesMotion: Bool

    init(
        isRecording: Bool = false, isAmbientListening: Bool = false, isMicrophoneMuted: Bool? = false, gate: HardwareLEDGate,
        isPairedMacActive: Bool = false, isSyncing: Bool = false, thermal: Thermal = .nominal, batteryPercent: Int? = nil,
        isCharging: Bool = false, reducesMotion: Bool = false
    ) {
        self.isRecording = isRecording
        self.isAmbientListening = isAmbientListening
        self.isMicrophoneMuted = isMicrophoneMuted
        self.gate = gate
        self.isPairedMacActive = isPairedMacActive
        self.isSyncing = isSyncing
        self.thermal = thermal
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.reducesMotion = reducesMotion
    }
}

enum HardwareStatusLEDEngine {
    static let lowBatteryPercent = 20

    /// Everything that is going on, the most important first. Never empty.
    ///
    /// A live microphone comes before all else, the locks included: a light that hid it would
    /// be a lie. During Privacy Mute the light says so in as many words. While anything is
    /// locked, muted or unknown, neither syncing nor the paired Mac is shown.
    static func activeStates(_ input: HardwareLEDInput) -> [HardwareLEDState] {
        let isClosed = !input.gate.isOpen
        let isPrivacyMuted = input.gate.privacyMuted == true
        let isLocked = input.gate.privacyLockEnabled != false || input.gate.vaultLocked != false || input.gate.privacyMuted == nil
        let isLive = input.isMicrophoneMuted != true
        let isLow = input.batteryPercent.map { (0...lowBatteryPercent).contains($0) } ?? false
        let active = HardwareLEDState.allCases.filter { state in
            switch state {
            case .liveDuringPrivacyMute: return isPrivacyMuted && isLive && (input.isRecording || input.isAmbientListening)
            case .recording: return input.isRecording && isLive
            case .ambientListening: return input.isAmbientListening && isLive
            case .microphoneMuted: return !isLive
            case .privacyMuted: return isPrivacyMuted
            case .overheating: return input.thermal.rawValue >= HardwareLEDInput.Thermal.serious.rawValue
            case .lowBattery: return isLow && !input.isCharging
            case .locked: return isLocked
            case .syncing: return input.isSyncing && !isClosed
            case .pairedMacActive: return input.isPairedMacActive && !isClosed
            case .idle: return false
            }
        }
        return active.isEmpty ? [.idle] : active
    }

    static func indicator(_ input: HardwareLEDInput) -> HardwareLEDIndicator {
        let states = activeStates(input)
        let look = look(of: states[0])
        // Reduce Motion: the same colour and symbol, holding still.
        var pattern = look.pattern
        if input.reducesMotion, case .breathing = pattern { pattern = .solid }
        return HardwareLEDIndicator(
            state: states[0],
            color: look.rgb.map { HardwareLEDColor($0) },
            pattern: pattern,
            symbolName: look.symbol,
            accessibilityLabel: states.map { Self.look(of: $0).label }.joined(separator: ". ")
        )
    }

    private struct Look {
        var rgb: UInt32?
        var pattern: HardwareLEDPattern
        var symbol: String
        var label: String
    }

    // No breath is shorter than two seconds: calm, and far from anything that flickers.
    private static func look(of state: HardwareLEDState) -> Look {
        switch state {
        case .liveDuringPrivacyMute:
            return Look(
                rgb: 0xE93D82, pattern: .breathing(periodSeconds: 2.4), symbol: "exclamationmark.triangle.fill",
                label: "Microphone is on during Privacy Mute"
            )
        case .recording:
            return Look(rgb: 0xE5484D, pattern: .breathing(periodSeconds: 2.4), symbol: "record.circle.fill", label: "Recording")
        case .ambientListening:
            return Look(rgb: 0x3EB4A0, pattern: .breathing(periodSeconds: 4), symbol: "ear.fill", label: "Ambient listening is on")
        case .microphoneMuted:
            return Look(rgb: 0xF5A623, pattern: .solid, symbol: "mic.slash.fill", label: "Microphone muted")
        case .privacyMuted:
            return Look(rgb: 0xD97706, pattern: .solid, symbol: "hand.raised.fill", label: "Privacy Mute is on")
        case .overheating:
            return Look(rgb: 0xF76B15, pattern: .breathing(periodSeconds: 3), symbol: "thermometer.high", label: "Device is too warm")
        case .lowBattery:
            return Look(rgb: 0xF0D650, pattern: .breathing(periodSeconds: 3.6), symbol: "battery.25percent", label: "Battery is low")
        case .locked:
            return Look(rgb: 0xC2410C, pattern: .solid, symbol: "lock.fill", label: "Locked for privacy")
        case .syncing:
            return Look(rgb: 0x3E8BF5, pattern: .breathing(periodSeconds: 2), symbol: "arrow.triangle.2.circlepath", label: "Syncing")
        case .pairedMacActive:
            return Look(rgb: 0xDCE6F2, pattern: .solid, symbol: "desktopcomputer", label: "Paired Mac is active")
        case .idle:
            return Look(rgb: nil, pattern: .off, symbol: "circle", label: "Idle")
        }
    }
}
