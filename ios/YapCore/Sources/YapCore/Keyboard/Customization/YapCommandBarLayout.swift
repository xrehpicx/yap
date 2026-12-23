import CoreGraphics
import Foundation

// The bar over the keys as a rail of modules the user orders and switches, and the things
// that live on it: the voice meter, the proof strip, the selection pills and the shelves.

// MARK: - Modules

public enum YapCommandBarModule: String, CaseIterable, Codable, Identifiable, Sendable {
    case mic
    case suggestions
    case tapeUndo
    case cursorNudge
    case snippets
    case catchUp
    case toneDial
    case mathResult
    case clipboardPeek
    case pocket
    case reply

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mic: return "Microphone"
        case .suggestions: return "Suggestions"
        case .tapeUndo: return "Tape Undo"
        case .cursorNudge: return "Cursor Nudge"
        case .snippets: return "Snippets"
        case .catchUp: return "Catch-Up"
        case .toneDial: return "Tone Dial"
        case .mathResult: return "Math Result"
        case .clipboardPeek: return "Clipboard Peek"
        case .pocket: return "Pocket"
        case .reply: return "Reply"
        }
    }

    /// Points it takes on the rail. The suggestions take what the others leave.
    var width: CGFloat {
        switch self {
        case .suggestions: return 0
        case .mic, .tapeUndo, .snippets, .catchUp, .pocket, .reply: return 40
        case .cursorNudge: return 72
        case .toneDial: return 64
        case .mathResult, .clipboardPeek: return 84
        }
    }

    /// Shows what was said, copied or saved: not under Privacy Lock.
    public var isPrivate: Bool {
        switch self {
        case .catchUp, .clipboardPeek, .pocket, .reply: return true
        case .mic, .suggestions, .tapeUndo, .cursorNudge, .snippets, .toneDial, .mathResult: return false
        }
    }

    /// Which go first on a bar too narrow for all of them. The microphone never goes.
    static let givesWayOrder: [YapCommandBarModule] = [
        .clipboardPeek, .cursorNudge, .toneDial, .catchUp, .reply, .pocket, .snippets, .tapeUndo, .mathResult
    ]
}

public struct YapCommandBarSlot: Codable, Equatable, Hashable, Sendable {
    public var module: YapCommandBarModule
    public var isOn: Bool

    public init(_ module: YapCommandBarModule, isOn: Bool = true) {
        self.module = module
        self.isOn = isOn
    }
}

/// The voice meter's look.
public enum YapWaveformInstrument: String, CaseIterable, Codable, Identifiable, Sendable {
    case vuNeedle
    case ledLadder
    case dotMatrix
    case oscilloscope
    case spinningPlatter

    public var id: String { rawValue }
}

/// The user's bar.
public struct YapCommandBarLayout: Codable, Equatable, Sendable {
    public static let `default` = YapCommandBarLayout()
    /// What the bar always had: the microphone and the suggestions, then the two extras.
    public static let defaultSlots: [YapCommandBarSlot] = [
        YapCommandBarSlot(.mic), YapCommandBarSlot(.suggestions), YapCommandBarSlot(.snippets), YapCommandBarSlot(.catchUp),
        YapCommandBarSlot(.tapeUndo, isOn: false), YapCommandBarSlot(.cursorNudge, isOn: false),
        YapCommandBarSlot(.toneDial, isOn: false), YapCommandBarSlot(.mathResult, isOn: false),
        YapCommandBarSlot(.clipboardPeek, isOn: false),
        YapCommandBarSlot(.pocket, isOn: false), YapCommandBarSlot(.reply, isOn: false)
    ]
    /// The suggestions are not squeezed under this.
    static let minimumSuggestionWidth: CGFloat = 132

    /// Every module once, in the order they stand.
    public private(set) var slots: [YapCommandBarSlot]
    /// `nil` is the waveform the bar has always drawn.
    public var waveform: YapWaveformInstrument?
    public var selectionPills: [YapSelectionPill]
    public var shelves: YapSnippetShelves
    public var drawerTabs: YapDrawerTabLayout
    /// The bar slims while the user is typing fast: `YapBreathingBar`.
    public var breathes: Bool
    /// The smiley button at the start of the bar for emoji, kaomoji, clipboard and stickers.
    public var showsDrawerKey: Bool

