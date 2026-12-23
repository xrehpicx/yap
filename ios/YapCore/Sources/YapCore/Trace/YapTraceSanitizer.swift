import Foundation

/// What an event may say, whoever made it. Runs before anything is written and again on
/// everything that is read, so running it twice changes nothing.
public enum YapTraceSanitizer {
    public static let maxDevice = 64
    static let maxAppID = 128
    static let maxApp = 64
    static let maxTitle = 120
    static let maxHost = 80
    static let maxTopic = 80
    static let maxLabel = 48
    static let maxSymbol = 48
    static let maxDevices = 16
    /// The longest anything is kept, whatever the device it comes from says.
    public static let maxRetention: Double = 30 * 86_400
    /// The year 2100. Later than that is not a time in seconds.
    private static let latest: Double = 4_102_444_800
    public static let defaultSymbol = "mappin.and.ellipse"

    /// Bundle identifiers of browsers, or how they begin. None of them ever has a title kept: it
    /// is the title of a page.
    static let browsers = [
        "com.apple.safari", "com.google.chrome", "org.chromium.", "org.mozilla.", "com.microsoft.edgemac",
        "com.brave.browser", "company.thebrowser.", "com.vivaldi.", "com.operasoftware.", "com.kagi.kagimacos",
        "com.duckduckgo.macos.browser", "org.torproject.", "app.zen-browser.", "net.waterfox.", "io.gitlab.librewolf",
        "ai.perplexity.comet", "com.openai.atlas", "com.sigmaos.", "net.imput.helium", "com.ardia.", "app.ardia.",
        "com.maxthon.", "ru.yandex.desktop.yandex-browser", "com.naver.whale", "org.qutebrowser.",
    ]

    public static func isBrowser(_ appId: String) -> Bool {
        let id = appId.lowercased()
        return browsers.contains { id.hasPrefix($0) }
    }

    // MARK: - Whole events

    /// The event as it may be kept, or nil when it is not one.
    public static func event(_ raw: YapTraceEvent) -> YapTraceEvent? {
        guard raw.v == YapTraceEvent.version, let id = uuid(raw.id), isTime(raw.start), isTime(raw.rev), isTime(raw.expires),
              let deviceId = line(raw.deviceId, limit: maxDevice)
        else { return nil }
        var out = raw
        out.id = id
        out.deviceId = deviceId
        out.deviceName = deviceName(raw.deviceName)
        out.start = raw.start.rounded(.down)
        if let end = raw.end {
            guard isTime(end), end.rounded(.down) >= out.start else { return nil }
            out.end = end.rounded(.down)
        }
        out.rev = (raw.rev * 1_000).rounded() / 1_000
        out.expires = min(raw.expires.rounded(.down), out.start + maxRetention)
        guard out.expires > out.start else { return nil }

        out.work = nil
        out.place = nil
        out.device = nil
        switch raw.kind {
        case .work:
            // One day at most, and an hour more when the clocks go back.
            guard raw.deviceClass.isMac, (out.end ?? out.start) - out.start <= 25 * 3_600,
                  let work = raw.work.flatMap(work) else { return nil }
            out.work = work
        case .place:
            guard let place = raw.place.flatMap(place) else { return nil }
            out.place = place
        case .device:
            guard !raw.deviceClass.isMac, let device = raw.device else { return nil }
            out.device = YapTraceEvent.DeviceEvent(
                type: device.type, ref: device.ref.flatMap(reference), count: device.count.map(count),
                words: device.words.map(count))
        }
        return out
    }

    private static func work(_ raw: YapTraceEvent.Work) -> YapTraceEvent.Work? {
        guard let appId = line(raw.appId, limit: maxAppID), let app = line(raw.app, limit: maxApp) else { return nil }
        // Only a browser has a host, so what has one is a browser, known by name or not.
        let host = raw.host.flatMap(host)
        return YapTraceEvent.Work(
            appId: appId, app: app, title: isBrowser(appId) || raw.host != nil ? nil : raw.title.flatMap(title), host: host,
            topic: raw.depth == .topic ? raw.topic.flatMap(topic) : nil, depth: raw.depth, switches: count(raw.switches))
    }

    private static func place(_ raw: YapTraceEvent.Place) -> YapTraceEvent.Place? {
        guard let label = label(raw.label) else { return nil }
        var seen: Set<String> = []
        let devices = raw.devices.compactMap { line($0, limit: maxDevice) }.filter { seen.insert($0).inserted }
        return YapTraceEvent.Place(
            placeId: raw.placeId.flatMap(uuid), label: label, precision: raw.precision,
            devices: Array(devices.sorted().prefix(maxDevices)))
    }

