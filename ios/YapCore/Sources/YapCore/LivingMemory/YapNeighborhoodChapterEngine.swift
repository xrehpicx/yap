import Foundation

// Chapter headers for the Ambient timeline, from roughly where the day was spent: "Morning
// at Home", "Coffee · Valencia St", "Afternoon at Office". Opt-in, and only ever a name and
// a time: there is no field here a coordinate could be kept in.

/// Arriving somewhere, as a coarse name.
public struct YapPlaceVisit: Codable, Equatable, Sendable {
    /// "Home", "Valencia St". Empty when what was handed over was not a coarse name.
    public let label: String
    public let enteredAt: Date
    /// A place the user named, such as Home or Office.
    public let isKnownPlace: Bool

    /// The label is made coarse here, so an exact address or a coordinate is never stored.
    public init(label: String, enteredAt: Date, isKnownPlace: Bool) {
        self.label = YapNeighborhoodChapterEngine.coarseLabel(label) ?? ""
        self.enteredAt = enteredAt
        self.isKnownPlace = isKnownPlace
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            label: try c.decode(String.self, forKey: .label),
            enteredAt: try c.decode(Date.self, forKey: .enteredAt),
            isKnownPlace: try c.decodeIfPresent(Bool.self, forKey: .isKnownPlace) ?? false
        )
    }
}

public struct YapNeighborhoodChapter: Identifiable, Equatable, Sendable {
    /// Stable while the chapter goes on: named after when it started.
    public var id: String
    /// "Morning at Home".
    public var title: String
    public var label: String
    public var start: Date
    /// When the next chapter starts. `nil` for the last one.
    public var end: Date?
    public var isKnownPlace: Bool
}

public enum YapNeighborhoodChapterEngine {
    /// Being back at a place sooner than this means it was never really left: the phone
    /// changed cell towers, or somebody took the bins out.
    public static let bounceSeconds = 8.0 * 60
    /// A morning stop somewhere unnamed that is no longer than this is called "Coffee".
    static let coffeeStopSeconds = 2.0 * 3600
    static let labelLimit = 40

    /// The chapters of `visits`, oldest first. None at all unless the user turned them on,
    /// and none while Privacy Lock is on.
    public static func chapters(
        from visits: [YapPlaceVisit],
        isEnabled: Bool,
        privacyLockEnabled: Bool,
        calendar: Calendar = .current
    ) -> [YapNeighborhoodChapter] {
        guard isEnabled, !privacyLockEnabled else { return [] }

        let sorted = visits.enumerated()
            .filter { !$0.element.label.isEmpty }
            .sorted { ($0.element.enteredAt, $0.offset) < ($1.element.enteredAt, $1.offset) }
            .map(\.element)

        var stays: [YapPlaceVisit] = []
        for visit in sorted {
            let key = YapLivingMemoryText.key(visit.label)
            if let index = stays.lastIndex(where: { YapLivingMemoryText.key($0.label) == key }) {
                if index == stays.count - 1 {
                    // Still there. A new day gets its own header all the same.
                    if calendar.isDate(stays[index].enteredAt, inSameDayAs: visit.enteredAt) { continue }
                } else if visit.enteredAt.timeIntervalSince(stays[index + 1].enteredAt) < bounceSeconds {
                    // Back already: whatever was in between did not happen.
                    stays.removeSubrange((index + 1)...)
                    continue
                }
            }
            stays.append(visit)
        }

        return stays.enumerated().map { index, stay in
            let end = index + 1 < stays.count ? stays[index + 1].enteredAt : nil
            return YapNeighborhoodChapter(
                id: "place-\(Int((stay.enteredAt.timeIntervalSince1970 * 1000).rounded()))-\(YapLivingMemoryText.key(stay.label))",
                title: title(of: stay, until: end, calendar: calendar),
                label: stay.label,
                start: stay.enteredAt,
                end: end,
                isKnownPlace: stay.isKnownPlace
            )
        }
    }

    private static func title(of stay: YapPlaceVisit, until end: Date?, calendar: Calendar) -> String {
        let hour = calendar.component(.hour, from: stay.enteredAt)
        let part = dayPart(hour: hour)
        if stay.isKnownPlace { return "\(part) at \(stay.label)" }
        let isShort = end.map { $0.timeIntervalSince(stay.enteredAt) <= coffeeStopSeconds } ?? true
        let isCoffee = (6..<12).contains(hour) && isShort
        return "\(isCoffee ? "Coffee" : part) · \(stay.label)"
    }

    static func dayPart(hour: Int) -> String {
        switch hour {
        case 5..<12: return "Morning"
        case 12..<17: return "Afternoon"
        case 17..<22: return "Evening"
        default: return "Night"
        }
    }

    /// A label no more exact than a street or a neighborhood: "742 Valencia St, San
    /// Francisco 94110" is "Valencia St". `nil` for a coordinate or a plus code, which are
    /// not names.
    ///
    /// Places the user named get no exception. "742 Valencia" is just as exact when it was
    /// typed in, and nothing tells it from "99 Ranch", so that loses its number as well.
    ///
    /// Repeated until nothing changes, so a stored label is never coarsened further when it
    /// is read back. Every pass that changes a label takes something out of it.
    static func coarseLabel(_ raw: String) -> String? {
        var label = raw
        while let coarser = coarsenedOnce(label) {
            if coarser == label { return label }
            label = coarser
        }
        return nil
    }

    private static func coarsenedOnce(_ raw: String) -> String? {
        guard let label = YapLivingMemoryText.line(raw, limit: 200) else { return nil }
        guard !isExactPosition(YapLivingMemoryText.key(label)) else { return nil }
        // The first part that is a name: "12, Rue Oberkampf" starts with one that is not.
        for part in label.components(separatedBy: ",") {
            let name = withoutHouseNumbers(part)
            if name.contains(where: \.isLetter) { return YapLivingMemoryText.line(name, limit: labelLimit) }
        }
        return nil
    }