    public init(
        slots: [YapCommandBarSlot] = YapCommandBarLayout.defaultSlots,
        waveform: YapWaveformInstrument? = nil,
        selectionPills: [YapSelectionPill] = YapSelectionPill.defaults,
        shelves: YapSnippetShelves = YapSnippetShelves(),
        drawerTabs: YapDrawerTabLayout = YapDrawerTabLayout(),
        breathes: Bool = false,
        showsDrawerKey: Bool = true
    ) {
        self.slots = Self.complete(slots)
        self.waveform = waveform
        self.selectionPills = selectionPills.withoutRepeats
        self.shelves = shelves
        self.drawerTabs = drawerTabs
        self.breathes = breathes
        self.showsDrawerKey = showsDrawerKey
    }

    private enum CodingKeys: String, CodingKey {
        case slots, waveform, selectionPills, shelves, drawerTabs, breathes, showsDrawerKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            slots: c.list(.slots, or: Self.defaultSlots),
            waveform: c.value(.waveform, or: nil),
            selectionPills: c.list(.selectionPills, or: YapSelectionPill.defaults),
            shelves: c.value(.shelves, or: YapSnippetShelves()),
            drawerTabs: c.value(.drawerTabs, or: YapDrawerTabLayout()),
            breathes: c.value(.breathes, or: false),
            showsDrawerKey: c.value(.showsDrawerKey, or: true)
        )
    }

    /// Each module once. One that is missing, as one a later build adds is, goes at the end,
    /// switched off: a rail the user arranged does not change by itself.
    private static func complete(_ slots: [YapCommandBarSlot]) -> [YapCommandBarSlot] {
        var seen = Set<YapCommandBarModule>()
        var complete = slots.filter { seen.insert($0.module).inserted }
        for module in YapCommandBarModule.allCases where !seen.contains(module) {
            complete.append(YapCommandBarSlot(module, isOn: false))
        }
        return complete
    }

    public func isOn(_ module: YapCommandBarModule) -> Bool {
        slots.contains { $0.module == module && $0.isOn }
    }

    public mutating func set(_ module: YapCommandBarModule, isOn: Bool) {
        guard let index = slots.firstIndex(where: { $0.module == module }) else { return }
        slots[index].isOn = isOn
    }

    /// Moves a module to `index`, counted without it.
    public mutating func move(_ module: YapCommandBarModule, to index: Int) {
        guard let from = slots.firstIndex(where: { $0.module == module }) else { return }
        let slot = slots.remove(at: from)
        slots.insert(slot, at: min(max(index, 0), slots.count))
    }

    /// What there is to show right now, besides what is switched on.
    public struct Context: Equatable, Sendable {
        public var allowsSuggestions: Bool
        /// "Show Catch-Up and Snippets on the keyboard's bar".
        public var showsExtras: Bool
        public var isPrivacyLocked: Bool
        /// A password, a code or a card: nothing that remembers is on the bar.
        public var isSensitiveField: Bool
        public var canUndo: Bool
        public var hasMathResult: Bool
        public var hasClipboard: Bool
        /// There is a Pocket draft, and it may be shown.
        public var offersPocket: Bool
        /// There is a message to answer.
        public var offersReply: Bool

        public init(
            allowsSuggestions: Bool = true, showsExtras: Bool = true, isPrivacyLocked: Bool = false,
            isSensitiveField: Bool = false, canUndo: Bool = false, hasMathResult: Bool = false, hasClipboard: Bool = false,
            offersPocket: Bool = false, offersReply: Bool = false
        ) {
            self.allowsSuggestions = allowsSuggestions
            self.showsExtras = showsExtras
            self.isPrivacyLocked = isPrivacyLocked
            self.isSensitiveField = isSensitiveField
            self.canUndo = canUndo
            self.hasMathResult = hasMathResult
            self.hasClipboard = hasClipboard
            self.offersPocket = offersPocket
            self.offersReply = offersReply
        }
    }

    public func visibleModules(in context: Context) -> [YapCommandBarModule] {
        slots.filter { slot in
            guard slot.isOn, !(slot.module.isPrivate && (context.isPrivacyLocked || context.isSensitiveField)) else { return false }
            switch slot.module {
            case .mic, .cursorNudge: return true
            case .toneDial: return !context.isSensitiveField
            case .suggestions: return context.allowsSuggestions
            case .tapeUndo: return context.canUndo && !context.isSensitiveField
            case .snippets: return context.showsExtras && !context.isSensitiveField
            case .catchUp: return context.showsExtras
            case .mathResult: return context.hasMathResult
            case .clipboardPeek: return context.hasClipboard
            case .pocket: return context.offersPocket
            case .reply: return context.offersReply
            }
        }.map(\.module)
    }

    public struct Placement: Equatable, Sendable {
        public var module: YapCommandBarModule
        public var frame: CGRect
    }

    /// Where each module goes on a bar of this size. The suggestions take what is left; when
    /// that is too little, the modules that matter least go, one at a time.
    public func placements(in context: Context, size: CGSize, spacing: CGFloat = 6, inset: CGFloat = 6) -> [Placement] {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return [] }
        var modules = visibleModules(in: context)
        let room = size.width - 2 * inset
        func left(_ modules: [YapCommandBarModule]) -> CGFloat {
            room - modules.reduce(0) { $0 + $1.width } - CGFloat(max(modules.count - 1, 0)) * spacing
        }
        for module in YapCommandBarModule.givesWayOrder {
            let least = modules.contains(.suggestions) ? Self.minimumSuggestionWidth : 0
            guard left(modules) < least else { break }
            modules.removeAll { $0 == module }
        }
        let flexible = max(left(modules), 0)
        var x = inset
        return modules.map { module in
            let width = module == .suggestions ? flexible : module.width
            defer { x += width + spacing }
            return Placement(module: module, frame: CGRect(x: x, y: 0, width: width, height: size.height))
        }
    }
}

