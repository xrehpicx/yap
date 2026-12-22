import Foundation

// A photo of a receipt, and what was said round the table while it was taken: "I got the
// ramen, Maya had the curry, split the appetizers". Who owes what follows from the two, to
// the cent, as an expense for a trip (`YapTripLedger`).
//
// All money is whole minor units. There is no floating point in here. The photo and what was
// read off it stay in Yap: nothing is ever put into Apple Photos, and nothing is logged.

// MARK: - What Goes In

/// A receipt as it was read. Amounts are in minor units of `currencyCode`.
public struct YapReceipt: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var name: String
        /// For all of them together, as receipts have it.
        public var amountMinor: Int
        public var quantity: Int

        public init(name: String, amountMinor: Int, quantity: Int = 1) {
            self.name = name
            self.amountMinor = amountMinor
            self.quantity = quantity
        }
    }

    public var id: UUID
    public var capturedAt: Date
    public var merchant: String?
    /// ISO code. `nil` when the receipt does not say.
    public var currencyCode: String?
    public var items: [Item]
    public var subtotalMinor: Int?
    public var taxMinor: Int?
    /// Service charges as well.
    public var tipMinor: Int?
    /// What was taken off, as a positive amount.
    public var discountMinor: Int?
    public var totalMinor: Int?

    /// Receipts are never written to Apple Photos. There is no way to say otherwise.
    public var savedToPhotos: Bool { false }

    public init(
        id: UUID = UUID(), capturedAt: Date, merchant: String? = nil, currencyCode: String?, items: [Item] = [],
        subtotalMinor: Int? = nil, taxMinor: Int? = nil, tipMinor: Int? = nil, discountMinor: Int? = nil, totalMinor: Int?
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.merchant = merchant
        self.currencyCode = currencyCode
        self.items = items
        self.subtotalMinor = subtotalMinor
        self.taxMinor = taxMinor
        self.tipMinor = tipMinor
        self.discountMinor = discountMinor
        self.totalMinor = totalMinor
    }

    /// Whether the items and what comes on top make exactly `total`. Tax may be in the prices
    /// already, as it is in most of Europe.
    func addsUp(to total: Int) -> Bool {
        var sum = 0
        for item in items {
            let (next, overflow) = sum.addingReportingOverflow(item.amountMinor)
            guard !overflow, item.amountMinor >= 0 else { return false }
            sum = next
        }
        let limit = Int(YapMoneyLimits.maximumMinorUnits)
        let extras = [taxMinor ?? 0, tipMinor ?? 0, discountMinor ?? 0]
        guard sum <= limit, extras.allSatisfy({ (0...limit).contains($0) }) else { return false }
        let taken = sum - extras[2]
        if let subtotalMinor, subtotalMinor != sum, subtotalMinor != taken { return false }
        return taken + extras[1] == total || taken + extras[1] + extras[0] == total
    }
}

/// Something that was said, by whom and when.
public struct YapReceiptSpokenSegment: Equatable, Sendable {
    public var id: UUID
    /// The speaker's name, `YapTripName.you` for the user. `nil` when it is not known who
    /// spoke: whose "I" it is cannot be told then.
    public var speaker: String?
    public var text: String
    public var startedAt: Date

    public init(id: UUID = UUID(), speaker: String?, text: String, startedAt: Date) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.startedAt = startedAt
    }

    /// "Speaker 2" is nobody's name.
    public init(turn: YapTranscriptTurn) {
        let name = YapTripName.display(turn.speaker)
        let isPlaceholder = name.isEmpty || ["speaker", "unknown", "someone", "guest"].contains {
            YapTripName.key(name).hasPrefix($0)
        }
        self.init(id: turn.id, speaker: isPlaceholder ? nil : name, text: turn.text, startedAt: turn.timestamp)
    }
}

// MARK: - What Comes Out

public struct YapReceiptShare: Equatable, Sendable {
    public var participant: String
    public var amountMinor: Int
    /// What they had, alone or with others. Empty when the whole receipt was divided equally.
    public var items: [String]
}

