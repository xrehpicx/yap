import Foundation

// One typed list of every setting. Search, the "N changed" badge, resets with Undo, and the line
// under each row of Settings are all read from it, so none of them can disagree.
//
// This file knows nothing about Yap's own settings: those are in `YapSettingsCatalog`.

// MARK: - Where a Setting Is

/// The seven panes of Settings on the Mac, in order.
public enum YapMacSettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general
    case shortcuts
    case dictation
    case meetingsAndAmbient
    case vibes
    case modelsAndAI
    case iPhone

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: return "General"
        case .shortcuts: return "Shortcuts"
        case .dictation: return "Dictation"
        case .meetingsAndAmbient: return "Meetings & Ambient"
        case .vibes: return "Vibes"
        case .modelsAndAI: return "Models & AI"
        case .iPhone: return "iPhone"
        }
    }
}

/// The parts of Settings on the iPhone, in order.
public enum YapSettingsPage: String, CaseIterable, Identifiable, Sendable {
    case lookAndFeel
    case sound
    case keyboard
    case dictation
    case ambientAndMeetings
    case vibes
    case mac
    case privacyAndStorage
    case shortcutsAndWidgets
    /// What's New and the setup guide.
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lookAndFeel: return "Look & Feel"
        case .sound: return "Sound"
        case .keyboard: return "Keyboard"
        case .dictation: return "Dictation"
        case .ambientAndMeetings: return "Ambient & Meetings"
        case .vibes: return "Vibes"
        case .mac: return "Mac"
        case .privacyAndStorage: return "Privacy & Storage"
        case .shortcutsAndWidgets: return "Shortcuts & Widgets"
        case .about: return "About & Setup"
        }
    }

    /// The pane on the Mac that covers the same ground. Every pane has at least one page.
    public var macPane: YapMacSettingsPane {
        switch self {
        case .lookAndFeel, .sound, .about: return .general
        case .keyboard, .shortcutsAndWidgets: return .shortcuts
        case .dictation: return .dictation
        case .ambientAndMeetings: return .meetingsAndAmbient
        case .vibes: return .vibes
        case .privacyAndStorage: return .modelsAndAI
        case .mac: return .iPhone
        }
    }
}

public enum YapSettingTier: String, CaseIterable, Sendable {
    /// On the page itself.
    case primary
    /// Behind the page's Fine-Tune row.
    case fineTune

    public static let fineTuneTitle = "Fine-Tune"

    /// `Keyboard › Feel`, `Keyboard › Fine-Tune › Trail Width`.
    fileprivate func breadcrumb(page: YapSettingsPage, title: String) -> String {
        let parts = self == .fineTune ? [page.title, Self.fineTuneTitle, title] : [page.title, title]
        return parts.joined(separator: " › ")
    }
}

// MARK: - A Setting

/// One setting: where it is, what it is called, and how to read and write it in `Root`.
public struct YapSetting<Root, Value: Equatable> {
    /// Stable, and namespaced by page: `keyboard.feel`.
    public let id: String
    public let title: String
    /// Other words people look for it by.
    public let keywords: [String]
    public let page: YapSettingsPage
    public let tier: YapSettingTier
    /// Whether the registry's resets reach it, and so whether it is counted as a change. Off for a
    /// setting that protects the user, such as Privacy Lock: neither its page's reset nor one of
    /// its own touches it.
    public let resetsWithSection: Bool

    private let getter: (Root) -> Value
    private let setter: (inout Root, Value) -> Void
    private let baseline: (Root, Root) -> Value
    private let summarizer: (Root) -> String?

    /// - Parameters:
    ///   - baseline: what the setting counts as unchanged at, given the root as it is and the
    ///     defaults. The value in the defaults when left out. A value a preset decides is unchanged
    ///     at what the chosen preset says, whatever the default preset is.
    ///   - summary: its part of the line under its page's row, or `nil` for none just now.
    public init(
        id: String,
        title: String,
        keywords: [String] = [],
        page: YapSettingsPage,
        tier: YapSettingTier = .primary,
        resetsWithSection: Bool = true,
        get: @escaping (Root) -> Value,
        set: @escaping (inout Root, Value) -> Void,
        baseline: ((_ current: Root, _ defaults: Root) -> Value)? = nil,
        summary: @escaping (Root) -> String? = { _ in nil }
    ) {
        self.id = id
        self.title = title
        self.keywords = keywords
        self.page = page
        self.tier = tier
        self.resetsWithSection = resetsWithSection
        getter = get
        setter = set
        self.baseline = baseline ?? { _, defaults in get(defaults) }
        summarizer = summary
    }

