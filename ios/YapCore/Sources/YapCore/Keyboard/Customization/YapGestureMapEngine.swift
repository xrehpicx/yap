import CoreGraphics
import Foundation

// Gestures the user can give a meaning to: flicks on the big keys, taps with two fingers,
// and letters reached from a held Space. What each does is decided here; the keyboard
// carries it out.

// MARK: - The map

public enum YapKeyboardGesture: String, CaseIterable, Codable, Identifiable, Sendable {
    case spaceUp
    case spaceDown
    case spaceDoubleTap
    case deleteUp
    case deleteDown
    case returnHold
    case returnSlideUp
    case twoFingerTap
    case twoFingerDoubleTap
    case shiftFlickUp
    case twoFingerHold

    public var id: String { rawValue }
}

public enum YapGestureAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case undo
    case redo
    case paste
    case cycleCase
    case mic
    case drawer
    case dismiss
    case deleteSentence
    case restoreSentence
    case insertNewline
    // Silent & Fast Typing. Each does something only while its feature is on.
    case expand
    case gist
    case burst
    case replyPad
    case pocket
    /// The key does what it always did.
    case none

    public var id: String { rawValue }
}

/// Which gesture does what. Nothing is mapped until the user maps it, so every key starts out
/// as it always was.
public struct YapGestureMapConfig: Codable, Equatable, Sendable {
    public static let `default` = YapGestureMapConfig()
    /// One tap in Settings for all of them.
    public static let suggested = YapGestureMapConfig([
        .spaceUp: .drawer, .spaceDown: .dismiss, .deleteUp: .deleteSentence, .deleteDown: .restoreSentence,
        .returnSlideUp: .insertNewline, .twoFingerTap: .undo, .twoFingerDoubleTap: .redo, .shiftFlickUp: .cycleCase
    ])

    /// By raw value, so what a later build maps is kept.
    private var actions: [String: String]

    public init(_ actions: [YapKeyboardGesture: YapGestureAction] = [:]) {
        self.actions = [:]
        for (gesture, action) in actions { self[gesture] = action }
    }

    public init(from decoder: Decoder) throws {
        actions = try decoder.singleValueContainer().decode([String: String].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(actions)
    }

    public subscript(gesture: YapKeyboardGesture) -> YapGestureAction {
        get { actions[gesture.rawValue].flatMap(YapGestureAction.init(rawValue:)) ?? .none }
        set { actions[gesture.rawValue] = newValue == .none ? nil : newValue.rawValue }
    }

    public var isEmpty: Bool { YapKeyboardGesture.allCases.allSatisfy { self[$0] == .none } }
}

/// What the keyboard may do in this field.
public struct YapGestureContext: Equatable, Sendable {
    public var hasFullAccess: Bool
    public var isSensitiveField: Bool
    public var canUndo: Bool
    public var canRedo: Bool
    public var hasSelection: Bool
    public var canRestoreSentence: Bool

    public init(
        hasFullAccess: Bool = true, isSensitiveField: Bool = false, canUndo: Bool = true, canRedo: Bool = true,
        hasSelection: Bool = false, canRestoreSentence: Bool = true
    ) {
        self.hasFullAccess = hasFullAccess
        self.isSensitiveField = isSensitiveField
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.hasSelection = hasSelection
        self.canRestoreSentence = canRestoreSentence
    }
}

/// Tells a gesture from a finger's path, and what it does from the map.
public enum YapGestureResolver {
    /// How far a flick goes, in points.
    public static let flickDistance: CGFloat = 24
    /// A flick is within this of straight up or down. Along Space moves the cursor.
    public static let maximumAngleDegrees: CGFloat = 35
    public static let holdDuration: TimeInterval = 0.45
    public static let doubleTapInterval: TimeInterval = 0.32
    /// Two fingers this close together in time came down as one, and have to lift as soon.
    public static let twoFingerWindow: TimeInterval = 0.06
    public static let twoFingerTapDuration: TimeInterval = 0.25
    public static let tapSlop: CGFloat = 10