// MARK: - The voice meter

/// What a meter shows of the voice, whichever instrument draws it. Feed it the level as it
/// comes and read the instrument that is on.
public struct YapInstrumentMeter: Equatable, Sendable {
    public static let historyLength = 48
    /// A needle takes 0.3 s to come up, as a VU meter's does, and as long to fall.
    static let needleTime = 0.3 / 4.6
    /// The lamp that stays on at the loudest there was.
    static let peakFall = 0.45
    /// One turn at 33⅓.
    static let turnsPerSecond = 100.0 / 3 / 60

    /// 0 to 1.
    public private(set) var needle = 0.0
    public private(set) var peak = 0.0
    /// The newest last.
    public private(set) var history: [Double] = []
    /// Degrees, 0 to 360.
    public private(set) var platterAngle = 0.0

    public init() {}

    /// - Parameters:
    ///   - level: 0 to 1.
    ///   - interval: seconds since the last one.
    public mutating func advance(level: Double, by interval: TimeInterval) {
        let level = YapBounds.clamp(level, to: 0...1, or: 0)
        let interval = YapBounds.clamp(interval, to: 0...1, or: 0)
        needle += (level - needle) * (1 - exp(-interval / Self.needleTime))
        peak = max(level, peak - Self.peakFall * interval)
        history.append(level)
        if history.count > Self.historyLength { history.removeFirst(history.count - Self.historyLength) }
        // A little faster for a loud voice, so the platter is seen to hear it.
        platterAngle = (platterAngle + 360 * Self.turnsPerSecond * (1 + 0.15 * level) * interval)
            .truncatingRemainder(dividingBy: 360)
    }

    /// The needle's angle: -45° at rest and 45° at full.
    public var needleAngle: Double { -45 + 90 * needle }

    /// How many of `count` lamps are lit, and the one that marks the peak.
    public func ladder(of count: Int) -> (lit: Int, peak: Int?) {
        guard count > 0 else { return (0, nil) }
        let lit = Int((needle * Double(count)).rounded())
        let top = Int((peak * Double(count)).rounded())
        return (lit, top > lit ? top - 1 : nil)
    }

    /// Dots lit in each column of a matrix, the newest column last.
    public func matrix(columns: Int, rows: Int) -> [Int] {
        guard columns > 0, rows > 0 else { return [] }
        let recent = history.suffix(columns).map { Int(($0 * Double(rows)).rounded()) }
        return [Int](repeating: 0, count: columns - recent.count) + recent
    }

