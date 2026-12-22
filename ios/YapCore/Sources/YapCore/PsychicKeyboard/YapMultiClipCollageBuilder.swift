import Foundation

// Quote Collage: tap several clips and Heard lines in the order they should appear, and
// paste them as one. Secrets never get in, and nothing comes out into a password field.

/// One thing that can go into a collage.
public struct YapCollageItem: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Origin: String, Equatable, Sendable {
        case clipboard, heard
    }

    public var id: UUID
    public var text: String
    public var origin: Origin
    /// Who said it, for a Heard line.
    public var speaker: String?
    /// Where it was copied from, for a clip.
    public var source: String?
    /// The app that copied it marked it as secret (`org.nspasteboard.ConcealedType`).
    public var isConcealed: Bool

    public init(
        id: UUID = UUID(),
        text: String,
        origin: Origin,
        speaker: String? = nil,
        source: String? = nil,
        isConcealed: Bool = false
    ) {
        self.id = id
        self.text = text
        self.origin = origin
        self.speaker = speaker
        self.source = source
        self.isConcealed = isConcealed
    }

    /// The longest text a collage takes, in UTF-8 bytes. Nothing longer is read at all, so
    /// a huge clip costs neither time nor memory.
    public static let maximumBytes = 16 * 1_024

    public var isTooLong: Bool { Self.exceeds(Self.maximumBytes, text) }

    /// Takes the same time for any length. A Swift string knows its bytes; one that came from
    /// the pasteboard knows its UTF-16 length, and has at least that many bytes.
    static func exceeds(_ limit: Int, _ text: String) -> Bool {
        if !text.isContiguousUTF8, text.utf16.count > limit { return true }
        return text.utf8.count > limit
    }

    /// Marked as secret, or plainly one: iOS does not always pass the mark on. A clip that is
    /// too long to check counts as one.
    public var isSecret: Bool {
        isConcealed || Self.looksSecret(text)
    }

    /// Never the text: this may end up in a log.
    public var description: String { "YapCollageItem(\(origin.rawValue), \(text.utf8.count) bytes)" }
    public var debugDescription: String { description }

    static func looksSecret(_ text: String) -> Bool {
        // Before anything reads the text.
        exceeds(maximumBytes, text) || YapClipSecretScanner.findsSecret(in: text)
    }
}

public enum YapCollageStyle: String, CaseIterable, Equatable, Sendable {
    case paragraphs, bullets, numbered, inlineSpace
}

