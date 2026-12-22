import Foundation

// Capitals that came from the Shift key and not from the user: two at the start of a word, a
// word typed with Caps Lock the wrong way round, and a capital put back after it was refused.

/// A word with its capitals put right.
public struct YapCapsFix: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Kind: String, Sendable {
        /// Shift was let go a letter too late: "THe".
        case doubleCapital
        /// Caps Lock was on and Shift turned it round: "tHE".
        case invertedCapsLock
    }

    public enum Confidence: String, Sendable {
        /// Replace the word when it is finished.
        case apply
        /// Only suggest it. A name Yap does not know can look like this: "eBPF".
        case offer
    }

    public var replacement: String
    public var kind: Kind
    public var confidence: Confidence
    /// Turn Caps Lock off, or the next word comes out the same way.
    public var releasesCapsLock: Bool

    public init(replacement: String, kind: Kind, confidence: Confidence, releasesCapsLock: Bool) {
        self.replacement = replacement
        self.kind = kind
        self.confidence = confidence
        self.releasesCapsLock = releasesCapsLock
    }

    public var redactedSummary: String {
        "YapCapsFix(\(kind.rawValue), \(confidence.rawValue), releases Caps Lock: \(releasesCapsLock))"
    }
}

/// Puts accidental capitals right, and remembers where the user would not have one.
public struct YapCapsRecoveryEngine: Equatable, Sendable {
    public init() {}

    // MARK: Words

    /// Words whose capitals look like a slip and are not. What `fix` would leave alone anyway,
    /// such as "HTML", "PhD" and "McDonalds", is not listed.
    static let deliberateCapitals: Set<String> = [
        // Two capitals, then small letters.
        "MHz", "GHz", "THz", "KHz", "MBps", "GBps", "KBps", "DMed", "DMing", "IDed", "IDing", "OKed", "OKing",
        "OAuth", "VMware", "BSc", "MSc", "BTech", "MTech", "BCom", "MCom", "BEd", "MEd", "BPharm",
        "DSouza", "DCosta", "DMello", "DCruz", "OReilly", "TShirt", "TShirts", "ECommerce", "XRay",
        "CCed", "CCing", "ODed", "OSes", "IPhone", "IPad", "IPod", "IMac", "IOs", "NYc",
        // One small letter, then capitals.
        "iOS", "iPHONE", "iPAD", "iMAC", "iOT", "eBAY", "eSIM", "eGFR", "eBPF", "eID", "gRPC", "mRNA", "tRNA",
        "rRNA", "cDNA", "kWH", "mAH", "pH", "dB", "kB", "kW", "kV", "kN", "kJ", "mA", "mV", "mW", "mL", "mM",
        "nM", "nVIDIA", "aWS", "uSD", "vLLM", "xAI", "tvOS", "xKCD"
    ]
    /// "TVs" and "PCs" are plurals of initials. These three-letter words are not.
    private static let shortWordsInS: Set<String> = [
        "his", "was", "its", "has", "yes", "gas", "bus", "les", "des", "las", "los", "mes", "ses"
    ]

    /// What `word` should have been, or `nil` when its capitals are fine.
    ///
    /// - Parameters:
    ///   - word: One word, with no spaces or punctuation round it.
    ///   - isCapsLockOn: Caps Lock is on now. An inverted word is then certain, and otherwise
    ///     only offered.
    ///   - protectedWords: Words to leave alone, written exactly so: vocabulary, learned terms,
    ///     and a fix the user has undone.
    public static func fix(
        for word: String, isCapsLockOn: Bool = false, protectedWords: Set<String> = []
    ) -> YapCapsFix? {
        guard word.allSatisfy({ $0.isLetter || YapTextClass.isApostrophe($0) }),
              !deliberateCapitals.contains(word), !protectedWords.contains(word)
        else { return nil }
        let letters = word.filter(\.isLetter)
        guard letters.count >= 2, let first = letters.first else { return nil }

        if first.isLowercase, letters.dropFirst().allSatisfy(\.isUppercase) {
            // Two letters are too few to go by, unless Caps Lock is there to explain them.
            guard letters.count > 2 || isCapsLockOn else { return nil }
            return YapCapsFix(
                replacement: capitalized(word), kind: .invertedCapsLock,
                confidence: isCapsLockOn ? .apply : .offer, releasesCapsLock: true
            )
        }

        let characters = Array(word)
        guard characters.count >= 3, characters[0].isUppercase, characters[1].isUppercase,
              characters[2].isLowercase, letters.dropFirst(2).allSatisfy(\.isLowercase)
        else { return nil }
        if characters.count == 3, characters[2] == "s", !shortWordsInS.contains(word.lowercased()) { return nil }
        return YapCapsFix(
            replacement: capitalized(word), kind: .doubleCapital, confidence: .apply, releasesCapsLock: false
        )
    }

    private static func capitalized(_ word: String) -> String {
        word.prefix(1).uppercased() + word.dropFirst().lowercased()
    }

    // MARK: Refused capitals

    private enum Step: Equatable, Sendable {
        case capitalTyped(YapPolishTextPosition)
        case capitalDeleted(YapPolishTextPosition)
    }

    /// Places remembered at once.
    static let overrideLimit = 8

    private var step: Step?
    private var overrides: [YapPolishTextPosition] = []

    /// A letter went in.
    ///
    /// - Parameters:
    ///   - contextBefore: The text before the letter.
    ///   - wasAutoCapitalized: The letter is a capital because Shift armed itself.
    public mutating func letterTyped(_ letter: Character, contextBefore: String, wasAutoCapitalized: Bool) {
        let position = YapPolishTextPosition(contextBefore)
        defer { step = wasAutoCapitalized && letter.isUppercase ? .capitalTyped(position) : nil }
        if letter.isUppercase {
            // A capital typed here after all: the refusal is taken back.
            overrides.removeAll { $0 == position }
        } else if letter.isLowercase, step == .capitalDeleted(position) {
            overrides.removeAll { $0 == position }
            overrides.append(position)
            if overrides.count > Self.overrideLimit { overrides.removeFirst() }
        }
    }

    /// One character was deleted.
    ///
    /// - Parameter contextAfterDelete: The text before the cursor now.
    public mutating func characterDeleted(contextAfterDelete: String) {
        let position = YapPolishTextPosition(contextAfterDelete)
        step = step == .capitalTyped(position) ? .capitalDeleted(position) : nil
    }

    /// Whether Shift must not arm itself here: the user has taken the capital out at this very
    /// place and typed a small letter instead.
    public func suppressesAutoCap(contextBefore: String) -> Bool {
        !overrides.isEmpty && overrides.contains(YapPolishTextPosition(contextBefore))
    }

    /// Anything else happened between the letters: the cursor moved, a word was inserted.
    /// Refused places are kept.
    public mutating func interrupted() {
        step = nil
    }

    /// Another field, or the message was sent and the field is empty again. Every place is
    /// forgotten: the start of the next message is not the start of the last one.
    public mutating func reset() {
        self = YapCapsRecoveryEngine()
    }
}