    public init(
        id: String,
        title: String,
        keywords: [String] = [],
        page: YapSettingsPage,
        tier: YapSettingTier = .primary,
        resetsWithSection: Bool = true,
        keyPath: WritableKeyPath<Root, Value>,
        summary: @escaping (Root) -> String? = { _ in nil }
    ) {
        self.init(
            id: id, title: title, keywords: keywords, page: page, tier: tier,
            resetsWithSection: resetsWithSection,
            get: { $0[keyPath: keyPath] },
            set: { $0[keyPath: keyPath] = $1 },
            summary: summary
        )
    }

    public var breadcrumb: String { tier.breadcrumb(page: page, title: title) }

    public func value(in root: Root) -> Value { getter(root) }

    public func set(_ value: Value, in root: inout Root) { setter(&root, value) }

    public func isModified(in root: Root, comparedTo defaults: Root) -> Bool {
        getter(root) != baseline(root, defaults)
    }

    public func reset(in root: inout Root, to defaults: Root) {
        setter(&root, baseline(root, defaults))
    }

    public func summary(in root: Root) -> String? { summarizer(root) }
}

/// A setting with its value's type put away, so settings of every type fit in one list.
public struct AnyYapSetting<Root>: Identifiable {
    public let id: String
    public let title: String
    public let keywords: [String]
    public let page: YapSettingsPage
    public let tier: YapSettingTier
    public let resetsWithSection: Bool
    public let breadcrumb: String

    private let modified: (Root, Root) -> Bool
    private let resetter: (inout Root, Root) -> Void
    private let summarizer: (Root) -> String?
    private let equal: (Root, Root) -> Bool
    private let copier: (Root, inout Root) -> Void
    private let switchReader: ((Root) -> Bool)?
    private let switchWriter: ((inout Root, Bool) -> Void)?

    public init<Value>(_ setting: YapSetting<Root, Value>) {
        id = setting.id
        title = setting.title
        keywords = setting.keywords
        page = setting.page
        tier = setting.tier
        resetsWithSection = setting.resetsWithSection
        breadcrumb = setting.breadcrumb
        modified = { setting.isModified(in: $0, comparedTo: $1) }
        resetter = { setting.reset(in: &$0, to: $1) }
        summarizer = { setting.summary(in: $0) }
        equal = { setting.value(in: $0) == setting.value(in: $1) }
        copier = { setting.set(setting.value(in: $0), in: &$1) }
        let onOff = setting as? YapSetting<Root, Bool>
        switchReader = onOff.map { flag in { flag.value(in: $0) } }
        switchWriter = onOff.map { flag in { flag.set($1, in: &$0) } }
    }

    public func isModified(in root: Root, comparedTo defaults: Root) -> Bool { modified(root, defaults) }
    public func reset(in root: inout Root, to defaults: Root) { resetter(&root, defaults) }
    public func summary(in root: Root) -> String? { summarizer(root) }

    // MARK: Switches

    /// On or off and nothing else, so search can show the switch itself.
    public var isSwitch: Bool { switchReader != nil }
    /// `nil` when it is not a switch.
    public func isOn(in root: Root) -> Bool? { switchReader?(root) }
    /// Changes nothing when it is not a switch.
    public func setOn(_ isOn: Bool, in root: inout Root) { switchWriter?(&root, isOn) }

    /// Whether it has the same value in both.
    public func hasSameValue(in a: Root, and b: Root) -> Bool { equal(a, b) }
    /// Gives it the value it has in `source`.
    public func copy(from source: Root, to root: inout Root) { copier(source, &root) }
}

public extension YapSetting {
    func erased() -> AnyYapSetting<Root> { AnyYapSetting(self) }
}

// MARK: - Things That Are Not Settings

