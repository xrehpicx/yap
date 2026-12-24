import CoreGraphics
import Foundation

// What the parts of Silent & Fast Typing say to each other. Shorthand, Eyes-Free and Sensors are
// each a lane of their own: they know these types and nothing of one another.

// MARK: - The text

/// The text a lane works on. Made for one question and not kept.
public struct YapSilentContext: Equatable, Sendable, YapRedactedDebugOutput {
    /// Before the cursor, as far as it is known.
    public var before: String
    /// `before` begins where the field does.
    public var startsAtFieldStart: Bool
    public var hasSelection: Bool
    /// Return sends, searches or goes, and does not begin a new line.
    public var returnActs: Bool
    public var gate: YapSilentGate

    public init(
        before: String, startsAtFieldStart: Bool = true, hasSelection: Bool = false, returnActs: Bool = false,
        gate: YapSilentGate
    ) {
        self.before = before
        self.startsAtFieldStart = startsAtFieldStart
        self.hasSelection = hasSelection
        self.returnActs = returnActs
        self.gate = gate
    }

    /// The sentence the cursor is at the end of: always the exact end of `before`.
    public var openSentence: String {
        String(before.suffix(YapSentenceTape.sentenceLength(in: before)))
    }

    public var redactedSummary: String { "YapSilentContext(\(before.count) graphemes)" }
}

// MARK: - The lattice

/// One thing a typed token may have been short for.
public struct YapSilentReading: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Kind: String, Sendable {
        case asTyped
        case stub
        case telegraph
        case initial
        case spelling
        /// Heard, or read off lips.
        case heard
    }

    public var text: String
    public var kind: Kind
    /// How unlikely it is. 0 is certain; the readings of one token are compared by it.
    public var cost: Double

    public init(_ text: String, kind: Kind, cost: Double) {
        self.text = text
        self.kind = kind
        self.cost = cost
    }

    public var redactedSummary: String { "YapSilentReading(\(kind.rawValue), \(text.count) graphemes)" }
}

/// A run of text without spaces, and what it may stand for.
public struct YapSilentToken: Equatable, Sendable, YapRedactedDebugOutput {
    public var typed: String
    /// The spaces after it, exactly as they were typed.
    public var trailing: String
    public var readings: [YapSilentReading]

    public init(typed: String, trailing: String = "", readings: [YapSilentReading]? = nil) {
        self.typed = typed
        self.trailing = trailing
        self.readings = readings ?? [YapSilentReading(typed, kind: .asTyped, cost: 0)]
    }

    public var redactedSummary: String { "YapSilentToken(\(typed.count) graphemes, \(readings.count) readings)" }
}

/// A sentence as it was typed, tapped or heard, with everything each part may be. One lane fills
/// it and another decodes it.
public struct YapSentenceLattice: Equatable, Sendable, YapRedactedDebugOutput {
    /// Spaces before the first token.
    public var leading: String
    public var tokens: [YapSilentToken]

    public init(leading: String = "", tokens: [YapSilentToken]) {
        self.leading = leading
        self.tokens = tokens
    }

    /// `text` as it stands: each token read only as it was typed.
    public init(text: String) {
        leading = String(text.prefix { $0.isWhitespace })
        tokens = []
        var rest = text.dropFirst(leading.count)
        while !rest.isEmpty {
            let word = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(word.count)
            let space = rest.prefix { $0.isWhitespace }
            rest = rest.dropFirst(space.count)
            tokens.append(YapSilentToken(typed: String(word), trailing: String(space)))
        }
    }

    /// The text it was made from.
    public var source: String { leading + tokens.map { $0.typed + $0.trailing }.joined() }

    public var redactedSummary: String { "YapSentenceLattice(\(tokens.count) tokens)" }
}

/// A sentence that was read out of a lattice.
public struct YapSilentDecoding: Equatable, Sendable, YapRedactedDebugOutput {
    public struct Word: Equatable, Sendable, YapRedactedDebugOutput {
        public var text: String
        /// `nil` for a word nobody typed.
        public var typed: String?
        /// 0 to 1.
        public var confidence: Double
        /// What else it may be, likeliest first.
        public var alternates: [String]

        public init(_ text: String, typed: String?, confidence: Double = 1, alternates: [String] = []) {
            self.text = text
            self.typed = typed
            self.confidence = confidence
            self.alternates = alternates
        }

        /// The receipt tints it: it is not what was typed.
        public var isAdded: Bool { text != typed }

        public var redactedSummary: String { "Word(\(text.count) graphemes)" }
    }

    /// Under this a word is one to look at again.
    public static let doubtfulConfidence = 0.6

    public var text: String
    public var words: [Word]

    public init(text: String, words: [Word]) {
        self.text = text
        self.words = words
    }

    public func doubts(as reason: YapFaultLineCandidate.Reason) -> [YapFaultLineCandidate] {
        words.filter { $0.confidence < Self.doubtfulConfidence }
            .map { YapFaultLineCandidate(word: $0.text, reason: reason, alternates: $0.alternates) }
    }

