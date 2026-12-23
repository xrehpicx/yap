import Foundation

// Live ink: the words of a dictation, or of a rewrite that is only a suggestion yet, in the
// text field itself while they may still change. They go in as marked text, which the app
// underlines, and are replaced as a whole each time there are better ones.
//
// Not every app does with marked text what UIKit does. Some type each version after the one
// before. What an app shows is compared with what it was handed, and one that makes a mess of
// it is tidied up once and gets no more marked text: the words then go in when they are final,
// with Undo, as they always did.

/// The state of the marked text in one field, and what the app was seen to make of it.
///
/// It touches nothing: the typing session's coordinator hands the text to the app and tells this
/// what the app shows. What an app shows may be late, cut short or missing, and none of these
/// counts against it.
public struct YapLiveInkEngine: Sendable, YapRedactedDebugOutput {
    /// What the app shows, held against what it was handed.
    public enum Look: Equatable, Sendable {
        /// Nothing is being looked for.
        case idle
        /// It shows the words where they belong.
        case shown
        /// It shows an earlier state, only a part, or nothing. That says nothing against it.
        case unclear
        /// Something else is before the cursor: it moved, or the app changed the text. Said
        /// once as `.unclear` first, with `wantsAnotherLook`.
        case departed
        /// The versions stand one after another. Take the mark off, then look again: what is
        /// left is counted from what the app shows then.
        case mangled
        /// What an app that made a mess of it left behind is before the cursor, this many
        /// characters of it, and nothing else.
        case leftovers(Int)
        /// It is tidy again.
        case tidied
        /// The words went in and the app did not keep them. Delete this many characters and
        /// type the words.
        case lost(deleting: Int, typing: String)
    }

    private enum Phase: Equatable, Sendable {
        case idle
        /// Marked text is in the field.
        case live
        /// An app that cannot do it is being tidied up after.
        case tidying(looks: Int)
        /// The words are in for good. The app is looked at once more.
        case landed(at: TimeInterval)
    }

    /// Text before the marked text that is compared.
    static let baselineLimit = 48
    /// Versions that are remembered. A mess shows with the second or third.
    static let maximumVersions = 8
    static let maximumTidyingLooks = 4
    /// An app has had time to show the final words after this long.
    public static let settleInterval: TimeInterval = 0.35
    /// Cursor moves and rewritten text in one field before it gets no more marked text.
    static let maximumDepartures = 3
    static let maximumRefusedFields = 32

    private var phase = Phase.idle
    /// The end of the text before the marked text.
    private var baseline = ""
    /// `baseline` is all there is before it.
    private var startsAtFieldStart = false
    private var versions: [String] = []
    private var documentID: String?
    private var wasShown = false
    private var departuresInARow = 0
    /// What the marked text took the place of, to be put back if it is not wanted.
    public private(set) var original: String?
    /// Fields whose app made a mess of it, the last ones.
    private var refusedFields: [String?] = []
    private var departures: [String: Int] = [:]

    public init() {}

    /// Marked text is in the field, and is `text`.
    public var isLive: Bool { phase == .live }
    /// The marked text. Empty when there is none.
    public var text: String { isLive ? versions.last ?? "" : "" }
    /// The text before the marked text, as far as it is compared.
    var textBefore: String { baseline }
    var textBeforeStartsField: Bool { startsAtFieldStart }
    /// An app that made a mess of it has not been tidied up after yet.
    public var isTidying: Bool {
        if case .tidying = phase { return true }
        return false
    }
    /// The final words went in, and the app is still to be seen to have kept them.
    public var isSettling: Bool {
        if case .landed = phase { return true }
        return false
    }
    /// The app was seen to show marked text as it should.
    public var isProven: Bool { wasShown }
    /// Look again on the next turn, without waiting for the app to call.
    public var wantsAnotherLook: Bool { isLive && departuresInARow == 1 }

    public var redactedSummary: String {
        "YapLiveInkEngine(\(isLive ? "live" : isTidying ? "tidying" : isSettling ? "settling" : "idle"), \(text.count) characters)"
    }

    /// Whether this field may have marked text: not one whose app made a mess of it.
    public func mayInk(documentID: String?) -> Bool { !refusedFields.contains(documentID) }

    // MARK: - What the keyboard does