/// A row search can jump to that holds no value: a list, a guide, or something that deletes.
///
/// Forgetting the keyboard's dictionary, unpairing a Mac and deleting audio are these. They have no
/// value to put back, so no reset in the registry can reach them and no Undo is offered for them.
public struct YapSettingsDestination: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let keywords: [String]
    public let page: YapSettingsPage
    public let tier: YapSettingTier
    /// Deletes something for good, and asks first.
    public let isDestructive: Bool
    /// A whole page, found by its own name.
    public let isPage: Bool

    public init(
        id: String,
        title: String,
        keywords: [String] = [],
        page: YapSettingsPage,
        tier: YapSettingTier = .primary,
        isDestructive: Bool = false,
        isPage: Bool = false
    ) {
        self.id = id
        self.title = title
        self.keywords = keywords
        self.page = page
        self.tier = tier
        self.isDestructive = isDestructive
        self.isPage = isPage
    }

    public var breadcrumb: String { isPage ? title : tier.breadcrumb(page: page, title: title) }
}

// MARK: - Search

/// Something search found: the page to open, the row to pulse, and what to say it is.
public struct YapSettingsMatch: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case setting
        case destination
        case destructive
        case page
    }

    public let id: String
    public let title: String
    public let page: YapSettingsPage
    public let tier: YapSettingTier
    public let breadcrumb: String
    /// The heading it is under on its page.
    public let section: String?
    public let kind: Kind
    /// Higher is better. Only worth comparing within one search.
    public let score: Int

    /// The line under its title in the results: `Keyboard › Fine-Tune · Touch & Gestures`.
    public var location: String {
        guard kind != .page else { return "Settings" }
        let path = tier == .fineTune ? "\(page.title) › \(YapSettingTier.fineTuneTitle)" : page.title
        guard let section, section != page.title, section != title else { return path }
        return "\(path) · \(section)"
    }

    fileprivate func scored(_ score: Int) -> YapSettingsMatch {
        YapSettingsMatch(
            id: id, title: title, page: page, tier: tier, breadcrumb: breadcrumb, section: section,
            kind: kind, score: score)
    }
}

enum YapSettingsSearch {
    /// The words of `text`, without case, accents or punctuation.
    static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// One row's words, worked out once.
    struct Entry {
        let match: YapSettingsMatch
        let titleTokens: [String]
        /// The title run together, so `autocorrection` finds "Auto-Correction".
        let compactTitle: String
        let keywordTokens: [String]
        /// The words of the line under the title: its page, and the heading it is under there.
        let locationTokens: [String]

        init(match: YapSettingsMatch, keywords: [String]) {
            self.match = match
            titleTokens = YapSettingsSearch.tokens(match.title)
            compactTitle = titleTokens.joined()
            keywordTokens = keywords.flatMap(YapSettingsSearch.tokens)
            locationTokens = YapSettingsSearch.tokens("\(match.page.title) \(match.location)")
        }

        /// How well the row answers `query`, or `nil` when any of its words is not in the row.
        func score(_ query: [String]) -> Int? {
            var total = 0
            for word in query {
                let points = score(word: word)
                guard points > 0 else { return nil }
                total += points
            }
            // The whole title, or the start of it, beats the same words scattered about.
            if compactTitle == query.joined() {
                total += 200
            } else if startsTitle(query) {
                total += 50
            }
            // A page's own row, before the finer points of the same thing.
            return match.tier == .primary ? total + 25 : total
        }

        /// The title begins with these words; the last may be cut short, as it is while typing.
        private func startsTitle(_ query: [String]) -> Bool {
            guard let last = query.last, query.count <= titleTokens.count else { return false }
            return titleTokens.starts(with: query.dropLast()) && titleTokens[query.count - 1].hasPrefix(last)
        }

        private func score(word: String) -> Int {
            if titleTokens.contains(word) { return 100 }
            // As good as the title: `haptics` is Haptic Feedback before the rows under it. Between
            // equals the order of the registry decides.
            if keywordTokens.contains(word) { return 100 }
            if titleTokens.contains(where: { $0.hasPrefix(word) }) || compactTitle.hasPrefix(word) { return 60 }
            if keywordTokens.contains(where: { $0.hasPrefix(word) }) { return 40 }
            if locationTokens.contains(where: { $0.hasPrefix(word) }) { return 20 }
            return 0
        }
    }
}

