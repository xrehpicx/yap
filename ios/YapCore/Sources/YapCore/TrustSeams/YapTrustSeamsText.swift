import Foundation

// What the rewrite guard and the scrubber both have to agree on: what counts as a link, a
// street address or a number. Kept in one place so that neither can drift from the other.
//
// The Mac has a twin of this file. `TrustSeamsTests` there fails when the two differ.

// MARK: - Patterns

/// A pattern that is known to compile, with the few ways it is used here.
///
/// Every pattern in this folder is anchored at the start of a run or has bounded repeats, so
/// the time taken grows with the length of the text and no faster.
struct YapTrustPattern: @unchecked Sendable {
    // NSRegularExpression is immutable and documented as safe to use from any thread.
    private let regex: NSRegularExpression

    init(_ pattern: String, ignoringCase: Bool = false) {
        // The patterns are constants. One that does not compile fails the first test.
        regex = try! NSRegularExpression(pattern: pattern, options: ignoringCase ? [.caseInsensitive] : [])
    }

    func matches(in text: NSString) -> [NSTextCheckingResult] {
        regex.matches(in: text as String, range: NSRange(location: 0, length: text.length))
    }

    func ranges(in text: NSString, group: Int = 0) -> [NSRange] {
        matches(in: text).map { $0.range(at: group) }.filter { $0.location != NSNotFound }
    }

