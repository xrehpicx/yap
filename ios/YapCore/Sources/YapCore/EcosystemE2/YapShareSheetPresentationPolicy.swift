import Foundation

/// The tick felt when something shared has been saved: one notch, as heavy as the sound pack
/// in use sounds. YapCore only says which; the share sheet makes it.
public struct YapShareHapticTick: Equatable, Sendable {
    /// The weights iOS has for an impact.
    public enum Weight: String, Codable, Sendable {
        case light, medium, rigid, soft
    }

    public let weight: Weight
    /// 0 to 1.
    public let intensity: Double

    public static func tick(for pack: YapSoundPack) -> YapShareHapticTick {
        switch pack {
        case .classic: return YapShareHapticTick(weight: .light, intensity: 0.7)
        case .shutter: return YapShareHapticTick(weight: .rigid, intensity: 0.8)
        case .walnut: return YapShareHapticTick(weight: .medium, intensity: 0.7)
        case .detent: return YapShareHapticTick(weight: .rigid, intensity: 1)
        case .transport: return YapShareHapticTick(weight: .medium, intensity: 0.9)
        case .frostTap: return YapShareHapticTick(weight: .light, intensity: 0.6)
        case .feltHalo: return YapShareHapticTick(weight: .soft, intensity: 0.6)
        case .ceramic: return YapShareHapticTick(weight: .rigid, intensity: 0.75)
        case .brass: return YapShareHapticTick(weight: .rigid, intensity: 0.85)
        case .ribbon: return YapShareHapticTick(weight: .soft, intensity: 0.7)
        case .typewriter: return YapShareHapticTick(weight: .rigid, intensity: 0.9)
        case .marimba: return YapShareHapticTick(weight: .medium, intensity: 0.65)
        case .pencil: return YapShareHapticTick(weight: .soft, intensity: 0.5)
        case .droplet: return YapShareHapticTick(weight: .light, intensity: 0.5)
        case .singingBowl: return YapShareHapticTick(weight: .soft, intensity: 0.8)
        case .splitFlap: return YapShareHapticTick(weight: .rigid, intensity: 0.95)
        case .pixel: return YapShareHapticTick(weight: .rigid, intensity: 0.6)
        }
    }
}

/// When the share sheet closes by itself: 0.4 seconds after what was shared has been saved, unless
/// the user wants to say why. A tap on the microphone or the note keeps it open until they are done
/// with both.
public struct YapShareSheetPresentationPolicy: Equatable, Sendable {
    public static let autoDismissDelaySeconds: TimeInterval = 0.4

    public enum Event: Equatable, Sendable {
        case saved
        /// It says so and stays open: closing would look like it had been saved.
        case saveFailed
        case micPillTapped
        case voiceCaptionEnded
        case noteFocused
        case noteEnded
    }

    public private(set) var isSaved = false
    public private(set) var isRecordingVoiceCaption = false
    public private(set) var isEditingNote = false
    /// Since when there has been nothing left to wait for.
    private var idleSince: Date?

    public init() {}

    /// Takes in what happened. Returns the tick to make for it: one, the first time the item
    /// is saved.
    public mutating func handle(
        _ event: Event, at now: Date, soundPack: YapSoundPack, hapticsEnabled: Bool = true
    ) -> YapShareHapticTick? {
        let wasSaved = isSaved
        switch event {
        case .saved: isSaved = true
        case .saveFailed: isSaved = false
        case .micPillTapped: isRecordingVoiceCaption = true
        case .voiceCaptionEnded: isRecordingVoiceCaption = false
        case .noteFocused: isEditingNote = true
        case .noteEnded: isEditingNote = false
        }
        let isIdle = isSaved && !isRecordingVoiceCaption && !isEditingNote
        idleSince = isIdle ? idleSince ?? now : nil
        return event == .saved && !wasSaved && hapticsEnabled ? .tick(for: soundPack) : nil
    }

    /// When to close. `nil`: not by itself, as things are.
    public var dismissAt: Date? {
        idleSince?.addingTimeInterval(Self.autoDismissDelaySeconds)
    }
}