    /// The flick a finger that landed on `role` has made, `dx`, `dy` from there. `dy` grows
    /// downward. `nil` until it is one.
    public static func flick(from role: YapKeyRole, dx: CGFloat, dy: CGFloat) -> YapKeyboardGesture? {
        guard dx.isFinite, dy.isFinite, abs(dy) >= flickDistance,
              abs(dx) <= abs(dy) * tan(maximumAngleDegrees * .pi / 180) else { return nil }
        switch (role, dy < 0) {
        case (.space, true): return .spaceUp
        case (.space, false): return .spaceDown
        case (.delete, true): return .deleteUp
        case (.delete, false): return .deleteDown
        case (.return, true): return .returnSlideUp
        case (.shift, true): return .shiftFlickUp
        default: return nil
        }
    }

    /// Two fingers on letters that landed as one, and have both stayed where they were.
    public static func twoFingerHold(
        began first: TimeInterval, _ second: TimeInterval, now: TimeInterval, moved: CGFloat
    ) -> YapKeyboardGesture? {
        abs(first - second) <= twoFingerWindow && now - min(first, second) >= holdDuration && moved <= tapSlop
            ? .twoFingerHold : nil
    }

    /// Return, held where it was pressed.
    public static func hold(on role: YapKeyRole, for duration: TimeInterval, moved: CGFloat) -> YapKeyboardGesture? {
        role == .return && duration >= holdDuration && moved <= tapSlop ? .returnHold : nil
    }

    /// What Silent & Fast Typing puts on a gesture the user has not mapped. Worked out from its
    /// switches each time and never saved, so resetting either leaves nothing of it behind.
    ///
    /// Gist is on the slide up from Return, on holding Return where the slide has another job, and
    /// on neither where both have.
    public static func silentDefault(
        for gesture: YapKeyboardGesture, map: YapGestureMapConfig, silent: YapSilentTypingConfig
    ) -> YapGestureAction? {
        guard map[gesture] == .none else { return nil }
        switch gesture {
        case .spaceUp: return silent.isOn(.expand) ? .expand : nil
        case .returnSlideUp: return silent.isOn(.gist) ? .gist : nil
        case .returnHold:
            return silent.isOn(.gist) && map[.returnSlideUp] != .none && map[.returnSlideUp] != .gist ? .gist : nil
        case .twoFingerHold: return silent.isOn(.burst) ? .burst : nil
        case .spaceDown, .spaceDoubleTap, .deleteUp, .deleteDown, .twoFingerTap, .twoFingerDoubleTap, .shiftFlickUp:
            return nil
        }
    }

    /// Whose a gesture is: the user's own mapping first, then Silent & Fast Typing's, and
    /// otherwise the key's.
    public static func owner(
        of gesture: YapKeyboardGesture, map: YapGestureMapConfig, silent: YapSilentTypingConfig?
    ) -> YapGestureAction {
        guard map[gesture] == .none else { return map[gesture] }
        return silent.flatMap { silentDefault(for: gesture, map: map, silent: $0) } ?? .none
    }

    /// Whether Return is held to a tap: with Gist on it, a finger that slid some way and lifted
    /// meant Gist, and the fragments are not to be sent for it.
    public static func guardsReturn(map: YapGestureMapConfig, silent: YapSilentGate) -> Bool {
        silent.allows(YapSilentFeature.gist)
            && [.returnSlideUp, .returnHold].contains { owner(of: $0, map: map, silent: silent.config) == .gist }
    }