    func isFound(in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}

// MARK: - Links

/// Tells `example.com:8/private` and `例え.jp/plan` from `Node.js` and `3:30`.
enum YapLinkDetector {
    private static let withScheme = YapTrustPattern(
        #"(?<![\p{L}\p{N}])[a-z][a-z0-9+\-]{1,20}://[^\s<>"]+"#, ignoringCase: true)
    /// Group 1 is the last label, group 2 the port, group 3 the path.
    private static let bare = YapTrustPattern(
        #"(?<![\p{L}\p{N}_.@\-])(?:[\p{L}\p{N}][\p{L}\p{N}\p{M}\-]{0,62}\.){1,8}((?:xn--[a-z0-9\-]{2,59})|\p{L}[\p{L}\p{M}]{1,23})(?![\p{L}\p{N}_])(:\d{1,5}(?!\d))?([/?#][^\s<>"]*)?"#,
        ignoringCase: true)
    /// `localhost:3000` and `10.0.0.2:8/x`. A plain dotted number is left to be a version.
    private static let localHost = YapTrustPattern(
        #"(?<![\p{L}\p{N}_.@\-])(?:localhost|\d{1,3}(?:\.\d{1,3}){3})(?::\d{1,5}(?!\d)(?:[/?#][^\s<>"]*)?|/[^\s<>"]*)"#,
        ignoringCase: true)

    private static let commonEndings: Set<String> = [
        "com", "org", "net", "edu", "gov", "mil", "int", "info", "biz", "io", "ai", "app", "dev", "co",
        "xyz", "tech", "cloud", "site", "online", "store", "shop", "blog", "page", "link", "live", "news",
        "jp", "uk", "de", "fr", "eu", "ca", "au", "nz", "ch", "nl", "se", "dk", "fi", "es", "pt", "ie",
        "cn", "kr", "tw", "hk", "sg", "br", "mx", "ar", "cl", "za", "ru", "ua", "tr", "il", "ae", "gr",
        "cz", "hu", "ro", "bg", "tv", "gg", "fm", "ly", "gl", "vc", "sh", "me", "us"
    ]
    /// Endings that are also how source files end. Alone they name a file, not a host.
    private static let fileEndings: Set<String> = [
        "js", "ts", "jsx", "tsx", "mjs", "cjs", "swift", "py", "rb", "go", "java", "kt", "c", "h", "m",
        "mm", "cpp", "hpp", "cs", "php", "html", "css", "scss", "json", "yml", "yaml", "toml", "xml",
        "txt", "csv", "pdf", "png", "jpg", "jpeg", "gif", "svg", "wav", "mp3", "mp4", "mov", "zip", "gz",
        "sql", "lock", "log", "plist", "rs", "sh", "md", "pl", "cc", "ps", "env", "vue", "doc", "docx",
        "xls", "xlsx", "ppt", "pptx", "ipynb", "ini", "conf", "cfg", "bak", "net"
    ]
    /// File endings a country also owns: `example.sh/private` is a link, `install.sh` is not.
    private static let endingsThatAreBoth: Set<String> = ["rs", "sh", "md", "pl", "cc", "ps", "py", "net"]

    static func ranges(in text: NSString) -> [NSRange] {
        var found = withScheme.ranges(in: text) + localHost.ranges(in: text)
        for match in bare.matches(in: text) {
            let ending = text.substring(with: match.range(at: 1))
            let hasPort = match.range(at: 2).location != NSNotFound
            let hasPath = match.range(at: 3).location != NSNotFound
            if isLink(ending: ending, host: text.substring(with: match.range), hasPort: hasPort, hasPath: hasPath) {
                found.append(match.range)
            }
        }
        return YapTextSpans.merged(found.map { trimmingTrailingPunctuation($0, in: text) })
    }

    private static func isLink(ending raw: String, host: String, hasPort: Bool, hasPath: Bool) -> Bool {
        let ending = raw.lowercased()
        if fileEndings.contains(ending), ending != "net" {
            return hasPath && endingsThatAreBoth.contains(ending)
        }
        // `ASP.NET` and `done.Me` are not links: a bare host is written in lower case.
        if commonEndings.contains(ending) { return hasPort || hasPath || raw == ending }
        if ending.hasPrefix("xn--") || !ending.allSatisfy(\.isASCII) { return true }
        if !host.allSatisfy(\.isASCII) { return hasPort || hasPath }
        // An ending not on the list, with a path or port after it, is still somebody's host.
        return hasPort || hasPath
    }

    private static let trailing = CharacterSet(charactersIn: ".,;:!?)]}'\"’”»。、")

    static func trimmingTrailingPunctuation(_ range: NSRange, in text: NSString) -> NSRange {
        var length = range.length
        while length > 1, let scalar = Unicode.Scalar(text.character(at: range.location + length - 1)),
              trailing.contains(scalar) {
            length -= 1
        }
        return NSRange(location: range.location, length: length)
    }
}

// MARK: - Street addresses

/// Tells where somebody lives (`742 Valencia St`) from a place with a number in its name
/// (`99 Ranch`, `Pier 39`).
enum YapStreetAddressDetector {
    /// Words that follow a number without being the name of a street.
    private static let notAStreetName =
        #"(?!(?:on|the|of|in|at|to|a|an|my|our|your|and|or|for|from|down|across|by|is|are|was|were|hours?|hrs?|minutes?|mins?|seconds?|days?|weeks?|months?|years?|miles?|km|kilomet(?:er|re)s?|met(?:er|re)s?|feet|ft|people|percent|blocks?|am|pm|times?|more|other|different|cars?|stars?|lanes?|of)\b)"#
    /// Endings nothing but a street has.
    private static let plainEnding =
        #"(?:street|st|avenue|ave|boulevard|blvd|road|rd|parkway|pkwy|terrace)"#
    /// Endings that are ordinary words too: `24 hour drive`, `5 star place`.
    private static let wordyEnding =
        #"(?:Street|St|Avenue|Ave|Boulevard|Blvd|Road|Rd|Parkway|Pkwy|Terrace|[Dd]rive|DRIVE|[Dd]r|[Ll]ane|LANE|[Ll]n|[Cc]ourt|COURT|[Cc]t|[Ww]ay|WAY|[Pp]lace|PLACE|[Pp]l|[Cc]ircle|[Cc]ir|[Ss]quare|[Ss]q|[Tt]rail|[Aa]lley|[Hh]ighway|[Hh]wy|[Ll]oop|[Pp]laza)"#
    private static let direction = #"(?:(?:north|south|east|west|[nsew]|ne|nw|se|sw)\.?[ \t]+)?"#

