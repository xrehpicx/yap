import Foundation

// "Keep the Words When Unsure". Anything that changes what somebody said (a formatter, a
// polisher, a language model) hands its result here before it is used. A rewrite that turns a
// yes into a no, or loses a number, a time, a link or a name with a number in it, is refused,
// and the words stay as they were spoken.
//
// The rules are written for English. For the other larger languages they know the common words
// for "not", and hold a rewrite to the numbers, the links and the words it shares.

// MARK: - Protected tokens

/// One stretch of text that a rewrite has to leave meaning the same.
public struct YapProtectedToken: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Kind: String, CaseIterable, Sendable {
        case link
        case filePath
        case commandFlag
        /// `Node.js`, `YapSpeechService.swift`, an email address.
        case technical
        case streetAddress
        /// `99 Ranch`, `Studio 54`, `I-80`.
        case numberedPlace
        /// `Build 12`, `iOS 26.3`, `v2.1`.
        case version
        case clockTime
        /// `$24`, `50%`.
        case amount
        case number
        case honorific
        case negation
        /// `tomorrow`, `midnight`, `Friday`.
        case day
    }

    public let kind: Kind
    public let text: String
    /// Where it is, in UTF-16 units.
    public let range: NSRange

    public init(kind: Kind, text: String, range: NSRange) {
        self.kind = kind
        self.text = text
        self.range = range
    }

    public var redactedSummary: String { "YapProtectedToken(\(kind.rawValue), \(text.count) characters)" }
}

// MARK: - Verdict

public enum YapRewriteRejection: Equatable, Sendable {
    /// A "not" came, went or moved to another word or another person.
    case polarityChanged
    case numberChanged
    case dayChanged
    case protectedTokenChanged(YapProtectedToken.Kind)
    /// A link nobody said.
    case linkIntroduced
    /// Too few of the words are ones that were spoken.
    case unrelatedWords
    case emptied
    /// Too long to compare word by word.
    case tooLong
}

public enum YapRewriteVerdict: Equatable, Sendable, YapRedactedDebugOutput {
    case accept(String)
    case keepOriginal(String, reason: YapRewriteRejection)

    /// The text to use, whichever way it went.
    public var text: String {
        switch self {
        case .accept(let text), .keepOriginal(let text, _): return text
        }
    }

    public var isAccepted: Bool {
        if case .accept = self { return true }
        return false
    }

    public var rejection: YapRewriteRejection? {
        if case .keepOriginal(_, let reason) = self { return reason }
        return nil
    }

    public var redactedSummary: String {
        switch self {
        case .accept(let text): return "accept(\(text.count) characters)"
        case .keepOriginal(let text, let reason): return "keepOriginal(\(text.count) characters, \(reason))"
        }
    }
}

public struct YapRewritePolicy: Equatable, Sendable {
    /// How much of the rewrite has to be words that were spoken, from 0 to 1. Whatever it is
    /// set to, a rewrite that shares no word at all with the original is refused.
    public var minimumSharedWords: Double
    /// Links, paths, flags and names like `Node.js` have to stay exactly as they are. Off for
    /// text that is about to be read aloud, where a link is better left out.
    public var keepsTechnicalTokens: Bool

    public init(minimumSharedWords: Double, keepsTechnicalTokens: Bool) {
        self.minimumSharedWords = minimumSharedWords.isFinite ? min(max(minimumSharedWords, 0), 1) : 1
        self.keepsTechnicalTokens = keepsTechnicalTokens
    }

    /// Punctuation, capitals and small repairs.
    public static let polish = YapRewritePolicy(minimumSharedWords: 0.5, keepsTechnicalTokens: true)
    /// A change of tone somebody asked for, which brings words of its own.
    public static let tone = YapRewritePolicy(minimumSharedWords: 0.2, keepsTechnicalTokens: true)
    /// Text on its way to a voice.
    public static let audioWhisper = YapRewritePolicy(minimumSharedWords: 0.5, keepsTechnicalTokens: false)
}

// MARK: - The guard

public enum YapProtectedTokenRewriteGuard {
    /// More words than this are not compared, and the original is kept.
    static let maximumWords = 6_000
    static let maximumUTF16Length = 60_000

    // MARK: Finding what is protected

    /// What has to survive a rewrite, in reading order. No two overlap: where a stretch could
    /// be two things, the one listed first in `Kind` wins.
    public static func extractProtectedTokens(from text: String) -> [YapProtectedToken] {
        let source = text as NSString
        var claimed: [NSRange] = []
        var tokens: [YapProtectedToken] = []
        for (kind, find) in finders {
            let new = YapTextSpans.merged(find(source)).filter { !YapTextSpans.overlaps($0, anyOf: claimed) }
            tokens += new.map { YapProtectedToken(kind: kind, text: source.substring(with: $0), range: $0) }
            claimed = YapTextSpans.merged(claimed + new)
        }
        return tokens.sorted { $0.range.location < $1.range.location }
    }

    private static let finders: [(YapProtectedToken.Kind, (NSString) -> [NSRange])] = [
        (.link, { YapLinkDetector.ranges(in: $0) }),
        (.filePath, { text in paths.ranges(in: text).map { YapLinkDetector.trimmingTrailingPunctuation($0, in: text) } }),
        (.commandFlag, { flags.ranges(in: $0) }),
        (.technical, { emails.ranges(in: $0) + dottedNames.ranges(in: $0) }),
        (.streetAddress, { YapStreetAddressDetector.ranges(in: $0) }),
        (.numberedPlace, { knownPlaces.ranges(in: $0) + placesBeforeNumber.ranges(in: $0) + placesAfterNumber.ranges(in: $0) }),
        (.version, { versions.ranges(in: $0) }),
        (.clockTime, { clocks.ranges(in: $0) }),
        (.amount, { amounts.ranges(in: $0) }),
        (.number, { numbers.ranges(in: $0) }),
        (.honorific, { honorifics.ranges(in: $0) }),
        (.negation, { text in wordPattern.ranges(in: text).filter { isNegationAnchor(normalized(text.substring(with: $0))) } }),
        (.day, { text in wordPattern.ranges(in: text).filter { dayWords.contains(normalized(text.substring(with: $0))) } })
    ]