/// Something the split takes for granted, for the user to check.
public enum YapReceiptSplitAssumption: String, CaseIterable, Sendable {
    /// "Three ways", and not everybody was named: there is a "Person 3". Or the name of
    /// somebody on the trip has a secret in it and is not shown.
    case peopleNotNamed
    /// Shared by those who were named, though there are more people on the trip.
    case onlyNamedPeople
    /// Nobody said who had them, so everybody shares them.
    case unclaimedItemsShared
    /// "The appetizers" were taken for whatever nobody else had.
    case categoryGuessed
    /// Part of what was said to name an item is not on the receipt.
    case itemGuessed
    /// Somebody had something that is not on the receipt.
    case claimNotOnReceipt
    /// Somebody who is not on the trip yet.
    case newPerson
}

public struct YapReceiptSpokenSplit: Equatable, Sendable {
    public var receiptID: UUID
    /// Without numbers and secrets. `nil` when nothing safe is left of it.
    public var merchant: String?
    public var currencyCode: String
    public var totalMinor: Int
    /// Add up to `totalMinor`, always.
    public var shares: [YapReceiptShare]
    public var assumptions: Set<YapReceiptSplitAssumption>
    /// What was said that this rests on.
    public var segmentIDs: [UUID]

    public var savedToPhotos: Bool { false }
    /// Show it before it is added to a trip.
    public var needsConfirmation: Bool { !assumptions.isEmpty }

    /// As an entry for `YapTripLedger.addExpense`. Who paid is not on a receipt.
    public func makeExpense(payer: String, date: Date, id: UUID = UUID()) -> YapTripExpense {
        YapTripExpense(
            id: id, title: merchant ?? "Receipt", amountMinor: Int64(totalMinor), currencyCode: currencyCode, payer: payer,
            participants: shares.map(\.participant),
            split: .exactMinorUnits(Dictionary(shares.map { ($0.participant, Int64($0.amountMinor)) }, uniquingKeysWith: +)),
            date: date
        )
    }
}

/// Why there is no split. Carries no names and no amounts.
public enum YapReceiptSplitRefusal: String, Error, CaseIterable, Sendable {
    /// Privacy Lock, the Vault or Privacy Mute is on, or it is not known whether they are.
    case locked
    case noTotal
    case unknownCurrency
    /// An amount is below zero or too large.
    case invalidAmount
    /// The items do not make the total, so who had what does not say who owes what.
    case receiptDoesNotAddUp
    /// Nothing was said about it within the window.
    case nothingSaid
    /// Something was said that this does not understand well enough to divide money by.
    case unclear
    /// "Scratch that", "no, don't", and nothing after it that says how to split instead.
    case canceled
    case ambiguousItem
    /// Two people had the same thing, or it was to be split in two different ways.
    case conflicting
    case unclearPerson
    /// "I", and it is not known who said it.
    case unknownSpeaker
    case peopleUnknown
    case headcountMismatch
    case tooManyPeople
}

public enum YapReceiptSplitDecision: Equatable, Sendable {
    case split(YapReceiptSpokenSplit)
    case refused(YapReceiptSplitRefusal)
}

extension YapReceipt: YapPrivateDescription {}
extension YapReceipt.Item: YapPrivateDescription {}
extension YapReceiptSpokenSegment: YapPrivateDescription {}
extension YapReceiptShare: YapPrivateDescription {}
extension YapReceiptSpokenSplit: YapPrivateDescription {}
extension YapReceiptSplitDecision: YapPrivateDescription {
    public var description: String {
        switch self {
        case .split: return "split(private)"
        case .refused(let reason): return "refused(\(reason.rawValue))"
        }
    }
}

// MARK: - The Engine

public struct YapReceiptSpokenSplitEngine: Sendable {
    /// How long before and after the photo something may have been said to count.
    public static let window: TimeInterval = 20
    public static let maxPeople = 20
    static let maxItems = 120
    static let maxSegments = 48
    /// Names that are looked at, the same one twice included.
    static let maxTable = 200

