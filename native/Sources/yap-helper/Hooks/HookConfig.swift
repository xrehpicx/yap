import Foundation

/// The spec calls a hook definition a "hook entry"; in code it is `EventHook`.
typealias HookEntry = EventHook

// MARK: - Actions a hook may ask Yap to take

/// What an approved hook may ask Yap to do with its stdout response. Covered by the approval
/// seal, so an approved hook can never grant itself a new action.
enum HookActionKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case notify
    case hud
    case speak
    case annotate
    case open

    var id: String { rawValue }

    var label: String {
        switch self {
        case .notify: return "Show notifications"
        case .hud: return "Flash the HUD"
        case .speak: return "Speak aloud"
        case .annotate: return "Annotate open loops"
        case .open: return "Open links"
        }
    }
}

/// Where an event came from, for `HookFilter.sources`.
enum HookEventSource: String, Codable, CaseIterable, Sendable {
    case ambient
    case meeting
    case collab
    case dictation
}

/// A local-time window of whole hours. `from: 23, to: 6` wraps past midnight (23:00–06:59).
struct HookHourRange: Codable, Equatable, Sendable {
    var from: Int
    var to: Int

    init(from: Int, to: Int) {
        self.from = from
        self.to = to
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        from = try c.decode(Int.self, forKey: .from)
        to = try c.decode(Int.self, forKey: .to)
        guard (0...23).contains(from), (0...23).contains(to) else {
            throw DecodingError.dataCorruptedError(
                forKey: .from, in: c, debugDescription: "hours must be local hours 0...23")
        }
    }

    private enum CodingKeys: String, CodingKey { case from, to }

    /// Inclusive on both ends: `{from: 9, to: 17}` covers 09:00 through 17:59.
    func contains(hour: Int) -> Bool {
        guard (0...23).contains(hour) else { return false }
        if from <= to { return hour >= from && hour <= to }
        return hour >= from || hour <= to
    }

    /// `23-6` or `9-17`, as used by `yap hook add --hours`.
    static func parse(_ raw: String) -> HookHourRange? {
        let parts = raw.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]),
              (0...23).contains(a), (0...23).contains(b)
        else { return nil }
        return HookHourRange(from: a, to: b)
    }

    var label: String { String(format: "%02d:00–%02d:59", from, to) }
}

// MARK: - Sealed response protocol (`{"yap": 1, …}` on stdout)

/// What a successful, actionable hook asked for: the last stdout line that is a JSON object with
/// `"yap": 1`. Every field is clipped, stripped of control characters, and URL-allowlisted here,
/// before Yap ever looks at it.
struct HookResponse: Equatable, Sendable {
    static let maxFieldLength = 280
    static let maxNotifyActions = 4
    static let maxURLLength = 2048
    static let hudSecondsRange: ClosedRange<Double> = 1...10
    static let defaultHUDSeconds: Double = 3
    /// Schemes a hook may ask Yap to open. Never `file:`, `javascript:`, or anything that runs code.
    static let allowedURLSchemes: Set<String> = ["https", "obsidian", "things", "raycast", "shortcuts", "x-yap"]

    struct NotifyAction: Equatable, Sendable {
        var label: String
        var copy: String?
        var open: URL?
    }

    struct Notify: Equatable, Sendable {
        var title: String
        var body: String
        var actions: [NotifyAction]
    }

    struct HUD: Equatable, Sendable {
        var title: String
        var detail: String?
        var seconds: Double
    }

    struct Annotate: Equatable, Sendable {
        var contextSummary: String
    }

    var notify: Notify?
    var hud: HUD?
    var speak: String?
    var annotate: Annotate?
    var open: URL?

    var kinds: Set<HookActionKind> {
        var out: Set<HookActionKind> = []
        if notify != nil { out.insert(.notify) }
        if hud != nil { out.insert(.hud) }
        if speak != nil { out.insert(.speak) }
        if annotate != nil { out.insert(.annotate) }
        if open != nil { out.insert(.open) }
        return out
    }

    var isEmpty: Bool { kinds.isEmpty }

