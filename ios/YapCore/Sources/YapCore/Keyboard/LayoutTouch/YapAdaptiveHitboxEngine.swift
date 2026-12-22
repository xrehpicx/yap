import CoreGraphics
import Foundation

// Decides which key a finger that lands near a boundary meant. Geometry comes first and
// almost always decides alone; only a touch in the sliver between two letters can be tipped
// toward the letter English makes likelier, or toward the key this user's thumb tends to
// miss that way. It is all arithmetic on a table of 728 bytes and the 52 small numbers of a
// `YapThumbDriftProfile`: nothing is learned or stored here.

/// How likely each letter is in English, alone and after another letter.
public enum YapEnglishLetterModel {
    /// Log-probabilities are stored in steps of this size, from 0 down to `floor`.
    public static let step: Double = 0.25
    /// Nothing is less likely than this, as far as the table goes.
    public static let floor: Double = -6

    /// One byte per letter `a` to `z`: `A` is log-probability 0, each next letter one
    /// `step` lower, `Y` the floor.
    static let unigram = "KRPOJQQLKYTNPLKQYMMJNTPYOY"
    /// The first letter of a word.
    static let initial = "JNMOQOQNJVUPNOMNYPLIPTLYMY"
    /// The next letter, given the one before it: row `a` to `z`, column `a` to `z`.
    static let bigram: [String] = [
        "YNNOYVRSPYQJPGYRYJKHSNYYNY", // a
        "KWWYEYYYMRYIYYJYYNSYIYYYLY", // b
        "GYRYJYYINYLOYYGXYNXJNYYYTY", // c
        "LWYQGYXYHYYPXPEYYQOYOYYYQY", // d
        "LXNKMQTXTYYMOJTRWGJKXPTOOY", // e
        "NYYYKLYYHYYOYYEYYJXNLYYYSY", // f
        "MYYYGYSIKYYOUPGYYKOWMYYYTY", // g
        "GYYYDYYYIYYYYYKYYTYPYYYYQY", // h
        "QSMORNOYYYQMMGMTYQHHYQYVYU", // i
        "NYYYIYYYUYYYYYJYYYYYBYYYYY", // j
        "JYYYDYYYKYYTYGUYYYLWVYWYVY", // k
        "KYYLGWYYIYUGYYJTYVQQPXUYJY", // l
        "HPYYEYYYLYYWQXJLYYRYOYYYJY", // m
        "NYNHJTIYNYORYVHXYYMHTVYYQY", // n
        "XSQOWLSTRYRPLIOPYJQLFQLYYY", // o
        "JYYYGYTLMYYIWYJMYIQMNYYYQY", // p
        "YYYYYYYYYYYSYYYYYYYYAYYYYY", // q
        "KWSREWSYJYROPPJUYOMOQWYYNY", // r
        "MYOYGYYKKYTSSUIOYYKGLXWYQY", // s
        "MYUYJXYDKYYSYYHYYONQRYUYSY", // t
        "PQOSOWOYPYYJNJXLYHHHYYYYVY", // u
        "IYYYBYYYKYYYXYPYYYYYYYYYYY", // v
        "HYYYGYYFHYYYYPKYYSUYYYYYYY", // w
        "HYMYJXYUJYYYTYRHYYOFVYYVQY", // x
        "USVWKYYYUYYSRSBPYUNPYYYYYY", // y
        "IYYYDYYYIYYSYYJYYYYYWYYYJO"  // z
    ]

    private static let unigramBytes = Array(unigram.utf8)
    private static let initialBytes = Array(initial.utf8)
    private static let bigramBytes = bigram.map { Array($0.utf8) }

    /// Bytes the tables take.
    public static var tableByteCount: Int {
        unigramBytes.count + initialBytes.count + bigramBytes.reduce(0) { $0 + $1.count }
    }

    /// 0 for `a` through 25 for `z`, either case. Nil for anything else.
    static func index(of character: Character) -> Int? {
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case 97...122: return Int(ascii) - 97
        case 65...90: return Int(ascii) - 65
        default: return nil
        }
    }

    private static func decode(_ byte: UInt8) -> Double {
        max(-Double(Int(byte) - 65) * step, floor)
    }

    /// Log-probability of `letter` anywhere in English text.
    public static func unigramLogProbability(of letter: Character) -> Double {
        guard let index = index(of: letter) else { return floor }
        return decode(unigramBytes[index])
    }

    /// Log-probability of `letter` given the character typed just before it: after a
    /// letter, how often the pair occurs; at the start of a word (nothing before, or a
    /// space or punctuation), how often words begin with it; after anything else, how
    /// common the letter is on its own.
    public static func logProbability(of letter: Character, after previous: Character?) -> Double {
        guard let index = index(of: letter) else { return floor }
        guard let previous else { return decode(initialBytes[index]) }
        if let row = self.index(of: previous) {
            return decode(bigramBytes[row][index])
        }
        if previous.isNumber || previous.isLetter {
            return decode(unigramBytes[index])
        }
        return decode(initialBytes[index])
    }
}