    private static let paths = YapTrustPattern(
        #"(?<![\w.\-/:~@])(?:(?:~|\.{1,2})?/[\w.\-]{1,100}(?:/[\w.\-]{0,100}){1,40}|[\w.\-]{1,100}(?:/[\w.\-]{1,100}){2,40}|[A-Za-z][\w\-]{0,60}/[\w\-]{1,60}\.[A-Za-z]{1,8})"#)
    private static let flags = YapTrustPattern(
        #"(?<![\p{L}\p{N}\-])(?:--[A-Za-z][A-Za-z0-9\-]{1,60}(?:=[^\s,;]{1,200})?|-[A-Za-z](?![\p{L}\p{N}\-]))"#)
    private static let emails = YapTrustPattern(
        #"(?<![\w.+\-])[\w.+\-]{1,64}@[\w\-]{1,63}(?:\.[\w\-]{1,63}){1,6}"#)
    private static let dottedNames = YapTrustPattern(
        #"(?<![\w.@\-])(?![ap]\.m(?!\w))[A-Za-z_][\w\-]{0,80}(?:\.[\w\-]{1,60}){0,6}\.(?:js|ts|jsx|tsx|mjs|cjs|swift|py|rb|go|java|kt|c|h|m|mm|cpp|hpp|cs|php|html|css|scss|json|yml|yaml|toml|xml|txt|csv|pdf|png|jpg|jpeg|gif|svg|wav|mp3|mp4|mov|zip|gz|sql|lock|log|plist|rs|sh|md|net|env|vue|docx?|xlsx?|pptx?|ipynb|ini|conf|cfg|ai|io)(?![\w\-])"#,
        ignoringCase: true)
    private static let knownPlaces = YapTrustPattern(
        #"(?<![\p{L}\p{N}])"# + YapStreetAddressDetector.knownNumberedPlaces + #"(?![\p{L}\p{N}])"#, ignoringCase: true)
    private static let placesBeforeNumber = YapTrustPattern(
        #"(?<![\p{L}\p{N}])(?:(?:studio|pier|route|highway|hwy|interstate|freeway|exit|gate|terminal|area|platform|room|suite|floor|unit|apartment|apt|track|channel|chapter|page|flight|section)[ \t]+\d{1,5}[a-z]?|(?:i|us|sr|ca)-\d{1,3})(?![\p{L}\p{N}])"#,
        ignoringCase: true)
    /// A number and a capitalized name: `99 Ranch`, `7-Eleven`. Not `5 March`.
    private static let placesAfterNumber = YapTrustPattern(
        #"(?<![\p{L}\p{N}.:,$€£/\-])\d{1,4}[ \-](?!(?:January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept?|Oct|Nov|Dec|Dollars?|Percent|Am|Pm|And|Or)\b)\p{Lu}\p{Ll}[\p{L}'’]{0,30}"#)
    private static let versions = YapTrustPattern(
        #"(?<![\p{L}\p{N}])(?:(?:build|version|release|ios|ipados|macos|watchos|tvos|visionos|android|windows|xcode|swift|python|node|chrome|safari|iphone|ipad)[ \t]+v?\d+(?:\.\d+){0,4}|v\d+(?:\.\d+){0,4}|\d+(?:\.\d+){2,4})(?![\p{L}\p{N}])"#,
        ignoringCase: true)
    private static let clocks = YapTrustPattern(
        #"(?<![\d:])\d{1,2}(?::\d{2}){1,2}(?!\d)(?:[   ]?[ap]\.?m\b\.?)?|(?<![\d.:])\d{1,2}[   ]?[ap]\.?m\b\.?"#,
        ignoringCase: true)
    private static let amounts = YapTrustPattern(
        #"[$€£¥₹][ \t]?\d+(?:[,.]\d+)*(?:[ \t]?(?:k|m|bn|b|thousand|million|billion)\b)?|(?<![\d.,])\d+(?:[,.]\d+)*[ \t]?(?:%|(?:percent|dollars?|bucks|euros?|pounds|yen|rupees?|cents?)\b)"#,
        ignoringCase: true)
    private static let numbers = YapTrustPattern(#"(?<!\d)\d+(?:[.,]\d+)*"#)
    private static let honorifics = YapTrustPattern(
        #"(?<![\p{L}\p{N}])(?:(?:Dr|Mr|Mrs|Ms|Prof|Sr|Jr|St)\.|(?:Dr|Mr|Mrs|Ms|Prof)(?![\p{L}\p{N}'’]))"#, ignoringCase: true)
    /// The same, with what comes right after. Group 1 is the name, 2 the period, 3 the rest.
    private static let honorificEndings = YapTrustPattern(
        #"(?<![\p{L}\p{N}])(Dr|Mrs|Mr|Ms|Prof|Sr|Jr|St)(?![\p{L}\p{N}'’])(\.)?([ \t]*(?:[,\n\r]|$)|[ \t]+)?"#, ignoringCase: true)

    // MARK: Checking a rewrite

    /// Says whether `candidate` may take the place of `original`. When there is any doubt it
    /// may not, and the verdict carries the original.
    public static func validateRewrite(
        original: String, candidate: String, policy: YapRewritePolicy = .polish
    ) -> YapRewriteVerdict {
        if original == candidate { return .accept(candidate) }
        if let reason = objection(original: original, candidate: candidate, policy: policy) {
            return .keepOriginal(original, reason: reason)
        }
        return .accept(candidate)
    }

    private static func objection(
        original: String, candidate: String, policy: YapRewritePolicy
    ) -> YapRewriteRejection? {
        guard original.utf16.count <= maximumUTF16Length, candidate.utf16.count <= maximumUTF16Length else { return .tooLong }
        let before = Reading(original)
        let after = Reading(candidate)
        guard before.words.count <= maximumWords, after.words.count <= maximumWords else { return .tooLong }
        if after.isBlank {
            // No words on either side, as with an emoji alone: that may not go missing either.
            func marks(_ text: String) -> String { text.filter { !$0.isWhitespace } }
            return before.isBlank && marks(original) == marks(candidate) ? nil : .emptied
        }

        if let reason = changedPolarityWord(before, after) { return reason }
        if let reason = changedToken(before, after, policy: policy) { return reason }
        guard before.numbers == after.numbers || before.numbers == after.numbersWithoutListMarkers else { return .numberChanged }
        guard before.days == after.days else { return .dayChanged }
        guard sharesEnoughWords(before, after, policy: policy) else { return .unrelatedWords }
        guard negationsStayInPlace(before, after), everyoneKeepsTheirPart(before, after) else { return .polarityChanged }
        return nil
    }

    /// `refused` for `agreed`, `disapproved` for `approved`. Negations are counted here too, so
    /// that a flipped sentence is called that whatever else is wrong with it.
    private static func changedPolarityWord(_ before: Reading, _ after: Reading) -> YapRewriteRejection? {
        if before.refusals != after.refusals { return .polarityChanged }
        // Written without spaces, where a "not" is no word of its own.
        if negationsInsideWords.ranges(in: before.text).count != negationsInsideWords.ranges(in: after.text).count {
            return .polarityChanged
        }
        if before.negations.isEmpty != after.negations.isEmpty { return .polarityChanged }
        let old = Set(before.content)
        let new = Set(after.content)
        func isOpposite(_ word: String, of others: Set<String>, unlessIn own: Set<String>) -> Bool {
            opposingPrefixes.contains { prefix in
                guard word.hasPrefix(prefix), word.count >= prefix.count + 3 else { return false }
                let rest = String(word.dropFirst(prefix.count))
                return others.contains(rest) && !own.contains(rest)
            }
        }
        if new.subtracting(old).contains(where: { isOpposite($0, of: old, unlessIn: new) })
            || old.subtracting(new).contains(where: { isOpposite($0, of: new, unlessIn: old) }) {
            return .polarityChanged
        }
        return keepsSides(before, after) ? nil : .polarityChanged
    }

    /// `enabled` may not become `disabled`, nor `before` become `after`. In a text that has both,
    /// what each of them is about has to stay in its place, and neither may go. Only words such
    /// as `on` may, which mostly come and go without being the opposite of anything.
    private static func keepsSides(_ before: Reading, _ after: Reading) -> Bool {
        let old = before.sides, new = after.sides
        var hasBoth = false
        for (pair, was) in old {
            let now = new[pair] ?? (0, 0)
            if was.first > 0, was.second > 0 {
                hasBoth = true
                if now != was, !particlePairs.contains(pair) { return false }
            }
            if now.first < was.first && now.second > was.second || now.first > was.first && now.second < was.second { return false }
        }
        let content = Set(before.content)
        // `not the budget but the hiring` sets two things against each other as well.
        hasBoth = hasBoth || !before.negations.isEmpty && before.words.contains(where: contrasts.contains)
        if !hasBoth {
            hasBoth = content.contains { word in
                opposingPrefixes.contains { word.count >= $0.count + 3 && word.hasPrefix($0) && content.contains(String(word.dropFirst($0.count))) }
            }
        }
        guard hasBoth else { return true }
        let kept = Set(after.content)
        return before.content.filter(kept.contains) == after.content.filter(content.contains)
    }

    private static func changedToken(
        _ before: Reading, _ after: Reading, policy: YapRewritePolicy
    ) -> YapRewriteRejection? {
        let candidate = after.text
        let folded = foldedName(candidate as String) as NSString
        // Each is looked for after the one before it: `copy a.txt over b.txt` and the other way
        // round have the same names in them.
        var place = 0
        var foldedPlace = 0
        var last: YapProtectedToken?
        for token in before.tokens {
            defer { if token.kind != .honorific, token.kind != .negation { last = token } }
            if let last, last.kind == token.kind, last.text == token.text { continue } // Said twice.
            switch token.kind {
            case .link, .filePath, .commandFlag:
                guard policy.keepsTechnicalTokens else { continue }
                guard let end = end(of: token.text, in: candidate, from: place, options: .literal) else {
                    return .protectedTokenChanged(token.kind)
                }
                place = end
            case .technical:
                guard policy.keepsTechnicalTokens else { continue }
                // `node.js` may become `Node.js`.
                guard let end = end(of: token.text, in: candidate, from: place, options: .caseInsensitive) else {
                    return .protectedTokenChanged(token.kind)
                }
                place = end
            case .numberedPlace, .version:
                let name = foldedName(token.text)
                guard let end = end(of: name, in: folded, from: foldedPlace, options: .caseInsensitive) else {
                    return .protectedTokenChanged(token.kind)
                }
                foldedPlace = end
            case .streetAddress:
                // `St` may become `Street`; the number and the name may not go.
                let names = Reading.normalizedWords(in: token.text as NSString).dropFirst().dropLast()
                let kept = Set(after.words)
                if !names.allSatisfy(kept.contains) { return .protectedTokenChanged(token.kind) }
            case .clockTime, .amount, .number, .negation, .honorific, .day:
                continue // Compared by what they mean, in order, elsewhere.
            }
        }
        if policy.keepsTechnicalTokens {
            let spoken = Set(before.allWordPieces)
            for token in after.tokens where token.kind == .link {
                guard Reading.pieces(of: token.text).allSatisfy({ spoken.contains($0) || linkGlue.contains($0) }) else {
                    return .linkIntroduced
                }
            }
        }
        return honorificsAreIntact(before.text, candidate) ? nil : .protectedTokenChanged(.honorific)
    }

    /// Hyphens and runs of space count as one space, so `7-Eleven` is `7 Eleven`.
    private static func foldedName(_ text: String) -> String {
        text.split { $0.isWhitespace || $0 == "-" || $0 == "‑" }.joined(separator: " ")
    }

    /// Where `token` ends in `text`, standing there as itself and not as part of something
    /// longer.
    private static func end(
        of token: String, in text: NSString, from place: Int, options: NSString.CompareOptions
    ) -> Int? {
        var start = place
        while start < text.length {
            let found = text.range(of: token, options: options, range: NSRange(location: start, length: text.length - start))
            guard found.location != NSNotFound else { return nil }
            if !continues(text, before: found.location) && !continues(text, after: NSMaxRange(found)) { return NSMaxRange(found) }
            start = found.location + 1
        }
        return nil
    }

    private static func isJoining(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar) || "_-/=&#@".unicodeScalars.contains(scalar)
    }

    private static func continues(_ text: NSString, before location: Int) -> Bool {
        guard location > 0 else { return false }
        let unit = text.character(at: location - 1)
        if unit == 0x2E, location > 1 { return isJoining(text.character(at: location - 2)) && !isSpace(text, location) }
        return isJoining(unit)
    }

    private static func continues(_ text: NSString, after location: Int) -> Bool {
        guard location < text.length else { return false }
        let unit = text.character(at: location)
        // A period, colon or question mark goes on only when something follows it directly.
        if unit == 0x2E || unit == 0x3A || unit == 0x3F {
            return location + 1 < text.length && isJoining(text.character(at: location + 1))
        }
        return isJoining(unit)
    }

    private static func isSpace(_ text: NSString, _ location: Int) -> Bool {
        location < text.length && (text.character(at: location) == 0x20 || text.character(at: location) == 0x0A)
    }

    /// `Dear Dr.` must not come back as `Dear Dr,`. A title that had its period or its name
    /// after it may not be left with a comma, a line break or nothing.
    private static func honorificsAreIntact(_ before: NSString, _ after: NSString) -> Bool {
        func damaged(_ text: NSString) -> [String: (total: Int, broken: Int, severed: Int)] {
            var result: [String: (total: Int, broken: Int, severed: Int)] = [:]
            for match in honorificEndings.matches(in: text) {
                let name = text.substring(with: match.range(at: 1)).lowercased()
                let hasPeriod = match.range(at: 2).location != NSNotFound
                let ending = match.range(at: 3)
                let rest = ending.location == NSNotFound ? "" : text.substring(with: ending)
                let isSevered = !hasPeriod && rest.contains { $0 == "," || $0.isNewline }
                let isBare = !hasPeriod && (ending.location == NSNotFound || NSMaxRange(ending) == text.length)
                var entry = result[name] ?? (0, 0, 0)
                entry.total += 1
                if isSevered || isBare { entry.broken += 1 }
                if isSevered { entry.severed += 1 }
                result[name] = entry
            }
            return result
        }
        let old = damaged(before)
        let new = damaged(after)
        for (name, was) in old {
            // A written-out `Doctor` or `Street` takes the place of the abbreviation.
            let now = new[name] ?? (0, 0, 0)
            if now.broken > was.broken || now.severed > was.severed { return false }
            if now.total < was.total {
                guard let long = longHonorifics[name],
                      after.range(of: long, options: .caseInsensitive).location != NSNotFound else { return false }
            }
        }
        return true
    }

    private static let longHonorifics = [
        "dr": "doctor", "mr": "mister", "prof": "professor", "sr": "senior", "jr": "junior", "st": "st"
    ]
    /// What a dictated address is held together with: `example dot com`.
    private static let linkGlue: Set<String> = ["http", "https", "www"]

    // MARK: Words

    private static func sharesEnoughWords(_ before: Reading, _ after: Reading, policy: YapRewritePolicy) -> Bool {
        // Nothing but small words, as in "it is on": they are all there is to go by.
        let old = before.content.isEmpty ? before.words : before.content
        let new = before.content.isEmpty || after.content.isEmpty ? after.words : after.content
        guard !new.isEmpty else { return true }
        guard !old.isEmpty else { return before.numbers.isEmpty == false && new.count <= 2 }
        // Both ways round: most of the rewrite was spoken, and most of what was spoken is there.
        return mostlyIn(old, new, policy: policy) && mostlyIn(new, old, policy: policy)
    }

    private static func mostlyIn(_ old: [String], _ new: [String], policy: YapRewritePolicy) -> Bool {
        let known = Set(old)
        var byInitial: [Character: Set<String>] = [:]
        for word in known { byInitial[word.first!, default: []].insert(word) }
        var budget = 200_000
        var shared = 0
        for word in new {
            if known.contains(word) { shared += 1; continue }
            for other in byInitial[word.first!] ?? [] where budget > 0 {
                budget -= 1
                if isSpellingOf(word, other) { shared += 1; break }
            }
        }
        return shared > 0 && Double(shared) >= policy.minimumSharedWords * Double(new.count)
    }

    /// `recieve` and `receive`: near enough to be a repair, for words long enough to tell.
    private static func isSpellingOf(_ first: String, _ second: String) -> Bool {
        let a = Array(first.unicodeScalars), b = Array(second.unicodeScalars)
        let shorter = min(a.count, b.count)
        guard shorter >= 4, max(a.count, b.count) <= 40 else { return false }
        let limit = shorter >= 6 ? 2 : 1
        guard abs(a.count - b.count) <= limit else { return false }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let cost = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = row[j]
                row[j] = cost
            }
        }
        return row[b.count] <= limit
    }

    /// Lines up the words both texts share and checks that between each pair of them there are
    /// as many negations as before. That way a "not" can neither go nor move to another word.
    private static func negationsStayInPlace(_ before: Reading, _ after: Reading) -> Bool {
        if before.negations.isEmpty, after.negations.isEmpty { return true }
        guard before.negations.count == after.negations.count else { return false }
        let changes = after.content.difference(from: before.content)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in changes {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        /// For each negation, how many shared words come before it.
        func places(_ reading: Reading, leavingOut gone: Set<Int>) -> [Int] {
            var sharedBefore = [0]
            for index in reading.content.indices { sharedBefore.append(sharedBefore[index] + (gone.contains(index) ? 0 : 1)) }
            return reading.negations.map { sharedBefore[$0] }
        }
        return places(before, leavingOut: removed) == places(after, leavingOut: inserted)
            && negationsStayAmongSmallWords(before, after)
    }

    /// The same over every word, for what the check above cannot see: `not 5 but 3` for
    /// `5 but not 3`, or `he can, she can not` for `he can not, she can`.
    private static func negationsStayAmongSmallWords(_ before: Reading, _ after: Reading) -> Bool {
        func others(_ words: [String]) -> [String] { words.filter { !negators.contains($0) } }
        func places(_ words: [String]) -> [Int] {
            var place = 0
            var result: [Int] = []
            for word in words { if negators.contains(word) { result.append(place) } else { place += 1 } }
            return result
        }
        if others(before.words) == others(after.words) { return places(before.words) == places(after.words) }
        // Lined up with as little change as possible, no negation is among what changed place.
        func marked(_ words: [String]) -> [String] { words.map { negators.contains($0) ? "not" : $0 } }
        return !marked(after.words).difference(from: marked(before.words)).contains { change in
            switch change {
            case .insert(_, let word, _), .remove(_, let word, _): return word == "not"
            }
        }
    }

    /// `you can't swim but I can` has every word of `I can't swim but you can`, and "not" in the
    /// same place among them. Only who cannot swim is another person.
    private static func everyoneKeepsTheirPart(_ before: Reading, _ after: Reading) -> Bool {
        let hasTwoSides = before.sides.values.contains { $0.first > 0 && $0.second > 0 }
        guard hasTwoSides || !before.negations.isEmpty || !before.refusals.isEmpty else { return true }
        let old = Parts(before.words), new = Parts(after.words)

        // Each "not" is about the same person as before, as far as both texts say who.
        guard old.subjects.count == new.subjects.count,
              zip(old.subjects, new.subjects).allSatisfy({ $0.isEmpty || $1.isEmpty || !$0.isDisjoint(with: $1) }) else { return false }

        // What both texts are about comes in the same order. One may repeat less than the other.
        var shared = Set(old.topics.map(\.word)).intersection(new.topics.map(\.word))
        // `this` and `that` tell two things apart only when both are there.
        if !shared.isSuperset(of: pointers.values) { shared.subtract(pointers.values) }
        let was = old.topics.filter { shared.contains($0.word) }
        let now = new.topics.filter { shared.contains($0.word) }
        guard was.count <= now.count
            ? isInOrder(was.map(\.word), in: now.map(\.word)) : isInOrder(now.map(\.word), in: was.map(\.word)) else { return false }

        // And on the same side of each "not", for every word there are as many of as before.
        let oldPlaces = Dictionary(grouping: was, by: \.word).mapValues { $0.map(\.negationsBefore) }
        let newPlaces = Dictionary(grouping: now, by: \.word).mapValues { $0.map(\.negationsBefore) }
        return oldPlaces.allSatisfy { word, places in
            guard let others = newPlaces[word], others.count == places.count else { return true }
            return others == places
        }
    }

    private static func isInOrder(_ few: [String], in many: [String]) -> Bool {
        var rest = few[...]
        for word in many where word == rest.first { rest.removeFirst() }
        return rest.isEmpty
    }

    /// Who and what a text is about, in order, and whom each "not", "refused" or "failed" in it
    /// is about.
    private struct Parts {
        /// People go by one name each: `me` and `my` are `i`.
        var topics: [(word: String, negationsBefore: Int)] = []
        /// For each negation the people it may be about. Empty when the text does not say, or
        /// not for certain.
        var subjects: [Set<String>] = []

        init(_ words: [String]) {
            typealias Guard = YapProtectedTokenRewriteGuard
            /// The last one named for certain, and the ones since then that could be somebody.
            var person: String?
            var maybe: Set<String> = []

            func meet(_ index: Int) {
                let word = words[index]
                if let somebody = Guard.people[word] {
                    topics.append((somebody, subjects.count))
                    // `you know` and `i mean` are mostly just said.
                    if index + 1 < words.count, Guard.asides.contains(words[index + 1]) {
                        maybe.insert(somebody)
                    } else {
                        (person, maybe) = (somebody, [])
                    }
                    return
                }
                if let somebody = Guard.perhapsPeople[word] { maybe.insert(somebody) }
                // `this Friday` can stand at either end of a sentence.
                if let pointer = Guard.pointers[word], index + 1 == words.count || !Guard.dayWords.contains(words[index + 1]) {
                    topics.append((pointer, subjects.count))
                }
                if !Guard.smallWords.contains(word), !Guard.dayWords.contains(word), !Guard.looseWords.contains(word),
                   !word.contains(where: \.isNumber) {
                    topics.append((Reading.stem(word), subjects.count))
                }
            }

            var index = 0
            while index < words.count {
                let word = words[index]
                if Guard.negators.contains(word) || Guard.refusals[word] != nil {
                    // `why can't we go` is about us, not about whoever came before.
                    if word == "not", index + 1 < words.count, Guard.people[words[index + 1]] != nil,
                       index > 0, Guard.helpers.contains(words[index - 1]),
                       index == 1 || Guard.questionWords.contains(words[index - 2]) {
                        meet(index + 1)
                        index += 1
                    }
                    subjects.append(person.map { maybe.union([$0]) } ?? [])
                } else {
                    meet(index)
                }
                index += 1
            }
        }
    }

    // MARK: Reading a text

    /// A text taken apart once, for all the checks.
    private struct Reading {
        let text: NSString
        let tokens: [YapProtectedToken]
        /// Lowercased, with contractions taken apart and stutters removed.
        let words: [String]
        /// The words that carry the meaning, without endings, numbers or small words.
        let content: [String]
        /// For each negation, how many words of `content` come before it.
        let negations: [Int]
        let refusals: [String]
        let days: [String]
        let numbers: [String]
        /// For each pair in `opposites`, how many words of either side there are.
        let sides: [Int: (first: Int, second: Int)]

        var isBlank: Bool { words.isEmpty && numbers.isEmpty && tokens.isEmpty }

        init(_ string: String) {
            text = string as NSString
            tokens = YapProtectedTokenRewriteGuard.extractProtectedTokens(from: string)
            words = Self.withoutStutters(Self.normalizedWords(in: text))
            var content: [String] = []
            var negations: [Int] = []
            var refusals: [String] = []
            var days: [String] = []
            var sides: [Int: (first: Int, second: Int)] = [:]
            for word in words {
                for side in YapProtectedTokenRewriteGuard.sidesOfWords[Self.stem(word)] ?? [] {
                    var count = sides[side.pair] ?? (0, 0)
                    if side.isFirst { count.first += 1 } else { count.second += 1 }
                    sides[side.pair] = count
                }
                if YapProtectedTokenRewriteGuard.negators.contains(word) { negations.append(content.count); continue }
                if YapProtectedTokenRewriteGuard.dayWords.contains(word) { days.append(word) }
                if let refusal = YapProtectedTokenRewriteGuard.refusals[word] {
                    refusals.append(refusal)
                    content.append(refusal)
                } else if !YapProtectedTokenRewriteGuard.smallWords.contains(word), !word.contains(where: \.isNumber) {
                    content.append(Self.stem(word))
                }
            }
            self.content = content
            self.negations = negations
            self.refusals = refusals
            self.days = days
            self.sides = sides
            numbers = YapNumberReader.facts(in: text, skipping: Self.verbatimRanges(tokens))
        }

        /// Numbers inside a link or a file name are compared with it, letter for letter.
        private static func verbatimRanges(_ tokens: [YapProtectedToken]) -> [NSRange] {
            tokens.filter { [.link, .filePath, .commandFlag, .technical].contains($0.kind) }.map(\.range)
        }

        /// The numbers, leaving out the ones a list put in front of its lines.
        var numbersWithoutListMarkers: [String] {
            let markers = YapProtectedTokenRewriteGuard.listMarkers.matches(in: text)
            guard markers.count >= 2 else { return numbers }
            for (index, marker) in markers.enumerated() where text.substring(with: marker.range(at: 1)) != String(index + 1) {
                return numbers
            }
            let skipped = YapTextSpans.merged(Self.verbatimRanges(tokens) + markers.map(\.range))
            return YapNumberReader.facts(in: text, skipping: skipped)
        }

        /// Every run of letters or digits, for checking that a link was spoken.
        var allWordPieces: [String] { Self.pieces(of: text as String) }

        static func pieces(of text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }

        static func normalizedWords(in text: NSString) -> [String] {
            YapProtectedTokenRewriteGuard.wordPattern.ranges(in: text).flatMap { range -> [String] in
                let word = YapProtectedTokenRewriteGuard.normalized(text.substring(with: range))
                switch word {
                case "won't", "wont": return ["will", "not"]
                case "can't", "cant", "cannot": return ["can", "not"]
                case "shan't": return ["shall", "not"]
                case "ain't", "aint": return ["is", "not"]
                default: break
                }
                if word.hasSuffix("n't") { return [String(word.dropLast(3)), "not"] }
                if YapProtectedTokenRewriteGuard.bareContractions.contains(word) { return [String(word.dropLast(2)), "not"] }
                if let mark = word.firstIndex(of: "'") {
                    return [String(word[..<mark]), String(word[word.index(after: mark)...])].filter { !$0.isEmpty }
                }
                return [word]
            }
        }

        /// `I did not I did not approve` says it once. Repeats of up to six words are dropped.
        static func withoutStutters(_ words: [String]) -> [String] {
            var result: [String] = []
            for word in words {
                result.append(word)
                for length in 1...6 where result.count >= 2 * length {
                    if result.suffix(length) == result.dropLast(length).suffix(length) {
                        result.removeLast(length)
                        break
                    }
                }
            }
            return result
        }

        static func stem(_ word: String) -> String {
            if let base = YapProtectedTokenRewriteGuard.irregular[word] { return base }
            var stem = word
            for ending in ["ing", "ied", "ies", "ed", "es", "s"] where stem.count >= ending.count + 3 && stem.hasSuffix(ending) {
                if ending == "s", stem.hasSuffix("ss") { break }
                stem.removeLast(ending.count)
                if ending == "ied" || ending == "ies" { stem.append("y") }
                break
            }
            if stem.count >= 4, stem.hasSuffix("e") { stem.removeLast() }
            if stem.count >= 4, let last = stem.last, stem.dropLast().last == last, last != "s", last != "l" { stem.removeLast() }
            return stem
        }
    }

    // MARK: Word lists

    fileprivate static let wordPattern = YapTrustPattern(#"[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:['’‘‛ʼʹ′´`＇][\p{L}\p{M}]+)*"#)
    /// Everything that keyboards and other apps put where an apostrophe belongs.
    private static let apostrophes: Set<Character> = ["’", "‘", "‛", "ʼ", "ʹ", "′", "´", "`", "＇"]
    fileprivate static let listMarkers = YapTrustPattern(#"(?:^|(?<=\n))[ \t]{0,8}(\d{1,3})[.)][ \t]"#)

    fileprivate static func normalized(_ word: String) -> String {
        String(word.lowercased().map { apostrophes.contains($0) ? "'" : $0 })
    }

    private static func isNegationAnchor(_ word: String) -> Bool {
        negators.contains(word) || word.hasSuffix("n't") || word == "cannot" || word == "cant" || word == "wont"
            || word == "aint" || bareContractions.contains(word) || refusals[word] != nil
    }

    fileprivate static let negators: Set<String> = [
        "not", "never", "no", "none", "without", "nothing", "nobody", "nowhere", "neither", "nor",
        // German and Dutch
        "nicht", "nichts", "nie", "niemals", "kein", "keine", "keinen", "keinem", "keiner", "keines", "ohne",
        "niet", "niets", "geen", "nooit", "zonder",
        // French, Spanish, Italian and Portuguese
        "ne", "n", "pas", "jamais", "aucun", "aucune", "sans", "nunca", "jamás", "nada", "ningún", "ninguna",
        "sin", "non", "mai", "senza", "nessuno", "não", "nao", "sem", "nenhum", "nenhuma",
        // Hindi, and Hindi in Latin letters
        "नहीं", "मत", "nahi", "nahin", "nahī"
    ]
    private static let negationsInsideWords = YapTrustPattern("[不没沒未無无]|ない|なかった|ません|않|못")
    fileprivate static let bareContractions: Set<String> = [
        "didnt", "dont", "doesnt", "havent", "hasnt", "hadnt", "isnt", "arent", "wasnt", "werent",
        "shouldnt", "wouldnt", "couldnt", "mustnt", "neednt"
    ]
    /// Verbs that say no by themselves, whatever form they are in.
    fileprivate static let refusals: [String: String] = {
        var result: [String: String] = [:]
        for (base, forms) in [
            "refuse": ["refuse", "refuses", "refused", "refusing"],
            "decline": ["decline", "declines", "declined", "declining"],
            "block": ["block", "blocks", "blocked", "blocking"],
            "reject": ["reject", "rejects", "rejected", "rejecting"],
            "cancel": ["cancel", "cancels", "cancelled", "canceled", "cancelling", "canceling"],
            "deny": ["deny", "denies", "denied", "denying"],
            "fail": ["fail", "fails", "failed", "failing"]
        ] {
            for form in forms { result[form] = base }
        }
        return result
    }()
    private static let opposingPrefixes = ["un", "dis", "de", "in", "im", "ir", "il", "non", "mis"]

    /// Words that turn a sentence around when one takes the place of the other. Any form of a
    /// word will do: they are compared without their endings.
    private static let opposites: [(String, String)] = [
        ("on", "off"), ("in", "out"), ("up", "down"), ("over", "under"),
        ("true truly truth correct right", "false falsely untrue incorrect wrong"),
        ("yes yeah yep yup", "no nope nah"), ("left", "right"), ("above", "below"),
        ("before", "after"), ("earlier early", "later late"), ("previous", "next"), ("first", "last"),
        ("enable enablement", "disable"), ("open opening", "close closed closure shut"),
        ("allow permit approve approval accept acceptance grant agree authorize confirm",
         "deny denial forbid forbidden forbade prohibit block reject rejection decline refuse refusal disallow disapprove disapproval"),
        ("public publicly", "private privately"),
        ("start begin began begun resume", "stop halt end pause quit"),
        ("include inclusion inclusive", "exclude exclusion exclusive omit"),
        ("add addition insert", "remove removal delete deletion subtract"), ("keep kept", "delete remove discard"),
        ("pass succeed success successful", "fail failure failed"),
        ("show shown visible", "hide hid hidden invisible"), ("online", "offline"),
        ("win won", "lose lost"), ("buy bought", "sell sold"), ("push", "pull"), ("send", "receive"),
        ("increase raise rise rose", "decrease reduce lower fall fell"), ("more", "less fewer"), ("most", "least"),
        ("high higher highest", "low lower lowest"), ("maximum max", "minimum min"),
        ("good better best", "bad worse worst"), ("always", "never"), ("all", "none"), ("same", "different"),
        ("import", "export"), ("encrypt", "decrypt"), ("attach", "detach"), ("love", "hate"), ("safe", "unsafe dangerous")
    ]
    private static let contrasts: Set<String> = [
        "but", "and", "or", "yet", "only", "just", "while", "whereas", "though", "although", "instead", "rather", "because", "unless", "until"
    ]
    /// The first four of them.
    private static let particlePairs = 0..<4
    fileprivate static let sidesOfWords: [String: [(pair: Int, isFirst: Bool)]] = {
        var result: [String: [(pair: Int, isFirst: Bool)]] = [:]
        for (pair, words) in opposites.enumerated() {
            for (side, isFirst) in [(words.0, true), (words.1, false)] {
                for stem in Set(side.split(separator: " ").map { Reading.stem(String($0)) }) {
                    result[stem, default: []].append((pair, isFirst))
                }
            }
        }
        return result
    }()

    fileprivate static let dayWords: Set<String> = [
        "today", "tomorrow", "yesterday", "tonight", "midnight", "noon",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"
    ]

    fileprivate static let irregular: [String: String] = [
        "sent": "send", "went": "go", "gone": "go", "goes": "go", "made": "mak", "done": "do", "got": "get",
        "gotten": "get", "said": "say", "told": "tell", "took": "tak", "taken": "tak", "gave": "giv",
        "given": "giv", "met": "meet", "paid": "pay", "wrote": "writ", "written": "writ"
    ]

    /// Everybody a small word can stand for, however it is written.
    private static let people: [String: String] = {
        var result: [String: String] = [:]
        for (person, forms) in [
            "i": "i me my mine myself im ive", "you": "you your yours yourself yourselves youre youve youll youd",
            "he": "he him his himself hes", "she": "she her hers herself shes", "it": "it its itself",
            "we": "we us our ours ourselves weve", "they": "they them their theirs themselves theyre theyve theyll theyd"
        ] {
            for form in forms.split(separator: " ") { result[String(form)] = person }
        }
        return result
    }()
    /// `were not going` can be "we're", and `there not ready` "they're".
    private static let perhapsPeople = [
        "ill": "i", "id": "i", "were": "we", "well": "we", "wed": "we", "hell": "he", "hed": "he", "shell": "she", "shed": "she",
        "there": "they", "these": "they", "those": "they", "that": "it", "thats": "it", "this": "it"
    ]
    private static let pointers = ["this": "this", "these": "this", "that": "that", "those": "that", "thats": "that"]
    private static let asides: Set<String> = ["know", "mean", "think", "guess", "believe", "suppose", "see"]
    /// Words that may stand almost anywhere in a sentence without changing it.
    private static let looseWords: Set<String> = [
        "honestly", "really", "actually", "probably", "basically", "literally", "obviously", "definitely", "certainly", "apparently",
        "unfortunately", "sadly", "hopefully", "currently", "frankly", "seriously", "simply", "clearly", "usually", "personally",
        "finally", "still", "also", "even", "maybe", "perhaps", "already", "yet", "anyway", "now", "please", "kind", "kinda", "sort", "sorta",
        "sorry", "thanks", "ok", "okay", "hey", "hi", "hello", "however", "though"
    ]
    private static let helpers: Set<String> = [
        "is", "are", "was", "were", "am", "do", "does", "did", "have", "has", "had", "will", "would", "shall", "should",
        "can", "could", "may", "might", "must"
    ]
    private static let questionWords: Set<String> = ["why", "how", "when", "where", "what", "who", "which"]

    /// Words that hold a sentence together and say little about what it is about.
    fileprivate static let smallWords: Set<String> = [
        "a", "an", "the", "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them",
        "my", "your", "his", "its", "our", "their", "this", "that", "these", "those", "there",
        "am", "is", "are", "was", "were", "be", "been", "being", "do", "does", "did", "have", "has", "had",
        "will", "would", "shall", "should", "can", "could", "may", "might", "must",
        "m", "s", "re", "ve", "ll", "d", "t",
        "and", "or", "but", "so", "if", "then", "than", "as", "of", "in", "on", "at", "to", "for", "from",
        "by", "with", "about", "into", "um", "uh", "erm", "hmm", "ah", "oh", "like", "well", "just",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred",
        "thousand", "million", "billion", "percent", "dollar", "dollars", "pm", "p", "point"
    ]
}

// MARK: - Settled text

/// What to do with a rewrite that arrives after its text is already on screen.
public enum YapSettledTextDecision: Equatable, Sendable, YapRedactedDebugOutput {
    /// Everything already read stays where it is; put this text in.
    case applyInPlace(String)
    /// It would change words already on screen: show it as an offer and touch nothing.
    case offerOnly(proposed: String)

    public var redactedSummary: String {
        switch self {
        case .applyInPlace(let text): return "applyInPlace(\(text.count) characters)"
        case .offerOnly(let text): return "offerOnly(\(text.count) characters)"
        }
    }
}

/// Remembers how much of a text has settled, so that it never jumps or reflows behind
/// somebody's eyes.
public struct YapSettledTextGuard: Equatable, Sendable, YapRedactedDebugOutput {
    public private(set) var settledText: String

    public init(settledText: String = "") {
        self.settledText = settledText
    }

    /// `text` is on screen now and is to stay as it is. Text that merely adds to what had
    /// settled moves the line further along. Anything else is refused and returns false: only
    /// `replaceSettledText` may take settled words back.
    @discardableResult
    public mutating func settle(_ text: String) -> Bool {
        guard Self.extends(settledText, with: text) else { return false }
        settledText = text
        return true
    }

    /// The person changed the text themselves, or a new one began.
    public mutating func replaceSettledText(with text: String = "") {
        settledText = text
    }

    /// `proposed` is the whole text as the rewrite would have it.
    public func decide(proposed: String) -> YapSettledTextDecision {
        Self.extends(settledText, with: proposed) ? .applyInPlace(proposed) : .offerOnly(proposed: proposed)
    }

    private static func extends(_ settled: String, with text: String) -> Bool {
        guard !settled.isEmpty else { return true }
        // Compared by scalar: `==` takes an accent typed two ways for the same text, and one
        // drawn in place of the other can still move the line.
        let old = settled.unicodeScalars
        guard text.unicodeScalars.starts(with: old) else { return false }
        let end = text.unicodeScalars.index(text.startIndex, offsetBy: old.count)
        guard end < text.endIndex else { return true }
        // An accent or a joiner would change the last character, and a letter the last word.
        guard end.samePosition(in: text) != nil else { return false }
        let last = settled.last!
        let next = text[end]
        return !((last.isLetter || last.isNumber) && (next.isLetter || next.isNumber))
    }

    public var redactedSummary: String { "YapSettledTextGuard(\(settledText.count) characters settled)" }
}
