import CryptoKit
import Foundation

// MARK: - agent_panels.json (agent-owned content)

/// Declarative, agent-authored panels attached to one meeting (`agent_panels.json`).
struct MeetingAgentSurface: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maxFileBytes = 256 * 1024
    static let maxPanels = 12
    static let maxBlocksPerPanel = 24
    static let maxItemsPerBlock = 100

    var schemaVersion: Int = currentSchemaVersion
    var updatedAt: String
    var panels: [AgentPanel] = []

    init(schemaVersion: Int = currentSchemaVersion, updatedAt: String = HookClock.now(), panels: [AgentPanel] = []) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.panels = panels
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, updatedAt, panels }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        panels = try c.decodeIfPresent([AgentPanel].self, forKey: .panels) ?? []
    }

    /// Panels with at least one block Yap can draw. Empty means: no rail chrome at all.
    var renderablePanels: [AgentPanel] { panels.filter(\.isRenderable) }

    /// Hard limits applied to whatever is on disk before the app draws it.
    func clamped() -> MeetingAgentSurface {
        var copy = self
        copy.panels = Array(panels.prefix(Self.maxPanels)).map { panel in
            var p = panel
            p.blocks = Array(panel.blocks.prefix(Self.maxBlocksPerPanel)).map { $0.clampedItems(Self.maxItemsPerBlock) }
            return p
        }
        return copy
    }

    struct ValidationError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Strict checks for CLI writes: limits, unique slugs, known block types, non-empty titles.
    func validateForWrite() throws {
        func fail(_ m: String) throws -> Never { throw ValidationError(message: m) }
        if panels.count > Self.maxPanels { try fail("too many panels (\(panels.count) > \(Self.maxPanels))") }
        var ids = Set<String>()
        for panel in panels {
            if !AgentPanel.isValidID(panel.id) {
                try fail("panel id \"\(panel.id)\" must be a slug (letters, digits, '-', '_', '.'; max 64)")
            }
            if !ids.insert(panel.id).inserted { try fail("duplicate panel id \"\(panel.id)\"") }
            if panel.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try fail("panel \"\(panel.id)\" needs a title")
            }
            if panel.blocks.count > Self.maxBlocksPerPanel {
                try fail("panel \"\(panel.id)\" has \(panel.blocks.count) blocks (max \(Self.maxBlocksPerPanel))")
            }
            var blockIds = Set<String>()
            for block in panel.blocks {
                if case .unknown(_, let raw) = block {
                    try fail(
                        "panel \"\(panel.id)\": unknown block type \"\(raw)\" (supported: markdown, checklist, list, facts, callout)")
                }
                if !blockIds.insert(block.id).inserted { try fail("panel \"\(panel.id)\": duplicate block id \"\(block.id)\"") }
                if block.itemCount > Self.maxItemsPerBlock {
                    try fail("panel \"\(panel.id)\": block \"\(block.id)\" has \(block.itemCount) items (max \(Self.maxItemsPerBlock))")
                }
            }
        }
        let size = (try? JSONEncoder().encode(self).count) ?? 0
        if size > Self.maxFileBytes { try fail("agent_panels.json would be \(size) bytes (max \(Self.maxFileBytes))") }
    }

    /// The surface with the user's checklist state applied (what `yap meeting panel get` prints).
    func merged(with state: MeetingAgentPanelState) -> MeetingAgentSurface {
        var copy = self
        for p in copy.panels.indices {
            let panelId = copy.panels[p].id
            for b in copy.panels[p].blocks.indices {
                guard case .checklist(var list) = copy.panels[p].blocks[b] else { continue }
                for i in list.items.indices {
                    list.items[i].checked = state.effectiveChecked(
                        panelId: panelId, itemId: list.items[i].id, contentChecked: list.items[i].checked)
                }
                copy.panels[p].blocks[b] = .checklist(list)
            }
        }
        return copy
    }
}

struct AgentPanelSource: Codable, Equatable, Sendable {
    var agent: String
    var updatedAt: String?
}