    /// What `gesture` does here. `nil` when the key should go on as it always did: nothing is
    /// mapped, or what is has nothing to do or may not be done in this field.
    ///
    /// - Parameter silent: Silent & Fast Typing. Without it none of its actions is done.
    public static func action(
        for gesture: YapKeyboardGesture, map: YapGestureMapConfig, context: YapGestureContext, silent: YapSilentGate? = nil
    ) -> YapGestureAction? {
        let action = owner(of: gesture, map: map, silent: silent?.config)
        switch action {
        case .none: return nil
        case .undo: return context.canUndo ? action : nil
        case .redo: return context.canRedo ? action : nil
        case .paste: return context.hasFullAccess ? action : nil
        case .cycleCase: return context.hasSelection && !context.isSensitiveField ? action : nil
        case .mic: return context.hasFullAccess && !context.isSensitiveField ? action : nil
        case .drawer: return context.isSensitiveField ? nil : action
        // What was in a password is neither read nor kept.
        case .deleteSentence: return context.isSensitiveField || context.hasSelection ? nil : action
        case .restoreSentence: return context.canRestoreSentence && !context.isSensitiveField ? action : nil
        case .dismiss, .insertNewline: return action
        case .expand, .gist, .burst, .replyPad, .pocket:
            return silent?.allows(action) == true && !context.isSensitiveField ? action : nil
        }
    }
}

/// Counts taps of two fingers, and of Space, to tell one from two.
public struct YapTapCounter: Equatable, Sendable {
    private var lastTap: TimeInterval?

    public init() {}

    /// A tap ended at `now`. Returns `true` when it is the second of two.
    public mutating func tapped(at now: TimeInterval) -> Bool {
        defer { lastTap = lastTap == nil ? now : nil }
        guard let lastTap else { return false }
        if now - lastTap <= YapGestureResolver.doubleTapInterval, now >= lastTap { return true }
        self.lastTap = nil
        return false
    }

    /// The first tap has waited long enough: it was only one.
    public mutating func isSingle(at now: TimeInterval) -> Bool {
        guard let lastTap, now - lastTap > YapGestureResolver.doubleTapInterval else { return false }
        self.lastTap = nil
        return true
    }

    /// Whether two touches were a tap of two fingers.
    public static func isTwoFingerTap(
        began first: TimeInterval, _ second: TimeInterval, ended: TimeInterval, moved: CGFloat
    ) -> Bool {
        abs(first - second) <= YapGestureResolver.twoFingerWindow
            && ended - min(first, second) <= YapGestureResolver.twoFingerTapDuration
            && moved <= YapGestureResolver.tapSlop
    }
}

// MARK: - Sentences

/// Takes out the sentence before the cursor and can put it back.
///
/// What it took is held in memory for the field it came from, and goes back only while the
/// text before the cursor is still what was left there. Tell the tape of either with
/// `YapTapeJournalEngine.noteTyping(deleted:inserted:)`, as for any other change, so its Undo
/// goes back over them as well.
public struct YapSentenceTape: Equatable, Sendable {
    public static let maximumSentences = 12
    /// How much text before the cursor is looked at for where the sentence began.
    static let window = 2_000
    private static let evidence = 48

    private struct Wipe: Equatable, Sendable {
        var text: String
        var tail: String
    }

    private var wipes: [Wipe] = []
    private var documentIdentifier: String?

    public init() {}

    public var canRestore: Bool { !wipes.isEmpty }

    /// How many characters back the sentence before the cursor begins. The spaces after a
    /// finished sentence go with it.
    public static func sentenceLength(in context: String) -> Int {
        let text = Array(context.suffix(window))
        var end = text.count
        while end > 0, text[end - 1].isWhitespace { end -= 1 }
        guard end > 0 else { return text.count }
        var start = end - 1
        while start > 0 {
            if text[start - 1].isWhitespace, !text[start].isWhitespace,
               YapAutoCapEvaluator.isSentenceStart(contextBefore: String(text[..<start]), startsAtFieldStart: true) {
                break
            }
            start -= 1
        }
        return text.count - start
    }

    /// - Returns: how many times to delete backward and what that takes out, or `nil` when
    ///   there is nothing before the cursor.
    public mutating func wipe(contextBefore context: String?, documentIdentifier: String?) -> (deleteCount: Int, removed: String)? {
        follow(documentIdentifier)
        guard let context, !context.isEmpty else { return nil }
        let length = Self.sentenceLength(in: context)
        let removed = String(context.suffix(length))
        // Two in a row go back in the order they were taken.
        wipes.append(Wipe(text: removed, tail: String(context.dropLast(length).suffix(Self.evidence))))
        if wipes.count > Self.maximumSentences { wipes.removeFirst() }
        return (length, removed)
    }

