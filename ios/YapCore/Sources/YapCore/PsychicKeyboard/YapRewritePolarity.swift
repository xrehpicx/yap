import Foundation

// Does a rewrite say the opposite? "Reject the transfer" shares all but one word with
// "Approve the transfer", so counting shared words cannot tell. This looks for a "not" that
// came, went or moved to another verb, and for a word traded for its opposite.
//
// The lists are English and short. They hold the words that do harm when they flip.

enum YapRewritePolarity {
    // MARK: Not

    /// "Not" in all its forms, for the words from it to the end of its clause.
    private static let forward = #"\b(?:not|never|cannot|unable|without|unless)\b|n't\b|\b(?:do|does|did|ca|wo|is|are|was|were|would|could|should|have|has|had)nt\b"#
    /// These turn the whole clause around, wherever they stand: "send no files".
    private static let whole = #"\b(?:no|none|nothing|nobody|neither|nor|nope)\b"#
    private static let forwardNegation = YapPsychicPattern(forward)
    private static let wholeNegation = YapPsychicPattern(whole)
    private static let negation = YapPsychicPattern(forward + "|" + whole)
    /// "If not, call me." But "approve it if not signed" is a real one.
    private static let softNegation = YapPsychicPattern(#"\bno (?:worries|problem|rush|pressure)\b|\bif not\b(?=\s*(?:[,.;:!?]|$))"#)
    private static let clauseEnd = YapPsychicPattern(
        #"[.,;:!?()\n–—]+|\b(?:but|because|so|and|or|nor|then|although|though|while|since)\b"#
    )
    private static let word = YapPsychicPattern(#"[\p{L}\p{N}]+(?:'[\p{L}]+)*"#)
    /// "Stop sending", "refuse to pay": a "not" in other words.
    private static let refusals: Set<String> = [
        "stop", "stops", "stopped", "avoid", "avoids", "avoided", "refuse", "refuses", "refused", "refrain", "quit",
    ]
    /// What may stand between "not" and the word it is about: "don't think we should approve".
    private static let betweenNotAndVerb: Set<String> = [
        "yet", "really", "actually", "ever", "even", "still", "going", "gonna", "able", "want", "think", "believe",
        "being", "quite", "very", "longer",
    ]
    /// After one of these comes a thing, not what is done with it.
    private static let beforeNoun: Set<String> = [
        "the", "a", "an", "my", "our", "your", "his", "her", "their", "its", "this", "that", "these", "those", "any",
        "some", "at", "with", "for", "of", "in", "on", "by", "from", "into", "about",
    ]
    /// "Don't move or I'll be late": the part after "or" is a new sentence.
    private static let subjects: Set<String> = [
        "i", "you", "he", "she", "it", "we", "they", "there", "this", "that", "else",
    ]

    private static let apostrophes = Set("’‘‛ʼʻʽʹʾʿˈ′‵＇´՚ꞌ".unicodeScalars)
    private static let hidden = Set("\u{AD}\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{2060}\u{FEFF}".unicodeScalars)
    /// "can`t" and any other sign somebody's keyboard has for it.
    private static let oddContraction = YapPsychicPattern(
        #"\b(?:do|does|did|ca|wo|is|are|was|were|would|could|should|have|has|had|must|might|need|ai|sha)n([^\p{L}\p{N}\s']{1,2})t\b"#
    )

    /// The text with every sign that serves as an apostrophe as "'", and without characters
    /// nobody can see. "canʼt" has to read as "can't". Only for comparing: never typed.
    static func plain(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !hidden.contains(scalar) {
            scalars.append(apostrophes.contains(scalar) ? "'" : scalar)
        }
        var plain = String(scalars)
        for match in oddContraction.all(in: plain).reversed() {
            if let sign = match.groups[1] { plain.replaceSubrange(sign, with: "'") }
        }
        return plain
    }

    /// Whether the text says "not" anywhere. "No worries" does not count.
    static func negates(_ text: String) -> Bool {
        negation.matches(withoutSoftNegation(plain(text)))
    }

    /// Whether the "not" now belongs to something else, or "stop doing it" came or went.
    static func movesNegation(from source: String, to output: String) -> Bool {
        let before = clauses(source), after = clauses(output)
        if refuses(before) && !mayRefuse(after) || refuses(after) && !mayRefuse(before) { return true }
        return isLifted(from: before, in: after) || isLifted(from: after, in: before)
            || tradesPlaces(from: before, in: after) || tradesPlaces(from: after, in: before)
    }

    /// "Rewrite it so it doesn't approve it": the "not" in the answer was asked for.
    static func asksToNegate(_ instruction: String, output: String) -> Bool {
        let asked = heads(of: clauses(instruction)), said = heads(of: clauses(output))
        return !said.isEmpty && said.allSatisfy { head in asked.contains { YapRewriteMeaningCheck.isForm($0.word, head.word) } }
    }

    private static let opposite = YapPsychicPattern(#"\b(?:opposite|reverse|negate|invert)\b"#)
    private static let sameMeaning = YapPsychicPattern(
        #"\b(?:same|original) (?:\w+ )?(?:meaning|sense|message|point|intent)\b|\b(?:keep|keeping|preserve|preserving) (?:\w+ ){0,3}meaning\b"#
    )
    private static let notThat = YapPsychicPattern(
        #"\b(?:avoid|avoiding|refrain|stop|prevent|instead of|rather than|other than|except|far from|anything but)\b[^.,;:!?\n]*\b(?:opposite|reverse|negate|invert|reversing|negating|inverting)\b"#
    )

    /// "Rewrite it to say the opposite." Not "without changing it to the opposite".
    static func asksForOpposite(_ instruction: String) -> Bool {
        let instruction = plain(instruction)
        guard opposite.matches(instruction), !sameMeaning.matches(instruction), !notThat.matches(instruction) else { return false }
        return clauses(instruction).contains { clause in
            !clause.negates && clause.words.contains(where: opposite.matches)
        }
    }

    private static func withoutSoftNegation(_ text: String) -> String {
        var text = text
        for match in softNegation.all(in: text).reversed() { text.removeSubrange(match.range) }
        return text
    }

    private struct Clause {
        let words: [String]
        /// "Don't approve the transfer or send the invoice" is about both.
        let isCarried: Bool
        let isWhole: Bool
        /// Where each "not" stands that reaches forward.
        let forward: [Int]

        init(_ words: [String], isCarried: Bool = false) {
            self.words = words
            self.isCarried = isCarried
            isWhole = words.contains(where: wholeNegation.matches)
            forward = words.indices.filter { forwardNegation.matches(words[$0]) }
        }

        var negates: Bool { isCarried || isWhole || !forward.isEmpty }

        func negates(_ index: Int) -> Bool {
            isCarried || isWhole || forward.first.map { $0 < index } == true
        }
    }

    private static func clauses(_ text: String) -> [Clause] {
        let text = withoutSoftNegation(plain(text))
        let ends = clauseEnd.all(in: text)
        var clauses: [Clause] = []
        var start = text.startIndex
        // What stood between the last clause and this one.
        var link = ""
        func add(upTo end: String.Index, before next: String) {
            let part = String(text[start..<end])
            let words = word.all(in: part).map { part[$0.range].lowercased() }
            guard !words.isEmpty else { return }
            let isNewSentence = subjects.contains(words[0].components(separatedBy: "'")[0])
            // "Don't call, text or email": the middle one has only a comma.
            let goesOn = link == "or" || link == "," && next == "or" && words.count <= 3
            let isCarried = link == "nor" || goesOn && !isNewSentence && clauses.last?.negates == true
            clauses.append(Clause(words, isCarried: isCarried))
            link = ""
        }
        for (index, match) in ends.enumerated() {
            let sign = text[match.range].lowercased()
            var next = sign
            if sign == ",", index + 1 < ends.count,
               text[match.range.upperBound..<ends[index + 1].range.lowerBound].allSatisfy(\.isWhitespace) {
                next = text[ends[index + 1].range].lowercased()
            }
            add(upTo: match.range.lowerBound, before: next)
            // ", or" is "or"; ". Or" begins a sentence.
            link = link.isEmpty || link == "," ? sign : link
            start = match.range.upperBound
        }
        add(upTo: text.endIndex, before: "")
        return clauses
    }

    /// What a "not" is about.
    private struct Head {
        let word: String
        /// What is not done, if that is said: the word itself, or an everyday one before it, as
        /// in "don't come to the meeting".
        let verb: String?
        /// What is done, so the "not" has to come before it. A thing may also come first:
        /// "no report", "the report is not there".
        let isAction: Bool
    }

    private static func heads(of clauses: [Clause]) -> [Head] {
        clauses.flatMap { clause -> [Head] in
            var starts = clause.words.indices.filter { negation.matches(clause.words[$0]) }.map { ($0 + 1, clause.forward.contains($0)) }
            if clause.isCarried { starts.insert((0, true), at: 0) }
            return starts.compactMap { start, reachesForward in
                var isAction = reachesForward
                var verb: String?
                var previous = ""
                for word in clause.words[start...] {
                    defer { previous = word }
                    if negation.matches(word) { return nil }
                    if beforeNoun.contains(word) { isAction = false }
                    if YapLearnedCorrections.stopWords.contains(word) || betweenNotAndVerb.contains(word) { continue }
                    if YapRewriteMeaningCheck.isOrdinary(word) {
                        if isAction { verb = verb ?? word }
                        continue
                    }
                    // "Don't need to send", but "can't make lunch".
                    if verb != nil, previous != "to" { isAction = false }
                    return Head(word: word, verb: verb ?? (isAction ? word : nil), isAction: isAction)
                }
                return nil
            }
        }
    }

    /// Whether a word with a "not" in one text stands in the other only without one.
    private static func isLifted(from first: [Clause], in second: [Clause]) -> Bool {
        heads(of: first).contains { head in
            var isThere = false
            for clause in second {
                for index in clause.words.indices where YapRewriteMeaningCheck.isForm(clause.words[index], head.word) {
                    if head.isAction ? clause.negates(index) : clause.negates { return false }
                    isThere = true
                }
            }
            return isThere
        }
    }

    /// "Don't send the invoice, send the report" says "don't send" either way round. So this
    /// looks at what stands next to the verb: whether something that had a "not" lost it.
    private static func tradesPlaces(from first: [Clause], in second: [Clause]) -> Bool {
        func company(of verb: String, in clauses: [Clause], negated: Bool) -> Set<String> {
            var words: Set<String> = []
            for clause in clauses {
                for index in clause.words.indices where clause.negates(index) == negated && YapRewriteMeaningCheck.isSame(clause.words[index], verb) {
                    words.formUnion(clause.words.enumerated().filter { $0.offset != index && !YapRewriteMeaningCheck.isOrdinary($0.element) && !negation.matches($0.element) }.map(\.element))
                }
            }
            return words
        }
        func has(_ words: Set<String>, _ word: String) -> Bool { words.contains { YapRewriteMeaningCheck.isForm($0, word) } }
        return Set(heads(of: first).flatMap { [$0.verb, $0.isAction ? $0.word : nil] }.compactMap { $0 }).contains { verb in
            let now = company(of: verb, in: second, negated: false)
            guard !now.isEmpty else { return false }
            let stillNot = company(of: verb, in: second, negated: true), wasFree = company(of: verb, in: first, negated: false)
            return company(of: verb, in: first, negated: true).contains { has(now, $0) && !has(stillNot, $0) && !has(wasFree, $0) }
        }
    }

    private static func refuses(_ clauses: [Clause]) -> Bool {
        clauses.contains { clause in
            zip(clause.words, clause.words.dropFirst()).contains { word, next in
                refusals.contains(word) && (["to", "from"].contains(next) || next.count > 4 && next.hasSuffix("ing"))
            }
        }
    }

    private static func mayRefuse(_ clauses: [Clause]) -> Bool {
        clauses.contains { $0.negates || $0.words.contains(where: refusals.contains) }
    }

    // MARK: Opposites

    /// Whether a word was traded for its opposite: "approve" for "reject".
    ///
    /// - Parameter instruction: a side named here was asked for.
    static func swapsOpposites(from source: [String], to output: [String], instruction: String = "") -> Bool {
        if asksForOpposite(instruction) { return false }
        let before = switches(in: source), after = switches(in: output)
        // "Without rejecting it" does not ask for a rejection.
        let asked = clauses(instruction).flatMap { clause in
            clause.words.indices.filter { !clause.negates($0) }.map { clause.words[$0] }
        }

        for (index, pair) in pairs.enumerated() {
            for (old, new) in [(pair.first, pair.second), (pair.second, pair.first)] {
                guard !before.isDisjoint(with: old), !after.isDisjoint(with: new), new.isDisjoint(with: asked) else { continue }
                if before.isDisjoint(with: new), pair.isStrict || after.isDisjoint(with: old) { return true }
            }
            // "Approve the invoice, reject the transfer" has both, before and after.
            let first = objects(of: index, in: source), second = objects(of: index, in: output)
            for (object, sides) in first where pair.isStrict {
                if let now = second[object], now.isDisjoint(with: sides),
                   asked.allSatisfy({ !pair.first.contains($0) && !pair.second.contains($0) }) { return true }
            }
        }
        // "Available" and "unavailable". "Unable" counts as a "not", which is compared elsewhere.
        return ["un", "dis"].contains { prefix in
            before.union(after).contains { word in
                let opposite = prefix + word
                guard word.count >= 4, word != "able" else { return false }
                return [(word, opposite), (opposite, word)].contains { old, new in
                    before.contains(old) && !before.contains(new) && after.contains(new) && !after.contains(old) && !asked.contains(new)
                }
            }
        }
    }

    static func areOpposite(_ a: String, _ b: String) -> Bool {
        pairs.contains { $0.first.contains(a) && $0.second.contains(b) || $0.first.contains(b) && $0.second.contains(a) }
    }

    /// The words, with "turn the alarm off" as "disable", and without the courtesies that
    /// only look like an answer: "no rush", "please accept my apologies".
    private static func switches(in words: [String]) -> Set<String> {
        var all: Set<String> = []
        for (index, word) in words.enumerated() {
            let next = words[(index + 1)...].prefix(4)
            switch word {
            case "no" where next.first.map(["worries", "problem", "rush", "pressure"].contains) == true: continue
            case "accept" where next.contains { $0.hasPrefix("apolog") }: continue
            case "turn", "turned", "turning", "switch", "switched", "switching":
                if let state = next.first(where: { $0 == "on" || $0 == "off" }) { all.insert(state == "on" ? "enable" : "disable") }
            default: break
            }
            all.insert(word)
        }
        return all
    }

    /// What each side of a pair is said about: the next word that means something.
    private static func objects(of pair: Int, in words: [String]) -> [String: Set<Int>] {
        var objects: [String: Set<Int>] = [:]
        for (index, word) in words.enumerated() {
            let side: Int
            if pairs[pair].first.contains(word) { side = 0 } else if pairs[pair].second.contains(word) { side = 1 } else { continue }
            guard let object = words[(index + 1)...].first(where: { !YapRewriteMeaningCheck.isOrdinary($0) }) else { continue }
            objects[object, default: []].insert(side)
        }
        return objects
    }

    private struct Pair {
        let first: Set<String>
        let second: Set<String>
        /// The opposite may not even turn up next to the word. Otherwise ("~" below) only a
        /// trade counts: "great" and "less" have other uses.
        let isStrict: Bool
    }

    private static let pairs: [Pair] = """
        approve approval authorize authorise | reject rejection deny denial decline refuse disapprove veto
        accept acceptance | reject rejection decline refuse deny
        remember remind reminder | forget forgot forgotten
        ~ confirm confirmation | cancel cancellation
        allow permit | block forbid forbidden deny prohibit ban prevent
        enable activate | disable deactivate
        send sent | cancel delete hold held withhold withheld
        keep kept | delete remove discard destroy
        buy bought purchase | sell sold
        ~ pay paid payment | refund
        include | exclude omit
        add | remove delete subtract
        start begin began begun resume | stop quit cease halt
        open | close shut
        lock | unlock
        agree agreement | disagree disagreement
        increase raise | decrease reduce lower cut
        before | after
        join | leave left quit
        hire | fire
        win won | lose lost
        pass | fail
        push | pull
        connect | disconnect
        subscribe | unsubscribe
        export | import
        borrow | lend lent
        deposit | withdraw withdrew withdrawn
        ~ yes yeah yep | no nope nah
        ~ always | never
        ~ more | less fewer
        ~ early earlier | late later
        ~ possible | impossible
        ~ true | false
        ~ right correct | wrong incorrect
        ~ good great excellent wonderful fantastic amazing | bad poor terrible awful horrible disappointing
        ~ love loved like liked | hate hated dislike disliked
        ~ happy glad pleased | sad unhappy upset angry
        ~ safe | unsafe dangerous
        """.split(whereSeparator: \.isNewline).map { line in
        let sides = line.drop { $0 == "~" }.split(separator: "|").map { side in
            Set(side.split(separator: " ").map(String.init).flatMap(forms(of:)))
        }
        return Pair(first: sides[0], second: sides[1], isStrict: !line.hasPrefix("~"))
    }

    /// "approve": "approves", "approved", "approving". Some of these are no words, and match
    /// nothing.
    private static func forms(of word: String) -> [String] {
        var forms = [word, word + "s", word + "es", word + "ed", word + "ing"]
        if word.hasSuffix("e") { forms += [word + "d", word.dropLast() + "ing"] }
        if word.hasSuffix("y") { forms += [word.dropLast() + "ies", word.dropLast() + "ied"] }
        if let last = word.last { forms += ["\(word)\(last)ed", "\(word)\(last)ing"] }
        return forms
    }
}
