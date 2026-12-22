import Foundation

// Is a rewrite still about the same thing? A model that goes wrong can answer with words
// that break no other rule: right length, no new numbers or names, and nothing to do with
// the draft. This compares what the two texts are about.
//
// There is no dictionary here, so in a longer draft one unknown word may pass as a
// paraphrase. Refusing is the safe mistake: the draft stays as it was. Opposites are the job
// of `YapRewritePolarity`.

enum YapRewriteMeaningCheck {
    /// How far a rewrite may go from the draft's own words.
    enum Freedom {
        /// A change of tone.
        case close
        /// Shorter: more may go.
        case shorter
        /// Something the person described ("like a pirate"), which brings its own words.
        case open
    }

    /// The name of the broken rule, or `nil` when the rewrite holds up.
    ///
    /// - Parameters:
    ///   - instruction: words of the request itself. They are not new when they turn up.
    ///   - dictated: what the message was asked to say. An answer that says it is right even
    ///     if nothing of the draft is left.
    static func problem(
        input: [String], output: [String], instruction: [String] = [], dictated: [String] = [], freedom: Freedom
    ) -> String? {
        let source = subjects(in: input), result = subjects(in: output)
        let asked = subjects(in: instruction)

        let wanted = subjects(in: dictated)
        let saysWhatWasAsked: Bool
        if wanted.isEmpty {
            // "I'm not coming" is all ordinary words, so those have to do.
            let said = Set(dictated)
            saysWhatWasAsked = !said.isEmpty && said.intersection(output).count * 2 >= said.count
        } else {
            saysWhatWasAsked = kept(wanted, in: result).count * 2 >= wanted.count
        }
        if !saysWhatWasAsked, !source.isEmpty {
            let share: Double
            switch freedom {
            case .close: share = 1.0 / 3
            case .shorter: share = 0.2
            case .open: share = 0.25
            }
            let kept = kept(source, in: result, orOpposite: !instruction.isEmpty).count
            guard kept >= max(1, Int((Double(source.count) * share).rounded(.up))) else { return "unrelated" }
        }

        let known = source.union(asked)
        let new = result.filter { word in !known.contains { isSame($0, word) } }
        // "Ok" cannot become a word nobody knows.
        if source.isEmpty, !saysWhatWasAsked, !new.isEmpty,
           !output.contains(where: { subjects(in: [$0]).isEmpty }) { return "unrelated" }
        let base = source.count
        let allowed: Int
        if freedom == .open {
            allowed = max(3, base)
        } else if isEnglish(input) {
            allowed = max(1, Int((Double(base) / 2).rounded(.down)))
        } else {
            // The lists below are English. Elsewhere "please" and "thank you" look new.
            allowed = base + 4
        }
        if new.count > allowed { return "new_words" }

        // "Approve the transfer" has two words that matter. Trading one for "review", or for
        // a "thanks", leaves a different message.
        if !saysWhatWasAsked, source.count <= 2 || input.count <= 4, !source.contains(where: { $0.count == 1 }) {
            let lost = source.subtracting(kept(source, in: result.union(output), orOpposite: !instruction.isEmpty))
            if isEnglish(input) {
                if !lost.isEmpty, !new.isEmpty || freedom != .shorter { return new.isEmpty ? "dropped_word" : "new_words" }
            } else if lost.contains(where: { $0.count > 3 }), new.contains(where: { $0.count > 3 }) {
                return "new_words"
            }
        }
        return nil
    }

    /// - Parameter orOpposite: the opposite counts too. Only when the person asked for a
    ///   change in their own words, and it was checked that they asked for this one.
    private static func kept(_ words: Set<String>, in result: Set<String>, orOpposite: Bool = false) -> Set<String> {
        words.filter { word in
            result.contains { isSame(word, $0) || orOpposite && YapRewritePolarity.areOpposite(word, $0) }
        }
    }

    // MARK: Words

    /// What a text is about: its words without the ones any message may have. Numbers are
    /// checked elsewhere.
    private static func subjects(in words: [String]) -> Set<String> {
        var subjects: Set<String> = []
        for word in words where !word.contains(where: \.isNumber) {
            // Chinese or Thai has no spaces, and Korean endings stick to the word. A whole
            // run would count as one word that always changes.
            if word.unicodeScalars.contains(where: isUnspaced) {
                subjects.formUnion(word.map(String.init))
                continue
            }
            // "don't", "won't": never what a message is about.
            if word.hasSuffix("n't") { continue }
            let plain = (word.split(separator: "'").first.map(String.init) ?? word)
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            if plain.count > 1, !isOrdinary(plain) { subjects.insert(plain) }
        }
        return subjects
    }