struct AgentPanel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var source: AgentPanelSource?
    var blocks: [AgentBlock]

    init(id: String, title: String, source: AgentPanelSource? = nil, blocks: [AgentBlock]) {
        self.id = id
        self.title = title
        self.source = source
        self.blocks = blocks
        normalizeBlockIDs()
    }

    private enum CodingKeys: String, CodingKey { case id, title, source, blocks }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id).trimmingCharacters(in: .whitespacesAndNewlines)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        source = try? c.decodeIfPresent(AgentPanelSource.self, forKey: .source)
        blocks = try c.decodeIfPresent([AgentBlock].self, forKey: .blocks) ?? []
        normalizeBlockIDs()
    }

    /// Blocks without an `id` get `<type>-<position>`; duplicates get a numeric suffix.
    private mutating func normalizeBlockIDs() {
        var seen = Set<String>()
        for i in blocks.indices {
            var id = blocks[i].id.isEmpty ? "\(blocks[i].typeName)-\(i + 1)" : blocks[i].id
            var n = 2
            let base = id
            while seen.contains(id) {
                id = "\(base)-\(n)"
                n += 1
            }
            seen.insert(id)
            if id != blocks[i].id { blocks[i].setID(id) }
        }
    }

    var isRenderable: Bool { blocks.contains(where: \.isRenderable) }

    static func isValidID(_ raw: String) -> Bool { EventHook.isValidID(raw) }

    var checklistProgress: (done: Int, total: Int)? {
        var done = 0
        var total = 0
        for case .checklist(let list) in blocks {
            total += list.items.count
            done += list.items.filter(\.checked).count
        }
        return total > 0 ? (done, total) : nil
    }
}

// MARK: Blocks

enum AgentBlock: Codable, Equatable, Identifiable, Sendable {
    case markdown(MarkdownBlock)
    case checklist(ChecklistBlock)
    case list(ListBlock)
    case facts(FactsBlock)
    case callout(CalloutBlock)
    /// A block type from a newer Yap (or a typo). Never rendered; rejected on CLI writes.
    case unknown(id: String, rawType: String)

    var id: String {
        switch self {
        case .markdown(let b): return b.id
        case .checklist(let b): return b.id
        case .list(let b): return b.id
        case .facts(let b): return b.id
        case .callout(let b): return b.id
        case .unknown(let id, _): return id
        }
    }

    var typeName: String {
        switch self {
        case .markdown: return "markdown"
        case .checklist: return "checklist"
        case .list: return "list"
        case .facts: return "facts"
        case .callout: return "callout"
        case .unknown(_, let raw): return raw
        }
    }

    /// Known type with something to show.
    var isRenderable: Bool {
        switch self {
        case .unknown: return false
        case .markdown(let b): return !b.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .checklist(let b): return !b.items.isEmpty
        case .list(let b): return !b.items.isEmpty
        case .facts(let b): return !b.items.isEmpty
        case .callout(let b):
            return !b.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(b.title ?? "").isEmpty
        }
    }

    var itemCount: Int {
        switch self {
        case .checklist(let b): return b.items.count
        case .list(let b): return b.items.count
        case .facts(let b): return b.items.count
        default: return 0
        }
    }

    mutating func setID(_ id: String) {
        switch self {
        case .markdown(var b): b.id = id; self = .markdown(b)
        case .checklist(var b): b.id = id; self = .checklist(b)
        case .list(var b): b.id = id; self = .list(b)
        case .facts(var b): b.id = id; self = .facts(b)
        case .callout(var b): b.id = id; self = .callout(b)
        case .unknown(_, let raw): self = .unknown(id: id, rawType: raw)
        }
    }

    func clampedItems(_ max: Int) -> AgentBlock {
        switch self {
        case .checklist(var b): b.items = Array(b.items.prefix(max)); return .checklist(b)
        case .list(var b): b.items = Array(b.items.prefix(max)); return .list(b)
        case .facts(var b): b.items = Array(b.items.prefix(max)); return .facts(b)
        default: return self
        }
    }