    /// The people on the trip, or at the table. The user is always one of them.
    public var knownParticipants: [String]
    /// Whose turn it is for the odd cent, as in `YapMoneySplitter`.
    public var roundingTurn: Int

    public init(knownParticipants: [String] = [], roundingTurn: Int = 0) {
        self.knownParticipants = knownParticipants
        self.roundingTurn = roundingTurn
    }

    public func split(
        _ receipt: YapReceipt, segments: [YapReceiptSpokenSegment], gate: YapPY2Gate
    ) -> YapReceiptSplitDecision {
        guard gate.isOpen else { return .refused(.locked) }
        do {
            return .split(try divided(receipt, segments: segments))
        } catch let refusal as YapReceiptSplitRefusal {
            return .refused(refusal)
        } catch {
            // The sums do not fit.
            return .refused(.invalidAmount)
        }
    }

    /// What was said about a photo taken at `date`, in the order it was said.
    static func segments(_ segments: [YapReceiptSpokenSegment], around date: Date) -> [YapReceiptSpokenSegment] {
        segments
            .filter { abs($0.startedAt.timeIntervalSince(date)) <= window }
            .sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
    }

    private func divided(_ receipt: YapReceipt, segments: [YapReceiptSpokenSegment]) throws -> YapReceiptSpokenSplit {
        guard let total = receipt.totalMinor else { throw YapReceiptSplitRefusal.noTotal }
        guard total > 0, total <= Int(YapMoneyLimits.maximumMinorUnits),
              receipt.items.allSatisfy({ $0.amountMinor >= 0 && $0.quantity >= 1 }) else {
            throw YapReceiptSplitRefusal.invalidAmount
        }
        guard let currency = receipt.currencyCode.flatMap(YapCurrencyCatalog.currency) else {
            throw YapReceiptSplitRefusal.unknownCurrency
        }
        let near = Self.segments(segments, around: receipt.capturedAt)
        // More than anybody says in forty seconds.
        guard near.count <= Self.maxSegments, receipt.items.count <= Self.maxItems else { throw YapReceiptSplitRefusal.unclear }

        guard knownParticipants.count <= Self.maxTable else { throw YapReceiptSplitRefusal.tooManyPeople }
        let (table, hidden) = Self.table(knownParticipants)
        guard table.count <= 40 else { throw YapReceiptSplitRefusal.tooManyPeople }
        let menu = YapReceiptMenu(items: receipt.items)
        let statements = try YapReceiptSpeechReader(menu: menu, knownParticipants: table).statements(in: near)
        guard !statements.isEmpty else { throw YapReceiptSplitRefusal.nothingSaid }

        var division = Division(table: table, hasTrip: table.count > 1, statements: statements)
        let isWhole = statements.contains { $0.target == .whole }
        let weights: [(name: String, weight: Int64, items: [Int])]
        if isWhole {
            // "Split this three ways" and "I got the ramen" do not go together.
            guard statements.allSatisfy({ $0.target == .whole }) else { throw YapReceiptSplitRefusal.conflicting }
            weights = try division.whole().map { ($0, 1, []) }
        } else {
            guard receipt.addsUp(to: total) else { throw YapReceiptSplitRefusal.receiptDoesNotAddUp }
            weights = try division.itemized(menu: menu)
        }

        let parts = try YapMoneySplitter.apportion(total: Int64(total), weights: weights.map(\.weight), turn: roundingTurn)
        // Not every receipt comes from `YapReceiptLineReader`, which looks out for this as well.
        var trail = YapPY2HeaderTrail()
        if let merchant = receipt.merchant { _ = trail.pass([merchant], isPriced: false) }
        let labels = receipt.items.enumerated().map { index, item -> String in
            let passed = trail.pass(YapReceiptLineReader.texts(ofItem: item.name, exponent: currency.minorUnitExponent), isPriced: true)
            return (passed.isSecret ? nil : YapPY2SecretScrubber.label(item.name, limit: 40)) ?? "Item \(index + 1)"
        }
        let shares = zip(weights, parts).map { person, part in
            YapReceiptShare(participant: person.name, amountMinor: Int(part), items: person.items.map { labels[$0] })
        }
        guard shares.reduce(0, { $0 + $1.amountMinor }) == total else { throw YapReceiptSplitRefusal.invalidAmount }
        let isNew = table.count > 1 && !Set(division.named.map(YapTripName.key)).isSubset(of: Set(table.map(YapTripName.key)))
        if isNew { division.assumptions.insert(.newPerson) }
        if shares.contains(where: { hidden.contains($0.participant) }) { division.assumptions.insert(.peopleNotNamed) }
        return YapReceiptSpokenSplit(
            receiptID: receipt.id, merchant: receipt.merchant.flatMap { YapPY2SecretScrubber.label($0, limit: 60) },
            currencyCode: currency.code, totalMinor: total, shares: shares, assumptions: division.assumptions,
            segmentIDs: Self.uniqueIDs(statements.map(\.segmentID))
        )
    }

