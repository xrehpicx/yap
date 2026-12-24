import Foundation

/// The short forms Yap knows from the start: `tm` is "tomorrow", `u` is "you".
///
/// None of them is a word of its own. What people write short on purpose and read as it is (lol,
/// btw) is not here, and is left alone.
public enum YapStubTable {
    /// What `short` may stand for, likeliest first. Empty for one that is not known.
    public static func expansions(of short: String) -> [String] { table[short.lowercased()] ?? [] }

    public static func contains(_ short: String) -> Bool { table[short.lowercased()] != nil }

    /// All of them by their short form, for the list in Settings.
    public static var all: [(short: String, texts: [String])] {
        table.map { ($0.key, $0.value) }.sorted { $0.short < $1.short }
    }

    /// Every word and phrase that one of them stands for.
    static let texts = Set(table.values.joined())

    /// Written short because that is how they are read. Neither written out nor put right.
    static let keptAsTyped: Set<String> = [
        "lol", "lmao", "rofl", "smh", "wtf", "omg", "ngl", "btw", "tbh", "tbf", "idk", "idc", "brb", "nvm", "lmk", "hbu", "wbu", "wyd",
        "ttyl", "gtg", "g2g", "np", "gg", "gm", "gn", "hth", "iirc", "imo", "imho", "fyi", "asap", "rsvp", "diy", "faq", "tldr", "ftw", "jk", "dm", "dms",
        "tv", "pc", "dj", "dvd", "cd", "cv", "hr", "pr", "pdf", "html", "css", "sql", "sdk", "nft", "xml", "gpt", "llm", "mp", "vpn", "url",
        "mr", "mrs", "ms", "dr", "jr", "sr", "st", "vs", "hmm", "mm", "mmm", "shh", "psst", "pfft", "brr", "grr", "zzz", "tsk",
        "nth", "phd", "bff", "bffs", "nyc", "sf", "dc", "bbq", "gps", "sms", "xl", "xs", "ps", "nb", "etc", "www", "http", "https"
    ]

    /// After a number these are what it counts.
    static let units: Set<String> = [
        "am", "pm", "h", "hr", "hrs", "m", "min", "mins", "mn", "s", "sec", "secs", "ms", "d", "wk", "wks", "mo", "mos", "yr", "yrs",
        "k", "km", "cm", "mm", "ft", "in", "yd", "yds", "mi", "mph", "kph", "kmh", "kg", "g", "mg", "lb", "lbs", "oz", "l", "ml",
        "kb", "mb", "gb", "tb", "kw", "kwh", "w", "v", "b", "bn", "c", "f", "x", "st", "nd", "rd", "th", "pts", "px", "pt"
    ]

    /// After one of these a letter is a letter: "plan b", "vitamin c".
    static let labels: Set<String> = [
        "plan", "vitamin", "option", "section", "part", "grade", "type", "team", "group", "gate", "class", "level", "room", "row", "side",
        "terminal", "block", "building", "unit", "letter", "exhibit", "hepatitis", "answer", "question", "point", "version", "drive", "line"
    ]

    private static let table: [String: [String]] = {
        var result: [String: [String]] = [:]
        for entry in source.split(whereSeparator: { $0 == "|" || $0.isNewline }) {
            let parts = entry.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            result[String(parts[0])] = parts[1].split(separator: ",").map(String.init)
        }
        return result
    }()

    private static let source = """
    u:you|r:are|n:and|w:with|b:be|c:see|y:why,yes|t:to,the|ur:your,you're|yr:your,year
    tm:tomorrow|tmr:tomorrow|tmrw:tomorrow|tmw:tomorrow|2moro:tomorrow|tn:tonight|tnt:tonight|2nite:tonight
    td:today|tdy:today|2day:today|yd:yesterday|yst:yesterday|mg:morning|mrng:morning
    wk:week,work|wknd:weekend|mt:meeting|mtg:meeting|mtgs:meetings|rn:right now
    th:the|tt:that|ths:this|thy:they|wt:what|wh:which|wr:where|wn:when|hw:how|bc:because|cuz:because|bcz:because
    bf:before|b4:before|ab:about|ag:again|w/:with|w/o:without|bw:between|sm:some|sn:soon
    nw:now|nv:never|lt:let|fr:for|fm:from|gd:good|gt:get|gv:give|kn:know|lk:like,look|mk:make|nd:need,and
    sd:said|sh:she,should|shd:should|wd:would|wl:will|hv:have|hd:had|vr:very|rl:really|rlly:really
    pl:please|pls:please|plz:please|tx:thanks|thx:thanks|thnx:thanks|ty:thank you|sry:sorry|srry:sorry
    msg:message|ppl:people|pj:project|dl:deadline,download|qn:question|rmbr:remember
    bday:birthday|prob:probably|probs:probably|prolly:probably|def:definitely|obv:obviously|esp:especially
    gr8:great|l8r:later|l8:late|2gether:together|sum1:someone|any1:anyone|every1:everyone|no1:no one|omw:on my way
    """
}
