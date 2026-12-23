import AppIntents
import Foundation
import YapCore

// The keyboard profile, set by a shortcut, by an automation ("when I open this app") or by a
// Focus. All of them run in the background, also while the device is locked, and only write
// to `YapKeyboardProfileOverrideStore`: the user's own keyboard settings are not touched.

/// `YapKeyboardProfilePresetID` as the system's pickers show it. An enum of the app's own, as
/// the names have to be compiled into the app that offers them.
enum YapKeyboardProfileOption: String, AppEnum {
    case `default`
    case reedCompact
    case voiceFirst
    case focusSilent
    case darkroomNight
    case meetingNotes
    case programmer

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Keyboard Profile"
    static let caseDisplayRepresentations: [YapKeyboardProfileOption: DisplayRepresentation] = [
        .default: "Default",
        .reedCompact: "Reed One-Row",
        .voiceFirst: "Voice-First",
        .focusSilent: "Silent Focus",
        .darkroomNight: "Darkroom Safelight",
        .meetingNotes: "Meeting Notes",
        .programmer: "Programmer"
    ]

    var presetID: YapKeyboardProfilePresetID {
        switch self {
        case .default: return .default
        case .reedCompact: return .reedCompact
        case .voiceFirst: return .voiceFirst
        case .focusSilent: return .focusSilent
        case .darkroomNight: return .darkroomNight
        case .meetingNotes: return .meetingNotes
        case .programmer: return .programmer
        }
    }
}

/// "Set Yap Keyboard Profile": for good, or for some minutes.
struct SetYapKeyboardProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Keyboard Profile"
    static let description = IntentDescription(
        "Switches the keyboard to a profile, for a while or until it’s changed. Your own keyboard settings stay as they are.",
        categoryName: "Keyboard"
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Profile")
    var profile: YapKeyboardProfileOption

    @Parameter(
        title: "Minutes",
        description: "How long the profile stays on. 0 keeps it until it’s changed.",
        default: 0,
        inclusiveRange: (0, 1440)
    )
    var minutes: Int

    @Parameter(
        title: "Silent & Fast Typing",
        description: "Turns it on or off while the profile is on. Left out, it stays as you have it. Privacy Lock and private fields still come first."
    )
    var silentTypingEnabled: Bool?

    static var parameterSummary: some ParameterSummary {
        Summary("Set Keyboard Profile to \(\.$profile)") {
            \.$minutes
            \.$silentTypingEnabled
        }
    }

    func perform() async throws -> some IntentResult {
        yapLog(.app, "intent.set_keyboard_profile", [
            "profile": profile.rawValue, "minutes": minutes, "silent": silentTypingEnabled
        ])
        do {
            try YapKeyboardProfileOverrideStore().set(
                YapKeyboardProfileOverride(
                    presetID: profile.presetID,
                    expiresAt: YapKeyboardProfileOverride.expiration(afterMinutes: minutes),
                    silentTyping: silentTypingEnabled
                ),
                from: .shortcuts
            )
        } catch {
            throw YapShortcutsIntentError(reason: .failed)
        }
        return .result()
    }
}

/// "Reset Yap Keyboard Profile": back to the user's own settings, whoever set the profile.
struct ClearYapKeyboardProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "Reset Keyboard Profile"
    static let description = IntentDescription(
        "Ends any keyboard profile that a shortcut or a Focus has set, and goes back to your own keyboard settings.",
        categoryName: "Keyboard"
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        yapLog(.app, "intent.reset_keyboard_profile")
        do {
            try YapKeyboardProfileOverrideStore().clear()
        } catch {
            throw YapShortcutsIntentError(reason: .failed)
        }
        return .result()
    }
}

/// The keyboard's part of a Focus, in Settings → Focus → Focus Filters.
///
/// The system runs it when the Focus goes on, and once more with every parameter at its
/// default when a Focus without this filter follows or none does. With nothing chosen it
/// therefore takes back what the last Focus set, and leaves a shortcut's profile alone.
struct YapKeyboardFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Keyboard Profile"
    static let description: IntentDescription? = IntentDescription(
        "Chooses a keyboard profile, the deep red night look, or silent keys while this Focus is on.",
        categoryName: "Keyboard"
    )

    @Parameter(title: "Profile")
    var profile: YapKeyboardProfileOption?

    @Parameter(title: "Darkroom Safelight", default: false)
    var darkroomEnabled: Bool

    @Parameter(title: "Hush Key Sounds", default: false)
    var hushKeySounds: Bool

    @Parameter(title: "Silent & Fast Typing", default: false)
    var silentTypingEnabled: Bool

    /// What the filter is set to, under its name in the Focus's settings.
    var displayRepresentation: DisplayRepresentation {
        var parts: [String] = []
        if let profile { parts.append(profile.presetID.displayName) }
        if darkroomEnabled, profile != .darkroomNight {
            parts.append(YapKeyboardProfilePresetID.darkroomNight.displayName)
        }
        if hushKeySounds { parts.append("Key Sounds Hushed") }
        if silentTypingEnabled { parts.append("Silent & Fast Typing") }
        let summary = parts.isEmpty ? "No Changes" : parts.joined(separator: ", ")
        return DisplayRepresentation(title: "Yap Keyboard", subtitle: "\(summary)")
    }

    func perform() async throws -> some IntentResult {
        yapLog(.app, "intent.focus_keyboard_profile", [
            "profile": profile?.rawValue, "darkroom": darkroomEnabled, "hush": hushKeySounds, "silent": silentTypingEnabled
        ])
        let store = YapKeyboardProfileOverrideStore()
        do {
            if profile == nil, !darkroomEnabled, !hushKeySounds, !silentTypingEnabled {
                try store.clear(.focusFilter)
            } else {
                // A switch that is off leaves it to the profile: Silent Focus stays silent.
                try store.set(
                    YapKeyboardProfileOverride(
                        presetID: profile?.presetID ?? .default,
                        hushKeySounds: hushKeySounds ? true : nil,
                        darkroomEnabled: darkroomEnabled ? true : nil,
                        silentTyping: silentTypingEnabled ? true : nil
                    ),
                    from: .focusFilter
                )
            }
        } catch {
            throw YapShortcutsIntentError(reason: .failed)
        }
        return .result()
    }
}
