import Foundation

/// One row of the keyboard's dictation drawer: something that was dictated, or a snippet.
public struct YapDictationFeedItem: Identifiable, Equatable, Sendable {
    public enum Origin: String, Codable, Sendable {
        case thisPhone
        case pairedMac
        /// Kept in Yap and synced with the paired Mac, so it is from neither.
        case snippet
    }

    /// Unique in a feed: a snippet and a dictation can share a UUID.
    public let id: String
    public let origin: Origin
    /// "Keyboard", the Mac's name, a snippet's label.
    public let title: String
    /// What the row shows: one line, cut short.
    public let preview: String
    /// What a tap types: all of it.
    public let text: String
    /// `nil` for a snippet.
    public let createdAt: Date?

    public var symbolName: String {
        switch origin {
        case .thisPhone: return "mic"
        case .pairedMac: return "desktopcomputer"
        case .snippet: return "text.quote"
        }
    }
}

/// What was said is never shown by when an item ends up in a log or an assertion.
extension YapDictationFeedItem: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "YapDictationFeedItem(\(origin.rawValue), text hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["origin": origin]) }
}

/// What the keyboard's dictation drawer lists, read from what Yap and Yap Sync have put in
/// the App Group. It writes nothing and logs nothing.
public struct YapKeyboardDictationFeed: Equatable, Sendable {
    /// Dictations and snippets together.
    public static let maximumCount = 25
    /// How many of each are looked at, from the front. Yap keeps 200 dictations, the newest
    /// first: a list that is longer than this is not one it wrote.
    static let maximumScanned = 1_000
    /// How many of those are held for snippets when there are more dictations than fit.
    public static let reservedForSnippets = 8

    /// Dictations, the newest first, from this iPhone and the Mac together.
    public var dictations: [YapDictationFeedItem]
    /// Snippets by name.
    public var snippets: [YapDictationFeedItem]

    public static let empty = YapKeyboardDictationFeed(dictations: [], snippets: [])

    /// Dictations, then snippets.
    public var items: [YapDictationFeedItem] { dictations + snippets }
    public var isEmpty: Bool { dictations.isEmpty && snippets.isEmpty }

    /// The feed of a store. With Privacy Lock on it is empty, and nothing that was said is
    /// read from disk to find that out. It is empty as well when the settings or the
    /// dictations cannot be read, make no sense or are larger than Yap writes them: an older
    /// copy is never shown in their place.
    ///
    /// Reads and decodes files, so not on the main thread.
    public static func load(from store: YapSharedStore, limit: Int = maximumCount) -> YapKeyboardDictationFeed {
        let files = YapDrawerSharedFiles(store: store)
        guard let settings = files.unlockedSettings(), let dictations = try? files.history() else { return .empty }
        return make(
            dictations: dictations,
            snippets: settings.snippets,
            macName: files.macName(),
            isPrivacyLocked: false,
            limit: limit
        )
    }

    /// - Parameters:
    ///   - dictations: the newest first, as Yap keeps them. No more than the first
    ///     `maximumScanned` are looked at, and as many snippets.
    ///   - macName: the name dictations from the Mac are listed under. Yap Sync does not say
    ///     which Mac one is from, so it is that of the Mac Yap syncs with.
    ///   - limit: no more than `maximumCount`, whatever is asked for.
    public static func make(
        dictations: [YapDictationItem],
        snippets: [YapSnippet] = [],
        macName: String? = nil,
        isPrivacyLocked: Bool,
        limit: Int = maximumCount
    ) -> YapKeyboardDictationFeed {
        let limit = min(max(limit, 0), maximumCount)
        guard !isPrivacyLocked, limit > 0 else { return .empty }

        let usable = snippets.prefix(maximumScanned)
            .filter { !$0.isDeleted && !isBlank($0.expansion) }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        let spoken = dictations.prefix(maximumScanned)
            .filter { !isBlank($0.formattedText) || !isBlank($0.rawText) }
            .sorted { $0.createdAt > $1.createdAt }

        let reserved = min(usable.count, reservedForSnippets, limit)
        let shownDictations = spoken.prefix(limit - reserved)
        let shownSnippets = usable.prefix(limit - shownDictations.count)

        let mac = macName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return YapKeyboardDictationFeed(
            dictations: shownDictations.map { item in
                let text = isBlank(item.formattedText) ? item.rawText : item.formattedText
                let isFromMac = item.source == .mac
                return YapDictationFeedItem(
                    id: "dictation-\(item.id.uuidString)",
                    origin: isFromMac ? .pairedMac : .thisPhone,
                    title: isFromMac && !mac.isEmpty ? mac : item.source.displayLabel,
                    preview: YapDrawerPreview.make(text),
                    text: text,
                    createdAt: item.createdAt
                )
            },
            snippets: shownSnippets.map { snippet in
                YapDictationFeedItem(
                    id: "snippet-\(snippet.id.uuidString)",
                    origin: .snippet,
                    title: isBlank(snippet.label) ? snippet.trigger : snippet.label,
                    preview: YapDrawerPreview.make(snippet.expansion),
                    text: snippet.expansion,
                    createdAt: nil
                )
            }
        )
    }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }
}