    private enum TypeKey: String, CodingKey { case type, id }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: TypeKey.self)
        let type = (try? c.decode(String.self, forKey: .type))?.lowercased() ?? ""
        switch type {
        case "markdown": self = .markdown(try MarkdownBlock(from: decoder))
        case "checklist": self = .checklist(try ChecklistBlock(from: decoder))
        case "list": self = .list(try ListBlock(from: decoder))
        case "facts": self = .facts(try FactsBlock(from: decoder))
        case "callout": self = .callout(try CalloutBlock(from: decoder))
        default:
            let id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? nil
            self = .unknown(id: id ?? "", rawType: type.isEmpty ? "(missing)" : type)
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .markdown(let b): try b.encode(to: encoder)
        case .checklist(let b): try b.encode(to: encoder)
        case .list(let b): try b.encode(to: encoder)
        case .facts(let b): try b.encode(to: encoder)
        case .callout(let b): try b.encode(to: encoder)
        case .unknown(let id, let raw):
            var c = encoder.container(keyedBy: TypeKey.self)
            try c.encode(raw, forKey: .type)
            try c.encode(id, forKey: .id)
        }
    }
}

/// Paragraphs, `###` headings, single-level `-` / `1.` lists, inline `**bold**`, `*italic*`,
/// `` `code` ``, `[label](url)`, and `[MM:SS]` / `[H:MM:SS]` timestamp chips. No tables, HTML, or images.
struct MarkdownBlock: Codable, Equatable, Sendable {
    var id: String
    var text: String

    init(id: String = "", text: String) {
        self.id = id
        self.text = text
    }

    private enum CodingKeys: String, CodingKey { case type, id, text }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("markdown", forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
    }
}

struct ChecklistItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var text: String
    var checked: Bool = false
    var assignee: String?
    var due: String?
    var timestampSeconds: Double?
    var url: String?

    init(
        id: String? = nil, text: String, checked: Bool = false, assignee: String? = nil, due: String? = nil,
        timestampSeconds: Double? = nil, url: String? = nil
    ) {
        self.id = id ?? AgentItemID.derive(from: text)
        self.text = text
        self.checked = checked
        self.assignee = assignee
        self.due = due
        self.timestampSeconds = timestampSeconds
        self.url = url
    }

    private enum CodingKeys: String, CodingKey { case id, text, checked, assignee, due, timestampSeconds, url }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        let rawId = (try c.decodeIfPresent(String.self, forKey: .id))?.trimmingCharacters(in: .whitespacesAndNewlines)
        id = (rawId?.isEmpty == false ? rawId : nil) ?? AgentItemID.derive(from: text)
        checked = try c.decodeIfPresent(Bool.self, forKey: .checked) ?? false
        assignee = try c.decodeIfPresent(String.self, forKey: .assignee)
        due = try c.decodeIfPresent(String.self, forKey: .due)
        timestampSeconds = try c.decodeIfPresent(Double.self, forKey: .timestampSeconds)
        url = try c.decodeIfPresent(String.self, forKey: .url)
    }
}

struct ChecklistBlock: Codable, Equatable, Sendable {
    var id: String
    var title: String?
    var items: [ChecklistItem]

    init(id: String = "", title: String? = nil, items: [ChecklistItem]) {
        self.id = id
        self.title = title
        self.items = AgentItemID.uniqued(items)
    }

    private enum CodingKeys: String, CodingKey { case type, id, title, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title)
        items = AgentItemID.uniqued(try c.decodeIfPresent([ChecklistItem].self, forKey: .items) ?? [])
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("checklist", forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(items, forKey: .items)
    }
}

struct ListItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var text: String
    var detail: String?
    var timestampSeconds: Double?
    var url: String?

    init(id: String? = nil, text: String, detail: String? = nil, timestampSeconds: Double? = nil, url: String? = nil) {
        self.id = id ?? AgentItemID.derive(from: text)
        self.text = text
        self.detail = detail
        self.timestampSeconds = timestampSeconds
        self.url = url
    }

    private enum CodingKeys: String, CodingKey { case id, text, detail, timestampSeconds, url }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        let rawId = (try c.decodeIfPresent(String.self, forKey: .id))?.trimmingCharacters(in: .whitespacesAndNewlines)
        id = (rawId?.isEmpty == false ? rawId : nil) ?? AgentItemID.derive(from: text)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        timestampSeconds = try c.decodeIfPresent(Double.self, forKey: .timestampSeconds)
        url = try c.decodeIfPresent(String.self, forKey: .url)
    }
}