// MARK: - Registry

public struct YapSettingsRegistry<Root> {
    /// In the order they are shown. Subtitles keep this order, and so do resets: a preset comes
    /// before the values it decides.
    public let settings: [AnyYapSetting<Root>]
    public let destinations: [YapSettingsDestination]
    private let index: [YapSettingsSearch.Entry]

    /// - Parameter sections: the heading each row is under on its page, by the row's ID.
    public init(
        settings: [AnyYapSetting<Root>],
        destinations: [YapSettingsDestination] = [],
        sections: [String: String] = [:]
    ) {
        self.settings = settings
        self.destinations = destinations
        index = settings.map { setting in
            .init(
                match: YapSettingsMatch(
                    id: setting.id, title: setting.title, page: setting.page, tier: setting.tier,
                    breadcrumb: setting.breadcrumb, section: sections[setting.id], kind: .setting, score: 0),
                keywords: setting.keywords)
        } + destinations.map { row in
            .init(
                match: YapSettingsMatch(
                    id: row.id, title: row.title, page: row.page, tier: row.tier,
                    breadcrumb: row.breadcrumb, section: sections[row.id],
                    kind: row.isPage ? .page : row.isDestructive ? .destructive : .destination, score: 0),
                keywords: row.keywords)
        }
        assert(Set(index.map(\.match.id)).count == index.count, "Two settings have the same id")
    }

    public func setting(id: String) -> AnyYapSetting<Root>? {
        settings.first { $0.id == id }
    }

    /// The settings of a page, or of one tier of it, in order.
    public func settings(on page: YapSettingsPage, tier: YapSettingTier? = nil) -> [AnyYapSetting<Root>] {
        settings.filter { $0.page == page && (tier == nil || $0.tier == tier) }
    }

    // MARK: Search

    /// The rows that answer `query`, best first. Every word has to be found, in the title, the
    /// keywords or where the row is, as a whole or as the start of one. A page's own rows have a
    /// head start on its Fine-Tune, and between equals the order of the registry decides.
    public func search(query: String, limit: Int = .max) -> [YapSettingsMatch] {
        let words = YapSettingsSearch.tokens(query)
        guard !words.isEmpty, limit > 0 else { return [] }
        let found = index.enumerated().compactMap { offset, entry in
            entry.score(words).map { (offset: offset, score: $0, match: entry.match) }
        }
        return found.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.match.tier != b.match.tier { return a.match.tier == .primary }
            return a.offset < b.offset
        }
        .prefix(limit)
        .map { $0.match.scored($0.score) }
    }

    // MARK: Changed

    /// The settings a reset of this page, or this tier of it, would change.
    public func modifiedSettings(
        for page: YapSettingsPage, tier: YapSettingTier? = nil, in root: Root, comparedTo defaults: Root
    ) -> [AnyYapSetting<Root>] {
        settings(on: page, tier: tier).filter {
            $0.resetsWithSection && $0.isModified(in: root, comparedTo: defaults)
        }
    }

    public func changedCount(
        for page: YapSettingsPage, tier: YapSettingTier? = nil, in root: Root, comparedTo defaults: Root
    ) -> Int {
        modifiedSettings(for: page, tier: tier, in: root, comparedTo: defaults).count
    }

    /// Whether to show the dot. For every page when `page` is left out.
    public func hasCustomizations(
        for page: YapSettingsPage? = nil, tier: YapSettingTier? = nil, in root: Root, comparedTo defaults: Root
    ) -> Bool {
        settings.contains {
            (page == nil || $0.page == page) && (tier == nil || $0.tier == tier)
                && $0.resetsWithSection && $0.isModified(in: root, comparedTo: defaults)
        }
    }

    /// `Fine-Tune`, or `Fine-Tune · 2 changed`.
    public func fineTuneLabel(for page: YapSettingsPage, in root: Root, comparedTo defaults: Root) -> String {
        let count = changedCount(for: page, tier: .fineTune, in: root, comparedTo: defaults)
        return count == 0 ? YapSettingTier.fineTuneTitle : "\(YapSettingTier.fineTuneTitle) · \(count) changed"
    }

    // MARK: Subtitles

    /// The line under a page's row: `System Glass · Balanced · Standard Autocorrect`. Its parts are
    /// always in the order of the registry, whatever was changed last. `nil` when there are none.
    public func pageSubtitle(for page: YapSettingsPage, in root: Root, maxParts: Int = 3) -> String? {
        let parts = settings.lazy
            .filter { $0.page == page }
            .compactMap { $0.summary(in: root) }
            .filter { !$0.isEmpty }
            .prefix(max(0, maxParts))
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Reset

    /// Resets a page, or one tier of it. Returns the Undo to offer, or `nil` when nothing changed.
    public func reset(
        page: YapSettingsPage, tier: YapSettingTier? = nil,
        in root: inout Root, to defaults: Root, at now: Date = Date()
    ) -> YapSettingsUndoSession<Root>? {
        reset(settings(on: page, tier: tier), in: &root, to: defaults, at: now)
    }

    /// Resets one row. Returns the Undo to offer, or `nil` when nothing changed, as for a row that
    /// no reset may touch.
    public func reset(
        id: String, in root: inout Root, to defaults: Root, at now: Date = Date()
    ) -> YapSettingsUndoSession<Root>? {
        reset(setting(id: id).map { [$0] } ?? [], in: &root, to: defaults, at: now)
    }

    private func reset(
        _ targets: [AnyYapSetting<Root>], in root: inout Root, to defaults: Root, at now: Date
    ) -> YapSettingsUndoSession<Root>? {
        let before = root
        for setting in targets
        where setting.resetsWithSection && setting.isModified(in: root, comparedTo: defaults) {
            setting.reset(in: &root, to: defaults)
        }
        return YapSettingsUndoSession(settings: settings, before: before, after: root, at: now)
    }
}

