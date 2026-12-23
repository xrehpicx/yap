import Foundation

/// What one word says about the next, in the decoder's units: how much cheaper it makes it.
///
/// The language's own habits (`YapGlideContext`) where they were counted, and otherwise which kind
/// of word comes after which: after "you" something is done, and after "the" there is a thing.
struct YapShorthandContext {
    /// Of the words asked about last. Those of a whole long sentence would be megabytes.
    private var followers: [String: [String: Double]] = [:]
    static let maximumKept = 64
    var keptCount: Int { followers.count }

    /// How much of a counted habit is taken at its word.
    static let followerWeight = 0.8
    private static let kindBonus = 1.3
    private static let kindPenalty = 1.6

    mutating func bonus(for word: String, after previous: String?) -> Double {
        guard let previous else {
            // A sentence begins with who it is about, with a question, or with what is to be done.
            return Self.openers.contains(word) ? 0.6 : Self.verbs.contains(word) ? 1.0 : 0
        }
        let counted: [String: Double]
        if let known = followers[previous] {
            counted = known
        } else {
            counted = YapGlideContext.followers(of: previous)
            if followers.count >= Self.maximumKept { followers.removeAll(keepingCapacity: true) }
            followers[previous] = counted
        }
        return min(counted[word] ?? 0, 4) * Self.followerWeight + Self.kindBonus(for: word, after: previous)
    }

    private static func kindBonus(for word: String, after previous: String) -> Double {
        if takesVerb.contains(previous) {
            if verbs.contains(word) || word == "not" || word == "never" { return kindBonus }
            return determiners.contains(word) && previous == "to" ? kindBonus / 2 : 0
        }
        if subjects.contains(previous) {
            if verbs.contains(word) || helpers.contains(word) || pasts.contains(word) { return kindBonus }
            return 0
        }
        // "Just got back": it is over.
        if previous == "just" { return pasts.contains(word) ? kindBonus : 0 }
        if determiners.contains(previous) {
            return verbs.contains(word) && !nouns.contains(word) || helpers.contains(word) || subjects.contains(word)
                || determiners.contains(word) || prepositions.contains(word) || pasts.contains(word) ? -kindPenalty : 0
        }
        if prepositions.contains(previous) {
            if determiners.contains(word) || objects.contains(word) { return kindBonus / 2 }
            return helpers.contains(word) || (verbs.contains(word) && !nouns.contains(word)) ? -kindPenalty / 2 : 0
        }
        if verbs.contains(previous), !nouns.contains(previous) {
            if determiners.contains(word) || objects.contains(word) { return kindBonus / 2 }
            return helpers.contains(word) || (verbs.contains(word) && !nouns.contains(word)) ? -kindPenalty / 2 : 0
        }
        return 0
    }

    private static func set(_ words: String) -> Set<String> { Set(words.split(separator: " ").map(String.init)) }

    private static let openers = set(
        "i can could will would what when where why how who are is do did have we you please thanks hey hi yes no it the let sorry should the just"
    )
    private static let subjects = set("i you we they he she it who that there")
    private static let objects = set("me you him her it us them this that")
    private static let determiners = set("the a an my your his her our their this that these those some any every each no")
    private static let helpers = set(
        "am is are was were be been can could will would should may might must do does did have has had can't couldn't won't wouldn't "
            + "shouldn't don't didn't doesn't isn't aren't wasn't weren't haven't hasn't hadn't"
    )
    private static let takesVerb = set(
        "to can could will would should may might must shall do did does can't couldn't won't wouldn't shouldn't don't didn't doesn't "
            + "cannot let's please i'll you'll we'll they'll he'll she'll i'd not never"
    )
    private static let prepositions = set(
        "of in on at for with from by about into over under after before between through without against during near around until"
    )
    private static let verbs = set(
        "be have do say get make go know take see come think look want give use find tell ask work seem feel try leave call need become "
            + "put mean keep let begin help talk turn start show hear play run move live believe hold bring write sit stand lose pay meet "
            + "include learn change understand watch follow stop speak read spend grow open walk win teach offer remember love consider buy "
            + "wait serve die send build stay fall cut reach kill remain suggest raise pass sell require decide pull check finish join order "
            + "share book cancel confirm finalize review update fix drop pick grab order eat drink drive leave reply respond answer email text "
            + "print schedule reschedule submit sign add remove delete save close forget hope wish like hate miss thank discuss invite visit "
            + "travel sleep wake cook clean wash wear plan post push print charge borrow lend return arrive catch explain describe prepare"
    )
    private static let nouns = set(
        "say look use work call change help play run move start show talk turn try need hope love order share book review update fix drop pick "
            + "drink drive reply answer email text print schedule sign wish plan post visit travel sleep return charge offer stop walk win cut "
            + "stay watch read pass wait close finish"
    )
    private static let pasts = set(
        "said got made went knew took saw came thought looked wanted gave used found told asked worked felt tried left called needed put "
            + "kept let began helped talked started showed heard played ran moved lived brought wrote sat lost paid met sent built stayed bought "
            + "finished forgot missed loved read spent"
    )
}
