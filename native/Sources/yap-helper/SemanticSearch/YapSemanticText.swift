import Foundation

/// How what was said is cut up before it gets a vector.
public enum YapSemanticText {
    /// A vector of more than this is about everything at once.
    static let longestStretch = 32
    /// "Right. Exactly." goes with what comes after it.
    static let shortestStretch = 5

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// `text` as sentences, or a few short ones together. Speech is not always punctuated, so a
    /// long one is cut by its words.
    public static func stretches(of text: String) -> [String] {
        var stretches: [String] = []
        var current: [Substring] = []
        func close() {
            if !current.isEmpty { stretches.append(current.joined(separator: " ")) }
            current = []
        }
        for word in text.split(whereSeparator: \.isWhitespace) {
            current.append(word)
            let endsSentence = word.last.map { ".!?…।".contains($0) } ?? false
            if current.count >= longestStretch || (endsSentence && current.count >= shortestStretch) { close() }
        }
        // What is left at the end is too little to stand by itself.
        if !stretches.isEmpty, current.count < shortestStretch, !current.isEmpty {
            stretches[stretches.count - 1] += " " + current.joined(separator: " ")
            current = []
        }
        close()
        return stretches
    }

    /// The words that say what `text` is about, in order.
    static func contentWords(in text: String, language: String) -> [String] {
        let ignored = language == "de" ? german : english
        return text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && $0 != "'" }
            .compactMap { raw in
                var word = raw.drop { $0 == "'" }
                if word.hasSuffix("'s") { word = word.dropLast(2) }
                while word.last == "'" { word = word.dropLast() }
                guard word.count > 2, !ignored.contains(String(raw)), !ignored.contains(String(word)) else { return nil }
                return String(word)
            }
    }

    private static func set(_ words: String) -> Set<String> {
        Set(words.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static let english = set("""
        a about after again all am an and any are as at be been before bit but by can could did do does don't
        down every ever for from get go going got had has have he her here his how i i'll i'm if in into is it
        it's its just keep keeps know let let's like lot made make many me more most much my need needs no not
        now of off ok okay on one or our out over really said say see she should so some still tell than that
        that's the their them then there these they think this those to too up us very want was we were what
        when where which who will with would yeah you your
        """)

    private static let german = set("""
        aber alle als also am an auch auf aus bei bin bis bist da dann das dass dem den der des dich die dir
        doch du ein eine einem einen einer es etwas für ganz gar gehen gerade gut habe haben hat hatte hier ich
        ihm ihn ihr im immer in ist ja jetzt kann kein keine können mach machen mal man mehr mein meine mich mir
        mit muss müssen nach nein nicht noch nur ob oder ohne schon sehr sein seine sich sie sind so soll sollen
        über um und uns unser unsere vom von vor war waren was weil wenn wer werden wie wieder will wir wird wo
        wollen wurde würde zu zum zur
        """)
}
