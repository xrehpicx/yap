import Foundation

// The one small light on the Recorder Deck, the Notch and the hardware decks: which state it
// shows, in which colour, and how it breathes. It never makes a sound or a vibration.
//
// `native/Sources/yap-helper/PureYapPY2/HardwareStatusLEDEngine.swift` is the Mac's copy, which
// does not link YapCore. The tests of both packages hold the same table. A change to one
// belongs in the other.

/// What the light can say, the most important first.
public enum YapHardwareLEDState: String, CaseIterable, Sendable {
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

public struct YapHardwareLEDColor: Equatable, Hashable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    init(_ rgb: UInt32) {
        red = UInt8(rgb >> 16 & 0xFF)
        green = UInt8(rgb >> 8 & 0xFF)
        blue = UInt8(rgb & 0xFF)
    }
}

public enum YapHardwareLEDPattern: Equatable, Hashable, Sendable {
    case off
    case solid
    /// Between `YapHardwareLEDIndicator.dimmestLevel` and full, once every so many seconds.
    case breathing(periodSeconds: Double)
}

/// What to draw.
public struct YapHardwareLEDIndicator: Equatable, Sendable {
    /// A breath never goes darker than this, so that a glance always finds the light on.
    public static let dimmestLevel = 0.45

    public let state: YapHardwareLEDState
    /// `nil` when the light is off.
    public let color: YapHardwareLEDColor?
    public let pattern: YapHardwareLEDPattern
    /// An SF Symbol, different for every state: colour alone does not tell everyone apart.
    public let symbolName: String
    /// Everything that is going on, not only what the light shows.
    public let accessibilityLabel: String

    /// How bright the light is `seconds` after it started, from 0 to 1. The same time always
    /// gives the same answer.
    public func level(at seconds: Double) -> Double {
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
public struct YapHardwareLEDInput: Equatable, Sendable {
    /// As `ProcessInfo.ThermalState` counts them.
    public enum Thermal: Int, CaseIterable, Sendable {
        case nominal, fair, serious, critical
    }

    public var isRecording: Bool
    public var isAmbientListening: Bool
    /// `nil` when it is not known. The light then shows the microphone as live.
    public var isMicrophoneMuted: Bool?
    public var gate: YapPY2Gate
    public var isPairedMacActive: Bool
    public var isSyncing: Bool
    public var thermal: Thermal
    /// 0 to 100. `nil` when there is no battery, or it is not known.
    public var batteryPercent: Int?
    public var isCharging: Bool
    /// Reduce Motion is on.
    public var reducesMotion: Bool

    public init(
        isRecording: Bool = false, isAmbientListening: Bool = false, isMicrophoneMuted: Bool? = false, gate: YapPY2Gate,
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

public enum YapHardwareStatusLEDEngine {
    public static let lowBatteryPercent = 20

    /// Everything that is going on, the most important first. Never empty.
    ///
    /// A live microphone comes before all else, the locks included: a light that hid it would
    /// be a lie. During Privacy Mute the light says so in as many words. While anything is
    /// locked, muted or unknown, neither syncing nor the paired Mac is shown.
    public static func activeStates(_ input: YapHardwareLEDInput) -> [YapHardwareLEDState] {
        let isClosed = !input.gate.isOpen
        let isPrivacyMuted = input.gate.privacyMuted == true
        let isLocked = input.gate.privacyLockEnabled != false || input.gate.vaultLocked != false || input.gate.privacyMuted == nil
        let isLive = input.isMicrophoneMuted != true
        let isLow = input.batteryPercent.map { (0...lowBatteryPercent).contains($0) } ?? false
        let active = YapHardwareLEDState.allCases.filter { state in
            switch state {
            case .liveDuringPrivacyMute: return isPrivacyMuted && isLive && (input.isRecording || input.isAmbientListening)
            case .recording: return input.isRecording && isLive
            case .ambientListening: return input.isAmbientListening && isLive
            case .microphoneMuted: return !isLive
            case .privacyMuted: return isPrivacyMuted
            case .overheating: return input.thermal.rawValue >= YapHardwareLEDInput.Thermal.serious.rawValue
            case .lowBattery: return isLow && !input.isCharging
            case .locked: return isLocked
            case .syncing: return input.isSyncing && !isClosed
            case .pairedMacActive: return input.isPairedMacActive && !isClosed
            case .idle: return false
            }
        }
        return active.isEmpty ? [.idle] : active
    }

    public static func indicator(_ input: YapHardwareLEDInput) -> YapHardwareLEDIndicator {
        let states = activeStates(input)
        let look = look(of: states[0])
        // Reduce Motion: the same colour and symbol, holding still.
        var pattern = look.pattern
        if input.reducesMotion, case .breathing = pattern { pattern = .solid }
        return YapHardwareLEDIndicator(
            state: states[0],
            color: look.rgb.map { YapHardwareLEDColor($0) },
            pattern: pattern,
            symbolName: look.symbol,
            accessibilityLabel: states.map { Self.look(of: $0).label }.joined(separator: ". ")
        )
    }

    private struct Look {
        var rgb: UInt32?
        var pattern: YapHardwareLEDPattern
        var symbol: String
        var label: String
    }

    // No breath is shorter than two seconds: calm, and far from anything that flickers.
    private static func look(of state: YapHardwareLEDState) -> Look {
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