    private static let plain = YapTrustPattern(
        #"(?<![\p{L}\p{N}.:$€£/\-])\d{1,6}[a-z]?[ \t]+"# + direction
            + #"(?:"# + notAStreetName + #"[\p{L}\p{N}][\p{L}\p{N}'’.\-]{0,30}[ \t]+){1,2}"# + plainEnding
            + #"(?![\p{L}\p{N}'’])"#,
        ignoringCase: true)
    private static let named = YapTrustPattern(
        #"(?<![\p{L}\p{N}.:$€£/\-])\d{1,6}[A-Za-z]?[ \t]+(?:(?:North|South|East|West|[NSEW]|NE|NW|SE|SW)\.?[ \t]+)?"#
            + #"(?:(?!(?:Hours?|Minutes?|Days?|Weeks?|Miles?|Stars?)\b)\p{Lu}[\p{L}\p{N}'’.\-]{0,30}[ \t]+){1,3}"#
            + wordyEnding + #"(?![\p{L}\p{N}'’])"#)
    /// `my address is 742 valencia`: the words before it say what it is. Group 1 is the address.
    private static let introduced = YapTrustPattern(
        #"\b(?:address(?:[ \t]+is|:)|(?:i|we|they|he|she)[ \t]+lives?[ \t]+at|living[ \t]+at|home[ \t]+is[ \t]+at)[ \t]+(\d{1,6}[a-z]?[ \t]+"#
            + direction + notAStreetName + #"\p{L}[\p{L}'’\-]{1,30}(?:[ \t]+"# + wordyEnding + #"(?![\p{L}\p{N}]))?)"#,
        ignoringCase: true)

    /// Places known by a number, however the sentence around them reads.
    static let knownNumberedPlaces =
        #"(?:99[ \t]+ranch|7[ \t\-]+eleven|24[ \t]+hour[ \t]+fitness|studio[ \t]+54|motel[ \t]+6|super[ \t]+8|forever[ \t]+21|21[ \t]+club|5[ \t]+guys|3[ \t]+arena)"#
    private static let startsWithKnownPlace = YapTrustPattern("^" + knownNumberedPlaces + #"\b"#, ignoringCase: true)

    static func ranges(in text: NSString) -> [NSRange] {
        let stated = introduced.ranges(in: text, group: 1).filter {
            !startsWithKnownPlace.isFound(in: text.substring(with: $0))
        }
        return YapTextSpans.merged(plain.ranges(in: text) + named.ranges(in: text) + stated)
    }
}

// MARK: - Spans

enum YapTextSpans {
    /// In order, with the ones that overlap joined.
    static func merged(_ ranges: [NSRange]) -> [NSRange] {
        var result: [NSRange] = []
        for range in ranges.sorted(by: { ($0.location, $0.length) < ($1.location, $1.length) }) where range.length > 0 {
            if let last = result.last, range.location < NSMaxRange(last) {
                result[result.count - 1] = NSUnionRange(last, range)
            } else {
                result.append(range)
            }
        }
        return result
    }

    static func overlaps(_ range: NSRange, anyOf sorted: [NSRange]) -> Bool {
        !touching(range, in: sorted).isEmpty
    }

    /// The spans that share something with `range`. They have to be in order and apart, as
    /// `merged` leaves them.
    static func touching(_ range: NSRange, in sorted: [NSRange]) -> ArraySlice<NSRange> {
        // The first span that ends after this one starts, and the ones right behind it.
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(sorted[middle]) <= range.location { low = middle + 1 } else { high = middle }
        }
        return sorted[low...].prefix { $0.location < NSMaxRange(range) }
    }
}

// MARK: - Numbers

/// Reads the numbers in a text the way they are meant, so that `three thirty pm` and
/// `3:30 PM` are the same and `3:30 pm` and `3:30 am` are not.
///
/// What comes out is a list in reading order: values, and next to them the things that
/// change what a value means (a currency, a percentage, morning or afternoon, a minus).
enum YapNumberReader {
    private static let pieces = YapTrustPattern(
        #"(\d{1,2}):(\d{2})(?::(\d{2}))?(?!\d)|(\d{1,3}(?:,\d{3})+(?:\.\d+)?(?!\d)|\d+(?:\.\d+)*)|([\p{L}\p{M}]+)|([$€£¥₹¢%])"#)

    private enum Piece {
        case clock([String])
        case number(String)
        case word(String)
        case symbol(String)
    }

    private static let small: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8,
        "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19,
        "twentieth": 20, "thirtieth": 30
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]
    private static let scales: [String: Int] = [
        "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000, "trillion": 1_000_000_000_000
    ]
    private static let currencies: [String: String] = [
        "$": "usd", "dollar": "usd", "dollars": "usd", "bucks": "usd", "usd": "usd",
        "€": "eur", "euro": "eur", "euros": "eur", "eur": "eur", "£": "gbp", "pounds": "gbp", "gbp": "gbp",
        "¥": "yen", "yen": "yen", "₹": "inr", "rupee": "inr", "rupees": "inr", "inr": "inr",
        "¢": "cent", "cent": "cent", "cents": "cent"
    ]