    private static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x9FFF, 0xAC00...0xD7AF: return true
        default: return false
        }
    }

    static func isOrdinary(_ word: String) -> Bool {
        YapLearnedCorrections.stopWords.contains(word) || ordinary.contains(word)
    }

    private static func isEnglish(_ words: [String]) -> Bool {
        let known = words.filter { isOrdinary($0) || $0.hasSuffix("n't") || meanings[$0] != nil }.count
        return known * 3 >= words.count
    }

    /// The same word, another form of it, or one that means the same.
    private static func isSame(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if let first = meaning(of: a), let second = meaning(of: b), !first.isDisjoint(with: second) { return true }
        return isForm(a, b)
    }

    /// "Sharing" means what "share" does.
    private static func meaning(of word: String) -> Set<Int>? {
        if let known = meanings[word] { return known }
        for ending in ["ing", "ed", "es", "s"] where word.hasSuffix(ending) && word.count >= ending.count + 3 {
            let stem = String(word.dropLast(ending.count))
            if let known = meanings[stem] ?? meanings[stem + "e"] { return known }
        }
        return nil
    }

    /// The same word, or another form of it.
    static func isForm(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard short.count >= 3, long.count - short.count <= 5 else { return false }
        // "fix", "fixed"
        if short.count == 3 { return long.hasPrefix(short) && endings.contains(String(long.dropFirst(3))) }
        // "schedule", "scheduling"
        return zip(short, long).prefix { $0 == $1 }.count >= max(4, short.count - 1)
    }

    private static let endings: Set<String> = ["s", "es", "ed", "er", "ing"]

    /// Courtesy, filler and light verbs. A change of tone adds and drops these freely.
    private static let ordinary: Set<String> = Set("""
        hi hey hello dear thanks thank thankful grateful gratitude regards best sincerely cheers kind kindly warm warmly
        ok okay yes yeah yep sure certainly absolutely definitely course sorry apologies apologize apologise afraid
        unfortunately regret excuse pardon hope hoping hopefully wish glad happy pleased pleasure delighted lovely love
        great good nice wonderful fantastic awesome appreciate appreciated appreciation welcome worry worries problem rush
        pressure trouble bother inconvenience mind possible possibly perhaps maybe might may must shall cannot need needs needed
        want wants wanted able quick quickly really very much many lot lots bit little so such quite truly super totally
        actually basically simply just only even still yet already again ever always also too well fine
        moment minute chance time times opportunity convenience convenient earliest soon soonest whenever while once
        get gets getting got give gives giving gave given make makes making made take takes taking took taken
        come coming came going gone went goes know knows let lets letting keep keeps doing does did done being
        help helps helping forward regarding concerning because since though although however therefore otherwise
        if whether until before after over under through during between around within upon per via
        he she it its they them those these that hers yours ours theirs mine myself yourself themselves
        im ive id ill ur pls plz thx ty gonna wanna gotta kinda sorta hmm oh ah wow
        guys folks everyone everybody anyone someone thing things something anything everything way back
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Words a rewrite commonly trades for each other, and forms that do not look alike.
    private static let meanings: [String: Set<Int>] = {
        let groups = """
            send sent share shared forward forwarded pass submit submitted deliver email mail provide
            report document file summary paperwork writeup
            deck slides presentation slideshow
            doc document file draft
            meet met meeting call sync catch chat session conversation discussion appointment
            talk speak spoke spoken discuss chat converse conversation discussion
            tell told inform notify update advise say said mention let
            think thought thoughts opinion opinions view views feedback input
            look looked review reviewed read check checked examine see saw seen glance inspect evaluate
            ask asked request requested inquire enquire question questions
            answer reply respond response replied responded
            buy bought purchase purchased order ordered pick grab
            finish finished complete completed completion done wrap finalize finalise conclude
            start started begin began begun kick commence launch
            fix fixed repair resolve resolved correct solve address
            broken broke break failing fails failed failure down
            bug issue issues problem error defect
            change changed update updated adjust modify revise revised edit
            move moved shift reschedule rescheduled postpone postponed push delay delayed
            late delay delayed delays behind overdue tardy
            cancel cancelled canceled scrap drop abort
            join joined attend attended participate come make
            leave left depart head exit
            arrive arrived arrival reach show get
            stop stopped cease halt end quit
            urgent urgently immediately asap promptly priority critical now
            quickly promptly fast speedy swiftly
            tomorrow tmrw tmr tomorrows
            tonight evening
            today tday
            contract agreement
            client customer customers clients
            boss manager supervisor
            team group crew everyone
            money funds payment cash
            pay paid payment payments settle
            invoice bill
            cost costs price pricing expense
            buy get
            big large huge major significant considerable
            small little minor tiny
            hard difficult tough challenging tricky
            easy simple straightforward
            bad poor terrible awful unacceptable disappointing horrible
            idea suggestion proposal plan
            suggest suggested recommend propose
            confirm confirmed verify verified ensure
            decide decided decision choose chose chosen choice
            need require required requires requirement necessary
            use using utilize
            home house place
            food dinner lunch meal
            kid kids child children
            car vehicle
            job work role position
            sick ill unwell
            busy swamped occupied tied unavailable
            free available availability open
            wait waiting hold await awaiting
            find found locate
            forget forgot forgotten
            remember reminder remind
            approve approved approval authorize authorized authorise authorised greenlight
            reject rejected decline declined deny denied refuse refused
            delete deleted remove removed erase erased
            show showed demonstrate present
            write wrote written
            try tried attempt
            agree agreed
            deadline due
            congrats congratulations congratulate
            """.split(whereSeparator: \.isNewline)
        var meanings: [String: Set<Int>] = [:]
        for (index, group) in groups.enumerated() {
            for word in group.split(separator: " ") { meanings[String(word), default: []].insert(index) }
        }
        return meanings
    }()
}
