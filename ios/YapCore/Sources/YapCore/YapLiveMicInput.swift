import Foundation

/// A microphone that a recording can listen through, as the live mic picker lists it.
public struct YapLiveMicInput: Equatable, Identifiable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case builtIn, bluetooth, wired, car, other

        /// - Parameter portType: the raw value of an `AVAudioSession.Port`.
        public init(portType: String) {
            switch portType {
            case "MicrophoneBuiltIn": self = .builtIn
            case "BluetoothHFP", "BluetoothLE", "BluetoothA2DPOutput": self = .bluetooth
            case "MicrophoneWired", "USBAudio", "LineIn": self = .wired
            case "CarAudio": self = .car
            default: self = .other
            }
        }

        /// What it is, under its name.
        public var label: String {
            switch self {
            case .builtIn: return "Built-in microphone"
            case .bluetooth: return "Bluetooth"
            case .wired: return "Wired"
            case .car: return "Car"
            case .other: return "External"
            }
        }
    }

    /// The port's own identifier. Never logged, as its name is not.
    public let id: String
    public let name: String
    public let kind: Kind

    public init(id: String, name: String, portType: String) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        kind = Kind(portType: portType)
    }

    public var symbolName: String {
        switch kind {
        case .builtIn: return "iphone"
        case .bluetooth:
            let name = name.lowercased()
            if name.contains("airpods max") { return "airpodsmax" }
            if name.contains("airpods pro") { return "airpodspro" }
            return name.contains("airpods") ? "airpods" : "headphones"
        case .wired: return "cable.connector"
        case .car: return "car"
        case .other: return "mic"
        }
    }

    /// The name on a deck, where there is little room. The built-in one is "iPhone Microphone"
    /// in every language's own words, so it is shown as it is.
    public var displayName: String { name.isEmpty ? kind.label : name }

    /// The list as it is shown: the built-in microphone first, then the rest by name, each once.
    public static func ordered(_ inputs: [YapLiveMicInput]) -> [YapLiveMicInput] {
        var seen = Set<String>()
        return inputs.filter { seen.insert($0.id).inserted }.sorted { one, other in
            if (one.kind == .builtIn) != (other.kind == .builtIn) { return one.kind == .builtIn }
            return one.displayName.localizedStandardCompare(other.displayName) == .orderedAscending
        }
    }
}