    static func facts(in text: NSString, skipping spans: [NSRange]) -> [String] {
        let source = pieces.matches(in: text).filter { !YapTextSpans.overlaps($0.range, anyOf: spans) }
        let items = source.map { piece($0, in: text) }
        /// Only a space or a hyphen lies between this piece and the one before it.
        func joins(_ index: Int) -> Bool {
            guard index > 0, index < source.count else { return false }
            let start = NSMaxRange(source[index - 1].range)
            let length = source[index].range.location - start
            guard length >= 0, length <= 3 else { return false }
            return text.substring(with: NSRange(location: start, length: length))
                .allSatisfy { $0 == " " || $0 == "-" || $0 == "\u{A0}" || $0 == "\u{202F}" }
        }

        var facts: [String] = []
        var pendingCurrency: String?
        var index = 0
        while index < items.count {
            var values: [String]
            var next = index + 1
            switch items[index] {
            case .symbol(let symbol):
                pendingCurrency = symbol == "%" ? nil : currencies[symbol]
                index = next
                continue
            case .clock(let parts):
                values = parts
            case .number(let digits):
                values = [digits]
                if next < items.count, let (scale, length) = scale(items, at: next, adjacent: joins(next), money: pendingCurrency != nil) {
                    values = [multiplied(digits, by: scale)]
                    next += length
                }
            case .word:
                guard let (value, end) = spelled(items, from: index, joins: joins) else {
                    pendingCurrency = nil
                    index = next
                    continue
                }
                values = [value]
                next = end
            }
            if isNegative(before: source[index].range.location, in: text) { facts.append("minus") }
            facts += values
            if let currency = pendingCurrency {
                facts.append(currency)
                pendingCurrency = nil
            } else if next < items.count, joins(next), case .word(let unit) = items[next], let currency = currencies[unit] {
                facts.append(currency)
                next += 1
            } else if next < items.count, joins(next), case .symbol(let unit) = items[next], unit == "¢" || unit == "€" {
                facts.append(currencies[unit]!)
                next += 1
            }
            if next < items.count, joins(next) {
                if case .symbol("%") = items[next] { facts.append("percent"); next += 1 }
                else if case .word("percent") = items[next] { facts.append("percent"); next += 1 }
            }
            if let (half, length) = halfOfDay(items, source: source, at: next, in: text) {
                facts.append(half)
                next += length
            }
            index = next
        }
        return facts
    }

    private static func piece(_ match: NSTextCheckingResult, in text: NSString) -> Piece {
        func group(_ index: Int) -> String? {
            let range = match.range(at: index)
            return range.location == NSNotFound ? nil : text.substring(with: range)
        }
        if let hour = group(1), let minute = group(2) {
            // `3:00` and `3` are the same time, and `09:05` is `9:05`.
            var parts = [hour, minute, group(3)].compactMap { $0 }.map(withoutLeadingZeros)
            while parts.count > 1, parts.last == "0" { parts.removeLast() }
            return .clock(parts)
        }
        if let digits = group(4) { return .number(plainDigits(digits)) }
        if let word = group(5) { return .word(word.lowercased()) }
        return .symbol(group(6) ?? "")
    }

    private static func withoutLeadingZeros(_ digits: String) -> String {
        let rest = digits.drop { $0 == "0" }
        return rest.isEmpty ? "0" : String(rest)
    }

    /// Without thousands separators, and `5.00` as `5`. `2.10` stays apart from `2.1`: as a
    /// version they are two different things.
    private static func plainDigits(_ digits: String) -> String {
        let plain = digits.replacingOccurrences(of: ",", with: "")
        let parts = plain.split(separator: ".")
        if parts.count == 2, parts[1].allSatisfy({ $0 == "0" }) { return String(parts[0]) }
        return plain
    }

    private static func multiplied(_ digits: String, by scale: Int) -> String {
        guard digits.count <= 20, let value = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")) else {
            return "\(digits)x\(scale)"
        }
        return NSDecimalNumber(decimal: value * Decimal(scale)).stringValue
    }

    private static func scale(_ items: [Piece], at index: Int, adjacent: Bool, money: Bool) -> (Int, Int)? {
        guard adjacent, case .word(let word) = items[index] else { return nil }
        if let scale = scales[word] { return (scale, 1) }
        if word == "hundred" { return (100, 1) }
        if word == "k" { return (1_000, 1) }
        if word == "bn" { return (1_000_000_000, 1) }
        // `5m` could be metres or minutes. `$5m` could not.
        if money, word == "m" || word == "mm" { return (1_000_000, 1) }
        if money, word == "b" { return (1_000_000_000, 1) }
        return nil
    }