/// Where the word being typed stands, for Space's upper edge.
public enum YapHitboxWordState: String, Sendable {
    /// Nothing is known, or no word is in progress. Space keeps its ordinary edge.
    case unknown
    /// What has been typed is a whole, valid word: Space is likely next.
    case completeValidWord
    /// What has been typed is not yet a word: another letter is likely next.
    case incompletePrefix
}

/// What the hitbox engine may know about the field and the text before the cursor.
public struct YapAdaptiveHitboxContext: Equatable, Sendable {
    public var keyboardType: YapKeyboardType
    /// A password or other secure field.
    public var isSecure: Bool
    /// A field that only takes plain ASCII, such as a username or a code.
    public var isStrictASCII: Bool
    /// False when the field sets `autocorrectionType = .no`.
    public var autocorrectionEnabled: Bool
    /// The character just before the cursor. Nil at the start of the field.
    public var previousCharacter: Character?
    public var wordState: YapHitboxWordState
    /// Where this user's thumbs land on each letter.
    public var thumbDrift: YapThumbDriftProfile

    public init(
        keyboardType: YapKeyboardType = .default,
        isSecure: Bool = false,
        isStrictASCII: Bool = false,
        autocorrectionEnabled: Bool = true,
        previousCharacter: Character? = nil,
        wordState: YapHitboxWordState = .unknown,
        thumbDrift: YapThumbDriftProfile = .neutral
    ) {
        self.keyboardType = keyboardType
        self.isSecure = isSecure
        self.isStrictASCII = isStrictASCII
        self.autocorrectionEnabled = autocorrectionEnabled
        self.previousCharacter = previousCharacter
        self.wordState = wordState
        self.thumbDrift = thumbDrift
    }

    /// Geometry only, whatever the layout.
    public static let geometricOnly = YapAdaptiveHitboxContext(autocorrectionEnabled: false)
}

/// Which key a touch-down resolved to, and why.
public struct YapHitboxResolution: Equatable, Sendable {
    public enum Reason: String, Sendable {
        /// Adaptive scoring is off here: plain geometry.
        case geometric
        /// The touch was in the middle of the key, which always wins.
        case core
        /// Scored against its neighbours and the geometric key held.
        case scoredGeometric
        /// Scored against its neighbours and a likelier neighbour won.
        case scoredNeighbor
        /// Space's upper edge moved for the word being typed.
        case spaceEdge
    }

    /// The key the touch counts as. Nil only when the layout has no keys.
    public var key: YapKeySpec?
    /// The key plain geometry would have given.
    public var geometricKeyID: YapKeyID?
    public var reason: Reason

    public init(key: YapKeySpec?, geometricKeyID: YapKeyID?, reason: Reason) {
        self.key = key
        self.geometricKeyID = geometricKeyID
        self.reason = reason
    }

    /// Whether anything but plain geometry decided.
    public var isAdapted: Bool {
        key?.id != geometricKeyID
    }
}

public enum YapAdaptiveHitboxEngine {
    /// The middle of a key, as a share of its width and height, where it always wins.
    public static let coreFraction: CGFloat = 0.5
    /// How near a neighbour's keycap must be to be looked at.
    public static let neighborRadius: CGFloat = 14
    /// How near a neighbour's keycap must be to win.
    public static let neighborWinDistance: CGFloat = 4.5
    public static let horizontalSpread: CGFloat = 0.55
    public static let verticalSpread: CGFloat = 0.50
    public static let languageWeight: Double = 0.22
    /// How far Space's upper edge rises after a whole word.
    public static let spaceExpansion: CGFloat = 2.5
    /// How far Space's upper edge drops in the middle of a word.
    public static let spaceRetreat: CGFloat = 1.5

    /// Whether language may tip a touch here: only the letter layer of an ordinary text
    /// field with autocorrection on. Never in URL, email, number, secure or ASCII-only
    /// fields, and never on the numbers, symbols or keypad layers.
    public static func isEnabled(context: YapAdaptiveHitboxContext, snapshot: YapKeyLayoutSnapshot) -> Bool {
        guard snapshot.layer == .letters, !snapshot.isCollapsed else { return false }
        guard context.keyboardType.allowsAdaptiveHitboxes, snapshot.keyboardType.allowsAdaptiveHitboxes else { return false }
        guard !context.isSecure, !context.isStrictASCII, context.autocorrectionEnabled else { return false }
        return true
    }

