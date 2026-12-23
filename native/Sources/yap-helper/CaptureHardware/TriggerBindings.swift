import CoreGraphics
import Foundation

/// What a pedal, a clicker or a controller can do.
enum TriggerAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case pushToTalk, meeting, mark, privacyMute, catchUp, back, forward, jog, scrub

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pushToTalk: return "Hold to talk"
        case .meeting: return "Start or stop a meeting"
        case .mark: return "Bookmark this moment"
        case .privacyMute: return "Turn Privacy Mute on"
        case .catchUp: return "Quick Catch-Up"
        case .back: return "Playback back 5 s"
        case .forward: return "Playback forward 5 s"
        case .jog: return "Scrub playback with an endless dial"
        case .scrub: return "Scrub playback with a knob"
        }
    }

    var reading: TriggerReading {
        switch self {
        case .jog: return .steps
        case .scrub: return .position
        default: return .press
        }
    }
}

/// What the numbers a control sends mean.
enum TriggerReading: Equatable, Sendable {
    case press
    /// How far it was turned.
    case steps
    /// Where it stands now.
    case position
}

/// One control of one kind of device.
enum TriggerControl: Codable, Hashable, Sendable {
    /// A key it types, written as Yap's shortcuts are.
    case key(spec: String)
    case hid(HIDControl)
    case midi(MIDIControl)

    struct HIDControl: Codable, Hashable, Sendable {
        var vendor: Int
        var product: Int
        var page: Int
        var usage: Int
    }

    struct MIDIControl: Codable, Hashable, Sendable {
        enum Kind: String, Codable, Sendable { case note, control }

        /// CoreMIDI's own number for the port it is on.
        var port: Int32
        var kind: Kind
        var channel: Int
        var number: Int
    }

    /// A key that types something is no trigger: it would be gone from every keyboard.
    static func usableKey(_ text: String) -> HotkeySpec? {
        guard let spec = try? HotkeySpec.parse(text), let code = spec.keyCode, spec.tapCount == 1 else { return nil }
        if spec.requiredModifiers & ~(CGEventFlags.maskShift.rawValue | HotkeySpec.fn) != 0 { return spec }
        let functionKeys = (1...20).compactMap { (try? HotkeySpec.parse("f\($0)"))?.keyCode }
        return functionKeys.contains(code) ? spec : nil
    }
}

struct TriggerBinding: Codable, Equatable, Identifiable, Sendable {
    var id = UUID().uuidString
    var control: TriggerControl
    var action: TriggerAction
    /// What the device calls itself, to show in Settings.
    var device = ""
}

/// Pack 2, Capture Hardware, under `system.captureHardware` in config.json.
struct MacCaptureHardwareConfig: Codable, Equatable, Sendable {
    var triggers: [TriggerBinding] = []
    /// Reads pedals, dials and decks that are not keyboards. Off until it is asked for.
    var hidDevices = false
    /// Also reads one that is a keyboard to macOS, by itself: needs Input Monitoring.
    var hidKeyboards = false
    /// While an app is on a call, record that call and nothing else the Mac plays.
    var recordsCallsAlone = true
    /// Bundle identifiers of apps that are silent, and not recorded, while a meeting is. What is in
    /// `ambientExcludedApps` is never tapped, for this either.
    var mutedWhileRecording: [String] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // One that is damaged, or from a later Yap, costs none of the others.
        triggers = c.tolerant(.triggers, default: [Tolerant]()).compactMap(\.binding)
        hidDevices = c.tolerant(.hidDevices, default: hidDevices)
        hidKeyboards = c.tolerant(.hidKeyboards, default: hidKeyboards)
        recordsCallsAlone = c.tolerant(.recordsCallsAlone, default: recordsCallsAlone)
        mutedWhileRecording = c.tolerant(.mutedWhileRecording, default: mutedWhileRecording)
    }

    private struct Tolerant: Decodable {
        let binding: TriggerBinding?
        init(from decoder: Decoder) throws { binding = try? TriggerBinding(from: decoder) }
    }
}