    /// Marked text is about to go in for the first time.
    ///
    /// - Parameters:
    ///   - before: the text before the cursor, as the shadow buffer and the app agree on it.
    ///   - original: what was just taken out to make room for it.
    /// - Returns: whether it may.
    public mutating func begin(
        documentID: String?, before: String, startsAtFieldStart: Bool, original: String? = nil
    ) -> Bool {
        guard mayInk(documentID: documentID), !isTidying else { return false }
        phase = .live
        self.documentID = documentID
        baseline = YapTextClass.tail(before, graphemes: Self.baselineLimit)
        self.startsAtFieldStart = startsAtFieldStart && baseline.count == before.count
        self.original = original
        versions = []
        wasShown = false
        departuresInARow = 0
        return true
    }

    /// - Returns: `false` for the words that are there already.
    public mutating func stage(_ text: String) -> Bool {
        guard isLive, versions.last != text else { return false }
        versions.append(text)
        if versions.count > Self.maximumVersions { versions.removeFirst() }
        return true
    }

    /// The mark comes off with `final` in the field, for good.
    public mutating func land(_ final: String, at now: TimeInterval) {
        guard isLive else { return }
        _ = stage(final)
        original = nil
        phase = .landed(at: now)
    }

    /// Something is typed, the cursor is moved or the field is another one: what was compared
    /// no longer holds. The words stay as they are in the field. Which fields may have no more of
    /// them is remembered, by the identifiers their apps give them.
    public mutating func leave() {
        phase = .idle
        versions = []
        baseline = ""
        original = nil
        departuresInARow = 0
    }

    // MARK: - What the app shows

    /// - Parameters:
    ///   - before: `documentContextBeforeInput`.
    ///   - hasText: with no text shown, whether there is any all the same.
    public mutating func look(before: String?, hasText: Bool, now: TimeInterval) -> Look {
        let seen = Self.folded(before ?? "")
        let isBlind = seen.isEmpty && hasText
        switch phase {
        case .idle:
            return .idle
        case .live:
            return isBlind ? .unclear : lookWhileLive(seen)
        case .tidying(let looks):
            return lookWhileTidying(seen, isBlind: isBlind, looks: looks)
        case .landed(let landedAt):
            return isBlind ? .unclear : lookOnceLanded(seen, hasSettled: now - landedAt >= Self.settleInterval)
        }
    }

    private mutating func lookWhileLive(_ seen: String) -> Look {
        guard let latest = versions.last else { return .unclear }
        if piled(in: seen) != nil {
            refuse()
            phase = .tidying(looks: 0)
            return .mangled
        }
        if shows(latest, in: seen) {
            wasShown = true
            departuresInARow = 0
            return .shown
        }
        if isEarlierState(seen) {
            departuresInARow = 0
            return .unclear
        }
        departuresInARow += 1
        guard departuresInARow > 1 else { return .unclear }
        if let documentID {
            departures[documentID, default: 0] += 1
            if departures[documentID, default: 0] >= Self.maximumDepartures { refuse() }
        }
        return .departed
    }

    private mutating func lookWhileTidying(_ seen: String, isBlind: Bool, looks: Int) -> Look {
        let isLastLook = looks + 1 >= Self.maximumTidyingLooks
        if !isBlind {
            // One that does not end with the newest words may still be on its way.
            if let left = leftovers(in: seen), isLastLook || endsWithLatest(seen) {
                leave()
                return .leftovers(left)
            }
            if isBaseline(seen) {
                leave()
                return .tidied
            }
        }
        // It is not guessed at: what cannot be told apart from the user's own text stays.
        guard !isLastLook else {
            leave()
            return .idle
        }
        phase = .tidying(looks: looks + 1)
        return .unclear
    }

    private mutating func lookOnceLanded(_ seen: String, hasSettled: Bool) -> Look {
        guard let final = versions.last else {
            leave()
            return .idle
        }
        if let mess = piled(in: seen), endsWithLatest(seen) {
            refuse()
            leave()
            return .lost(deleting: mess, typing: final)
        }
        if shows(final, in: seen) {
            leave()
            return .shown
        }
        guard hasSettled else { return .unclear }
        // Only an app that did show the words can be told to have dropped them: one that never
        // has may be behind. An empty field is a message that was sent.
        let isDropped = wasShown && !baseline.isEmpty && isBaseline(seen)
        leave()
        guard isDropped else { return .idle }
        refuse()
        return .lost(deleting: 0, typing: final)
    }