    /// Everybody at the table, the user first. A name with a secret in it is not used, but the
    /// person still counts: left out, the others would pay for them. They are a "Person 2",
    /// and `hidden` has what they are called now.
    private static func table(_ participants: [String]) -> (names: [String], hidden: Set<String>) {
        let safe = participants.map { YapPY2SecretScrubber.hasSecret($0, isSpoken: false) ? nil : $0 }
        var table = unique([YapTripName.you] + safe.compactMap { $0 })
        var hidden = Set<String>()
        for _ in Set(zip(participants, safe).filter { $1 == nil }.map(\.0)) {
            let name = nextPlaceholder(in: table)
            table.append(name)
            hidden.insert(name)
        }
        return (table, hidden)
    }

    /// "Person 3" for the third one, unless somebody is called that already.
    fileprivate static func nextPlaceholder(in names: [String]) -> String {
        let keys = Set(names.map(YapTripName.key))
        var number = names.count + 1
        while keys.contains(YapTripName.key("Person \(number)")) { number += 1 }
        return "Person \(number)"
    }

    fileprivate static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.map(YapTripName.display).filter { !$0.isEmpty && seen.insert(YapTripName.key($0)).inserted }
    }

    private static func uniqueIDs(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}

// MARK: - Who Owes How Much

/// Puts what was said together with what is on the receipt.
private struct Division {
    let table: [String]
    /// The table is a known one, and not only the user.
    let hasTrip: Bool
    let statements: [YapReceiptStatement]
    /// Everybody who was named, in the order they were.
    let named: [String]
    var assumptions: Set<YapReceiptSplitAssumption> = []

    init(table: [String], hasTrip: Bool, statements: [YapReceiptStatement]) {
        self.table = table
        self.hasTrip = hasTrip
        self.statements = statements
        named = YapReceiptSpokenSplitEngine.unique(statements.flatMap { $0.people?.names ?? [] })
        if statements.contains(where: \.isUnmatched) { assumptions.insert(.claimNotOnReceipt) }
        if statements.contains(where: \.isGuessed) { assumptions.insert(.itemGuessed) }
        if statements.contains(where: \.isCategory) { assumptions.insert(.categoryGuessed) }
    }

    /// The people a receipt is divided equally between.
    mutating func whole() throws -> [String] {
        try agreed(statements)
    }

    /// Those that several ways of saying the same thing agree on: "three ways", and then
    /// "between me, Maya and Alex".
    private mutating func agreed(_ statements: [YapReceiptStatement]) throws -> [String] {
        let counts = Set(statements.compactMap(\.headcount))
        guard counts.count <= 1 else { throw YapReceiptSplitRefusal.conflicting }
        let groups = try statements.compactMap(\.people).map { try members(of: $0) }
        guard Set(groups.map { Set($0.map(YapTripName.key)) }).count <= 1 else { throw YapReceiptSplitRefusal.conflicting }
        return try people(groups.first, headcount: counts.first)
    }

