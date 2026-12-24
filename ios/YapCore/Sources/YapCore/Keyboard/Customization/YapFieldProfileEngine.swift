import Foundation

// A keyboard that suits itself to the field: by what the field says it is, by what the user
// did in fields like it, by a Shortcut, and by whether a meeting is being recorded. What
// keeps a secret field secret is applied last, over all of it.

// MARK: - Fingerprints

/// What a field says of itself. Every value is one UIKit gives a keyboard, none of them text
/// from the field.
public struct YapFieldFingerprint: Codable, Equatable, Hashable, Sendable {
    /// Fields that say the same of themselves.
    public let kind: String
    /// This one field. `nil` when the app names no document.
    public let document: String?

    /// - Parameter documentIdentifier: from `YapSafeDocumentIdentifier.readString`.
    public init(
        keyboardType: YapKeyboardType,
        returnKeyType: YapReturnKeyType,
        textContentType: String? = nil,
        autocapitalization: YapAutocapitalizationKind? = nil,
        documentIdentifier: String? = nil
    ) {
        // Lengths and all, so no two different fields can spell the same line.
        let content = textContentType ?? ""
        let line = "\(keyboardType.rawValue)|\(returnKeyType.rawValue)|\(content.utf8.count):\(content)|\(autocapitalization.map { "\($0)" } ?? "-")"
        // The same between launches, which `Hasher` is not.
        kind = YapDocumentAnchor.hash(line)
        document = documentIdentifier.flatMap { $0.isEmpty ? nil : YapDocumentAnchor.hash(line + "|" + $0) }
    }
}

// MARK: - Profiles

/// The profiles that come with Yap, for a Shortcut to choose from.
public enum YapKeyboardProfilePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    /// Small letters are left small, and Space twice is two spaces.
    case relaxedChat
    /// No capitals and no full stops that were not typed.
    case search
    case code
    case terminal
    case meetingNotes

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .standard: return "Standard"
        case .relaxedChat: return "Relaxed Chat"
        case .search: return "Search"
        case .code: return "Code"
        case .terminal: return "Terminal"
        case .meetingNotes: return "Meeting Notes"
        }
    }

    public var profile: YapFieldProfile {
        switch self {
        case .standard: return YapFieldProfile()
        case .relaxedChat: return YapFieldProfile(autoCapitalization: false, periodShortcut: false)
        case .search: return YapFieldProfile(autoCapitalization: false, periodShortcut: false, tone: .verbatim)
        case .code:
            return YapFieldProfile(
                autoCapitalization: false, periodShortcut: false, autoCorrection: false, smartPunctuation: false,
                extraRows: [.programmer], tone: .verbatim
            )
        case .terminal:
            return YapFieldProfile(
                autoCapitalization: false, periodShortcut: false, autoCorrection: false, smartPunctuation: false,
                extraRows: [.terminal], tone: .verbatim
            )
        case .meetingNotes: return YapFieldProfile(meetingNotes: true)
        }
    }
}

/// What a field changes. `nil` leaves the user's setting as it is.
public struct YapFieldProfile: Codable, Equatable, Sendable {
    public var autoCapitalization: Bool?
    public var periodShortcut: Bool?
    public var autoCorrection: Bool?
    public var smartPunctuation: Bool?
    public var alphaLayout: YapKeyboardAlphaLayout?
    public var extraRows: [YapExtraKeyRow]?
    public var tone: YapToneDialSetting?
    public var blend: Double?
    public var landing: YapLandingStyle?
    public var meetingNotes: Bool?
    /// `true` where the user asked Yap not to learn.
    public var pausesLearning: Bool?
    /// Silent & Fast Typing, all of it, as it is to be.
    public var silent: YapSilentTypingConfig?