    /// A trace across the scope, -1 to 1: a wave as tall as the voice was at each place.
    public func trace(points: Int) -> [Double] {
        guard points > 1 else { return [] }
        return (0..<points).map { index in
            let place = Double(index) / Double(points - 1)
            let height: Double
            if history.count > 1 {
                let at = place * Double(history.count - 1)
                let low = Int(at), high = min(low + 1, history.count - 1)
                height = history[low] + (history[high] - history[low]) * (at - Double(low))
            } else {
                height = history.first ?? 0
            }
            // Still at both edges of the glass.
            return sin(place * .pi * 14) * sin(place * .pi) * height
        }
    }
}

// MARK: - Proof strip

/// A dictation that waits on the bar before it goes in: flick down to insert it, left to
/// throw it away, and tap a word to put another in its place.
public struct YapProofStrip: Equatable, Sendable {
    public static let flickDistance: CGFloat = 28

    public struct Word: Equatable, Identifiable, Sendable {
        public let id: Int
        /// With whatever punctuation is written against it.
        public internal(set) var text: String
        /// The space after it, exactly as it came.
        let trailing: String
    }

    public enum State: Equatable, Sendable {
        case empty
        case holding
        /// This word was tapped, and the bar offers others for it.
        case replacing(word: Int)
    }

    public enum Outcome: Equatable, Sendable {
        case none
        case insert(String)
        case discard(String)
    }

    public private(set) var state: State = .empty
    public private(set) var words: [Word] = []
    private var leading = ""
    /// The last one thrown away, until the next lands. Undo brings it back.
    public private(set) var discarded: String?

    public init() {}

    public var text: String { leading + words.map { $0.text + $0.trailing }.joined() }

    /// A dictation is ready. One that is already waiting goes in front of it.
    public mutating func land(_ text: String) {
        let whole: String
        if words.isEmpty {
            whole = text
        } else {
            let held = self.text
            whole = held.last?.isWhitespace == true || text.first?.isWhitespace == true ? held + text : held + " " + text
        }
        split(whole)
        discarded = nil
        state = words.isEmpty ? .empty : .holding
    }

    private mutating func split(_ text: String) {
        leading = String(text.prefix { $0.isWhitespace })
        words = []
        var rest = text.dropFirst(leading.count)
        while !rest.isEmpty {
            let word = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(word.count)
            let space = rest.prefix { $0.isWhitespace }
            rest = rest.dropFirst(space.count)
            words.append(Word(id: words.count, text: String(word), trailing: String(space)))
        }
    }

    /// A tap on a word opens its replacements, and a tap on it again closes them.
    public mutating func tapWord(_ id: Int) {
        guard state != .empty, words.indices.contains(id) else { return }
        state = state == .replacing(word: id) ? .holding : .replacing(word: id)
    }

    /// Puts `replacement` in the tapped word's place, with that word's punctuation and, for
    /// one that began with a capital, its capital.
    @discardableResult
    public mutating func replace(with replacement: String) -> Bool {
        guard case .replacing(let id) = state else { return false }
        let new = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { return false }
        let old = words[id].text
        let edges = YapVoiceMagicText.edgePunctuation
        let before = old.prefix { edges.contains($0) }
        let core = old.dropFirst(before.count)
        let after = String(core.reversed().prefix { edges.contains($0) }.reversed())
        let isCapital = core.first?.isUppercase == true && new.first?.isLowercase == true
        words[id].text = before + (isCapital ? new.prefix(1).uppercased() + new.dropFirst() : new) + after
        state = .holding
        return true
    }

    /// A finger was flicked across the strip. `dy` grows downward.
    public mutating func flick(dx: CGFloat, dy: CGFloat) -> Outcome {
        guard state != .empty, dx.isFinite, dy.isFinite else { return .none }
        if dy >= Self.flickDistance, dy > abs(dx) { return insert() }
        if -dx >= Self.flickDistance, -dx > abs(dy) { return discard() }
        return .none
    }

    public mutating func insert() -> Outcome {
        guard state != .empty else { return .none }
        let text = self.text
        clear()
        return .insert(text)
    }

    public mutating func discard() -> Outcome {
        guard state != .empty else { return .none }
        let text = self.text
        clear()
        discarded = text
        return .discard(text)
    }

    /// Puts back what was thrown away last.
    @discardableResult
    public mutating func restoreDiscarded() -> Bool {
        guard state == .empty, let text = discarded else { return false }
        land(text)
        return state != .empty
    }

    /// The keyboard left, or the field changed: nothing of it is kept.
    public mutating func reset() {
        clear()
        discarded = nil
    }

