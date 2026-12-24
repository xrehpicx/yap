import Foundation
import YapCore

// What is laid over the user's own keyboard settings, and in which order: the profile a
// Shortcut or a Focus set, then what the field in front calls for. Each makes a changed copy.
// What the user saved is never written from here.

// MARK: - A Shortcut's or a Focus's Profile

public extension YapKeyboardProfileOverride {
    /// The user's preferences with this profile over them.
    func applied(to saved: YapKeyboardPreferences) -> YapKeyboardPreferences {
        var preferences = saved
        switch presetID {
        case .default, .reedCompact, .focusSilent, .darkroomNight:
            // All there is to these is in the three switches below.
            break
        case .voiceFirst:
            preferences.defaultDeckMode = .voice
            // Someone who has the slider has it all the way over to the microphone.
            if preferences.customization.fusion.blend != nil { preferences.customization.fusion.blend = 0 }
        case .meetingNotes:
            preferences.customization.fields.meetingNotesProfile = true
        case .programmer:
            preferences.defaultDeckMode = .abc
            if preferences.customization.fusion.blend != nil { preferences.customization.fusion.blend = 1 }
            preferences = Self.code.applied(to: preferences)
        }

        if effectivePreferReed {
            preferences.defaultDeckMode = .abc
            preferences.customization.fusion.blend = YapKeyboardBlend.reed
        } else if preferReed == false, preferences.startsInReed {
            preferences.customization.fusion.blend = 1
        }
        if effectiveHushKeySounds {
            preferences.keyboardClicks = false
            preferences.customization.switchVoice.isEnabled = false
        }
        if effectiveDarkroomEnabled {
            // The same minute twice is the whole day.
            preferences.customization.fields.darkroom = YapDarkroomSchedule(
                isEnabled: true, startMinute: 0, endMinute: 0, requiresDarkAppearance: false
            )
        } else if darkroomEnabled == false {
            preferences.customization.fields.darkroom.isEnabled = false
        }
        preferences.customization.silent = applied(to: preferences.customization.silent)
        return preferences
    }

    /// Yap's Code profile: a row of brackets, and nothing put right by itself.
    private static var code: YapResolvedFieldProfile {
        YapFieldProfileEngine.resolve(
            field: YapFieldProfileEngine.Field(
                fingerprint: YapFieldFingerprint(keyboardType: .default, returnKeyType: .default)
            ),
            config: .default, shortcut: YapKeyboardProfilePayload(preset: .code), conditions: YapFieldProfileEngine.Conditions()
        )
    }
}

// MARK: - The Blend

enum YapKeyboardBlend {
    /// The middle of the slider's part that is Reed.
    static let reed = 0.5
}

public extension YapKeyboardPreferences {
    /// The slider between microphone and keys stands where Reed is.
    var startsInReed: Bool {
        customization.fusion.blend.map { YapVoiceKeyBlend.posture($0) == .reed } ?? false
    }

    /// These preferences with the keyboard the blend slider is on. Without a slider, as they
    /// are.
    var followingBlend: YapKeyboardPreferences {
        guard let blend = customization.fusion.blend else { return self }
        var preferences = self
        preferences.defaultDeckMode = YapVoiceKeyBlend.posture(blend) == .voiceOnly ? .voice : .abc
        return preferences
    }
}

// MARK: - The Field

extension YapResolvedFieldProfile {
    /// `applied(to:)` for the settings a keyboard runs on, which hold what a field can change
    /// under the same names.
    func applied(to settings: YapKeyboardRuntimeSettings) -> YapKeyboardRuntimeSettings {
        var preferences = YapKeyboardPreferences(
            autoCapitalization: settings.autoCapitalization, autoCorrection: settings.autoCorrection,
            smartPunctuation: settings.smartPunctuation, periodShortcut: settings.doubleSpacePeriod
        )
        preferences.customization = settings.customization
        preferences = applied(to: preferences)
        var settings = settings
        settings.autoCapitalization = preferences.autoCapitalization
        settings.autoCorrection = preferences.autoCorrection
        settings.smartPunctuation = preferences.smartPunctuation
        settings.doubleSpacePeriod = preferences.periodShortcut
        settings.customization = preferences.customization
        return settings
    }
}