    public init(
        autoCapitalization: Bool? = nil, periodShortcut: Bool? = nil, autoCorrection: Bool? = nil,
        smartPunctuation: Bool? = nil, alphaLayout: YapKeyboardAlphaLayout? = nil, extraRows: [YapExtraKeyRow]? = nil,
        tone: YapToneDialSetting? = nil, blend: Double? = nil, landing: YapLandingStyle? = nil,
        meetingNotes: Bool? = nil, pausesLearning: Bool? = nil, silent: YapSilentTypingConfig? = nil
    ) {
        self.autoCapitalization = autoCapitalization
        self.periodShortcut = periodShortcut
        self.autoCorrection = autoCorrection
        self.smartPunctuation = smartPunctuation
        self.alphaLayout = alphaLayout
        self.extraRows = extraRows
        self.tone = tone
        self.blend = blend.map { YapBounds.clamp($0, to: 0...1, or: 0) }
        self.landing = landing
        self.meetingNotes = meetingNotes
        self.pausesLearning = pausesLearning
        self.silent = silent
    }

    private enum CodingKeys: String, CodingKey {
        case autoCapitalization, periodShortcut, autoCorrection, smartPunctuation, alphaLayout, extraRows
        case tone, blend, landing, meetingNotes, pausesLearning, silent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            autoCapitalization: c.value(.autoCapitalization, or: nil), periodShortcut: c.value(.periodShortcut, or: nil),
            autoCorrection: c.value(.autoCorrection, or: nil), smartPunctuation: c.value(.smartPunctuation, or: nil),
            alphaLayout: c.value(.alphaLayout, or: nil),
            extraRows: c.contains(.extraRows) ? c.list(.extraRows, or: []) : nil,
            tone: c.value(.tone, or: nil), blend: c.number(.blend, in: 0...1), landing: c.value(.landing, or: nil),
            meetingNotes: c.value(.meetingNotes, or: nil), pausesLearning: c.value(.pausesLearning, or: nil),
            silent: c.value(.silent, or: nil)
        )
    }

    public var isEmpty: Bool { self == YapFieldProfile() }

    /// This profile, with whatever `other` has something to say about as `other` has it.
    public func overlaid(with other: YapFieldProfile) -> YapFieldProfile {
        YapFieldProfile(
            autoCapitalization: other.autoCapitalization ?? autoCapitalization,
            periodShortcut: other.periodShortcut ?? periodShortcut,
            autoCorrection: other.autoCorrection ?? autoCorrection,
            smartPunctuation: other.smartPunctuation ?? smartPunctuation,
            alphaLayout: other.alphaLayout ?? alphaLayout,
            extraRows: other.extraRows ?? extraRows,
            tone: other.tone ?? tone,
            blend: other.blend ?? blend,
            landing: other.landing ?? landing,
            meetingNotes: other.meetingNotes ?? meetingNotes,
            pausesLearning: other.pausesLearning ?? pausesLearning,
            silent: other.silent ?? silent
        )
    }
}

/// What the user chose in fields, by fingerprint: the last ones they used.
public struct YapFieldProfileBook: Codable, Equatable, Sendable {
    public static let capacity = 120

    public enum Scope: String, Sendable {
        /// "Remember for this field".
        case thisField
        /// "Remember for fields like this".
        case fieldsLikeThis
    }

    private struct Entry: Codable, Equatable, Sendable {
        var key: String
        var profile: YapFieldProfile
    }