/// Decisions, open questions, takeaways, chapters and follow-up links.
struct ListBlock: Codable, Equatable, Sendable {
    enum Style: String, Codable, Sendable {
        case bullet, numbered, timestamp
    }

    var id: String
    var title: String?
    var style: Style = .bullet
    var items: [ListItem]

    init(id: String = "", title: String? = nil, style: Style = .bullet, items: [ListItem]) {
        self.id = id
        self.title = title
        self.style = style
        self.items = AgentItemID.uniqued(items)
    }

    private enum CodingKeys: String, CodingKey { case type, id, title, style, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title)
        style = (try? c.decodeIfPresent(String.self, forKey: .style)).flatMap { $0 }.flatMap(Style.init(rawValue:)) ?? .bullet
        items = AgentItemID.uniqued(try c.decodeIfPresent([ListItem].self, forKey: .items) ?? [])
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("list", forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(style, forKey: .style)
        try c.encode(items, forKey: .items)
    }
}

struct FactItem: Codable, Equatable, Sendable {
    var label: String
    var value: String
    var url: String?
}

/// Key-value metadata and concise metrics.
struct FactsBlock: Codable, Equatable, Sendable {
    var id: String
    var title: String?
    var items: [FactItem]

    init(id: String = "", title: String? = nil, items: [FactItem]) {
        self.id = id
        self.title = title
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case type, id, title, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title)
        items = try c.decodeIfPresent([FactItem].self, forKey: .items) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("facts", forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(items, forKey: .items)
    }
}

struct CalloutBlock: Codable, Equatable, Sendable {
    enum Tone: String, Codable, Sendable {
        case neutral, accent
    }

    var id: String
    var tone: Tone = .neutral
    var title: String?
    var text: String

    init(id: String = "", tone: Tone = .neutral, title: String? = nil, text: String) {
        self.id = id
        self.tone = tone
        self.title = title
        self.text = text
    }

    private enum CodingKeys: String, CodingKey { case type, id, tone, title, text }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        tone = (try? c.decodeIfPresent(String.self, forKey: .tone)).flatMap { $0 }.flatMap(Tone.init(rawValue:)) ?? .neutral
        title = try c.decodeIfPresent(String.self, forKey: .title)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("callout", forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encode(tone, forKey: .tone)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(text, forKey: .text)
    }
}

/// Deterministic item IDs so agents that omit `id` (or rewrite the whole file) keep user check-offs.
enum AgentItemID {
    static func normalize(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    static func derive(from text: String) -> String {
        let digest = SHA256.hash(data: Data(normalize(text).utf8))
        return "item-" + digest.map { String(format: "%02x", $0) }.joined().prefix(12)
    }

    /// Duplicate ids inside one block get `-2`, `-3`… so SwiftUI identity and state keys stay unique.
    static func uniqued<T: AgentPanelItem>(_ items: [T]) -> [T] {
        var seen = Set<String>()
        return items.map { item in
            guard seen.contains(item.id) else {
                seen.insert(item.id)
                return item
            }
            var n = 2
            while seen.contains("\(item.id)-\(n)") { n += 1 }
            var copy = item
            copy.id = "\(item.id)-\(n)"
            seen.insert(copy.id)
            return copy
        }
    }
}

/// Checklist and list items: identified by a stable, possibly derived, string id.
protocol AgentPanelItem: Identifiable, Sendable where ID == String {
    var id: String { get set }
}

extension ChecklistItem: AgentPanelItem {}
extension ListItem: AgentPanelItem {}

// MARK: - agent_panel_state.json (app/user-owned)

struct MeetingAgentPanelState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    struct CheckOverride: Codable, Equatable, Sendable {
        /// User's chosen checked state.
        var checked: Bool
        /// The agent's `item.checked` value at the moment the user toggled.
        var base: Bool
    }

    var schemaVersion: Int = currentSchemaVersion
    /// Keyed by `"\(panelId)/\(itemId)"`.
    var checks: [String: CheckOverride] = [:]
    /// Panel IDs the user collapsed in the rail.
    var collapsedPanelIds: [String] = []