    private func members(of group: YapReceiptPeople) throws -> [String] {
        guard group.isEveryone else { return YapReceiptSpokenSplitEngine.unique(group.names) }
        let everyone = hasTrip ? table : named
        let left = Set(group.excluded.map(YapTripName.key))
        let members = YapReceiptSpokenSplitEngine.unique(everyone + group.names).filter { !left.contains(YapTripName.key($0)) }
        guard hasTrip || members.count > 1 else { throw YapReceiptSplitRefusal.peopleUnknown }
        return members
    }

    private mutating func people(_ group: [String]?, headcount: Int?) throws -> [String] {
        let people: [String]
        if let group {
            guard headcount == nil || headcount == group.count else { throw YapReceiptSplitRefusal.headcountMismatch }
            people = group
        } else if let headcount {
            guard headcount <= YapReceiptSpokenSplitEngine.maxPeople else { throw YapReceiptSplitRefusal.tooManyPeople }
            if named.count == headcount {
                people = named
            } else if table.count == headcount {
                people = table
            } else {
                var some = YapReceiptSpokenSplitEngine.unique([YapTripName.you] + named)
                guard some.count <= headcount else { throw YapReceiptSplitRefusal.headcountMismatch }
                while some.count < headcount { some.append(YapReceiptSpokenSplitEngine.nextPlaceholder(in: some)) }
                assumptions.insert(.peopleNotNamed)
                people = some
            }
        } else if named.count > 1 {
            people = named
            if hasTrip, named.count < table.count { assumptions.insert(.onlyNamedPeople) }
        } else {
            guard hasTrip else { throw YapReceiptSplitRefusal.peopleUnknown }
            people = table
        }
        guard !people.isEmpty else { throw YapReceiptSplitRefusal.peopleUnknown }
        guard people.count <= YapReceiptSpokenSplitEngine.maxPeople else { throw YapReceiptSplitRefusal.tooManyPeople }
        return people
    }