    /// The one used last is last.
    private var entries: [Entry] = []

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = Array(c.list(.entries, or: []).suffix(Self.capacity))
    }

    public var count: Int { entries.count }

    /// What is remembered for a field: what was chosen for fields like it, and over that what
    /// was chosen for it alone.
    public func profile(for fingerprint: YapFieldFingerprint) -> YapFieldProfile {
        let like = entry(fingerprint.kind)?.profile ?? YapFieldProfile()
        guard let document = fingerprint.document, let own = entry(document)?.profile else { return like }
        return like.overlaid(with: own)
    }

    private func entry(_ key: String) -> Entry? { entries.last { $0.key == key } }

    /// Changes what is remembered. Nothing is ever remembered of a field that is a secret.
    ///
    /// - Returns: whether it was: `false` too for a field with no name of its own when only
    ///   that field was meant.
    @discardableResult
    public mutating func remember(
        _ scope: Scope, for fingerprint: YapFieldFingerprint, isSensitiveField: Bool, _ change: (inout YapFieldProfile) -> Void
    ) -> Bool {
        guard !isSensitiveField, let key = scope == .thisField ? fingerprint.document : fingerprint.kind else { return false }
        var profile = entry(key)?.profile ?? YapFieldProfile()
        change(&profile)
        entries.removeAll { $0.key == key }
        if !profile.isEmpty { entries.append(Entry(key: key, profile: profile)) }
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        return true
    }

    public mutating func forget(_ fingerprint: YapFieldFingerprint) {
        entries.removeAll { $0.key == fingerprint.kind || $0.key == fingerprint.document }
    }

    public mutating func removeAll() {
        entries = []
    }
}

/// What `SetYapKeyboardProfileIntent` leaves for the keyboard: a profile, until a time.
public struct YapKeyboardProfilePayload: Codable, Equatable, Sendable {
    public static let defaultLifetime: TimeInterval = 8 * 3_600

    public var preset: YapKeyboardProfilePreset
    /// What the Shortcut sets on top of the preset.
    public var overrides: YapFieldProfile
    /// The app the Shortcut was set up for, to show. A keyboard is not told which app it is in.
    public var appName: String?
    public var setAt: Date
    public var expiresAt: Date

    public init(
        preset: YapKeyboardProfilePreset, overrides: YapFieldProfile = YapFieldProfile(), appName: String? = nil,
        setAt: Date = Date(), lifetime: TimeInterval = YapKeyboardProfilePayload.defaultLifetime
    ) {
        self.preset = preset
        self.overrides = overrides
        self.appName = appName
        self.setAt = setAt
        expiresAt = setAt.addingTimeInterval(lifetime.isFinite ? max(lifetime, 0) : Self.defaultLifetime)
    }

    /// A clock set back does not make it last longer.
    public func isActive(at now: Date) -> Bool { now >= setAt.addingTimeInterval(-60) && now < expiresAt }

    public var profile: YapFieldProfile { preset.profile.overlaid(with: overrides) }
}

// MARK: - Darkroom

/// A red keyboard at night, which leaves eyes used to the dark as they are.
public struct YapDarkroomSchedule: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    /// Minutes after midnight. From `start` up to `end`, over midnight when `end` is first.
    public var startMinute: Int
    public var endMinute: Int
    /// Only on a keyboard that is dark already.
    public var requiresDarkAppearance: Bool

    public init(
        isEnabled: Bool = false, startMinute: Int = 22 * 60, endMinute: Int = 6 * 60, requiresDarkAppearance: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.startMinute = min(max(startMinute, 0), 1_439)
        self.endMinute = min(max(endMinute, 0), 1_439)
        self.requiresDarkAppearance = requiresDarkAppearance
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, startMinute, endMinute, requiresDarkAppearance
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = YapDarkroomSchedule()
        self.init(
            isEnabled: c.value(.isEnabled, or: d.isEnabled), startMinute: c.value(.startMinute, or: d.startMinute),
            endMinute: c.value(.endMinute, or: d.endMinute),
            requiresDarkAppearance: c.value(.requiresDarkAppearance, or: d.requiresDarkAppearance)
        )
    }

    public func isActive(at date: Date, isDark: Bool, calendar: Calendar = .current) -> Bool {
        guard isEnabled, isDark || !requiresDarkAppearance else { return false }
        let time = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (time.hour ?? 0) * 60 + (time.minute ?? 0)
        // The same time twice is the whole day.
        guard startMinute != endMinute else { return true }
        return startMinute < endMinute
            ? (startMinute..<endMinute).contains(minute)
            : minute >= startMinute || minute < endMinute
    }

    /// `color` by a safelight: as bright as it was to the eye, or nearly, in red alone.
    public static func safelit(_ color: YapThemeColor) -> YapThemeColor {
        let brightness = max(color.red, color.green, color.blue)
        let level = 0.35 * brightness + 0.65 * (0.299 * color.red + 0.587 * color.green + 0.114 * color.blue)
        return YapThemeColor(red: min(level * 0.95, 1), green: level * 0.06, blue: 0, alpha: color.alpha)
    }
}