    public var redactedSummary: String { "YapSilentDecoding(\(words.count) words)" }
}

public protocol YapSentenceDecoding: Sendable {
    /// `nil` when it comes to nothing but what was typed.
    func decode(_ lattice: YapSentenceLattice, in context: YapSilentContext) -> YapSilentDecoding?
}

/// The cheapest reading of each token by itself, with no thought for the words round it. It stands
/// in for Shorthand's decoder until that is there, and in tests.
public struct YapReferenceSentenceDecoder: YapSentenceDecoding {
    public init() {}

    public func decode(_ lattice: YapSentenceLattice, in context: YapSilentContext) -> YapSilentDecoding? {
        var text = lattice.leading
        var words: [YapSilentDecoding.Word] = []
        for token in lattice.tokens {
            // Of two that cost the same, the first.
            let ranked = token.readings.enumerated().sorted {
                ($0.element.cost, $0.offset) < ($1.element.cost, $1.offset)
            }.map(\.element)
            let best = ranked.first?.text ?? token.typed
            let margin = ranked.count > 1 ? ranked[1].cost - ranked[0].cost : 1
            words.append(YapSilentDecoding.Word(
                best, typed: token.typed, confidence: min(max(margin, 0), 1),
                alternates: ranked.dropFirst().map(\.text)
            ))
            text += best + token.trailing
        }
        guard text != lattice.source else { return nil }
        return YapSilentDecoding(text: text, words: words)
    }
}

// MARK: - The edit

/// Something in an edit that would change what is meant if it were wrong: a name, a time, a "not".
public struct YapSilentSafetyChip: Equatable, Identifiable, Sendable, YapRedactedDebugOutput {
    public enum Kind: String, Sendable {
        case name
        case time
        case negation
    }

    public let id: Int
    public var kind: Kind
    /// The word as it went in.
    public var word: String
    public var alternates: [String]

    public init(id: Int, kind: Kind, word: String, alternates: [String] = []) {
        self.id = id
        self.kind = kind
        self.word = word
        self.alternates = alternates
    }

    public var redactedSummary: String { "YapSilentSafetyChip(\(kind.rawValue))" }
}

/// Text that goes in at the cursor, in the place of what was typed for it.
public struct YapSilentEdit: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Commit: Equatable, Sendable {
        /// It goes in now, and one Delete puts back what was typed.
        case atOnce
        /// It was heard and not typed: it waits behind Insert and Discard.
        case staged
    }

    public var source: YapSilentFeature
    /// What is right before the cursor and goes. Empty for text that only goes in.
    public var replaced: String
    public var inserted: String
    public var commit: Commit
    public var words: [YapSilentDecoding.Word]
    public var doubts: [YapFaultLineCandidate]
    public var chips: [YapSilentSafetyChip]

    public init(
        source: YapSilentFeature, replacing replaced: String = "", with inserted: String, commit: Commit = .atOnce,
        words: [YapSilentDecoding.Word] = [], doubts: [YapFaultLineCandidate] = [], chips: [YapSilentSafetyChip] = []
    ) {
        self.source = source
        self.replaced = replaced
        self.inserted = inserted
        self.commit = commit
        self.words = words
        self.doubts = doubts
        self.chips = chips
    }

    /// There is something for it to do.
    public var changesText: Bool { !inserted.isEmpty && inserted != replaced }

    public var redactedSummary: String {
        "YapSilentEdit(\(source.rawValue), \(replaced.count) -> \(inserted.count) graphemes, \(doubts.count) doubts)"
    }
}

// MARK: - A lane

/// What a lane makes of an action.
public enum YapSilentAnswer: Equatable, Sendable {
    /// Nothing to do: the key goes on as it always did.
    case pass
    case edit(YapSilentEdit)
    /// It has something to show or to listen for: `start(_:in:)` is called once the finger has been
    /// taken from the keys.
    case start
}

/// Words that autocorrect leaves as they are, because they are short for something. Asked on the
/// queue the bar is worked out on as well.
public protocol YapSilentTokenGuard: Sendable {
    func protects(_ word: String) -> Bool
}

/// A key pressed while a lane has the keys to itself.
public struct YapSilentKeystroke: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Key: Equatable, Sendable {
        case text(String)
        case space
        case delete
        case `return`
    }

    public var key: Key
    /// Where the finger landed, in the deck's points.
    public var point: CGPoint
    public var time: TimeInterval

    public init(key: Key, point: CGPoint, time: TimeInterval) {
        self.key = key
        self.point = point
        self.time = time
    }

    public var redactedSummary: String { "YapSilentKeystroke" }
}

/// A finger on Reed's one row, which has gestures of its own.
public struct YapSilentTouch: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case began
        case moved
        case ended
        case cancelled
    }

    public var id: UInt64
    public var phase: Phase
    /// In the strip's points.
    public var point: CGPoint
    public var time: TimeInterval

    public init(id: UInt64, phase: Phase, point: CGPoint, time: TimeInterval) {
        self.id = id
        self.phase = phase
        self.point = point
        self.time = time
    }
}

