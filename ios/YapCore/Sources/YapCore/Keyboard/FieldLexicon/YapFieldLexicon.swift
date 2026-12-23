import Foundation

// What the keyboard knows of words, suited to the field: names and addresses where an address
// goes, nothing changed where code goes, and the people and terms of the meeting where notes on
// it are taken. Nothing on the keyboard says so. It is only right more often.

// MARK: - What a field is for

/// What a field is for, from what it says of itself: its keyboard, its Return key and what it
/// says goes in it. Never from what is in it.
public enum YapFieldPurpose: String, CaseIterable, Sendable {
    case prose
    case search
    case email
    case webAddress
    /// Code, a terminal, a name of an account or a number: taken as it is typed.
    case verbatim
    case meetingNotes
}

public struct YapFieldLexiconPlan: Equatable, Sendable {
    public let purpose: YapFieldPurpose

    public init(purpose: YapFieldPurpose) {
        self.purpose = purpose
    }

    /// - Parameters:
    ///   - contentType: `UITextContentType.rawValue`.
    ///   - usesCodeKeys: the user has keys for code or a terminal over the letters here.
    ///   - isTakingMeetingNotes: a meeting is being recorded, and this is where its notes go.
    public init(
        traits: YapTextFieldTraits, returnKeyType: YapReturnKeyType = .default, contentType: String? = nil,
        usesCodeKeys: Bool = false, isTakingMeetingNotes: Bool = false
    ) {
        purpose = Self.purpose(
            traits: traits, returnKeyType: returnKeyType, contentType: contentType, usesCodeKeys: usesCodeKeys,
            isTakingMeetingNotes: isTakingMeetingNotes
        )
    }

    private static func purpose(
        traits: YapTextFieldTraits, returnKeyType: YapReturnKeyType, contentType: String?, usesCodeKeys: Bool,
        isTakingMeetingNotes: Bool
    ) -> YapFieldPurpose {
        // A secret is nothing but what was typed.
        if traits.policy.isRestricted { return .verbatim }
        let content = YapTextContentKind(uiTextContentTypeRawValue: contentType)
        if traits.keyboardKind == .emailAddress || content == .emailAddress { return .email }
        if traits.keyboardKind == .url || content == .url { return .webAddress }
        if usesCodeKeys || holdsCode(traits) { return .verbatim }
        switch returnKeyType {
        case .search, .google, .yahoo: return .search
        default: break
        }
        if traits.keyboardKind == .webSearch { return .search }
        return isTakingMeetingNotes ? .meetingNotes : .prose
    }

    /// A field that wants nothing put right in it and no quotation marks changed.
    private static func holdsCode(_ traits: YapTextFieldTraits) -> Bool {
        guard !traits.autocorrectionEnabled, !traits.spellCheckingEnabled else { return false }
        return traits.keyboardKind == .asciiCapable || (!traits.smartQuotesEnabled && !traits.smartDashesEnabled)
    }

    /// A dictation may be tidied before it goes in: its punctuation, its capitals, its lists.
    public var allowsDictationRewrite: Bool { purpose != .verbatim && purpose != .webAddress }

    /// Names from the user's contacts and the addresses they use are offered.
    public var completesAddresses: Bool { purpose == .email }

    public var usesMeetingTerms: Bool { purpose == .meetingNotes }

    /// The field's traits as the typing engine is to have them. It only ever switches something
    /// off that the field left on.
    public func applied(to traits: YapTextFieldTraits) -> YapTextFieldTraits {
        var traits = traits
        switch purpose {
        case .prose, .meetingNotes:
            break
        case .search:
            // Nobody searches in sentences. A field that wants every word with a capital has it.
            if traits.resolvedAutocapitalization == .sentences { traits.autocapitalizationKind = YapAutocapitalizationKind.none }
        case .email, .webAddress, .verbatim:
            if traits.resolvedAutocapitalization == .sentences { traits.autocapitalizationKind = YapAutocapitalizationKind.none }
            traits.autocorrectionEnabled = false
            traits.smartQuotesEnabled = false
            traits.smartDashesEnabled = false
        }
        return traits
    }
}

// MARK: - Addresses

/// One thing to put in the place of what was typed.
public struct YapFieldCompletion: Equatable, Sendable {
    /// What is before the cursor already, and goes.
    public var typed: String
    public var text: String

    public init(typed: String, text: String) {
        self.typed = typed
        self.text = text
    }
}

/// The names and addresses the user has, for a field that takes an address.
///
/// Out of the system's own lexicon (the names in Contacts, and text replacements that are an
/// address), the address the user gave Yap, and the names Yap learned. In memory only.
public struct YapAddressLexicon: Equatable, Sendable, YapRedactedDebugOutput {
    /// Where most addresses are, after the ones the user is known to use.
    static let commonDomains = ["gmail.com", "icloud.com", "outlook.com", "yahoo.com", "hotmail.com"]

    /// The user's own first.
    private(set) var addresses: [String] = []
    private var shortcuts: [String: String] = [:]
    private(set) var names: [String] = []
    private(set) var domains: [String] = []

