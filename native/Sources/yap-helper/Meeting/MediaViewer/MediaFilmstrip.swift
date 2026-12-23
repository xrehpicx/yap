import Foundation

// MARK: - What the media viewer shows, and in what order

/// A photo or a clip the viewer can open: a picture from a paired iPhone, or an image or movie
/// attached on this Mac. Every other kind of file stays with Quick Look.
struct MediaViewerItem: Identifiable, Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case photo(AmbientSyncedPhoto)
        case attachment(AmbientLocalAttachment)
    }

    let content: Content

    init(_ photo: AmbientSyncedPhoto) { content = .photo(photo) }

    /// Nil for a PDF, a sound or any other file.
    init?(_ attachment: AmbientLocalAttachment) {
        guard attachment.media == .image || attachment.media == .movie else { return nil }
        content = .attachment(attachment)
    }

    init?(_ visual: DeckVisual) {
        switch visual {
        case .photo(let photo): self.init(photo)
        case .attachment(let attachment): self.init(attachment)
        }
    }

    var visual: DeckVisual {
        switch content {
        case .photo(let photo): return .photo(photo)
        case .attachment(let attachment): return .attachment(attachment)
        }
    }

    /// The same identifier the timeline's cards use (`DeckVisual.id`).
    var id: String { visual.id }
    var capturedAt: Date { visual.capturedAt }

    var isClip: Bool {
        if case .attachment(let attachment) = content { return attachment.media == .movie }
        return false
    }

    var kindLabel: String {
        switch content {
        case .photo(let photo): return photo.kindLabel
        case .attachment(let attachment): return attachment.kindLabel
        }
    }

    var symbol: String {
        switch content {
        case .photo(let photo): return photo.kindSymbol
        case .attachment(let attachment): return attachment.symbol
        }
    }

    /// The file the picture or clip is read from.
    var fileURL: URL {
        switch content {
        case .photo(let photo): return photo.imageURL
        case .attachment(let attachment): return attachment.fileURL
        }
    }

    var bytes: Int {
        switch content {
        case .photo(let photo): return photo.bytes
        case .attachment(let attachment): return attachment.bytes
        }
    }

    /// What the user wrote about it. Never anything that was said.
    var caption: String {
        guard case .photo(let photo) = content else { return "" }
        return (photo.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What was read in the picture and is kept with it.
    var storedText: String {
        guard case .photo(let photo) = content else { return "" }
        return (photo.ocrText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The look it came with, and the item without one: changing how a photo is drawn does not make
    /// it another photo.
    var look: YapLookRecipe? {
        guard case .photo(let photo) = content else { return nil }
        return photo.look
    }

    func with(look: YapLookRecipe?) -> MediaViewerItem {
        guard case .photo(var photo) = content else { return self }
        photo.look = look
        return MediaViewerItem(photo)
    }

    var ambientSessionId: String? {
        switch content {
        case .photo(let photo): return photo.sessionId
        case .attachment(let attachment): return attachment.sessionId
        }
    }

    var meetingId: String? {
        switch content {
        case .photo(let photo): return photo.meetingId
        case .attachment(let attachment): return attachment.meetingId
        }
    }

    /// Seconds on its meeting's clock, when it was kept with them.
    var meetingSeconds: Double? {
        guard case .attachment(let attachment) = content else { return nil }
        return attachment.timestampSeconds
    }
}

/// The strip along the bottom of the viewer: one day's photos and clips in the order they were
/// taken, and which of them is open.
struct MediaFilmstrip: Equatable {
    private(set) var items: [MediaViewerItem] = []
    private(set) var selectedID: String?

    /// `all` in capture order. Two taken in the same instant keep one fixed order.
    static func ordered(_ all: [MediaViewerItem]) -> [MediaViewerItem] {
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
            .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
    }

    /// The day `item` was taken, out of `all`. `item` itself is always in it.
    static func day(
        of item: MediaViewerItem, in all: [MediaViewerItem], calendar: Calendar = .current
    ) -> [MediaViewerItem] {
        ordered([item] + all.filter { calendar.isDate($0.capturedAt, inSameDayAs: item.capturedAt) })
    }

    init(opening item: MediaViewerItem, among all: [MediaViewerItem], calendar: Calendar = .current) {
        items = Self.day(of: item, in: all, calendar: calendar)
        selectedID = item.id
    }

    init() {}

    var index: Int? { items.firstIndex { $0.id == selectedID } }
    var current: MediaViewerItem? { index.map { items[$0] } }
    var canStepBack: Bool { index.map { $0 > 0 } ?? false }
    var canStepForward: Bool { index.map { $0 < items.count - 1 } ?? false }

    /// Moves along the day. False at either end: the strip never wraps round.
    @discardableResult
    mutating func step(by delta: Int) -> Bool {
        guard let index, items.indices.contains(index + delta), delta != 0 else { return false }
        selectedID = items[index + delta].id
        return true
    }

    @discardableResult
    mutating func select(_ id: String) -> Bool {
        guard id != selectedID, items.contains(where: { $0.id == id }) else { return false }
        selectedID = id
        return true
    }

    /// Draws `id` in another look from now on.
    mutating func setLook(_ look: YapLookRecipe?, of id: String) {
        items = items.map { $0.id == id ? $0.with(look: look) : $0 }
    }

    enum Outcome: Equatable {
        /// The open one is still there and is as it was.
        case unchanged
        /// The open one is another now, or has changed on disk.
        case reload
        /// The open one may not be shown any more: it was locked away, forgotten or taken back.
        case gone
    }

    /// Takes in what may be shown now. `successor` is what the open one was replaced by, when the
    /// viewer replaced it itself (a redacted attachment is kept under a new identifier).
    mutating func reconcile(
        with all: [MediaViewerItem], successor: String? = nil, calendar: Calendar = .current
    ) -> Outcome {
        guard let current else { return .gone }
        let next = all.first { $0.id == successor } ?? all.first { $0.id == current.id }
        guard let next else {
            // Its replacement is on its way: nothing else is opened in the meantime.
            if successor != nil { return .unchanged }
            items.removeAll { $0.id == current.id }
            return .gone
        }
        items = Self.day(of: next, in: all, calendar: calendar)
        selectedID = next.id
        return next.with(look: nil) == current.with(look: nil) ? .unchanged : .reload
    }
}

// MARK: - Keys

/// What a key does in the viewer.
enum MediaViewerCommand: Equatable {
    case close
    case playPause
    case previous
    case next
    case copy
    /// The picture as it was taken, whatever look it is shown in.
    case copyOriginal
    /// Puts the selected words where the user was typing, or copies them when that is not possible.
    case insert
    case zoomIn
    case zoomOut
    case actualFit
    case undoRedaction
    case deleteRedaction
    case leaveRedaction

    struct Modifiers: OptionSet {
        let rawValue: Int
        static let command = Modifiers(rawValue: 1)
        static let shift = Modifiers(rawValue: 2)
        static let option = Modifiers(rawValue: 4)
        static let control = Modifiers(rawValue: 8)
    }

    /// `characters` are the key's own, without modifiers. Nil for a key the viewer leaves alone.
    /// Space closes a photo, as it opened it, and plays or pauses a clip: Escape and ⌘W close both.
    static func command(
        keyCode: UInt16, characters: String, modifiers: Modifiers, redacting: Bool, isClip: Bool = false
    ) -> MediaViewerCommand? {
        if modifiers == [.command, .option], characters.lowercased() == "c" { return .copyOriginal }
        if modifiers.contains(.option) || modifiers.contains(.control) { return nil }
        if modifiers.contains(.command) {
            switch characters.lowercased() {
            case "c": return modifiers.contains(.shift) ? nil : .copy
            case "w": return modifiers.contains(.shift) ? nil : .close
            case "+", "=": return .zoomIn
            case "-", "_": return .zoomOut
            case "0": return .actualFit
            case "z": return redacting && !modifiers.contains(.shift) ? .undoRedaction : nil
            default: return nil
            }
        }
        switch keyCode {
        case 49: return redacting ? nil : (isClip ? .playPause : .close)  // Space
        case 53: return redacting ? .leaveRedaction : .close  // Escape
        case 123: return redacting ? nil : .previous
        case 124: return redacting ? nil : .next
        case 36, 76: return redacting ? nil : .insert  // Return, Enter
        case 51, 117: return redacting ? .deleteRedaction : nil  // Delete, Forward Delete
        default: return nil
        }
    }
}
