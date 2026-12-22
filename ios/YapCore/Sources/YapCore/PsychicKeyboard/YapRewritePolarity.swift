import Foundation

// Does a rewrite say the opposite? "Reject the transfer" shares all but one word with
// "Approve the transfer", so counting shared words cannot tell. This looks for a "not" that
// came, went or moved to another verb, and for a word traded for its opposite.
//
// The lists are English and short. They hold the words that do harm when they flip.

enum YapRewritePolarity {
    // MARK: Not

    private static let negation = YapPsychicPattern(
        #"\b(?:no|not|never|none|nothing|nobody|neither|nor|without|cannot|unable|nope)\b|n['’]t\b|\b(?:do|does|did|ca|wo|is|are|was|were|would|could|should|have|has|had)nt\b"#
    )
    private static let softNegation = YapPsychicPattern(#"\bno (?:worries|problem|rush|pressure)\b|\bif not\b"#)
    private static let clauseEnd = YapPsychicPattern(#"[.,;:!?()\n–—]+|\b(?:but|because|so|and|then|although|though|while|since)\b"#)
    private static let word = YapPsychicPattern(#"[\p{L}\p{N}]+(?:['’][\p{L}]+)*"#)
    /// "Stop sending", "refuse to pay": a "not" in other words.
    private static let refusals: Set<String> = [
        "stop", "stops", "stopped", "avoid", "avoids", "avoided", "refuse", "refuses", "refused", "refrain", "quit",
    ]
    /// What may stand between "not" and the word it is about: "don't think we should approve".
    private static let betweenNotAndVerb: Set<String> = [
        "yet", "really", "actually", "ever", "even", "still", "going", "gonna", "able", "want", "think", "believe",
        "being", "quite", "very",
    ]

    /// Whether the text says "not" anywhere. "No worries" does not count.
    static func negates(_ text: String) -> Bool {
        negation.matches(withoutSoftNegation(text))
    }

    /// Whether the "not" now belongs to something else, or "stop doing it" came or went.
    static func movesNegation(from source: String, to output: String) -> Bool {
        let before = clauses(source), after = clauses(output)
        if refuses(before) && !mayRefuse(after) || refuses(after) && !mayRefuse(before) { return true }
        return isLifted(from: before, in: after) || isLifted(from: after, in: before)
    }

    /// "Rewrite it so it doesn't approve it": the "not" in the answer was asked for.
    static func asksToNegate(_ instruction: String, output: String) -> Bool {
        let asked = negatedWords(clauses(instruction)), said = negatedWords(clauses(output))
        return !said.isEmpty && said.allSatisfy { word in asked.contains { YapRewriteMeaningCheck.isForm($0, word) } }
    }

    /// "Rewrite it to say the opposite."
    static func asksForOpposite(_ instruction: [String]) -> Bool {
        !Set(["opposite", "reverse", "negate", "invert"]).isDisjoint(with: instruction)
    }

    private static func withoutSoftNegation(_ text: String) -> String {
        var text = text
        for match in softNegation.all(in: text).reversed() { text.removeSubrange(match.range) }
        return text
    }

    private static func clauses(_ text: String) -> [[String]] {
        let text = withoutSoftNegation(text)
        var clauses: [[String]] = []
        var start = text.startIndex
        func add(upTo end: String.Index) {
            let part = String(text[start..<end])
            let words = word.all(in: part).map { part[$0.range].lowercased().replacingOccurrences(of: "’", with: "'") }
            if !words.isEmpty { clauses.append(words) }
        }
        for match in clauseEnd.all(in: text) {
            add(upTo: match.range.lowerBound)
            start = match.range.upperBound
        }
        add(upTo: text.endIndex)
        return clauses
    }

    /// The word each "not" is about, unless that is one any message may have.
    private static func negatedWords(_ clauses: [[String]]) -> [String] {
        clauses.flatMap { clause in
            clause.indices.filter { negation.matches(clause[$0]) }.compactMap { index in
                let next = clause[(index + 1)...].first {
                    !YapLearnedCorrections.stopWords.contains($0) && !betweenNotAndVerb.contains($0)
                }
                return next.flatMap { YapRewriteMeaningCheck.isOrdinary($0) ? nil : $0 }
            }
        }
    }

    /// Whether a word with a "not" in one text stands in the other only without one.
    private static func isLifted(from first: [[String]], in second: [[String]]) -> Bool {
        negatedWords(first).contains { word in
            let places = second.filter { $0.contains { YapRewriteMeaningCheck.isForm($0, word) } }
            return !places.isEmpty && !places.contains { $0.contains(where: negation.matches) }
        }
    }

    private static func refuses(_ clauses: [[String]]) -> Bool {
        clauses.contains { clause in
            zip(clause, clause.dropFirst()).contains { word, next in
                refusals.contains(word) && (["to", "from"].contains(next) || next.count > 4 && next.hasSuffix("ing"))
            }
        }
    }

    private static func mayRefuse(_ clauses: [[String]]) -> Bool {
        clauses.contains { $0.contains { refusals.contains($0) || negation.matches($0) } }
    }

    // MARK: Opposites

    /// Whether a word was traded for its opposite: "approve" for "reject".
    ///
    /// - Parameter instruction: a side named here was asked for.
    static func swapsOpposites(from source: [String], to output: [String], instruction: [String] = []) -> Bool {
        if asksForOpposite(instruction) { return false }
        let before = switches(in: source), after = switches(in: output)
        let unwanted = negatedWords([instruction])
        let asked = instruction.filter { !unwanted.contains($0) }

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