    // MARK: - Comparing

    private mutating func refuse() {
        guard mayInk(documentID: documentID) else { return }
        refusedFields.append(documentID)
        if refusedFields.count > Self.maximumRefusedFields { refusedFields.removeFirst() }
    }

    /// Characters an app may put in the place of others as it takes text in.
    static func folded(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 >= 0x80 }) else { return text }
        return String(text.map { character -> Character in
            switch character {
            case "’", "‘": return "'"
            case "”", "“": return "\""
            case "\u{00A0}", "\u{202F}": return " "
            default: return character
            }
        })
    }

    /// `seen` ends with the text before the marked text and then `ink`. A field that was empty
    /// has to hold `ink` and no more.
    private func ends(_ seen: String, with ink: String) -> Bool {
        let whole = Self.folded(baseline + ink)
        return startsAtFieldStart ? seen == whole : YapTextClass.ends(seen, with: whole)
    }

    /// The app shows `ink` in its place. It may show less than all of it.
    private func shows(_ ink: String, in seen: String) -> Bool {
        if ends(seen, with: ink) { return true }
        let whole = Self.folded(baseline + ink)
        return !seen.isEmpty && seen.count < whole.count && whole.hasSuffix(seen)
    }

    private func isBaseline(_ seen: String) -> Bool {
        if baseline.isEmpty { return seen.isEmpty }
        return ends(seen, with: "")
    }

    /// The app is behind, or does not count marked text among the text before the cursor.
    private func isEarlierState(_ seen: String) -> Bool {
        isBaseline(seen) || (!seen.isEmpty && Self.folded(baseline).hasSuffix(seen))
            || versions.dropLast().contains { shows($0, in: seen) }
    }

    private func endsWithLatest(_ seen: String) -> Bool {
        versions.last.map { !$0.isEmpty && seen.hasSuffix(Self.folded($0)) } ?? false
    }

    /// Two versions or more, one after another where only the last should be: how many
    /// characters they are.
    private func piled(in seen: String) -> Int? {
        run(in: seen, atLeast: 2)
    }

    private func leftovers(in seen: String) -> Int? {
        run(in: seen, atLeast: 1)
    }

    private func run(in seen: String, atLeast count: Int) -> Int? {
        let shown = versions.filter { !$0.isEmpty }
        guard shown.count >= count else { return nil }
        // The longest first: a short run is the end of a longer one.
        for length in stride(from: shown.count, through: count, by: -1) {
            for start in 0...(shown.count - length) {
                let pile = shown[start..<(start + length)].joined()
                // What is right is no mess, however it is spelled.
                if length > 1, shown.contains(pile) { continue }
                if ends(seen, with: pile) { return pile.count }
            }
        }
        return nil
    }
}

// MARK: - After the words were left in the field

/// The user went on typing while a dictation was still being written out: the words that were
/// in the field stayed there. This says what of the finished text is not in the field yet.
public enum YapLiveInkRest: Equatable, Sendable {
    /// All of it is there.
    case nothing
    case words(String)
    /// The finished text says something else than the words that stayed: it has to be asked.
    case different

    /// Compared by the words alone. Capitals and punctuation are what changes last.
    public static func rest(of final: String, after left: String) -> YapLiveInkRest {
        let finalWords = final.split(whereSeparator: \.isWhitespace)
        let leftWords = left.split(whereSeparator: \.isWhitespace).map(bare).filter { !$0.isEmpty }
        guard !leftWords.isEmpty else { return finalWords.isEmpty ? .nothing : .words(final) }
        var matched = 0
        var end = final.startIndex
        for word in finalWords {
            guard matched < leftWords.count else { break }
            let plain = bare(word)
            if !plain.isEmpty {
                guard plain == leftWords[matched] else { return .different }
                matched += 1
            }
            end = word.endIndex
        }
        guard matched == leftWords.count else { return .different }
        let rest = final[end...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.contains(where: { $0.isLetter || $0.isNumber }) ? .words(rest) : .nothing
    }

    private static func bare(_ word: some StringProtocol) -> String {
        String(word.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