    /// `S = -0.5 * ((dx / (0.55 * W))² + (dy / (0.50 * H))²) + 0.22 * clamp(logP, -6, 0)`,
    /// with `dx`, `dy` measured from the keycap's centre and `W`, `H` its size.
    public static func score(point: CGPoint, key: YapKeySpec, logProbability: Double) -> Double {
        let cap = key.visualFrame
        let dx = Double((point.x - cap.midX) / (horizontalSpread * max(cap.width, 1)))
        let dy = Double((point.y - cap.midY) / (verticalSpread * max(cap.height, 1)))
        let clamped = min(max(logProbability, YapEnglishLetterModel.floor), 0)
        return -0.5 * (dx * dx + dy * dy) + languageWeight * clamped
    }

    /// The same score, measured from where this user's thumb lands on the key. `offset` is
    /// in points.
    static func score(point: CGPoint, key: YapKeySpec, offset: CGPoint, logProbability: Double) -> Double {
        score(
            point: CGPoint(x: point.x - offset.x, y: point.y - offset.y), key: key, logProbability: logProbability
        )
    }

    /// The middle half of a keycap.
    public static func core(of key: YapKeySpec) -> CGRect {
        let cap = key.visualFrame
        return cap.insetBy(dx: cap.width * (1 - coreFraction) / 2, dy: cap.height * (1 - coreFraction) / 2)
    }

    /// The key a finger landing at `point` meant. For `touchesBegan` only: a finger that
    /// is already down and sliding is followed by geometry alone.
    public static func resolveTouchDown(
        at point: CGPoint,
        in snapshot: YapKeyLayoutSnapshot,
        context: YapAdaptiveHitboxContext
    ) -> YapHitboxResolution {
        guard let geometric = snapshot.hitKey(at: point) else {
            return YapHitboxResolution(key: nil, geometricKeyID: nil, reason: .geometric)
        }
        guard isEnabled(context: context, snapshot: snapshot) else {
            return YapHitboxResolution(key: geometric, geometricKeyID: geometric.id, reason: .geometric)
        }
        let location = snapshot.clampedToDeck(point)

        // Space's upper edge first: it decides which row the touch is in at all.
        var base = geometric
        var movedEdge = false
        if let space = snapshot.key(.space), location.x >= space.hitFrame.minX, location.x < space.hitFrame.maxX {
            let edge = space.hitFrame.minY
            switch context.wordState {
            case .completeValidWord where location.y < edge && location.y >= edge - spaceExpansion:
                return YapHitboxResolution(key: space, geometricKeyID: geometric.id, reason: .spaceEdge)
            case .incompletePrefix where location.y >= edge && location.y < edge + spaceRetreat:
                if let above = snapshot.hitKey(at: CGPoint(x: location.x, y: edge - 0.01)), above.id != space.id {
                    base = above
                    movedEdge = true
                }
            default:
                break
            }
        }

        guard base.isLetter else {
            return YapHitboxResolution(key: base, geometricKeyID: geometric.id, reason: movedEdge ? .spaceEdge : .geometric)
        }
        if core(of: base).contains(location) {
            return YapHitboxResolution(key: base, geometricKeyID: geometric.id, reason: .core)
        }

        func logProbability(_ key: YapKeySpec) -> Double {
            guard let letter = key.output?.first else { return YapEnglishLetterModel.floor }
            return YapEnglishLetterModel.logProbability(of: letter, after: context.previousCharacter)
        }
        // The middle of a key has already won above, whatever the drift: it only moves the
        // line between two neighbours.
        let pitch = context.thumbDrift.isNeutral ? 0 : snapshot.letterPitch ?? 0
        func offset(_ key: YapKeySpec) -> CGPoint {
            guard pitch > 0, let letter = key.output?.first else { return .zero }
            let drift = context.thumbDrift.drift(for: letter)
            return CGPoint(x: CGFloat(drift.dx) * pitch, y: CGFloat(drift.dy) * pitch)
        }
        var best = base
        var bestScore = score(
            point: location, key: base, offset: offset(base), logProbability: logProbability(base)
        )
        let maxDist = min(neighborRadius, neighborWinDistance)
        let maxDistSq = maxDist * maxDist
        let keys = snapshot.keys
        for index in snapshot.letterKeyIndices {
            let candidate = keys[index]
            if candidate.id == base.id { continue }
            let distSq = YapKeyLayoutSnapshot.distanceSquared(from: location, to: candidate.visualFrame)
            // Looked at within 14 pt, but only allowed to win from within 4.5 pt.
            guard distSq <= maxDistSq else { continue }
            let candidateScore = score(
                point: location, key: candidate, offset: offset(candidate), logProbability: logProbability(candidate)
            )
            if candidateScore > bestScore {
                best = candidate
                bestScore = candidateScore
            }
        }
        let reason: YapHitboxResolution.Reason
        if best.id != base.id {
            reason = .scoredNeighbor
        } else {
            reason = movedEdge ? .spaceEdge : .scoredGeometric
        }
        return YapHitboxResolution(key: best, geometricKeyID: geometric.id, reason: reason)
    }
}