// MARK: - Meeting notes

/// Notes taken while a meeting is being recorded.
public enum YapMeetingNotesFormatter {
    public static let bullet = "• "

    public struct Edit: Equatable, Sendable {
        public var deleteCount: Int
        public var insert: String
    }

    /// `12:34`, or `1:02:34` past an hour.
    public static func timestamp(_ elapsed: TimeInterval) -> String {
        let seconds = elapsed.isFinite ? Int(min(max(elapsed, 0), 359_999)) : 0
        let (hours, minutes, rest) = (seconds / 3_600, seconds / 60 % 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%02d:%02d", minutes, rest)
    }

    /// The timestamp key: at the start of a line it goes before the note, and in the middle of
    /// one it stands by itself.
    public static func timestampEdit(elapsed: TimeInterval, contextBefore: String?) -> Edit {
        let line = currentLine(contextBefore)
        let needsSpace = line.last.map { !$0.isWhitespace } ?? false
        return Edit(deleteCount: 0, insert: (needsSpace ? " " : "") + "[" + timestamp(elapsed) + "] ")
    }

    /// Return at the end of a note begins the next, and on an empty one ends the list.
    /// `nil` for a line that is not a note: Return is only Return there.
    public static func returnEdit(contextBefore: String?) -> Edit? {
        let line = currentLine(contextBefore)
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        let body = line.dropFirst(indent.count)
        guard let mark = ["• ", "- ", "* "].first(where: body.hasPrefix) else { return nil }
        guard body.dropFirst(mark.count).contains(where: { !$0.isWhitespace }) else {
            return Edit(deleteCount: line.count, insert: "")
        }
        return Edit(deleteCount: 0, insert: "\n" + indent + mark)
    }

    /// The bullet for the first thing typed on an empty line.
    public static func openingBullet(contextBefore: String?) -> String? {
        currentLine(contextBefore).isEmpty ? bullet : nil
    }

    private static func currentLine(_ context: String?) -> Substring {
        guard let context else { return "" }
        return context.lastIndex(where: \.isNewline).map { context[context.index(after: $0)...] } ?? context[...]
    }
}

// MARK: - The whole of it

/// Whether Yap learns from this field, for the lamp on the bar.
public enum YapLearningLamp: String, Sendable {
    case active
    /// The user turned it off, for this field or altogether.
    case paused
    /// Never on: a password, a code, a card, or Privacy Lock.
    case off
}

public enum YapMicCapState: String, Sendable {
    case open
    /// The microphone key shows a closed shutter and does nothing.
    case shutterClosed
}

public struct YapFieldProfileConfig: Codable, Equatable, Sendable {
    public static let `default` = YapFieldProfileConfig()

    /// Send is a relaxed chat, and Search and Go have no capitals or full stops of their own.
    public var returnKeyProfiles: Bool
    /// Notes in a meeting: a timestamp key, bullets, and what was heard first on the bar.
    public var meetingNotesProfile: Bool
    public var showsLearningLamp: Bool
    public var darkroom: YapDarkroomSchedule
    /// Privacy Lock closes the microphone on the keyboard as well.
    public var closesShutterWhenLocked: Bool

    public init(
        returnKeyProfiles: Bool = false, meetingNotesProfile: Bool = false, showsLearningLamp: Bool = false,
        darkroom: YapDarkroomSchedule = YapDarkroomSchedule(), closesShutterWhenLocked: Bool = false
    ) {
        self.returnKeyProfiles = returnKeyProfiles
        self.meetingNotesProfile = meetingNotesProfile
        self.showsLearningLamp = showsLearningLamp
        self.darkroom = darkroom
        self.closesShutterWhenLocked = closesShutterWhenLocked
    }

