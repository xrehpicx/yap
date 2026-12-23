import Foundation

// A keyboard profile that a shortcut or a Focus puts over the user's own settings for a
// while. It is kept apart from `YapKeyboardPreferences`, in a file of its own, so that taking
// it away again leaves every setting as the user had it.

/// The profiles a shortcut or a Focus can choose. The raw values are saved, and are part of
/// the shortcuts people have made: they never change.
public enum YapKeyboardProfilePresetID: String, CaseIterable, Codable, Sendable {
    /// The user's own settings.
    case `default`
    case reedCompact
    case voiceFirst
    case focusSilent
    case darkroomNight
    case meetingNotes
    case programmer

    public var displayName: String {
        switch self {
        case .default: return "Default"
        case .reedCompact: return "Reed One-Row"
        case .voiceFirst: return "Voice-First"
        case .focusSilent: return "Silent Focus"
        case .darkroomNight: return "Darkroom Safelight"
        case .meetingNotes: return "Meeting Notes"
        case .programmer: return "Programmer"
        }
    }

    /// Key sounds are off in this profile, unless the override says otherwise.
    public var hushesKeySounds: Bool { self == .focusSilent || self == .meetingNotes }
    /// The deep red night look is on in this profile, unless the override says otherwise.
    public var enablesDarkroom: Bool { self == .darkroomNight }
    /// The one-row layout is used in this profile, unless the override says otherwise.
    public var prefersReed: Bool { self == .reedCompact }
}

/// Who set an override. Each has one at a time, and only ever takes back its own.
public enum YapKeyboardProfileOverrideSource: String, CaseIterable, Codable, Sendable {
    case shortcuts
    case focusFilter

    public var label: String {
        switch self {
        case .shortcuts: return "Shortcuts"
        case .focusFilter: return "Focus Filter"
        }
    }
}

public struct YapKeyboardProfileOverride: Codable, Equatable, Sendable {
    public var presetID: YapKeyboardProfilePresetID
    /// Where it came from, in words that can be shown.
    public var sourceLabel: String?
    /// When it stops counting. `nil` is until it is changed.
    public var expiresAt: Date?
    /// These three go before what the profile says. `nil` leaves it to the profile.
    public var hushKeySounds: Bool?
    public var darkroomEnabled: Bool?
    public var preferReed: Bool?
    /// Silent & Fast Typing, the whole of it, on or off. `nil` leaves it as the user has it.
    public var silentTyping: Bool?

    public init(
        presetID: YapKeyboardProfilePresetID,
        sourceLabel: String? = nil,
        expiresAt: Date? = nil,
        hushKeySounds: Bool? = nil,
        darkroomEnabled: Bool? = nil,
        preferReed: Bool? = nil,
        silentTyping: Bool? = nil
    ) {
        self.presetID = presetID
        self.sourceLabel = sourceLabel
        self.expiresAt = expiresAt
        self.hushKeySounds = hushKeySounds
        self.darkroomEnabled = darkroomEnabled
        self.preferReed = preferReed
        self.silentTyping = silentTyping
    }

    /// `minutes` from `now`, and `nil`, which is until it is changed, for none.
    public static func expiration(afterMinutes minutes: Int, from now: Date = Date()) -> Date? {
        minutes > 0 ? now.addingTimeInterval(TimeInterval(minutes) * 60) : nil
    }

    public func isExpired(now: Date = Date()) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    /// `config` while this override stands.
    public func applied(to config: YapSilentTypingConfig) -> YapSilentTypingConfig {
        silentTyping.map(config.switched(on:)) ?? config
    }

    public var effectiveHushKeySounds: Bool { hushKeySounds ?? presetID.hushesKeySounds }
    public var effectiveDarkroomEnabled: Bool { darkroomEnabled ?? presetID.enablesDarkroom }
    public var effectivePreferReed: Bool { preferReed ?? presetID.prefersReed }
}

/// One at a time across every store in the process: a change reads what is there first. Only
/// Yap changes the file, as shortcuts and Focus filters run in its process. Yap Keyboard only
/// reads it, and always finds a whole file, as it is replaced in one step.
private let keyboardProfileOverrideLock = NSLock()

/// The overrides, in the App Group.
///
/// Of a shortcut's and a Focus's, the one set last counts. When it is cleared or runs out, the
/// other counts again if it still stands: a Focus that ends does not take a shortcut's
/// profile with it.
///
/// It is read and written by `YapSharedStore`'s own file functions, which follow no link in
/// place of the file or of Yap's folder. Reading takes no lock file, so it also works for a
/// keyboard without Full Access, which can write nothing in the App Group.
///
/// It holds nothing the user said or typed, so Privacy Lock has no say in it.
public struct YapKeyboardProfileOverrideStore: Sendable {
    public static let fileName = "yap.shared.keyboardProfileOverride.v1.json"

    private struct Entry: Codable, Equatable {
        var source: YapKeyboardProfileOverrideSource
        var override: YapKeyboardProfileOverride
    }

    private let store: YapSharedStore

    public init(store: YapSharedStore = .shared) {
        self.store = store
    }

    /// The override that counts now. `nil` is the user's own settings: nothing is set, it has
    /// run out, or the file cannot be read.
    public func activeOverride(now: Date = Date()) -> YapKeyboardProfileOverride? {
        load(now: now).first?.override
    }

    /// Sets the override of `source`, in place of the one it had, and tells the keyboard.
    /// Throws a `YapDrawerStorageError` when it was not kept.
    ///
    /// The system can hand over the same Focus again while it is on. That changes nothing, and
    /// does not put it before a shortcut that was run since.
    public func set(
        _ override: YapKeyboardProfileOverride,
        from source: YapKeyboardProfileOverrideSource,
        now: Date = Date()
    ) throws {
        var override = override
        override.sourceLabel = override.sourceLabel ?? source.label
        let entry = Entry(source: source, override: override)
        try change(now: now) { entries in
            if source == .focusFilter, entries.contains(entry) { return }
            entries.removeAll { $0.source == source }
            entries.insert(entry, at: 0)
        }
    }

    /// Takes back the override of `source`, or of everyone, and tells the keyboard.
    public func clear(_ source: YapKeyboardProfileOverrideSource? = nil, now: Date = Date()) throws {
        try change(now: now) { entries in
            entries.removeAll { source == nil || $0.source == source }
        }
    }

    /// The ones that still stand, the one set last first.
    private func load(now: Date) -> [Entry] {
        guard let data = try? store.readFile(named: Self.fileName),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.filter { !$0.override.isExpired(now: now) }
    }

    private func change(now: Date, _ body: (inout [Entry]) -> Void) throws {
        try keyboardProfileOverrideLock.withLock {
            let before = load(now: now)
            var entries = before
            body(&entries)
            guard entries != before else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(entries) else { throw YapDrawerStorageError.notSaved }
            try store.writeFile(data, named: Self.fileName)
        }
        // The keyboard reads what it goes by again when it hears this, and Yap does too.
        store.postIfNotifying(.keyboardPreferencesChanged)
    }
}