    /// Drops every part the hook was not approved for (or the event does not support).
    func restricted(to allowed: Set<HookActionKind>) -> HookResponse {
        var copy = self
        if !allowed.contains(.notify) { copy.notify = nil }
        if !allowed.contains(.hud) { copy.hud = nil }
        if !allowed.contains(.speak) { copy.speak = nil }
        if !allowed.contains(.annotate) { copy.annotate = nil }
        if !allowed.contains(.open) { copy.open = nil }
        return copy
    }

    // MARK: Parsing

    /// The last line of `stdout` that is a `{"yap": 1, …}` object, sanitized. Nil when there is
    /// none or nothing in it survives validation.
    static func parse(stdout: String) -> HookResponse? {
        for line in stdout.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = obj["yap"] as? NSNumber, version.intValue == 1,
                  CFGetTypeID(version) != CFBooleanGetTypeID()
            else { continue }
            let response = parse(object: obj)
            return response.isEmpty ? nil : response
        }
        return nil
    }

    static func parse(object obj: [String: Any]) -> HookResponse {
        var out = HookResponse()
        if let n = obj["notify"] as? [String: Any] {
            let title = clean(n["title"])
            let body = clean(n["body"])
            var actions: [NotifyAction] = []
            for raw in (n["actions"] as? [Any] ?? []) {
                guard actions.count < maxNotifyActions, let a = raw as? [String: Any],
                      let label = clean(a["label"])
                else { continue }
                let copy = clean(a["copy"])
                let open = (a["open"] as? String).flatMap(allowedURL)
                guard copy != nil || open != nil else { continue }
                actions.append(NotifyAction(label: label, copy: copy, open: open))
            }
            if title != nil || body != nil {
                out.notify = Notify(title: title ?? "", body: body ?? "", actions: actions)
            }
        }
        if let h = obj["hud"] as? [String: Any], let title = clean(h["title"]) {
            let requested = (h["seconds"] as? NSNumber)?.doubleValue ?? defaultHUDSeconds
            let seconds = requested.isFinite ? requested : defaultHUDSeconds
            out.hud = HUD(
                title: title, detail: clean(h["detail"]),
                seconds: min(hudSecondsRange.upperBound, max(hudSecondsRange.lowerBound, seconds)))
        }
        out.speak = clean(obj["speak"])
        if let a = obj["annotate"] as? [String: Any], let summary = clean(a["contextSummary"]) {
            out.annotate = Annotate(contextSummary: summary)
        }
        out.open = (obj["open"] as? String).flatMap(allowedURL)
        return out
    }

    /// Trimmed, control-character-free, at most `maxFieldLength` characters; nil when empty.
    static func clean(_ raw: Any?) -> String? {
        guard let raw = raw as? String else { return nil }
        return sanitize(raw)
    }

    static func sanitize(_ raw: String, limit: Int = maxFieldLength) -> String? {
        var scalars = String.UnicodeScalarView()
        for s in raw.unicodeScalars {
            if s == "\n" || s == "\r" || s == "\t" {
                scalars.append(" ")
            } else if s.properties.generalCategory == .control || bidiControls.contains(s.value) {
                continue
            } else {
                scalars.append(s)
            }
        }
        let collapsed = String(scalars)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > limit ? String(collapsed.prefix(limit)) : collapsed
    }

    /// Bidi overrides/isolates that can disguise text (e.g. a fake file extension).
    private static let bidiControls: Set<UInt32> = [
        0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
    ]

    /// A URL Yap may open for a hook: allowlisted scheme, no whitespace or control characters, and
    /// a host for `https`.
    static func allowedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxURLLength,
              !trimmed.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || $0 == " " || bidiControls.contains($0.value)
              }),
              let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              allowedURLSchemes.contains(scheme)
        else { return nil }
        if scheme == "https" {
            guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        }
        return url
    }
}

/// Where an action came from, handed to the app-side action callbacks.
struct HookActionOrigin: Equatable, Sendable {
    var hookId: String
    var hookName: String
    var event: HookEventType
    var eventId: String
}