    private mutating func clear() {
        words = []
        leading = ""
        state = .empty
    }
}

// MARK: - Selection pills

/// What the bar offers while text is selected.
public enum YapSelectionPill: String, CaseIterable, Codable, Identifiable, Sendable {
    case cut
    case copy
    case cycleCase
    case bold
    case inlineCode
    case quote
    case bulletList
    case checklist
    case cleanLinks
    case speakEdit

    public static let defaults: [YapSelectionPill] = [.cut, .copy, .cycleCase, .bold, .bulletList, .speakEdit]

    public var id: String { rawValue }

    /// The edit `YapTextSuperpowersEngine` makes. `nil` for one that is not an edit.
    public var edit: YapSelectionEdit? {
        switch self {
        case .cut, .copy, .speakEdit: return nil
        case .cycleCase: return .cycleCase
        case .bold: return .bold
        case .inlineCode: return .inlineCode
        case .quote: return .wrap("\"")
        case .bulletList: return .bulletList
        case .checklist: return .checklist
        case .cleanLinks: return .cleanLinks
        }
    }

    /// Needs Full Access: the clipboard, or the microphone in Yap.
    public var needsFullAccess: Bool { self == .cut || self == .copy || self == .speakEdit }

    public static func offered(
        _ pills: [YapSelectionPill], selection: String?, hasFullAccess: Bool, isSensitiveField: Bool
    ) -> [YapSelectionPill] {
        guard let selection, !selection.isEmpty, !isSensitiveField else { return [] }
        return pills.filter { pill in
            guard hasFullAccess || !pill.needsFullAccess else { return false }
            return pill != .cleanLinks || selection.contains("://")
        }
    }
}

// MARK: - Shelves and drawers

/// The kinds of field that have a shelf of snippets of their own.
public enum YapSnippetPlace: String, CaseIterable, Codable, Hashable, Sendable {
    case chat
    case compose
    case search
    case email
    case web

    public init(
        keyboardType: YapKeyboardType, returnKeyType: YapReturnKeyType, contentKind: YapTextContentKind? = nil
    ) {
        switch YapFieldContextSpec.resolve(keyboardType: keyboardType, contentKind: contentKind).kind {
        case .email: self = .email
        case .url: self = .web
        case .text, .webSearch, .numpad:
            switch YapFieldStyleBucket(returnKeyType: returnKeyType, keyboardType: keyboardType) {
            case .chatSend: self = .chat
            case .composeReturn: self = .compose
            case .searchGo: self = .search
            }
        }
    }
}

/// Which snippets come first in which kind of field.
public struct YapSnippetShelves: Codable, Equatable, Sendable {
    public static let maximumPerShelf = 12

    /// By `YapSnippetPlace.rawValue`, so a kind of field a later build adds is kept.
    private var shelves: [String: [UUID]]

    public init(_ shelves: [YapSnippetPlace: [UUID]] = [:]) {
        self.shelves = [:]
        for (place, ids) in shelves { set(ids, for: place) }
    }

    public init(from decoder: Decoder) throws {
        shelves = try decoder.singleValueContainer().decode([String: [UUID]].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(shelves)
    }

    public func shelf(for place: YapSnippetPlace) -> [UUID] { shelves[place.rawValue] ?? [] }

    public mutating func set(_ ids: [UUID], for place: YapSnippetPlace) {
        let kept = Array(ids.withoutRepeats.prefix(Self.maximumPerShelf))
        shelves[place.rawValue] = kept.isEmpty ? nil : kept
    }

    /// The snippets to offer: the shelf's own in its order, then the rest as they were. A
    /// field with no shelf has all of them.
    public func snippets(for place: YapSnippetPlace, from all: [YapSnippet]) -> [YapSnippet] {
        let usable = all.filter { !$0.isDeleted }
        let shelf = shelf(for: place)
        let first = shelf.compactMap { id in usable.first { $0.id == id } }
        return first + usable.filter { !shelf.contains($0.id) }
    }
}

/// The drawers' tabs in the user's order, without the ones they put away.
public struct YapDrawerTabLayout: Codable, Equatable, Sendable {
    private var order: [String]
    private var hidden: [String]

    public init(order: [YapKeyboardDrawer] = YapKeyboardDrawer.allCases, hidden: [YapKeyboardDrawer] = []) {
        self.order = order.map(\.rawValue).withoutRepeats
        self.hidden = hidden.map(\.rawValue).withoutRepeats
    }

