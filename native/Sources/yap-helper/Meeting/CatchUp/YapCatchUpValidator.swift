import Foundation

// What a model wrote, and how much of it is true. A model cites lines and never writes down who
// said something or when: both are looked up. What the cited line does not bear out is dropped.

/// A model's answer as it came, checked by nobody.
public struct YapCatchUpDraft: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        /// Nil in notes.
        public var section: YapCatchUpCard.Section?
        public var text: String
        /// The number of the cited line: 17 for "t17".
        public var line: Int?

        public init(section: YapCatchUpCard.Section?, text: String, line: Int?) {
            self.section = section
            self.text = text
            self.line = line
        }
    }

    public var gist: String
    public var items: [Item]

    public init(gist: String = "", items: [Item] = []) {
        self.gist = gist
        self.items = items
    }

    /// Reads the JSON object in `raw`, also between other words, in a code fence or cut off in the
    /// middle, and failing that a list whose points name their line. Nil when it is neither.
    public static func parse(_ raw: String) -> YapCatchUpDraft? {
        if let object = object(in: raw) {
            var draft = YapCatchUpDraft(gist: (object["gist"] as? String) ?? "")
            let keys: [(String, YapCatchUpCard.Section?)] = [
                ("forYou", .forYou), ("for_you", .forYou), ("decisions", .decisions), ("openThreads", .openThreads),
                ("open_threads", .openThreads), ("positions", .positions), ("notes", nil),
            ]
            for (key, section) in keys {
                for value in object[key] as? [Any] ?? [] {
                    if let item = value as? [String: Any], let text = item["text"] as? String {
                        draft.items.append(Item(section: section, text: text, line: number(item["turn"] ?? item["id"])))
                    } else if let text = value as? String {
                        draft.items.append(cited(text, section: section))
                    }
                }
            }
            return draft
        }
        let items = raw.split(whereSeparator: \.isNewline).compactMap { line -> Item? in
            guard YapCatchUpText.contains(#"^\s*(?:[-*•]|\d{1,2}[.)])\s"#, in: String(line)) else { return nil }
            return cited(YapCatchUpText.replacing(#"^\s*(?:[-*•]|\d{1,2}[.)])\s+"#, in: String(line)), section: .positions)
        }
        return items.isEmpty ? nil : YapCatchUpDraft(items: items)
    }

    private static func number(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        guard let text = value as? String, let digits = YapCatchUpText.matches(#"\d+"#, in: text).first else { return nil }
        return Int(digits)
    }

    /// "Wants to ship on Friday (t4)".
    private static func cited(_ text: String, section: YapCatchUpCard.Section?) -> Item {
        let pattern = #"\s*[\[(]?\bt(\d+)\b[\])]?\s*[:.]?\s*"#
        guard let tag = YapCatchUpText.matches(pattern, in: text).first else { return Item(section: section, text: text, line: nil) }
        return Item(section: section, text: YapCatchUpText.replacing(pattern, in: text, with: " "), line: number(tag))
    }

    private static func object(in raw: String) -> [String: Any]? {
        guard let start = raw.firstIndex(of: "{") else { return nil }
        let body = raw[start...]
        // Closed where it ends, or after the last thing that was whole.
        var open: [Character] = []
        var isInString = false, isEscaped = false
        var whole: (end: String.Index, open: [Character])?
        for index in body.indices {
            let character = body[index]
            if isEscaped { isEscaped = false; continue }
            if isInString {
                if character == "\\" { isEscaped = true } else if character == "\"" { isInString = false }
                continue
            }
            switch character {
            case "\"": isInString = true
            case "{", "[": open.append(character == "{" ? "}" : "]")
            case "}", "]":
                guard open.popLast() == character else { return nil }
                whole = (body.index(after: index), open)
            default: break
            }
            if open.isEmpty { break }
        }
        guard let whole else { return nil }
        let json = String(body[..<whole.end]) + String(whole.open.reversed())
        return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }
}

public enum YapCatchUpValidator {
    public struct Checked: Equatable, Sendable {
        public var card: YapCatchUpCard
        public var kept: Int
        public var dropped: Int
    }

    static let textLimit = 190
    static let gistLimit = 320
    static let quoteLimit = 240

    /// The words for saying something, which a summary may add.
    private static let reporting = YapCatchUpText.content("""
        says said say tells told asks asked asking wants wanted wanting thinks thought suggests suggested proposes proposed agrees agreed \
        plans planned needs needed mentions mentioned explains explained reports reported confirms confirmed offers offered discusses \
        discussed talked talking hopes expects believes feels notes noted speaker listener someone somebody whether still
        """)

    /// The card, with only what the lines bear out. `invalidOutput` when most of it was made up,
    /// or nothing is left.
    public static func card(
        from draft: YapCatchUpDraft, lines: [YapCatchUpLine], itemLimit: Int, listenerNames: [String] = []
    ) -> Result<Checked, YapCatchUpFailure> {
        let source = Source(lines, listenerNames: listenerNames)
        var card = YapCatchUpCard()
        var seen: [(line: Int, words: Set<String>)] = []
        var kept = 0, dropped = 0
        // What is asked of the reader first: said twice, a thing stays where it matters most.
        for section in YapCatchUpCard.Section.allCases {
            for item in draft.items where (item.section ?? .positions) == section {
                guard let (line, text) = source.checked(item) else {
                    dropped += 1
                    continue
                }
                let words = YapCatchUpText.content(text)
                // Saying the same thing twice is no lie, only no news.
                if seen.contains(where: { YapCatchUpText.overlap($0.words, words) >= 0.7 }) { continue }
                var place = section
                // Nobody asks themselves, and what was not put to the reader is not for them.
                if section == .forYou, !source.isPutToListener(line) { place = line.text.hasSuffix("?") ? .openThreads : .positions }
                if section == .decisions, text.hasSuffix("?") || YapCatchUpExtractive.isOnePersonsPlan(line.text) { place = .openThreads }
                if place != .decisions, source.asksListenerByName(line) { place = .forYou }
                guard card[place].count < place.limit, card.items.count < itemLimit else { continue }
                seen.append((line.number, words))
                kept += 1
                card[place].append(YapCatchUpItem(
                    text: text, speaker: line.speaker, turnID: source.turnID(of: text, in: line), at: line.at.timeIntervalSince1970,
                    quote: YapCatchUpText.clipped(line.text, to: quoteLimit), isVerbatim: false))
            }
        }
        // Asked by name and overlooked by the model: that is what somebody catches up for.
        for line in lines.reversed() where source.asksListenerByName(line) && card.forYou.count < YapCatchUpCard.Section.forYou.limit {
            let text = source.request(in: line), words = YapCatchUpText.content(text)
            guard !card.forYou.contains(where: { $0.turnID == line.turnIDs[0] }),
                  !seen.contains(where: { YapCatchUpText.overlap($0.words, words) >= 0.5 }) else { continue }
            seen.append((line.number, words))
            card.forYou.append(YapCatchUpItem(
                text: text, speaker: line.speaker, turnID: line.turnIDs[0], at: line.at.timeIntervalSince1970,
                quote: YapCatchUpText.clipped(line.text, to: quoteLimit), isVerbatim: true))
        }
        let gist = YapCatchUpText.clean(draft.gist)
        if !gist.isEmpty {
            let told = YapCatchUpExtractive.sentences(gist).filter(source.bearsOut).joined(separator: " ")
            if told.isEmpty { dropped += 1 } else { card.gist = YapCatchUpText.clipped(told, to: gistLimit) }
        }
        guard kept > 0 || !card.gist.isEmpty, dropped <= kept + (card.gist.isEmpty ? 0 : 1) else { return .failure(.invalidOutput) }
        return .success(Checked(card: card, kept: kept, dropped: dropped))
    }

    /// Notes on `lines`, each with the line it is about.
    static func notes(from draft: YapCatchUpDraft, lines: [YapCatchUpLine], listenerNames: [String]) -> [(line: YapCatchUpLine, text: String)] {
        let source = Source(lines, listenerNames: listenerNames)
        return Array(draft.items.compactMap(source.checked).prefix(6))
    }

    // MARK: Against what was said

    private struct Source {
        let lines: [Int: YapCatchUpLine]
        let words: Set<String>
        let stems: Set<String>
        let numbers: Set<String>
        /// What each of them said, by name.
        let saidBy: [String: Set<String>]
        let speakers: [YapCatchUpSpeaker]
        let listenerNames: [String]
        /// German writes every noun with a capital: there a capital says nothing about names.
        let capitalsAreNames: Bool

        init(_ all: [YapCatchUpLine], listenerNames: [String]) {
            lines = Dictionary(all.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
            speakers = Array(Set(all.map(\.speaker)))
            self.listenerNames = listenerNames.filter { !$0.isEmpty }
            let everything = (all.map(\.text) + speakers.map(\.name) + listenerNames).joined(separator: "\n")
            words = Set(YapCatchUpText.words(everything))
            stems = YapCatchUpText.content(everything)
            numbers = YapCatchUpText.numbers(everything)
            saidBy = Dictionary(grouping: all, by: \.speaker.name).mapValues { YapCatchUpText.content($0.map(\.text).joined(separator: "\n")) }
            let said = all.map(\.text).joined(separator: " ")
            let capitals = Self.capitalised(said).count
            capitalsAreNames = Double(capitals) <= 0.2 * Double(max(10, YapCatchUpText.words(said).count))
        }

        /// The words with a capital that do not begin a sentence.
        private static func capitalised(_ text: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: #"(?<=[\p{Ll}\p{N},;:'’\")] )\p{Lu}[\p{L}\p{M}\p{N}'’]+"#) else { return [] }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
        }

        private func isKnown(_ name: String) -> Bool {
            YapCatchUpText.words(name).allSatisfy { word in
                let bare = word.hasSuffix("'s") ? String(word.dropLast(2)) : word
                return words.contains(bare) || stems.contains(String(bare.prefix(5))) || ["i", "i'm", "i'll", "i've", "i'd"].contains(bare)
            }
        }

        /// A name that nobody said and nobody has.
        private func namesAStranger(_ text: String) -> Bool {
            guard capitalsAreNames else { return false }
            if Self.capitalised(text).contains(where: { !isKnown($0) }) { return true }
            // "Marcus will send it": the first word has a capital anyway, and what follows gives it away.
            let opening = #"^\p{Lu}[\p{L}'’]+(?=(?:['’]s)?\s+(?:will|is|was|has|had|and|said|says|asked|asks|wants|agreed|needs|can|should|would|thinks)\b)"#
            guard let first = YapCatchUpText.matches(opening, in: text).first, first.first?.isUppercase == true else { return false }
            let common: Set<String> = ["the", "everyone", "everybody", "nobody", "someone", "they", "he", "she", "it", "we", "you", "this", "that", "there", "team", "who", "what"]
            return !isKnown(first) && !common.contains(first.lowercased())
        }

        /// The item's line and its text, or nil when the line does not say that.
        func checked(_ item: YapCatchUpDraft.Item) -> (line: YapCatchUpLine, text: String)? {
            guard let number = item.line, let line = lines[number] else { return nil }
            var text = YapCatchUpText.replacing(#"[<>]|\*\*"#, in: YapCatchUpText.clean(item.text)).trimmingCharacters(in: .whitespaces)
            text = YapCatchUpText.replacing(#"\s*[\[(]t\d+[\])]"#, in: text)
            // A small model that gets stuck says one sentence over and over.
            var told: [String] = []
            for sentence in YapCatchUpExtractive.sentences(text) where !told.contains(sentence) { told.append(sentence) }
            text = told.joined(separator: " ")
            // "Priya: wants …" is under Priya's name already. Under somebody else's it is a mix-up,
            // unless the line itself speaks of Priya.
            for speaker in speakers.sorted(by: { $0.name.count > $1.name.count }) {
                let name = "^" + NSRegularExpression.escapedPattern(for: speaker.name) + #"(?:\s*[:—–-]\s*|\s+(?=\p{Ll}))"#
                guard YapCatchUpText.contains(name, in: text) else { continue }
                if speaker.name == line.speaker.name {
                    let rest = YapCatchUpText.replacing(name, in: text)
                    text = rest
                } else if speaker.kind != .you, !YapCatchUpText.contains(#"(?<!\p{L})\#(NSRegularExpression.escapedPattern(for: speaker.name))(?!\p{L})"#, in: line.text) {
                    return nil
                }
                break
            }
            text = YapCatchUpText.clipped(text.trimmingCharacters(in: .whitespacesAndNewlines), to: YapCatchUpValidator.textLimit)
            guard YapCatchUpText.words(text).count >= 2, !YapCatchUpText.contains(#"\bas an ai\b|\bi (?:cannot|can't) (?:help|assist)\b"#, in: text) else { return nil }

            let around = [lines[number - 1]?.text, line.text, lines[number + 1]?.text].compactMap { $0 }.joined(separator: "\n")
            guard YapCatchUpText.numbers(text).isSubset(of: YapCatchUpText.numbers(line.text)), !namesAStranger(text) else { return nil }
            let own = YapCatchUpText.content(line.text + " " + line.speaker.name)
            let said = YapCatchUpText.content(text).subtracting(YapCatchUpValidator.reporting.subtracting(own))
            guard !said.isEmpty else { return nil }
            func support(_ source: Set<String>) -> Double { Double(said.intersection(source).count) / Double(said.count) }
            let names = YapCatchUpText.content((speakers.map(\.name) + listenerNames).joined(separator: " "))
            guard support(own.union(names)) >= 0.34, support(own.union(names).union(YapCatchUpText.content(around))) >= 0.5 else { return nil }
            // "We won’t ship" is not "ship".
            let closest = YapCatchUpExtractive.sentences(line.text).max {
                said.intersection(YapCatchUpText.content($0)).count < said.intersection(YapCatchUpText.content($1)).count
            } ?? line.text
            if YapCatchUpText.isNegated(text) ? !YapCatchUpText.isNegated(line.text) : (YapCatchUpText.isNegated(closest) && !Self.isPolite(closest)) {
                return nil
            }
            return (line, text)
        }

        private static func isPolite(_ text: String) -> Bool {
            YapCatchUpText.contains(#"\bno (?:rush|worries|problem|pressure)\b|\bnot only\b|\b(?:don|can|isn|aren|didn|won|wouldn|couldn|shouldn)['’]t (?:worry|wait|hesitate|we|you|it|that|they|i)\b|^\W*no[,.]"#, in: text)
        }

        /// A sentence about the whole. One that names people is held to what those people said.
        func bearsOut(_ sentence: String) -> Bool {
            guard YapCatchUpText.numbers(sentence).isSubset(of: numbers), !namesAStranger(sentence) else { return false }
            let named = speakers.map(\.name).filter {
                YapCatchUpText.contains(#"(?<!\p{L})\#(NSRegularExpression.escapedPattern(for: $0))(?!\p{L})"#, in: sentence)
            }
            let names = YapCatchUpText.content((speakers.map(\.name) + listenerNames).joined(separator: " "))
            let said = YapCatchUpText.content(sentence).subtracting(YapCatchUpValidator.reporting).subtracting(names)
            guard !said.isEmpty else { return false }
            let heard = named.isEmpty ? stems : named.reduce(into: Set<String>()) { $0.formUnion(saidBy[$1] ?? []) }
            return Double(said.intersection(heard).count) / Double(said.count) >= 0.5
        }

        func isPutToListener(_ line: YapCatchUpLine) -> Bool {
            line.speaker.kind != .you && YapCatchUpExtractive.addresses(line.text, listenerNames: listenerNames)
        }

        /// "Raj, can you send it?", to Raj.
        func asksListenerByName(_ line: YapCatchUpLine) -> Bool {
            line.speaker.kind != .you && YapCatchUpExtractive.addresses(line.text, listenerNames: [])
                && YapCatchUpExtractive.names(listenerNames, in: line.text)
        }

        /// The sentences of the line from the listener's name on.
        func request(in line: YapCatchUpLine) -> String {
            let sentences = YapCatchUpExtractive.sentences(line.text)
            let from = sentences.firstIndex { YapCatchUpExtractive.names(listenerNames, in: $0) } ?? 0
            return YapCatchUpText.clipped(sentences[from...].prefix(2).joined(separator: " "), to: YapCatchUpExtractive.textLimit)
        }

        /// Of the turns in a line, the first. They are seconds apart.
        func turnID(of text: String, in line: YapCatchUpLine) -> String { line.turnIDs[0] }
    }
}

// MARK: - Without a model

/// The card made of what was said, word for word. The same turns always give the same card.
public enum YapCatchUpExtractive {
    public static let itemLimit = 4
    static let textLimit = 145

    private static let decisionCue =
        #"\b(?:we|we've|we have|i've|they|all) (?:have )?(?:decided|agreed|settled)\b|^\W*(?:decided|agreed)\b|\bdecision(?: is)?\b|\blet['’]s (?:go with|lock|ship|keep|drop)\b|\bwe(?:['’]ll| will|['’]re going to) go with\b"#
    private static let openCue =
        #"\b(?:i['’]ll|i will|we['’]ll|we will|i need to|we need to|you need to|someone (?:needs|has) to|next steps?|to-?do|follow up|action item|still (?:open|need|waiting)|remind me|blocked|blocker)\b"#
    private static let addressCue =
        #"\b(?:can|could|would|will|did|do|have|are|should) you\b|\byou (?:need|have) to\b|\bplease\b|\byour\b|\b(?:puedes|podr[ií]as|tu|pouvez|peux|votre|kannst|k[öo]nnen sie|puoi|voc[êe])\b"#
    private static let keywords = [
        "decided", "agreed", "decision", "plan", "ship", "launch", "release", "deadline", "tomorrow", "today", "monday", "tuesday", "wednesday",
        "thursday", "friday", "next week", "next step", "action", "todo", "follow up", "blocker", "blocked", "issue", "bug", "fix", "need to",
        "needs to", "will ", "i'll", "we'll", "let's", "can you", "could you", "should we", "what do you think", "question", "confirm", "review",
        "deploy", "merge", "budget", "timeline", "priority",
    ]

    /// Whether a line is put to the listener: it has a question or a request in it, or their name.
    static func addresses(_ text: String, listenerNames: [String]) -> Bool {
        if text.contains("?") || text.contains("？") || YapCatchUpText.contains(addressCue, in: text) { return true }
        return names(listenerNames, in: text)
    }

    static func names(_ listenerNames: [String], in text: String) -> Bool {
        let words = Set(YapCatchUpText.words(text))
        return listenerNames.contains { name in
            guard let first = YapCatchUpText.words(name).first, first.count > 1, first != "you" else { return false }
            return words.contains(first)
        }
    }

    /// "I can take that": an offer, and nothing that was settled.
    static func isOnePersonsPlan(_ text: String) -> Bool {
        !YapCatchUpText.contains(decisionCue, in: text)
            && YapCatchUpText.contains(#"\bi(?:['’]ll| will| can| could| might| want| think| need)\b|\?\s*$"#, in: text)
    }

    static func sentences(_ text: String) -> [String] {
        let found = YapCatchUpText.matches(#"[^.!?…。？！]+(?:[.!?…](?=\S)[^.!?…。？！]*)*[.!?…。？！]*"#, in: text)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return found.isEmpty ? [text] : found
    }

    /// How much a line has to say.
    static func salience(_ text: String) -> Double {
        let plain = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let count = YapCatchUpText.words(text).count
        var score = 1.0
        if count <= 2 || YapCatchUpText.isFiller(text) {
            score -= 2.5
        } else if (6...36).contains(count) {
            score += 1.4
        } else {
            score += count > 36 ? 0.9 : 0.3
        }
        if plain.contains("?") || plain.contains("？") { score += 1.8 }
        score += min(3, Double(keywords.filter(plain.contains).count) * 0.9)
        if YapCatchUpText.contains(decisionCue, in: plain) { score += 1 }
        if plain.contains(where: \.isNumber) { score += 0.6 }
        return score
    }

    public static func card(_ turns: [YapCatchUpTurn], listenerNames: [String] = [], limit: Int = itemLimit) -> YapCatchUpCard {
        let words = YapCatchUpPacker.wordCount(turns)
        let ordered = turns.compactMap { turn -> YapCatchUpTurn? in
            var turn = turn
            turn.text = YapCatchUpText.clean(turn.text)
            return turn.text.isEmpty ? nil : turn
        }.sorted { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }

        if words < YapCatchUpPacker.quoteOnlyBelow {
            // All there is, as it was said.
            let said = ordered.filter { !YapCatchUpText.isFiller($0.text) }
            let quotes = (said.isEmpty ? ordered : said).suffix(max(1, min(3, limit)))
            return YapCatchUpCard(positions: quotes.map { item($0, listenerNames: listenerNames).item }, isThin: true)
        }

        // Half sentences said in a row are one.
        var groups: [YapCatchUpTurn] = []
        for turn in ordered {
            if let last = groups.last, last.speaker == turn.speaker, turn.at.timeIntervalSince(last.end) <= 8,
               last.text.count + turn.text.count < 220, last.hints.isEmpty, turn.hints.isEmpty {
                groups[groups.count - 1].text += " " + turn.text
                groups[groups.count - 1].end = max(last.end, turn.end)
            } else {
                groups.append(turn)
            }
        }
        let substantive = groups.filter { !YapCatchUpText.isFiller($0.text) && YapCatchUpText.words($0.text).count > 2 }
        let pool = substantive.isEmpty ? groups : substantive
        let span = Double(max(1, pool.count - 1))
        typealias Ranked = (index: Int, turn: YapCatchUpTurn, score: Double)
        let hinted: [(hint: YapCatchUpTurn.Hint, worth: Double)] = [(.decision, 4), (.action, 3.8), (.question, 2.6), (.focus, 2)]
        var ranked: [Ranked] = []
        for (index, turn) in pool.enumerated() {
            // Between two that say as much, the newer one.
            var score: Double = salience(turn.text) + 0.8 * Double(index) / span
            for (hint, worth) in hinted where turn.hints.contains(hint) { score += worth }
            ranked.append((index, turn, score))
        }
        ranked.sort { (a: Ranked, b: Ranked) -> Bool in a.score != b.score ? a.score > b.score : a.index > b.index }

        let wanted = min(limit, itemLimit, YapCatchUpPacker.itemLimit(words: words))
        var picked: [(index: Int, turn: YapCatchUpTurn, words: Set<String>)] = []
        for candidate in ranked where picked.count < wanted {
            // The same thing again is no news. The same about another number is.
            let said = YapCatchUpText.content(candidate.turn.text), numbers = YapCatchUpText.numbers(candidate.turn.text)
            if picked.contains(where: {
                YapCatchUpText.overlap($0.words, said) >= 0.6 && YapCatchUpText.numbers($0.turn.text) == numbers
            }) { continue }
            picked.append((candidate.index, candidate.turn, said))
        }
        // "You" means the reader when nobody else could be meant, or when they are named.
        let speakers = Set(ordered.map(\.speaker))
        let isBetweenTwo = speakers.count == 2 && speakers.contains(.you)
        var card = YapCatchUpCard()
        for pick in picked.sorted(by: { $0.index < $1.index }) {
            let (item, section) = item(pick.turn, listenerNames: listenerNames, isBetweenTwo: isBetweenTwo)
            card[section].append(item)
        }
        return card
    }

    private static func item(
        _ turn: YapCatchUpTurn, listenerNames: [String], isBetweenTwo: Bool = false
    ) -> (item: YapCatchUpItem, section: YapCatchUpCard.Section) {
        let text = excerpt(turn.text)
        let isQuestion = text.hasSuffix("?") || text.hasSuffix("？")
        let isAsked = isQuestion || YapCatchUpText.contains(addressCue, in: text)
        let section: YapCatchUpCard.Section
        if turn.hints.contains(.decision) || (!isQuestion && YapCatchUpText.contains(decisionCue, in: text)) {
            section = .decisions
        } else if turn.speaker.kind != .you, isAsked, names(listenerNames, in: turn.text)
            || (isBetweenTwo && YapCatchUpText.contains(#"\byour?\b"#, in: text)) {
            section = .forYou
        } else if isQuestion || turn.hints.contains(.action) || turn.hints.contains(.question) || YapCatchUpText.contains(openCue, in: text) {
            section = .openThreads
        } else {
            section = .positions
        }
        return (YapCatchUpItem(
            text: text, speaker: turn.speaker, turnID: turn.id, at: turn.at.timeIntervalSince1970,
            quote: YapCatchUpText.clipped(turn.text, to: YapCatchUpValidator.quoteLimit), isVerbatim: true), section)
    }

    /// The part of a long turn that says the most.
    private static func excerpt(_ text: String) -> String {
        guard text.count > textLimit else { return text }
        let parts = sentences(text)
        guard parts.count > 1, let best = parts.indices.max(by: { salience(parts[$0]) < salience(parts[$1]) }) else {
            return YapCatchUpText.clipped(text, to: textLimit)
        }
        var excerpt = parts[best]
        var next = best + 1
        while next < parts.count, excerpt.count + parts[next].count + 1 <= textLimit {
            excerpt += " " + parts[next]
            next += 1
        }
        return YapCatchUpText.clipped(excerpt, to: textLimit)
    }
}