    init(checks: [String: CheckOverride] = [:], collapsedPanelIds: [String] = []) {
        self.checks = checks
        self.collapsedPanelIds = collapsedPanelIds
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, checks, collapsedPanelIds }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)).flatMap { $0 } ?? Self.currentSchemaVersion
        checks = (try? c.decodeIfPresent([String: CheckOverride].self, forKey: .checks)).flatMap { $0 } ?? [:]
        collapsedPanelIds = (try? c.decodeIfPresent([String].self, forKey: .collapsedPanelIds)).flatMap { $0 } ?? []
    }

    static func itemKey(panelId: String, itemId: String) -> String { "\(panelId)/\(itemId)" }

    /// Resolves an item's checked state without timestamps:
    /// - content still equals `override.base` → the agent has not changed its mind → the user wins;
    /// - content differs from `override.base` → the agent deliberately changed it → the agent wins.
    func effectiveChecked(panelId: String, itemId: String, contentChecked: Bool) -> Bool {
        guard let ov = checks[Self.itemKey(panelId: panelId, itemId: itemId)] else { return contentChecked }
        return contentChecked == ov.base ? ov.checked : contentChecked
    }

    /// Records a user toggle against the agent's current value.
    mutating func setChecked(_ checked: Bool, panelId: String, itemId: String, contentChecked: Bool) {
        let key = Self.itemKey(panelId: panelId, itemId: itemId)
        if checked == contentChecked {
            checks.removeValue(forKey: key)
        } else {
            checks[key] = CheckOverride(checked: checked, base: contentChecked)
        }
    }

    /// Drops overrides whose item is gone or whose `base` no longer matches the agent's value
    /// (the agent won), plus collapsed ids of panels that no longer exist.
    mutating func prune(against surface: MeetingAgentSurface) {
        var contentChecked: [String: Bool] = [:]
        for panel in surface.panels {
            for case .checklist(let list) in panel.blocks {
                for item in list.items {
                    contentChecked[Self.itemKey(panelId: panel.id, itemId: item.id)] = item.checked
                }
            }
        }
        checks = checks.filter { key, ov in
            guard let content = contentChecked[key] else { return false }
            return content == ov.base && ov.checked != content
        }
        let panelIds = Set(surface.panels.map(\.id))
        collapsedPanelIds = collapsedPanelIds.filter { panelIds.contains($0) }
    }

    func pruned(against surface: MeetingAgentSurface) -> MeetingAgentPanelState {
        var copy = self
        copy.prune(against: surface)
        return copy
    }
}

// MARK: - URLs & timestamps

/// The single gate for anything clickable in agent panels.
enum AgentURLPolicy {
    static let defaultSchemes: Set<String> = ["https", "http", "mailto"]
    /// Never allowed, even if configured.
    static let blockedSchemes: Set<String> = ["javascript", "file", "data", "vbscript", "shortcuts", "x-apple-systempreferences"]

    static func allowedSchemes(custom: [String]) -> Set<String> {
        defaultSchemes.union(custom.map { $0.lowercased() }).subtracting(blockedSchemes)
    }

    /// A URL that may be opened, or nil (render as inert text).
    static func safeURL(_ raw: String?, customSchemes: [String] = []) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw), let scheme = url.scheme?.lowercased()
        else { return nil }
        guard allowedSchemes(custom: customSchemes).contains(scheme) else { return nil }
        if scheme == "http" || scheme == "https" { guard url.host?.isEmpty == false else { return nil } }
        return url
    }

    static func isAllowed(_ url: URL, customSchemes: [String] = []) -> Bool {
        safeURL(url.absoluteString, customSchemes: customSchemes) != nil
    }

    static func helpText(for url: URL) -> String { url.host ?? url.absoluteString }
}

enum AgentTimestamp {
    /// Matches `[MM:SS]` or `[H:MM:SS]`.
    static let pattern = #"\[(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\]"#
    private static let regex = try! NSRegularExpression(pattern: pattern)

    static func parse(_ token: String) -> Double? {
        let ns = token as NSString
        guard let m = regex.firstMatch(in: token, range: NSRange(location: 0, length: ns.length)),
              m.range.location == 0, m.range.length == ns.length
        else { return nil }
        return seconds(from: m, in: ns)
    }

