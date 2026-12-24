import Foundation

/// What a message was about, where a few plain rules can tell for certain.
public enum YapMessageKind: String, Codable, CaseIterable, Sendable {
    case onMyWay
    case runningLate
    case arrived
    case thanks
    /// Something is asked of the other person: "Can you send me the file?"
    case request
    /// "Want to get lunch?"
    case invitation
    case question
    /// "See you at 7"
    case plan
    case apology
    case goodNight
    case birthday
    case congratulations
}

/// The follow-ups Yap knows before it knows its user, and how it tells what a message was about.
/// Nothing here is learned from anyone, and none of it states a fact the user has not.
enum YapFollowUpStarters {
    /// The likeliest first. None promises anything, or says where the user is.
    static func texts(for kind: YapMessageKind) -> [String] {
        switch kind {
        case .onMyWay: return ["See you soon!", "Need anything?", "Text me if anything changes"]
        case .runningLate: return ["Sorry!", "Start without me", "I'll keep you posted", "Thanks for waiting"]
        case .arrived: return ["Where are you?", "No rush", "Take your time"]
        case .thanks: return ["Really appreciate it", "You're the best", "Talk soon", "Have a great day!"]
        case .request: return ["No rush", "Thanks!", "Whenever you get a chance", "Let me know"]
        case .invitation: return ["No worries if not", "Let me know", "Totally up to you"]
        case .question: return ["Just checking", "Let me know", "No rush", "Thanks!"]
        case .plan: return ["Looking forward to it!", "Can't wait!", "Let me know if anything changes"]
        case .apology: return ["Hope that's okay", "Thanks for understanding", "Let me know how I can help"]
        case .goodNight: return ["Sleep well!", "Talk tomorrow", "Sweet dreams"]
        case .birthday: return ["Hope you have a great day!", "Any plans today?", "Let's celebrate soon"]
        case .congratulations: return ["So happy for you!", "Well deserved!", "Let's celebrate!"]
        }
    }

    /// A longer message is about more than one thing.
    private static let maximumWords = 16

    /// `nil` where it is not plain. English only: no other language has these words.
    static func kind(of text: String) -> YapMessageKind? {
        let words = text.split(whereSeparator: \.isWhitespace).map { YapSentenceText.key($0) }.filter { !$0.isEmpty }
        guard !words.isEmpty, words.count <= maximumWords else { return nil }
        let line = " " + words.joined(separator: " ") + " "
        func says(_ phrases: [String]) -> Bool { phrases.contains { line.contains(" \($0) ") } }
        func opens(_ phrases: [String]) -> Bool { phrases.contains { line.hasPrefix(" \($0) ") } }

        if opens(requests) { return says(["believe", "imagine", "hear", "see"]) ? nil : .request }
        let asks = text.last { !$0.isWhitespace } == "?"
        if asks || opens(["wanna", "want to", "are you free", "you free"]) {
            if says(invitations) { return .invitation }
            // Something to be found out, and no "How are you?"
            return words.count > 2 && opens(questions) && !says(["ok", "okay", "alright", "serious", "kidding"]) ? .question : nil
        }
        if says(["happy birthday", "happy bday"]) { return .birthday }
        // "Congrats" to someone, and not talk of it.
        if opens(["congrats", "congratulations", "huge congrats", "big congrats"]) { return .congratulations }
        if says(["good night", "goodnight"]) || opens(["gn", "night night", "sleep well"]), words.count <= 6 { return .goodNight }
        // Whatever is said not to be so.
        if words.contains(where: { negations.contains($0) || $0.hasSuffix("n't") }) { return nil }
        // Nor what is said of somebody else.
        let isAboutOthers = words.contains(where: others.contains)
        if says(late) { return isAboutOthers ? nil : .runningLate }
        if !isAboutOthers, says(["on my way", "omw", "on our way", "heading over", "heading there", "leaving now", "just left", "be there soon"]) {
            return .onMyWay
        }
        if words.count <= 5, says(["i'm here", "im here", "we're here", "just got here", "just arrived", "i'm outside", "im outside", "i've arrived"]),
           !says(["for you", "here for", "if you", "to help"]) {
            return .arrived
        }
        if opens(["sorry about that", "so sorry about that", "my bad", "sorry i missed", "sorry i forgot", "sorry for the delay"]) { return .apology }
        if words.count <= 8, opens(["thanks", "thank you", "thx", "tysm", "many thanks"]), !opens(["thanks to", "thank you to"]) { return .thanks }
        if opens(["see you", "see ya", "let's meet", "let's do"]), words.count > 2, words.count <= 8, !says(["soon", "later", "around"]) { return .plan }
        return nil
    }

    private static let requests = [
        "can you", "could you", "would you mind", "do you mind", "can u", "will you please", "would you please", "please send",
        "please call", "please let", "please bring", "please check", "hey can you", "hey could you", "hi can you", "hi could you"
    ]
    private static let invitations = [
        "want to", "wanna", "are you free", "you free", "should we", "shall we", "how about", "are you down", "you down",
        "what time works", "when works", "care to", "do you want", "would you like", "join us", "join me"
    ]
    private static let late = [
        "running late", "running a bit late", "running a little late", "running behind", "running a few minutes late",
        "going to be late", "gonna be late", "i'll be late", "stuck in traffic", "minutes late", "mins late", "min late"
    ]
    private static let questions = [
        "did", "do", "does", "is", "are", "was", "were", "has", "have", "any", "when", "where", "what time", "which", "who"
    ]
    private static let others: Set<String> = [
        "he", "she", "they", "you", "he's", "she's", "they're", "you're", "who's"
    ]
    private static let negations: Set<String> = ["not", "never", "no", "without", "cannot"]
}