    public init(lexicon: [YapSupplementaryLexiconEntry] = [], savedEmail: String? = nil, learnedTerms: [String] = []) {
        func add(_ address: String) {
            if !addresses.contains(where: { $0.lowercased() == address.lowercased() }) { addresses.append(address) }
        }
        if let saved = savedEmail.flatMap(Self.address) { add(saved) }
        var seen = Set<String>()
        for entry in lexicon {
            let output = entry.documentText.trimmingCharacters(in: .whitespacesAndNewlines)
            let input = entry.userInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let address = Self.address(output) {
                add(address)
                if !input.isEmpty, input != output.lowercased() { shortcuts[input] = address }
            } else if input == output.lowercased(), !input.isEmpty, seen.insert(input).inserted {
                names.append(output)
            }
        }
        // A learned term is a name when it is written like one.
        for term in learnedTerms where term.first?.isUppercase == true && seen.insert(term.lowercased()).inserted {
            names.append(term)
        }
        for domain in addresses.compactMap(Self.domain) + Self.commonDomains where !domains.contains(domain) {
            domains.append(domain)
        }
    }

    public var redactedSummary: String { "YapAddressLexicon(\(addresses.count) addresses, \(names.count) names)" }

    /// What may be meant by the text before the cursor, likeliest first: an address of the
    /// user's, a name, or behind an `@` the rest of the domain.
    public func completions(forTextBeforeCursor text: String, limit: Int = 3) -> [YapFieldCompletion] {
        let typed = Self.lastEntry(in: text)
        guard limit > 0 else { return [] }
        let key = typed.lowercased()
        var found: [String] = []
        if let at = typed.lastIndex(of: "@") {
            let local = typed[..<at], started = typed[typed.index(after: at)...].lowercased()
            guard !local.isEmpty, !local.contains("@") else { return [] }
            found += addresses.filter { $0.lowercased().hasPrefix(key) }
            found += domains.filter { $0.hasPrefix(started) }.map { "\(local)@\($0)" }
        } else if typed.isEmpty {
            // Only what the user said is theirs: names out of nowhere help nobody.
            found += addresses.prefix(1)
        } else {
            found += shortcuts.keys.filter { $0.hasPrefix(key) }.sorted().compactMap { shortcuts[$0] }
            found += addresses.filter { $0.lowercased().hasPrefix(key) }
            if typed.count >= 2 {
                found += names.filter { name in
                    let name = name.lowercased()
                    return name.hasPrefix(key) || name.split(separator: " ").contains { $0.hasPrefix(key) }
                }
            }
        }
        var seen: Set<String> = [key]
        return found.filter { seen.insert($0.lowercased()).inserted }.prefix(limit).map { YapFieldCompletion(typed: typed, text: $0) }
    }

    /// The address being typed, where there may be several with commas between them.
    static func lastEntry(in text: String) -> String {
        String(text.reversed().prefix { !$0.isWhitespace && !",;<>()\"".contains($0) }.reversed())
    }

    /// `text`, where it is one address and nothing else.
    static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 254, !text.contains(where: \.isWhitespace) else { return nil }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix(".")
        else { return nil }
        return text
    }

    private static func domain(of address: String) -> String? {
        address.split(separator: "@").last.map { $0.lowercased() }
    }
}

// MARK: - The meeting

/// The people in the meeting that is being recorded and the terms that were said in it, for
/// the notes on it.
public enum YapMeetingVocabulary {
    public static let maximumTerms = 80

    /// What a voice nobody has named yet is called.
    private static let placeholders: Set<String> = ["you", "me", "speaker", "unknown", "guest", "someone"]

    /// The people first, then the words of the title, then what was said, the most said first.
    public static func terms(of meeting: YapMeetingSession, turns: [YapTranscriptTurn]) -> [String] {
        let heard = turns.filter { $0.sessionId == meeting.id && $0.duplicateOfTurnID == nil }
        var terms: [String] = []
        var seen = Set<String>()
        func add(_ words: [String]) {
            for word in words {
                guard let term = YapPersonalKeyboardModel.term(word), term.display.count >= 2,
                      YapGlideLexicon.shouldKeepUserTerm(term.display), seen.insert(term.key).inserted
                else { continue }
                terms.append(term.display)
            }
        }
        for person in meeting.participants + heard.map(\.speaker) {
            add(YapKeyboardCorrectorEngine.words(in: person).filter { word in
                word.first?.isUppercase == true && !placeholders.contains(word.lowercased())
            })
        }
        let title = YapKeyboardCorrectorEngine.words(in: meeting.title)
        // The first word of a title has its capital from being the first.
        add(title.enumerated().filter { $0.offset > 0 && $0.element.first?.isUppercase == true }.map(\.element))
        // Newest first, as `distill` wants them.
        add(YapVocabularyBridge.distill(heard.reversed().map(\.text), limit: maximumTerms).map(\.text))
        return Array(terms.prefix(maximumTerms))
    }

    /// Reads and decodes files, so not on the main thread. Empty with no meeting going on, and
    /// under Privacy Lock.
    public static func load(from store: YapSharedStore, now: Date = Date()) -> [String] {
        let files = YapDrawerSharedFiles(store: store)
        guard !files.isPrivacyLocked, store.isMeetingActive(now: now),
              let meeting = store.loadMeetings().filter(\.isActive).max(by: { $0.startedAt < $1.startedAt })
        else { return [] }
        return terms(of: meeting, turns: (try? files.turns()) ?? [])
    }
}