    private static func seconds(from m: NSTextCheckingResult, in ns: NSString) -> Double? {
        func num(_ i: Int) -> Int? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : Int(ns.substring(with: r))
        }
        guard let mm = num(2), let ss = num(3), ss < 60 else { return nil }
        let hh = num(1) ?? 0
        if num(1) != nil && mm >= 60 { return nil }
        return Double(hh * 3600 + mm * 60 + ss)
    }

    /// Every `[MM:SS]` in `text` with its range and value.
    static func matches(in text: String) -> [(range: Range<String.Index>, seconds: Double)] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let secs = seconds(from: m, in: ns), let r = Range(m.range, in: text) else { return nil }
            return (r, secs)
        }
    }
}

// MARK: - Markdown export

enum MeetingAgentPanelMarkdown {
    /// Renders renderable panels as `## Title` sections (checklists merged with the user's state).
    static func render(_ surface: MeetingAgentSurface?, state: MeetingAgentPanelState) -> String {
        guard let surface else { return "" }
        let merged = surface.merged(with: state)
        return merged.renderablePanels.map { panel in
            var parts = ["## \(panel.title)"]
            for block in panel.blocks where block.isRenderable {
                parts.append(render(block))
            }
            return parts.joined(separator: "\n\n")
        }.joined(separator: "\n\n")
    }

    private static func clock(_ s: Double?) -> String? { s.map { "[\(MeetingFormatting.clock($0))]" } }

    static func render(_ block: AgentBlock) -> String {
        switch block {
        case .markdown(let b):
            return b.text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .checklist(let b):
            var lines: [String] = []
            if let t = b.title, !t.isEmpty { lines.append("### \(t)") }
            for item in b.items {
                var meta: [String] = []
                if let a = item.assignee, !a.isEmpty { meta.append("@\(a)") }
                if let d = item.due, !d.isEmpty { meta.append("due \(d)") }
                if let c = clock(item.timestampSeconds) { meta.append(c) }
                let suffix = meta.isEmpty ? "" : " (\(meta.joined(separator: " · ")))"
                lines.append("- [\(item.checked ? "x" : " ")] \(item.text)\(suffix)")
            }
            return lines.joined(separator: "\n")
        case .list(let b):
            var lines: [String] = []
            if let t = b.title, !t.isEmpty { lines.append("### \(t)") }
            for (i, item) in b.items.enumerated() {
                let detail = (item.detail ?? "").isEmpty ? "" : " — \(item.detail!)"
                let ts = clock(item.timestampSeconds).map { "\($0) " } ?? ""
                switch b.style {
                case .numbered: lines.append("\(i + 1). \(ts)\(item.text)\(detail)")
                case .bullet, .timestamp: lines.append("- \(ts)\(item.text)\(detail)")
                }
            }
            return lines.joined(separator: "\n")
        case .facts(let b):
            var lines: [String] = []
            if let t = b.title, !t.isEmpty { lines.append("### \(t)") }
            for item in b.items { lines.append("- **\(item.label):** \(item.value)") }
            return lines.joined(separator: "\n")
        case .callout(let b):
            let head = (b.title ?? "").isEmpty ? "" : "**\(b.title!)** "
            return b.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                .map { i, line in "> " + (i == 0 ? head : "") + line }.joined(separator: "\n")
        case .unknown:
            return ""
        }
    }
}

enum MeetingExport {
    /// `# Title`, then `## Notes`, then each agent panel as `## <title>`, then `## Transcript`.
    static func combinedMarkdown(
        for doc: MeetingTranscriptDocument, notes: String, agentSurface: MeetingAgentSurface? = nil,
        panelState: MeetingAgentPanelState = MeetingAgentPanelState()
    ) -> String {
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let panels = MeetingAgentPanelMarkdown.render(agentSurface, state: panelState)
        guard !trimmedNotes.isEmpty || !panels.isEmpty else { return doc.renderMarkdown() }
        var out = "# \(doc.title)\n\n"
        if !trimmedNotes.isEmpty { out += "## Notes\n\n\(trimmedNotes)\n\n" }
        if !panels.isEmpty { out += panels + "\n\n" }
        out += "## Transcript\n\n"
        out += doc.segments.map {
            "**[\(MeetingFormatting.clock($0.start))] \(doc.resolvedLabel(for: $0.speakerId))**: \($0.text)"
        }.joined(separator: "\n\n")
        return out + "\n"
    }
}