    private static func withoutHouseNumbers(_ text: String) -> String {
        text
            .replacingOccurrences(of: houseNumber, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\(\s*\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\(\s+"#, with: "(", options: .regularExpression)
            .replacingOccurrences(of: #"\s+\)"#, with: ")", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .-–—:;|/#_"))
    }

    /// "742", "221B", "742-A" or "9 1/2".
    private static let oneHouse = #"\d+(?:\s\d/\d|\s?[½¼¾])?(?:-?\p{L}\d*(?!\p{L}))?"#

    /// One house or a range of them, "12-14" or "742A-744B", also as "#5" or "No. 7",
    /// wherever it stands in the label.
    /// Not the "24th" of 24th St, the "24" of 24 St or of 24 Hour Fitness, Pier 39 or I-80.
    private static let houseNumber =
        // Not in the middle of a word or a number, but "Hauptstraße12" is a number too.
        #"(?:(?<![\p{L}\p{N}])|(?<=\p{L}{5})(?=\d))"#
            + #"(?<!\b(?:pier|highway|hwy|route|terminal|sector|district|zone|phase|block)\s#?|\b(?:i|us)[\s-])"#
            + #"(?!24[\s-]?(?:hours?|hrs?)\b)(?!7[\s-]?eleven\b)(?!\d+\s(?:st|street|ave|avenue)\.?$)"#
            + #"(?:(?:no|nr)\.?\s?|№\s?)?#?\#(oneHouse)(?:\s*[-–—/]\s*\#(oneHouse))*"#
            // "742-Valencia" and "742Valencia" as well.
            + #"(?:[-–—]*(?![\p{L}\p{N}–—-])|(?!(?:(?<=1)st|(?<=2)nd|(?<=3)rd|th)\b)[-–—]*(?=\p{L}{2})"#
            // The "740" of "740-24th St", and any other number that stands alone.
            + #"|\s*[-–—/]\s*(?=\d)|(?![\p{L}\p{N}]))"#

    // MARK: - Coordinates

    private static let exactPatterns = [
        // 37.7599
        #"\d{1,3}[.]\d{2,}"#,
        // 37°45'35"N, also with the signs that get typed in its place
        #"\d\s*[°º˚]"#,
        // 849VQHQ5+XX
        #"\b[23456789CFGHJMPQRVWX]{4,8}\+[23456789CFGHJMPQRVWX]{2,3}\b"#,
    ]

    private static let latitudeWords: Set<String> = [
        "n", "s", "north", "south", "lat", "latitude", "nord", "norte", "sud", "sur",
    ]
    private static let longitudeWords: Set<String> = [
        "e", "w", "o", "east", "west", "lon", "long", "lng", "longitude", "est", "este", "ost", "oeste", "ouest",
    ]
    /// "s" is South as well.
    private static let unitWords: Set<String> = [
        "d", "deg", "degs", "degree", "degrees", "m", "min", "mins", "minute", "minutes", "sec", "secs", "second", "seconds", "and",
    ]

    /// Whether `text`, already folded, has a coordinate in it, however it is written.
    ///
    /// Punctuation says nothing here: "37 45 35 N, 122 24 53 W", "N37/45/35" and
    /// "37d45m35s" are all numbers with only sides and units among them. Any other word, as
    /// in "450 W 42 St" or "12-14 N Main St", ends such a run.
    private static func isExactPosition(_ text: String) -> Bool {
        if exactPatterns.contains(where: { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) {
            return true
        }
        // The half of "9 1/2 Main St", "9 1/2-11 Main St" or "Main St 9 1/2" is not minutes
        // and seconds.
        let plain = text.replacingOccurrences(
            of: #"(?<=\d)\s[13]/[2348](?=\s\p{L}{2}|\s*[-–—/]\s*\d|\s*\)|\s*$)"#, with: "", options: .regularExpression
        )

        var numbers = 0, decimals = 0, hasLatitude = false, hasLongitude = false, isPacked = false
        var isRunOpen = false
        var end = plain.startIndex
        while let range = plain.range(
            // The "s" of "Joe's" is not South.
            of: #"\d+(?:\.\d+)?|\p{L}{2,}['’]s(?!\p{L})|\p{L}+"#, options: .regularExpression, range: end..<plain.endIndex
        ) {
            var token = String(plain[range])
            // "35sN"
            if token.count == 2, "dms".contains(token.prefix(1)), "nsew".contains(token.suffix(1)),
               range.lowerBound == end, end > plain.startIndex {
                token.removeFirst()
            }
            end = range.upperBound
            isRunOpen = true
            if token.first?.isNumber == true {
                numbers += 1
                decimals += token.contains(".") ? 1 : 0
                // 374535
                isPacked = isPacked || token.prefix { $0 != "." }.count >= 6
            } else if latitudeWords.contains(token) {
                hasLatitude = true
            } else if longitudeWords.contains(token) {
                hasLongitude = true
            } else if !unitWords.contains(token) {
                (numbers, decimals, hasLatitude, hasLongitude, isPacked) = (0, 0, false, false, false)
                isRunOpen = false
            }
            // Degrees, minutes and seconds; two decimals; or one number for each axis.
            if numbers >= 3 || decimals >= 2 || (numbers >= 2 && hasLatitude && hasLongitude) { return true }
            if isPacked, hasLatitude || hasLongitude { return true }
        }
        // One axis alone, "37 45 N", with no street name after it.
        return isRunOpen && numbers >= 2 && (hasLatitude || hasLongitude)
    }
}