    private enum CodingKeys: String, CodingKey {
        case returnKeyProfiles, meetingNotesProfile, showsLearningLamp, darkroom, closesShutterWhenLocked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            returnKeyProfiles: c.value(.returnKeyProfiles, or: false),
            meetingNotesProfile: c.value(.meetingNotesProfile, or: false),
            showsLearningLamp: c.value(.showsLearningLamp, or: false),
            darkroom: c.value(.darkroom, or: YapDarkroomSchedule()),
            closesShutterWhenLocked: c.value(.closesShutterWhenLocked, or: false)
        )
    }
}

/// The keyboard for one field.
public struct YapResolvedFieldProfile: Equatable, Sendable {
    /// What differs from the user's settings.
    public var profile: YapFieldProfile
    public var learning: YapLearningLamp
    public var micCap: YapMicCapState
    public var isSafelit: Bool
    public var isTakingMeetingNotes: Bool
    /// What was heard goes before the other suggestions.
    public var putsHeardFirst: Bool { isTakingMeetingNotes }

    /// The user's preferences as they are in this field. A profile turns a behavior off, or
    /// back on where the user has it on; it never turns on what they turned off.
    public func applied(to preferences: YapKeyboardPreferences) -> YapKeyboardPreferences {
        var preferences = preferences
        if let value = profile.autoCapitalization { preferences.autoCapitalization = preferences.autoCapitalization && value }
        if let value = profile.periodShortcut { preferences.periodShortcut = preferences.periodShortcut && value }
        if let value = profile.autoCorrection { preferences.autoCorrection = preferences.autoCorrection && value }
        if let value = profile.smartPunctuation { preferences.smartPunctuation = preferences.smartPunctuation && value }
        if let value = profile.alphaLayout { preferences.customization.layout.alphaLayout = value }
        if let value = profile.extraRows { preferences.customization.layout.extraRows = value }
        if let value = profile.tone { preferences.customization.fusion.tone = value }
        if let value = profile.blend { preferences.customization.fusion.blend = value }
        if let value = profile.landing { preferences.customization.fusion.landing = value }
        if let value = profile.silent { preferences.customization.silent = value }
        if isTakingMeetingNotes, preferences.customization.layout.rightOfSpace == nil {
            preferences.customization.layout.rightOfSpace = .timestamp
        }
        return preferences
    }
}

public enum YapFieldProfileEngine {
    public struct Field: Equatable, Sendable {
        public var fingerprint: YapFieldFingerprint
        public var keyboardType: YapKeyboardType
        public var returnKeyType: YapReturnKeyType
        /// `YapKeyboardPrivacyPolicy.isRestricted`, or a content type that is a secret.
        public var isSensitive: Bool
        /// The field takes a password.
        public var isSecure: Bool

        public init(
            fingerprint: YapFieldFingerprint, keyboardType: YapKeyboardType = .default,
            returnKeyType: YapReturnKeyType = .default, isSensitive: Bool = false, isSecure: Bool = false
        ) {
            self.fingerprint = fingerprint
            self.keyboardType = keyboardType
            self.returnKeyType = returnKeyType
            self.isSensitive = isSensitive || isSecure
            self.isSecure = isSecure
        }
    }

    public struct Conditions: Equatable, Sendable {
        public var isPrivacyLocked: Bool
        public var isLearningEnabled: Bool
        public var isMeetingRecording: Bool
        public var isDark: Bool
        public var now: Date

        public init(
            isPrivacyLocked: Bool = false, isLearningEnabled: Bool = true, isMeetingRecording: Bool = false,
            isDark: Bool = false, now: Date = Date()
        ) {
            self.isPrivacyLocked = isPrivacyLocked
            self.isLearningEnabled = isLearningEnabled
            self.isMeetingRecording = isMeetingRecording
            self.isDark = isDark
            self.now = now
        }
    }