    /// The sentence taken last, to insert at the cursor. `nil`, with everything forgotten,
    /// when the text is no longer what was left.
    public mutating func restore(contextBefore context: String?, documentIdentifier: String?) -> String? {
        follow(documentIdentifier)
        guard let last = wipes.last else { return nil }
        let context = context ?? ""
        guard last.tail.isEmpty ? context.isEmpty : context.hasSuffix(last.tail) else {
            wipes = []
            return nil
        }
        wipes.removeLast()
        return last.text
    }

    public mutating func reset() {
        self = YapSentenceTape()
    }

    private mutating func follow(_ identifier: String?) {
        guard identifier != documentIdentifier else { return }
        wipes = []
        documentIdentifier = identifier
    }
}

/// Return, slid up: a new line in a field where Return sends.
public enum YapReturnSlide {
    /// U+2028. A text view breaks the line on it, and an app that sends when it sees `\n` go
    /// in does not see one.
    public static let lineSeparator = "\u{2028}"

    /// - Parameter actsOnReturn: the field's Return does something: Send, Search, Go.
    public static func newline(returnKeyType: YapReturnKeyType, keyboardType: YapKeyboardType = .default) -> String {
        switch returnKeyType.resolved(for: keyboardType) {
        case .default, .next, .continue: return "\n"
        case .go, .google, .join, .route, .search, .send, .yahoo, .done, .emergencyCall: return lineSeparator
        }
    }
}

// MARK: - Space-leader chords

/// What a letter reached from a held Space puts in.
public enum YapLeaderBinding: Equatable, Hashable, Sendable {
    /// The address saved for email fields.
    case email
    /// The user's postal address.
    case address
    /// The date and time, as the locale writes them.
    case timestamp
    case text(String)
    case snippet(UUID)
}

extension YapLeaderBinding: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, text, snippet
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "email": self = .email
        case "address": self = .address
        case "timestamp": self = .timestamp
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "snippet": self = .snippet(try c.decode(UUID.self, forKey: .snippet))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown binding")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .email: try c.encode("email", forKey: .kind)
        case .address: try c.encode("address", forKey: .kind)
        case .timestamp: try c.encode("timestamp", forKey: .kind)
        case .text(let text):
            try c.encode("text", forKey: .kind)
            try c.encode(text, forKey: .text)
        case .snippet(let id):
            try c.encode("snippet", forKey: .kind)
            try c.encode(id, forKey: .snippet)
        }
    }
}

public struct YapSpaceLeaderConfig: Codable, Equatable, Sendable {
    public static let `default` = YapSpaceLeaderConfig()
    public static let defaultBindings: [String: YapLeaderBinding] = ["e": .email, "a": .address, "t": .timestamp]

    public var isEnabled: Bool
    /// By lowercase letter.
    public private(set) var bindings: [String: YapLeaderBinding]
    /// What `.address` types. Empty until the user writes one.
    public var address: String

    public init(
        isEnabled: Bool = false, bindings: [String: YapLeaderBinding] = YapSpaceLeaderConfig.defaultBindings, address: String = ""
    ) {
        self.isEnabled = isEnabled
        self.bindings = [:]
        self.address = address
        for (letter, binding) in bindings { bind(letter, to: binding) }
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, bindings, address
    }

    private struct Entry: Codable {
        var letter: String
        var binding: YapLeaderBinding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let entries: [Entry]? = c.contains(.bindings) ? c.list(.bindings, or: []) : nil
        self.init(
            isEnabled: c.value(.isEnabled, or: false),
            bindings: entries.map { Dictionary($0.map { ($0.letter, $0.binding) }) { _, last in last } } ?? Self.defaultBindings,
            address: c.value(.address, or: "")
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(
            bindings.sorted { $0.key < $1.key }.map { Entry(letter: $0.key, binding: $0.value) }, forKey: .bindings
        )
        try c.encode(address, forKey: .address)
    }