    public static func placeName(_ raw: YapTracePlaceName) -> YapTracePlaceName? {
        guard let id = uuid(raw.id), isTime(raw.rev) else { return nil }
        var out = raw
        out.id = id
        out.rev = (raw.rev * 1_000).rounded() / 1_000
        // One that is deleted is no longer named, here or on any other device.
        guard !raw.deleted else {
            out.label = ""
            out.symbol = defaultSymbol
            out.policy = .record
            return out
        }
        guard let label = label(raw.label) else { return nil }
        out.label = label
        let isSymbol = !raw.symbol.isEmpty && raw.symbol.utf8.count <= maxSymbol
            && raw.symbol.utf8.allSatisfy { isLowercase($0) || isDigit($0) || $0 == UInt8(ascii: ".") }
        if !isSymbol { out.symbol = defaultSymbol }
        return out
    }

    // MARK: - Words

    /// One line in NFC, without control or invisible characters, and no longer than `limit`
    /// scalars. Nil when that leaves nothing.
    public static func line(_ text: String, limit: Int) -> String? {
        // More than this is not looked at, so a title of a million characters costs nothing.
        let bounded = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit * 8)))
        var scalars = String.UnicodeScalarView()
        for scalar in bounded.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: scalars.append(" ")
            case .format, .surrogate, .privateUse, .unassigned: continue
            default: scalars.append(scalar)
            }
        }
        // What was taken out may have stood between two that go together.
        let words = String(scalars).precomposedStringWithCanonicalMapping.split(separator: " ").joined(separator: " ")
        var out = ""
        var used = 0
        for character in words {
            used += character.unicodeScalars.count
            guard used <= limit else { break }
            out.append(character)
        }
        out = out.trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? nil : out
    }

    /// A window's title with secrets, addresses, links and paths taken out. Nil when nothing is
    /// left, or when it says of itself that it is about something private.
    public static func title(_ raw: String) -> String? { scrubbed(raw, limit: maxTitle) }

    /// One to three terms.
    public static func topic(_ raw: String) -> String? { scrubbed(raw, limit: maxTopic) }

    private static func scrubbed(_ raw: String, limit: Int) -> String? {
        guard var current = line(raw, limit: limit * 4) else { return nil }
        // Taking something out can put two halves of something else together.
        for _ in 0..<6 {
            guard !YapTraceSecretFilter.isSensitiveField(role: nil, subrole: nil, labels: [current]) else { return nil }
            let next = line(YapTraceSecretFilter.scrub(withoutPaths(current)), limit: limit)
            guard let next, next.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            if next == current { return next }
            current = next
        }
        return nil
    }

    /// `~/work/client/plan.md` is `plan.md`, and so is `~/Big Client/plan.md`. A link, with a scheme
    /// or without one, and anything with a query in it, is gone whole.
    private static func withoutPaths(_ text: String) -> String {
        var words = text.split(separator: " ")
        // The names of folders may have spaces: a path goes on to the last slash there is.
        if let first = words.firstIndex(where: { $0.hasPrefix("/") || $0.hasPrefix("~/") }),
           let last = words.lastIndex(where: { $0.contains("/") }), last > first
        {
            words.removeSubrange(first..<last)
            words[first] = words[first].split(separator: "/").last ?? ""
        }
        return words.compactMap { word -> Substring? in
            if word.contains("://") { return nil }
            if let mark = word.firstIndex(of: "?"), word[mark...].contains(where: { $0.isLetter || $0.isNumber }) { return nil }
            let parts = word.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count > 1 else { return word }
            if let first = parts.first, first.contains("."), !first.hasPrefix(".") { return nil }
            let isPath = parts.count > 2 || word.hasPrefix("/") || word.hasPrefix("~") || word.hasPrefix(".")
            return isPath ? parts.last { !$0.isEmpty } : word
        }.joined(separator: " ")
    }

    /// The host of a page, or of a host already taken from one: lowercase and without `www.`. Nil
    /// for an address made of numbers, this computer, the local network, or a link with a port or
    /// a name and password in it.
    public static func host(_ raw: String) -> String? {
        var name = raw
        if raw.contains("://") {
            guard let link = URLComponents(string: raw), ["http", "https"].contains(link.scheme?.lowercased() ?? ""),
                  link.port == nil, link.user == nil, link.password == nil, let host = link.host
            else { return nil }
            name = host
        }
        name = name.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        while name.hasPrefix("www.") { name.removeFirst(4) }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= maxHost, labels.count > 1, let last = labels.last,
              labels.allSatisfy({ label in
                  !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                      && label.utf8.allSatisfy { isLowercase($0) || isDigit($0) || $0 == UInt8(ascii: "-") }
              }),
              // `127.0.0.1`, and the ways to write it that have a letter in them.
              last.utf8.first.map(isLowercase) == true,
              !["localhost", "local", "internal", "lan", "home", "arpa", "test"].contains(last),
              !labels.contains(where: { YapTraceSecretFilter.looksRandom(String($0)) })
        else { return nil }
        return name
    }

    /// The name of a place. Nil for a pair of numbers that would say where it is.
    public static func label(_ raw: String) -> String? {
        guard let label = line(raw, limit: maxLabel), label.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let isPosition = position.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
        return isPosition ? nil : label
    }

    private static let position = try! NSRegularExpression(pattern: #"\d{1,3}[.,]\d{3,}|\d\s*°"#)

    public static func deviceName(_ raw: String) -> String { line(raw, limit: maxDevice) ?? "Device" }

    // MARK: - Numbers and ids

    static func uuid(_ raw: String) -> String? { UUID(uuidString: raw)?.uuidString.lowercased() }

    /// An id from another store. Words are not one.
    private static func reference(_ raw: String) -> String? {
        let isID = (1...80).contains(raw.utf8.count) && raw.utf8.allSatisfy {
            isLowercase($0) || (0x41...0x5A).contains($0) || isDigit($0) || "-_.:#".utf8.contains($0)
        }
        return isID ? raw : nil
    }

    private static func count(_ raw: Int) -> Int { min(max(raw, 0), 1_000_000) }

    static func isTime(_ seconds: Double) -> Bool { seconds.isFinite && seconds > 0 && seconds < latest }

    static func cursor(_ raw: Double?) -> Double { raw.flatMap { isTime($0) ? $0 : nil } ?? 0 }

    static func ids(_ raw: [String]) -> [String] {
        Array(raw.compactMap(uuid).prefix(YapTraceSyncRequest.maxForgotten))
    }

    static func ranges(_ raw: [YapTraceRange]) -> [YapTraceRange] {
        Array(raw.filter { $0.from.isFinite && $0.from >= 0 && isTime($0.to) && $0.to > $0.from }
            .prefix(YapTraceSyncRequest.maxForgotten))
    }

    private static func isLowercase(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte) }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
}