/// Which items are picked, and in what order.
public struct YapMultiClipCollageBuilder: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumItems = 8
    /// All picked items together, in UTF-8 bytes. It bounds the paste and the checks before it.
    public static let maximumTotalBytes = 48 * 1_024

    public enum Block: String, Equatable, Sendable {
        case secureField, privacyLock, secretItem, emptyItem, full
        /// Longer than `YapCollageItem.maximumBytes`, or too much with what is already picked.
        case tooLong
        /// Picking has not been started.
        case notSelecting
    }

    public enum ToggleResult: Equatable, Sendable {
        /// Picked; the number for its badge, from 1.
        case selected(Int)
        case deselected
        case blocked(Block)
    }

    public private(set) var isSelecting = false
    /// In the order they were tapped.
    public private(set) var items: [YapCollageItem] = []

    public init() {}

    public var count: Int { items.count }
    public var isFull: Bool { items.count >= Self.maximumItems }

    /// Never the clips: this may end up in a log.
    public var description: String { "YapMultiClipCollageBuilder(\(items.count) items)" }
    public var debugDescription: String { description }

    /// Starts picking. Returns why not, if it cannot.
    @discardableResult
    public mutating func begin(context: YapPsychicFieldContext) -> Block? {
        cancel()
        if let block = Self.block(for: context) { return block }
        isSelecting = true
        return nil
    }

    public mutating func cancel() {
        isSelecting = false
        items.removeAll()
    }

    /// Picks an item, or puts it back. The ones after it move up.
    public mutating func toggle(_ item: YapCollageItem, context: YapPsychicFieldContext) -> ToggleResult {
        if let block = Self.block(for: context) {
            cancel()
            return .blocked(block)
        }
        guard isSelecting else { return .blocked(.notSelecting) }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items.remove(at: index)
            return .deselected
        }
        // Everything that takes no time comes first. What cannot be picked anyway is never read.
        guard !item.isConcealed else { return .blocked(.secretItem) }
        guard !isFull else { return .blocked(.full) }
        guard Self.fitting(items + [item]).count > items.count else { return .blocked(.tooLong) }
        guard !item.isSecret else { return .blocked(.secretItem) }
        guard !Self.lines(of: item).isEmpty else { return .blocked(.emptyItem) }
        items.append(item)
        return .selected(items.count)
    }

    /// The number on an item's badge, from 1. `nil` when it is not picked.
    public func selectionIndex(of id: UUID) -> Int? {
        items.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    /// Drops picked items that are no longer in the list: deleted, or expired.
    public mutating func retain(_ availableIDs: Set<UUID>) {
        items.removeAll { !availableIDs.contains($0.id) }
    }

    /// The cursor went to another field, or Privacy Lock changed.
    public mutating func contextDidChange(_ context: YapPsychicFieldContext) {
        if Self.block(for: context) != nil { cancel() }
    }

    /// The text to paste, or `nil` when there is nothing or it may not go in this field.
    /// Checked again here: the field can change between the last tap and the paste.
    public func pasteText(style: YapCollageStyle, context: YapPsychicFieldContext) -> String? {
        guard isSelecting, Self.block(for: context) == nil else { return nil }
        let text = Self.join(items, style: style)
        return text.isEmpty ? nil : text
    }

    private static func block(for context: YapPsychicFieldContext) -> Block? {
        if context.isSecureTextEntry { return .secureField }
        return context.allowsCollage ? nil : .privacyLock
    }

    // MARK: Joining

    /// The items from the first on that stay within the limits together.
    private static func fitting(_ items: [YapCollageItem]) -> ArraySlice<YapCollageItem> {
        var total = 0
        return items.prefix(maximumItems).prefix { item in
            guard !item.isTooLong else { return false }
            total += item.text.utf8.count
            return total <= maximumTotalBytes
        }
    }

    /// Secret and oversized items are left out here as well, whoever calls this.
    static func join(_ items: [YapCollageItem], style: YapCollageStyle) -> String {
        let blocks = fitting(items.filter { !$0.isConcealed && !$0.isTooLong }).filter { !$0.isSecret }.map(lines(of:)).filter { !$0.isEmpty }
        switch style {
        case .paragraphs:
            return blocks.map { $0.joined(separator: "\n") }.joined(separator: "\n\n")
        case .bullets:
            return blocks.map { list($0, marker: "• ") }.joined(separator: "\n")
        case .numbered:
            return blocks.enumerated().map { list($1, marker: "\($0 + 1). ") }.joined(separator: "\n")
        case .inlineSpace:
            return blocks.flatMap { $0 }
                .flatMap { $0.split(whereSeparator: \.isWhitespace) }
                .joined(separator: " ")
        }
    }

    private static let listMarker = YapPsychicPattern(#"^\s*(?:[•◦▪*\-–]|\d{1,2}[.)])\s+"#)

    private static func list(_ lines: [String], marker: String) -> String {
        var lines = lines.filter { !$0.isEmpty }
        // A clip that is itself one list entry keeps its words, not its old marker.
        if lines.count == 1, let old = listMarker.first(in: lines[0]) {
            lines[0].removeSubrange(old.range)
        }
        lines[0] = String(lines[0].drop(while: \.isWhitespace))
        let indent = String(repeating: " ", count: marker.count)
        return marker + lines.joined(separator: "\n" + indent)
    }

    /// The item's lines with its attribution in front, no space at the end of any of them
    /// and no blank ones at either end. Indentation is kept: it may be code.
    private static func lines(of item: YapCollageItem) -> [String] {
        var lines = item.text
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { line -> String in
                var line = line
                while line.last?.isWhitespace == true { line.removeLast() }
                return String(line)
            }
        while lines.last?.isEmpty == true { lines.removeLast() }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        guard !lines.isEmpty, let name = attribution(of: item) else { return lines }
        let first = lines[0].drop(while: \.isWhitespace)
        if first.lowercased().hasPrefix(name.lowercased() + ":") { return lines }
        lines[0] = "\(name): \(first)"
        return lines
    }

    private static func attribution(of item: YapCollageItem) -> String? {
        for (label, isSpeaker) in [(item.speaker, true), (item.source, false)] {
            // A name, not a second way in for a long text.
            let name = String((label ?? "").unicodeScalars.prefix(80))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            guard !name.isEmpty else { continue }
            // Yap calls the owner "You". Whoever reads the paste would take that as them.
            return isSpeaker && name.lowercased() == "you" ? "Me" : name
        }
        return nil
    }
}