    /// `nil` takes a letter's binding away.
    public mutating func bind(_ letter: String, to binding: YapLeaderBinding?) {
        let key = letter.lowercased()
        guard key.count == 1, key.first?.isLetter == true else { return }
        bindings[key] = binding
    }
}

/// Space, held, with the finger slid up on to a letter.
///
/// Along Space the finger moves the cursor, as it always has: whichever way it goes first
/// settles which of the two this is.
public struct YapSpaceLeaderChordEngine: Equatable, Sendable {
    /// How long Space is held before a letter counts. A flick up is a gesture of its own.
    public static let holdDelay: TimeInterval = 0.18
    /// Sideways travel, still over Space, that makes it the trackpad.
    static let trackpadTravel: CGFloat = 12
    /// How far over Space's keycap a finger has to be before it is on its way to a letter.
    static let departure: CGFloat = 6

    public enum State: Equatable, Sendable {
        case idle
        /// Down on Space, and not yet either.
        case armed
        /// It is moving the cursor. Not ours any more.
        case trackpad
        /// Among the letters, over this one if it is bound to something.
        case leading(letter: String?)
    }

    public private(set) var state: State = .idle
    public var config: YapSpaceLeaderConfig
    private var origin = CGPoint.zero
    private var beganAt: TimeInterval = 0

    public init(config: YapSpaceLeaderConfig = .default) {
        self.config = config
    }

    public mutating func began(at point: CGPoint, time: TimeInterval) {
        guard config.isEnabled, !config.bindings.isEmpty else { return }
        origin = point
        beganAt = time
        state = .armed
    }

    /// Returns the state after the move, for the keyboard to light the letter.
    @discardableResult
    public mutating func moved(to point: CGPoint, time: TimeInterval, in snapshot: YapKeyLayoutSnapshot) -> State {
        guard let space = snapshot.key(.space) else { return state }
        switch state {
        case .idle, .trackpad:
            break
        case .armed:
            if point.y < space.visualFrame.minY - Self.departure {
                if time - beganAt >= Self.holdDelay {
                    state = .leading(letter: letter(at: point, in: snapshot))
                } else {
                    // Too soon: a flick up, or a finger that slipped.
                    state = .idle
                }
            } else if abs(point.x - origin.x) >= Self.trackpadTravel {
                state = .trackpad
            }
        case .leading:
            state = .leading(letter: letter(at: point, in: snapshot))
        }
        return state
    }

    /// Space was held still long enough to be the canvas before the finger left it: going up is
    /// for the canvas now. A chord that has begun is not taken back.
    public mutating func canvasLatched() {
        if state == .armed { state = .trackpad }
    }

    private func letter(at point: CGPoint, in snapshot: YapKeyLayoutSnapshot) -> String? {
        guard let key = snapshot.hitKey(at: point), key.isLetter, let letter = key.output,
              config.bindings[letter] != nil else { return nil }
        return letter
    }

    /// The finger lifted. The binding it lifted on; `nil` for none, and then no space is
    /// typed either if it was among the letters.
    public mutating func ended() -> YapLeaderBinding? {
        defer { state = .idle }
        guard case .leading(let letter?) = state else { return nil }
        return config.bindings[letter]
    }

    public mutating func cancelled() {
        state = .idle
    }

    /// What a binding types. `nil` when it has nothing to: no address was written, or the
    /// snippet is gone.
    public static func text(
        for binding: YapLeaderBinding, config: YapSpaceLeaderConfig, savedEmail: String?, snippets: [YapSnippet],
        now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
    ) -> String? {
        func usable(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }
        switch binding {
        case .email: return usable(savedEmail)
        case .address: return usable(config.address)
        case .timestamp:
            return YapTriggerExpander(calendar: calendar, locale: locale)
                .expansion(of: YapTriggerExpander.DateTrigger.now.rawValue, at: now)
        case .text(let text): return usable(text)
        case .snippet(let id): return usable(snippets.first { $0.id == id && !$0.isDeleted }?.expansion)
        }
    }
}