    /// Everybody's part of the items, as weights to divide the total by. Tax, tip and discount
    /// follow what each had. The weights are exact, so nothing is rounded before the end.
    mutating func itemized(menu: YapReceiptMenu) throws -> [(name: String, weight: Int64, items: [Int])] {
        /// One of them, for a line with a quantity.
        struct Unit {
            var line: Int
            var owners: [String]?
        }
        var units = menu.lines.indices.flatMap { line in
            (0..<menu.lines[line].units).map { _ in Unit(line: line, owners: nil) }
        }

        // "The miso ramen" before "the ramen", which then is the other one.
        let claims = statements.flatMap { statement -> [(YapReceiptStatement, YapReceiptPhrase)] in
            guard case .items(let phrases) = statement.target else { return [] }
            return phrases.map { (statement, $0) }
        }
        let bySpecificity = claims.enumerated().sorted { ($1.element.1.words.count, $0.offset) < ($0.element.1.words.count, $1.offset) }
        for (_, (statement, phrase)) in bySpecificity {
            let owners = try people(statement.people.map(members), headcount: statement.headcount)
            let key = Set(owners.map(YapTripName.key))
            let matching = units.indices.filter { menu.lines[units[$0].line].words.isSuperset(of: phrase.words) }
            let free = matching.filter { units[$0].owners == nil }
            guard !free.isEmpty else {
                // "Mac and cheese" is one line, said as two things.
                let isMine = matching.contains { Set((units[$0].owners ?? []).map(YapTripName.key)) == key }
                guard isMine, phrase.count == nil else {
                    throw matching.isEmpty ? YapReceiptSplitRefusal.ambiguousItem : YapReceiptSplitRefusal.conflicting
                }
                continue
            }
            guard Set(free.map { menu.lines[units[$0].line].words }).count == 1 else { throw YapReceiptSplitRefusal.ambiguousItem }
            // "Maya and I had a beer" is one each, as far as there are that many.
            let wanted = phrase.count ?? (phrase.isPlural || !statement.isClaim ? free.count : min(owners.count, free.count))
            guard wanted <= free.count else { throw YapReceiptSplitRefusal.conflicting }
            for index in free.prefix(wanted) { units[index].owners = owners }
        }

        let left = units.indices.filter { units[$0].owners == nil }
        let rest = statements.filter { $0.target == .rest }
        if !left.isEmpty {
            let owners: [String]
            if rest.isEmpty {
                assumptions.insert(.unclaimedItemsShared)
                owners = try people(nil, headcount: nil)
            } else {
                owners = try agreed(rest)
            }
            for index in left { units[index].owners = owners }
        }

        // A multiple of every number of people and pieces an item is divided by.
        var multiple: Int64 = 1
        for unit in units {
            let by = Int64(menu.lines[unit.line].units * max(1, unit.owners?.count ?? 1))
            multiple = try YapMoneyMath.multiply(multiple / Self.greatestCommonDivisor(multiple, by), by)
        }
        let people = YapReceiptSpokenSplitEngine.unique(named + units.flatMap { $0.owners ?? [] })
        guard people.count <= YapReceiptSpokenSplitEngine.maxPeople else { throw YapReceiptSplitRefusal.tooManyPeople }
        let index = Dictionary(uniqueKeysWithValues: people.enumerated().map { (YapTripName.key($1), $0) })
        var weights = people.map { (name: $0, weight: Int64(0), items: [Int]()) }
        for unit in units {
            let owners = unit.owners ?? []
            let line = menu.lines[unit.line]
            let part = try YapMoneyMath.multiply(Int64(line.amountMinor), multiple / Int64(line.units * owners.count))
            for owner in owners {
                guard let person = index[YapTripName.key(owner)] else { continue }
                weights[person].weight = try YapMoneyMath.add(weights[person].weight, part)
                if weights[person].items.last != unit.line { weights[person].items.append(unit.line) }
            }
        }
        // Only things that cost nothing.
        guard weights.contains(where: { $0.weight > 0 }) else { throw YapReceiptSplitRefusal.invalidAmount }
        // Somebody who was named and had nothing is not part of it.
        return weights.filter { !$0.items.isEmpty }
    }

    private static func greatestCommonDivisor(_ a: Int64, _ b: Int64) -> Int64 {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}

// MARK: - The Items

/// The items of a receipt by the words in their names.
struct YapReceiptMenu {
    struct Line {
        var words: Set<String>
        var amountMinor: Int
        /// How many separate ones there are to give out.
        var units: Int
    }

    let lines: [Line]
    let vocabulary: Set<String>

    init(items: [YapReceipt.Item]) {
        lines = items.map { item in
            let words = YapPY2SecretScrubber.fits(item.name) ? Self.words(item.name) : []
            return Line(words: Set(words), amountMinor: item.amountMinor, units: item.quantity <= 12 ? item.quantity : 1)
        }
        vocabulary = lines.reduce(into: []) { $0.formUnion($1.words) }
    }

    static let loose: Set<String> = ["the", "a", "an", "and", "of", "with", "in", "on", "x", "my", "our", "some", "w"]

    static func words(_ text: String) -> [String] {
        YapPY2SecretScrubber.visible(text)
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }
            .map { word(String($0)) }
            .filter { !$0.isEmpty && !loose.contains($0) }
    }

    /// "Ramens", "RAMEN" and "ramén" as one word.
    static func word(_ raw: String) -> String {
        var word = YapLivingMemoryText.key(raw).filter { $0.isLetter || $0.isNumber }
        for (ending, replacement) in [("ies", "y"), ("ches", "ch"), ("shes", "sh"), ("sses", "ss"), ("xes", "x"), ("oes", "o")]
        where word.count > ending.count + 1 && word.hasSuffix(ending) {
            return word.dropLast(ending.count) + replacement
        }
        if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") { word.removeLast() }
        return word
    }
}