    /// A number written in words, starting at `start`. Returns it and where it ends.
    private static func spelled(_ items: [Piece], from start: Int, joins: (Int) -> Bool) -> (String, Int)? {
        func word(_ index: Int, continuing: Bool) -> String? {
            guard index < items.count, !continuing || joins(index), case .word(let word) = items[index] else { return nil }
            return word
        }
        func belowHundred(_ index: Int, continuing: Bool) -> (Int, Int)? {
            guard let first = word(index, continuing: continuing) else { return nil }
            if let value = small[first] { return (value, index + 1) }
            guard let ten = tens[first] else { return nil }
            if let next = word(index + 1, continuing: true), let unit = small[next], (1...9).contains(unit) {
                return (ten + unit, index + 2)
            }
            return (ten, index + 1)
        }
        func rest(after index: Int) -> (Int, Int)? {
            if let direct = belowHundred(index, continuing: true) { return direct }
            guard word(index, continuing: true) == "and" else { return nil }
            return belowHundred(index + 1, continuing: true)
        }
        func belowThousand(_ index: Int, continuing: Bool) -> (Int, Int)? {
            var value: Int
            var end: Int
            if word(index, continuing: continuing) == "hundred" {
                (value, end) = (100, index + 1)
            } else {
                guard let head = belowHundred(index, continuing: continuing) else { return nil }
                (value, end) = head
                guard (1...99).contains(value), word(end, continuing: true) == "hundred" else { return head }
                value *= 100
                end += 1
            }
            if let (more, after) = rest(after: end) { return (value + more, after) }
            return (value, end)
        }

        var total = 0
        var end = start
        var lastScale = Int.max
        if let first = word(start, continuing: false), let scale = scales[first] {
            (total, end, lastScale) = (scale, start + 1, scale)
        }
        while let (value, after) = belowThousand(end, continuing: end > start) {
            if let name = word(after, continuing: true), let scale = scales[name], scale < lastScale {
                total += value * scale
                lastScale = scale
                end = after + 1
            } else if lastScale == Int.max || lastScale >= 1_000 && value < lastScale {
                total += value
                end = after
                break
            } else {
                break
            }
        }
        guard end > start else { return nil }

        // `twenty twenty six` and `nineteen ninety nine` are years.
        if (17...20).contains(total), let (rest, after) = belowHundred(end, continuing: true), rest >= 10 {
            return (String(total * 100 + rest), after)
        }

        // `twenty six point three`
        if word(end, continuing: true) == "point" {
            var fraction = ""
            var index = end + 1
            while let digit = word(index, continuing: true).flatMap({ small[$0] }), digit < 10 {
                fraction += String(digit)
                index += 1
            }
            if !fraction.isEmpty { return ("\(total).\(fraction)", index) }
        }
        return (String(total), end)
    }

    private static func isNegative(before location: Int, in text: NSString) -> Bool {
        let start = max(0, location - 10)
        let before = text.substring(with: NSRange(location: start, length: location - start)).lowercased()
        if before.hasSuffix("minus ") || before.hasSuffix("negative ") { return true }
        guard let sign = before.last, sign == "-" || sign == "−" else { return false }
        guard let previous = before.dropLast().last else { return location == 1 || start == 0 }
        return previous.isWhitespace || previous == "("
    }

    /// `pm`, `p.m.` and `P M` after a number.
    private static func halfOfDay(
        _ items: [Piece], source: [NSTextCheckingResult], at index: Int, in text: NSString
    ) -> (String, Int)? {
        guard index > 0, index < items.count, case .word(let first) = items[index] else { return nil }
        let gapStart = NSMaxRange(source[index - 1].range)
        let gap = source[index].range.location - gapStart
        guard gap >= 0, gap <= 1 else { return nil }
        if first == "am" || first == "pm" { return (first, 1) }
        guard first == "a" || first == "p", index + 1 < items.count, case .word("m") = items[index + 1] else { return nil }
        let between = source[index + 1].range.location - NSMaxRange(source[index].range)
        return between <= 2 ? (first + "m", 2) : nil
    }
}
