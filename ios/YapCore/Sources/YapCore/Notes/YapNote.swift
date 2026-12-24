import Foundation

/// One of the user's notes, on this iPhone. It is in the App Group and nowhere else: not in a
/// widget, not in Spotlight, and not in what a paired Mac is sent.
public struct YapNote: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var text: String
    public var marks: [YapNoteMark]
    /// Which paper it is on (`YapNotePaper`): the theme's own come first, then the ones that
    /// are the same in every theme.
    public var paper: Int
    /// Its first line is the title, even while there is nothing on it.
    public var isTitled: Bool
    public var isPinned: Bool
    /// A Scratchpad draft, and how far along it is. `nil` for a note that is kept.
    public var draft: YapNoteDraft?
    // In whole milliseconds, which come back from a file exactly as they went in.
    public var createdAtMillis: Int64
    public var updatedAtMillis: Int64

    public init(
        id: UUID = UUID(), text: String = "", marks: [YapNoteMark] = [], paper: Int = 0, isTitled: Bool = false,
        isPinned: Bool = false, createdAtMillis: Int64 = YapNote.now(), updatedAtMillis: Int64? = nil,
        draft: YapNoteDraft? = nil
    ) {
        self.draft = draft
        self.id = id
        self.text = text
        self.marks = marks
        self.paper = paper
        self.isTitled = isTitled
        self.isPinned = isPinned
        self.createdAtMillis = createdAtMillis
        self.updatedAtMillis = updatedAtMillis ?? createdAtMillis
    }

    public static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    public var isBlank: Bool { text.utf16.allSatisfy(YapNoteText.isSpace) }

    /// What to call it. Empty when there is nothing on it.
    public var title: String { YapNoteText.title(text) }

    /// With a first line for the title: the one it has, if that was styled as one, or else a
    /// new one above what is there.
    public func withTitle() -> YapNote {
        let hasBreak = text.utf16.contains(YapNoteText.lineBreak)
        var note = self
        note.isTitled = true
        if isTitled || marks.contains(where: { $0.style == .title && $0.start == 0 }) {
            if !hasBreak { note.text += "\n" }
        } else {
            note.text = "\n" + text
            note.marks = marks.map { YapNoteMark($0.style, $0.start + 1, $0.end + 1) }
        }
        return note
    }

    /// To look at rather than write in: no empty line where a title would go, nor any at the end.
    public func forShow() -> YapNote {
        let units = text.noteUnits
        let from = units.prefix { $0 == YapNoteText.lineBreak }.count
        let end = max(from, (units.lastIndex { !YapNoteText.isSpace($0) } ?? -1) + 1)
        var note = self
        note.text = YapNoteText.string(units[from..<end])
        note.marks = marks
            .map { YapNoteMark($0.style, max($0.start - from, 0), min($0.end, end) - from) }
            .filter { $0.end > $0.start }
        return note
    }

    // MARK: - Reading

    private enum CodingKeys: String, CodingKey {
        case id, text, marks, paper, createdAtMillis, updatedAtMillis, draft
        case isTitled = "titled", isPinned = "pinned"
    }

    /// Only the id has to be there: a note written before something was added to it is read
    /// with that at its default.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let created = try values.decodeIfPresent(Int64.self, forKey: .createdAtMillis) ?? 0
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            text: try values.decodeIfPresent(String.self, forKey: .text) ?? "",
            marks: try values.decodeIfPresent([YapNoteMark].self, forKey: .marks) ?? [],
            paper: try values.decodeIfPresent(Int.self, forKey: .paper) ?? 0,
            isTitled: try values.decodeIfPresent(Bool.self, forKey: .isTitled) ?? false,
            isPinned: try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false,
            createdAtMillis: created,
            updatedAtMillis: try values.decodeIfPresent(Int64.self, forKey: .updatedAtMillis) ?? created,
            // One that makes no sense costs the draft its state, and not the user their notes.
            draft: (try? values.decodeIfPresent(YapNoteDraft.self, forKey: .draft)) ?? nil
        )
    }
}