// MARK: - Undo

/// The Undo offered for six seconds after a reset.
///
/// It puts back the settings the reset changed, and only those, into the root as it is by then.
/// Anything else that happened meanwhile stays: a sync, a new pairing, a word added, or the
/// keyboard's dictionary being reset.
///
/// A class, so that everything holding it shares the one use and the one expiry.
public final class YapSettingsUndoSession<Root> {
    public static var lifetime: TimeInterval { 6 }

    public let startedAt: Date
    /// What the reset changed, in the order of the registry.
    public let restoredIDs: [String]
    public private(set) var isUsed = false
    /// Set for good the first time the session is asked at a moment outside its six seconds.
    public private(set) var isExpired = false

    /// The latest moment it was asked at. Its time never runs backwards from there.
    private var lastObservedAt: Date
    private let settings: [AnyYapSetting<Root>]
    private let before: Root

    /// `nil` when nothing in `settings` differs between `before` and `after`.
    public init?(settings: [AnyYapSetting<Root>], before: Root, after: Root, at now: Date = Date()) {
        // Compared, not taken from the list that was reset: resetting a preset also moves the
        // values it decides.
        let changed = settings.filter { !$0.hasSameValue(in: before, and: after) }.map(\.id)
        guard !changed.isEmpty else { return nil }
        self.settings = settings
        self.before = before
        restoredIDs = changed
        startedAt = now
        lastObservedAt = now
    }

    public var expiresAt: Date { startedAt.addingTimeInterval(Self.lifetime) }

    /// Whether the offer still stands. Once it has lapsed, a clock set back does not revive it.
    public func canUndo(at now: Date = Date()) -> Bool {
        if now >= startedAt {
            lastObservedAt = max(lastObservedAt, now)
        } else {
            isExpired = true
        }
        if lastObservedAt >= expiresAt { isExpired = true }
        return !isUsed && !isExpired
    }

    /// Puts the settings back into `root`. Works once. Returns whether it did.
    @discardableResult
    public func undo(in root: inout Root, at now: Date = Date()) -> Bool {
        guard canUndo(at: now) else { return false }
        isUsed = true
        let current = root
        let restored = Set(restoredIDs)
        // Every setting is written, in order: putting a preset back moves the values it decides,
        // and those that were not reset have to end up where they are now.
        for setting in settings {
            setting.copy(from: restored.contains(setting.id) ? before : current, to: &root)
        }
        return true
    }
}