// MARK: - Secrets

/// The Mac's `BenchSecretFilter`, rule for rule: a title is cleaned the same wherever it is read.
/// `docs/fixtures/trace-v1.json` holds both to it.
enum YapTraceSecretFilter {
    /// Matches are removed whole, so no half of a secret is left behind.
    private static let patterns: [NSRegularExpression] = [
        #"-----BEGIN [A-Z ]+-----[\s\S]*?(?:-----END [A-Z ]+-----|$)"#,
        #"\b(?:proxy-)?authorization\s*[:=]\s*[^\n]+"#,
        #"\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{6,}"#,
        #"\b(?:set-)?cookie\s*:\s*[^\n]+"#,
        // password = …, API_KEY: …, "token": "…"
        #"[A-Za-z0-9_.-]*(?:password|passwd|passphrase|pwd|secret|token|api[_ -]?key|access[_ -]?key|private[_ -]?key|credential|client[_ -]?id|otp|passcode|pin|cvv|cvc)[A-Za-z0-9_.-]*["'”]?\s*(?:[:=]|\bis\b)\s*["'“]?[^\s"'”,;]+"#,
        #"--?(?:password|token|secret|api-key|key|user)[= ]\S+"#,
        #"[a-z][a-z0-9+.-]*://\S+"#,
        #"\S+@\S+"#,
        #"\b(?:sk|pk|rk|ghp|gho|ghu|ghs|ghr|glpat|xox[abeprs]|npm|hf|pat|whsec|shpat)[-_][A-Za-z0-9_-]{8,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]+"#,
        #"\b(?:AKIA|ASIA|AIza)[A-Za-z0-9_-]{12,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]+)*"#,
        // Card, account and phone numbers, however they are grouped, and one-time codes.
        #"(?<![\w.])\+?\d(?:[ -]?\d){7,18}(?![\w.])"#,
        #"\b\d{3}[ -]?\d{3}\b"#,
        #"\b\d{4,8}\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func scrub(_ text: String) -> String {
        var out = text
        for pattern in patterns {
            out = pattern.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "\n")
        }
        return out.split(whereSeparator: \.isWhitespace).filter { !looksRandom(String($0)) }.joined(separator: " ")
    }

    /// Letters and digits shuffled together the way keys and hashes are, and names are not.
    static func looksRandom(_ token: String) -> Bool {
        token.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { part in
            guard part.count >= 12 else { return false }
            let digits = part.filter(\.isNumber).count
            if part.count >= 16, part.allSatisfy(\.isHexDigit), digits > 0 { return true }
            var changes = 0
            var previous: Int?
            for character in part {
                let kind = character.isNumber ? 0 : (character.isUppercase ? 1 : 2)
                if let previous, previous != kind { changes += 1 }
                previous = kind
            }
            return digits >= 2 && changes * 3 >= part.count
        }
    }

    private static let sensitiveLabel = try! NSRegularExpression(
        pattern: #"pass(?:word|code|phrase|wd)|secret|token|api.?key|private.?key|one.?time|\botp\b|\b2fa\b|verification|security code|\bcvv\b|\bcvc\b|\bpin\b|card number|\bssn\b|\biban\b|credential"#,
        options: [.caseInsensitive])

    /// Whether a field says of itself that it holds something private.
    static func isSensitiveField(role: String?, subrole: String?, labels: [String?]) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
        return labels.compactMap { $0 }.contains {
            sensitiveLabel.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
        }
    }
}