    private enum CodingKeys: String, CodingKey {
        case order, hidden
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        order = c.list(.order, or: YapKeyboardDrawer.allCases.map(\.rawValue)).withoutRepeats
        hidden = c.list(.hidden, or: []).withoutRepeats
    }

    /// All of them in order: one this layout has never heard of is last.
    public var all: [YapKeyboardDrawer] {
        let known = order.compactMap(YapKeyboardDrawer.init(rawValue:))
        return known + YapKeyboardDrawer.allCases.filter { !known.contains($0) }
    }

    public func isHidden(_ drawer: YapKeyboardDrawer) -> Bool { hidden.contains(drawer.rawValue) }

    /// The tabs to show. Privacy Lock takes the private ones away. There is always one: with
    /// all the others hidden, the first that may be shown is.
    public func tabs(isPrivacyLocked: Bool) -> [YapKeyboardDrawer] {
        let allowed = YapKeyboardDrawer.available(isPrivacyLocked: isPrivacyLocked)
        let offered = all.filter(allowed.contains)
        let shown = offered.filter { !isHidden($0) }
        return shown.isEmpty ? Array(offered.prefix(1)) : shown
    }

    public mutating func setHidden(_ isHidden: Bool, _ drawer: YapKeyboardDrawer) {
        hidden.removeAll { $0 == drawer.rawValue }
        if isHidden { hidden.append(drawer.rawValue) }
    }

    /// Moves a tab to `index`, counted without it.
    public mutating func move(_ drawer: YapKeyboardDrawer, to index: Int) {
        var order = all.map(\.rawValue)
        order.removeAll { $0 == drawer.rawValue }
        order.insert(drawer.rawValue, at: min(max(index, 0), order.count))
        self.order = order
    }
}

// MARK: - Breathing bar

/// How tall the bar is while the user types: slim through a burst of keys, and whole again as
/// soon as there is a pause to read it in.
public struct YapBreathingBar: Equatable, Sendable {
    /// Keys closer together than this are a burst once there are `burstKeys` of them.
    public static let burstInterval: TimeInterval = 0.28
    public static let burstKeys = 6
    /// How long after the last key the bar begins to come back, and how long it takes.
    public static let pause: TimeInterval = 0.6
    public static let transition: TimeInterval = 0.22
    /// How much of the bar is left at its slimmest.
    public static let slimFraction = 0.62

    private var lastKey: TimeInterval?
    private var run = 0
    /// When the present burst reached `burstKeys`.
    private var slimSince: TimeInterval?

    public init() {}

    public mutating func keyTyped(at now: TimeInterval) {
        guard now.isFinite else { return }
        let gap = lastKey.map { now - $0 }
        if let gap, gap >= 0, gap <= Self.burstInterval {
            run += 1
        } else if gap.map({ $0 < 0 || $0 > Self.pause }) ?? true {
            run = 1
            slimSince = nil
        }
        lastKey = now
        if run >= Self.burstKeys, slimSince == nil { slimSince = now }
    }

    public mutating func reset() {
        self = YapBreathingBar()
    }

    /// The bar's height at `now`, of `full`.
    public func height(full: CGFloat, at now: TimeInterval, reducesMotion: Bool = false) -> CGFloat {
        full * CGFloat(1 - (1 - Self.slimFraction) * slimness(at: now, reducesMotion: reducesMotion))
    }

    /// 0 for a whole bar to 1 for a slim one.
    func slimness(at now: TimeInterval, reducesMotion: Bool = false) -> Double {
        guard let slimSince, let lastKey, now.isFinite, now >= slimSince else { return 0 }
        let isBack = now - lastKey - Self.pause
        // Without motion it is one or the other.
        if reducesMotion { return isBack >= 0 ? 0 : 1 }
        let going = YapBounds.smoothstep(now - slimSince, from: 0, to: Self.transition)
        let coming = YapBounds.smoothstep(isBack, from: 0, to: Self.transition)
        return going * (1 - coming)
    }

    /// Whether the bar is still changing, and has to be asked again on the next frame.
    public func isMoving(at now: TimeInterval) -> Bool {
        guard let slimSince, let lastKey else { return false }
        return now - slimSince < Self.transition || now - lastKey < Self.pause + Self.transition
    }
}