/// One of the three parts of the suite, on the keyboard. It is only ever asked for what
/// `YapSilentGate` allows, and told to forget as soon as that closes.
@MainActor
public protocol YapSilentLane: AnyObject {
    /// The gestures and keys it answers to. With none the keyboard is as it was without it.
    var actions: Set<YapGestureAction> { get }
    /// It has to be told of every change of the text.
    var watchesText: Bool { get }
    /// A mode is latched, and what is typed is the lane's: `keyTyped(_:)`.
    var capturesKeys: Bool { get }
    /// The iPhone is at the user's ear: what touches the keys is no finger.
    var ignoresTouches: Bool { get }
    /// Built for `gate`, which has the user's switches. `nil` where nothing is protected.
    func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)?
    /// There is something behind the action's module on the bar just now.
    func offers(_ action: YapGestureAction, gate: YapSilentGate) -> Bool
    /// What it would do. It changes nothing yet: the finger may still turn out to type.
    func answer(to action: YapGestureAction, in context: YapSilentContext) -> YapSilentAnswer
    func start(_ action: YapGestureAction, in context: YapSilentContext)
    func textDidChange(in context: YapSilentContext)
    /// Returns whether it kept the key. One it did not is typed as usual.
    func keyTyped(_ stroke: YapSilentKeystroke) -> Bool
    /// Shown each finger on Reed before Reed is. Returns whether it kept it, which it then has to do
    /// until the finger lifts. Never one that landed in a private field, and after `forget()` no
    /// more of those that were down.
    func reedTouched(_ touch: YapSilentTouch) -> Bool
    /// The deck let go of every finger and will not tell of them lifting: a drawer or a panel opened
    /// over it, or the keyboard goes. What else the lane holds stays: `forget()` would close the panel
    /// that is just opening.
    func touchesWereDropped()
    /// Delete took it back, right after it went in.
    func editWasUndone(_ edit: YapSilentEdit)
    /// The keyboard came up, or Yap saved something: what is read from its files is read again,
    /// off the main thread.
    func reload()
    /// The field is another, the keyboard goes, or it may not go on here. No text is kept.
    func forget()
}

public extension YapSilentLane {
    var watchesText: Bool { false }
    var capturesKeys: Bool { false }
    var ignoresTouches: Bool { false }
    func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)? { nil }
    func offers(_ action: YapGestureAction, gate: YapSilentGate) -> Bool { false }
    func answer(to action: YapGestureAction, in context: YapSilentContext) -> YapSilentAnswer { .pass }
    func start(_ action: YapGestureAction, in context: YapSilentContext) {}
    func textDidChange(in context: YapSilentContext) {}
    func keyTyped(_ stroke: YapSilentKeystroke) -> Bool { false }
    func reedTouched(_ touch: YapSilentTouch) -> Bool { false }
    func touchesWereDropped() {}
    func editWasUndone(_ edit: YapSilentEdit) {}
    func reload() {}
    func forget() {}
}

// MARK: - Whole messages

/// Where the finger is on the Reply Pad: from No to Yes, and from Brief to Warm. -1 to 1 each.
public struct YapReplyStance: Equatable, Sendable {
    public static let neutral = YapReplyStance(agreement: 0, warmth: 0)

    public let agreement: Double
    public let warmth: Double

    public init(agreement: Double, warmth: Double) {
        self.agreement = YapBounds.clamp(agreement, to: -1...1, or: 0)
        self.warmth = YapBounds.clamp(warmth, to: -1...1, or: 0)
    }
}

/// A message to be written whole.
public enum YapSilentComposeRequest: Equatable, Sendable, YapPrivateContent {
    /// Gist: the fragments, in order.
    case gist(beats: [String])
    /// The Reply Pad.
    case reply(to: String, stance: YapReplyStance)

    public var feature: YapSilentFeature {
        switch self {
        case .gist: return .gist
        case .reply: return .replyPad
        }
    }

    public var draft: String {
        switch self {
        case .gist(let beats): return beats.joined(separator: "\n")
        case .reply: return ""
        }
    }

    public var transform: YapDraftTransform {
        switch self {
        case .gist: return .expandBeats
        case .reply(let message, let stance): return .reply(message: message, stance: stance)
        }
    }
}

/// Makes the prompt for a message. The lane that knows what is wanted has one, and the service that
/// runs the model is handed it.
public protocol YapSilentPromptBuilder: Sendable {
    func prompt(for request: YapSilentComposeRequest, privacyLockEnabled: Bool) -> Result<YapOnDevicePrompt, YapDraftRejection>
}

/// `YapDraftTasks`' own prompts.
public struct YapReferencePromptBuilder: YapSilentPromptBuilder {
    public init() {}

    public func prompt(
        for request: YapSilentComposeRequest, privacyLockEnabled: Bool
    ) -> Result<YapOnDevicePrompt, YapDraftRejection> {
        YapDraftTasks.prompt(draft: request.draft, transform: request.transform, privacyLockEnabled: privacyLockEnabled)
    }
}