    /// What Return says of the field.
    public static func automaticProfile(for field: Field) -> YapFieldProfile {
        switch YapFieldStyleBucket(returnKeyType: field.returnKeyType, keyboardType: field.keyboardType) {
        case .chatSend: return YapKeyboardProfilePreset.relaxedChat.profile
        case .searchGo: return YapKeyboardProfilePreset.search.profile
        case .composeReturn: return YapFieldProfile()
        }
    }

    /// Each over the one before: what Return says, what the user chose in fields like this,
    /// the Shortcut, and what a secret field allows.
    public static func resolve(
        field: Field, config: YapFieldProfileConfig, book: YapFieldProfileBook = YapFieldProfileBook(),
        shortcut: YapKeyboardProfilePayload? = nil, conditions: Conditions, calendar: Calendar = .current
    ) -> YapResolvedFieldProfile {
        var profile = config.returnKeyProfiles ? automaticProfile(for: field) : YapFieldProfile()
        profile = profile.overlaid(with: book.profile(for: field.fingerprint))
        if let shortcut, shortcut.isActive(at: conditions.now) { profile = profile.overlaid(with: shortcut.profile) }

        let isCompose = YapFieldStyleBucket(returnKeyType: field.returnKeyType, keyboardType: field.keyboardType) == .composeReturn
            && !field.keyboardType.isKeypad
        let wantsNotes = profile.meetingNotes ?? (config.meetingNotesProfile && isCompose)
        let takesNotes = wantsNotes && conditions.isMeetingRecording && !field.isSensitive && !conditions.isPrivacyLocked

        let learning: YapLearningLamp
        if field.isSensitive || conditions.isPrivacyLocked {
            learning = .off
        } else {
            learning = conditions.isLearningEnabled && profile.pausesLearning != true ? .active : .paused
        }
        return YapResolvedFieldProfile(
            profile: profile,
            learning: learning,
            micCap: field.isSecure || (conditions.isPrivacyLocked && config.closesShutterWhenLocked) ? .shutterClosed : .open,
            isSafelit: config.darkroom.isActive(at: conditions.now, isDark: conditions.isDark, calendar: calendar),
            isTakingMeetingNotes: takesNotes
        )
    }
}

// MARK: - On disk

public extension YapSharedStore {
    private var fieldProfileFile: YapProtectedJSONFile<YapFieldProfileBook> {
        YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: "KeyboardProfiles"), name: "fields.json", maximumBytes: 256_000
        )
    }

    private var shortcutProfileFile: YapProtectedJSONFile<YapKeyboardProfilePayload?> {
        YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: "KeyboardProfiles"), name: "shortcut.json", maximumBytes: 32_000
        )
    }

    func loadFieldProfiles() -> YapFieldProfileBook {
        ((try? fieldProfileFile.load()) ?? nil) ?? YapFieldProfileBook()
    }

    @discardableResult
    func updateFieldProfiles(_ change: (inout YapFieldProfileBook) -> Void) throws -> YapFieldProfileBook {
        try fieldProfileFile.update(default: YapFieldProfileBook(), change)
    }

    /// The profile a Shortcut set, while it lasts.
    func loadKeyboardProfile(now: Date = Date()) -> YapKeyboardProfilePayload? {
        guard let payload = ((try? shortcutProfileFile.load()) ?? nil) ?? nil, payload.isActive(at: now) else { return nil }
        return payload
    }

    /// For `SetYapKeyboardProfileIntent`. `nil` goes back to the user's own settings. Tells
    /// the keyboard (`keyboardPreferencesChanged`).
    func setKeyboardProfile(_ payload: YapKeyboardProfilePayload?) throws {
        try shortcutProfileFile.update(default: nil) { $0 = payload }
        postIfNotifying(.keyboardPreferencesChanged)
    }
}
