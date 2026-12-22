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
        self.label = YapNeighborhoodChapterEngine.coarseLabel(label, isKnownPlace: isKnownPlace) ?? ""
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
    /// not names. What the user called a place themselves ("24 Hour Fitness") keeps its
    /// numbers, unless it is a street address.
    static func coarseLabel(_ raw: String, isKnownPlace: Bool) -> String? {
        guard var label = YapLivingMemoryText.line(raw, limit: 200) else { return nil }
        for pattern in exactPatterns where label.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }
        if !isKnownPlace || label.range(of: streetAddress, options: [.regularExpression, .caseInsensitive]) != nil {
            label = label.components(separatedBy: ",").first ?? ""
            // A house number, "742", "12-14" or "221B", but not the "24th" of 24th St.
            label = label.replacingOccurrences(
                of: #"^\s*#?\d+(?:\s*[-–/]\s*\d+)?[A-Za-z]?\s+"#, with: "", options: .regularExpression
            )
            // "Hauptstraße 12", but not "Pier 39".
            label = label.replacingOccurrences(
                of: #"(?<!\b(?:pier|highway|hwy|route|terminal|sector|district|zone|phase|block))\s+#?\d+(?:\s*[-–/]\s*\d+)?[A-Za-z]?$"#,
                with: "", options: [.regularExpression, .caseInsensitive]
            )
        }
        guard label.contains(where: \.isLetter) else { return nil }
        return YapLivingMemoryText.line(label, limit: labelLimit)
    }

    private static let streetAddress =
        #"^\s*#?\d+[A-Za-z]?\s.*\b(?:st|street|ave|avenue|rd|road|blvd|boulevard|ln|lane|dr|drive|way|ct|court|pl|place)\b"#

    private static let exactPatterns = [
        // 37.7599
        #"\d{1,3}[.]\d{2,}"#,
        // 37°45'35"N
        #"\d\s*°"#,
        // 849VQHQ5+XX
        #"\b[23456789CFGHJMPQRVWX]{4,8}\+[23456789CFGHJMPQRVWX]{2,3}\b"#,
    ]
}