/// What Yap is doing while the keyboard is up, as far as the keyboard goes by it.
public struct YapKeyboardSurroundings: Equatable, Sendable {
    public var isMeetingRecording = false
    /// For the time a note is taken at.
    public var meetingStartedAt: Date?
    public var isAmbientListening = false

    public init(isMeetingRecording: Bool = false, meetingStartedAt: Date? = nil, isAmbientListening: Bool = false) {
        self.isMeetingRecording = isMeetingRecording
        self.meetingStartedAt = meetingStartedAt
        self.isAmbientListening = isAmbientListening
    }

    /// Reads two small files. Off the main thread.
    public static func read(from store: YapSharedStore, now: Date = Date()) -> YapKeyboardSurroundings {
        let isRecording = store.isMeetingActive(now: now)
        return YapKeyboardSurroundings(
            isMeetingRecording: isRecording,
            meetingStartedAt: isRecording ? meetingStart(in: store) : nil,
            isAmbientListening: store.isAmbientActive(now: now)
        )
    }

    /// When Yap wrote that a meeting is being recorded, which it does as one starts.
    private static func meetingStart(in store: YapSharedStore) -> Date? {
        let file = store.containerURL.appendingPathComponent("yap.shared.meetingActivity.v1.json")
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONDecoder().decode(YapMeetingActivityState.self, from: data) else { return nil }
        return Date(timeIntervalSince1970: state.updatedAt)
    }

    /// Whether these preferences do anything with it. When they do not, nothing is read.
    static func matters(to customization: YapKeyboardCustomization) -> Bool {
        (customization.switchVoice.isEnabled && customization.switchVoice.hushesWhileRecording)
            || customization.fields.meetingNotesProfile || customization.layout.leftOfSpace == .timestamp
            || customization.layout.rightOfSpace == .timestamp
    }
}

// MARK: - What the Keyboard Remembers for Itself

/// Three facts the keyboard keeps between one time it is up and the next, in its own defaults:
/// a keyboard without Full Access can write nothing in the App Group. None says anything
/// about what was typed.
struct YapKeyboardMemory {
    private let defaults: UserDefaults
    private let prefix: String

    /// - Parameter store: the store of the keyboard this is for. One on another store shares
    ///   nothing with it.
    init(store: YapSharedStore, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        prefix = "yap.keyboard.\(store.containerURL.lastPathComponent)."
    }

    /// The bar was last pulled down to Reed, and not back up. `nil` before it ever was.
    var prefersReed: Bool? {
        get { defaults.object(forKey: prefix + "prefersReed") as? Bool }
        nonmutating set { defaults.set(newValue, forKey: prefix + "prefersReed") }
    }

    /// How many hands-free dictations were taken on this keyboard, as far as it matters to somebody
    /// who is new to it (`YapDictationBar.coachedTakes`).
    var handsFreeTakes: Int {
        get { defaults.integer(forKey: prefix + "handsFreeTakes") }
        nonmutating set { defaults.set(newValue, forKey: prefix + "handsFreeTakes") }
    }

    /// The "Reset Keyboard Dictionary" this keyboard last acted on.
    var resetGeneration: Int {
        get { defaults.integer(forKey: prefix + "resetGeneration") }
        nonmutating set { defaults.set(newValue, forKey: prefix + "resetGeneration") }
    }

    /// Which copy on the clipboard was seen last, and whether it was answered. A number and a
    /// time, and nothing of what was copied.
    var clipboardRecord: YapIncomingClipboardRecord? {
        get {
            defaults.data(forKey: prefix + "clipboardRecord")
                .flatMap { try? JSONDecoder().decode(YapIncomingClipboardRecord.self, from: $0) }
        }
        nonmutating set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: prefix + "clipboardRecord") }
    }
}
