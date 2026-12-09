import Accelerate
import Foundation
import SwiftUI

// MARK: - 1. Headphones-On Room Awareness (Live Alerts & Name-Call Tap)

struct AmbientAlertEvent: Equatable, Sendable {
    enum Kind: String, Sendable {
        case roomSound
        case nameCall
    }

    let kind: Kind
    let symbol: String
    let title: String
    let detail: String
    let at: Date
    /// Classifier confidence (0…1) for room sounds; nil for name calls.
    var confidence: Double? = nil
}

/// Watches live ambient mic audio for high-signal room alerts (door knocks, phone rings, alarms,
/// doorbells, dog barking, crying) via CED-Tiny and inspects finalized ambient slices for name calls
/// while the user is wearing headphones / ANC AirPods.
final class AmbientRoomAwareness: @unchecked Sendable {
    static let actionableSoundLabels: [String: (symbol: String, title: String)] = [
        "Door knock": ("door.left.hand.closed", "Door knock"),
        "Phone ring": ("phone.badge.waveform", "Phone ringing"),
        "Alarm / Siren": ("exclamationmark.triangle.fill", "Alarm or siren"),
        "Notification": ("bell.badge.fill", "Doorbell or chime"),
        "Dog barking": ("pawprint.fill", "Dog barking"),
        "Crying": ("waveform.badge.exclamationmark", "Crying detected"),
    ]

    private let lock = NSLock()
    private var ringBuffer: [Float] = []
    private var samplesSinceLastCheck = 0
    private var lastAlertByKey: [String: Date] = [:]
    private var seenNameCallSegmentIDs: Set<String> = []

    private let windowSamples = MeetingSoundEventDetector.windowSamples // 2.55 s @ 16 kHz
    private let checkHopSamples = 20_400 // 1.275 s
    private let soundCooldown: TimeInterval = 60
    private let nameCallCooldown: TimeInterval = 25

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        ringBuffer.removeAll(keepingCapacity: false)
        samplesSinceLastCheck = 0
        seenNameCallSegmentIDs.removeAll()
    }

    /// Feeds a 16 kHz mono mic chunk from Ambient capture. Only invokes Core ML CED-Tiny (~1.5 ms)
    /// when a 1.28 s hop has accumulated AND peak energy exceeds a transient floor, keeping idle CPU ~0%.
    func ingestLiveMicChunk(
        _ chunk16k: [Float],
        now: Date = Date()
    ) -> AmbientAlertEvent? {
        guard !chunk16k.isEmpty, MeetingSoundEventDetector.shared.isAvailable else { return nil }

        let windowToInspect: [Float]? = {
            lock.lock()
            defer { lock.unlock() }
            ringBuffer.append(contentsOf: chunk16k)
            if ringBuffer.count > windowSamples {
                ringBuffer.removeFirst(ringBuffer.count - windowSamples)
            }
            samplesSinceLastCheck += chunk16k.count
            guard ringBuffer.count >= windowSamples, samplesSinceLastCheck >= checkHopSamples else {
                return nil
            }
            samplesSinceLastCheck = 0
            return ringBuffer
        }()

        guard let samples = windowToInspect else { return nil }

        // Skip quiet windows before touching Core ML.
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buf in
            vDSP_maxmgv(buf.baseAddress!, 1, &peak, vDSP_Length(samples.count))
        }
        guard peak >= 0.05 else { return nil }

        let hits = MeetingSoundEventDetector.shared.detect(samples16k: samples, channel: .mic)
        guard let best = hits
            .filter({ Self.actionableSoundLabels[$0.label] != nil && $0.confidence >= 0.72 })
            .max(by: { $0.confidence < $1.confidence }),
            let meta = Self.actionableSoundLabels[best.label]
        else { return nil }

        let key = "sound:\(best.label)"
        lock.lock()
        let prev = lastAlertByKey[key]
        if let prev, now.timeIntervalSince(prev) < soundCooldown {
            lock.unlock()
            return nil
        }
        lastAlertByKey[key] = now
        lock.unlock()

        return AmbientAlertEvent(
            kind: .roomSound,
            symbol: meta.symbol,
            title: meta.title,
            detail: "Heard in room · \(Int((best.confidence * 100).rounded()))%",
            at: now,
            confidence: Double(best.confidence)
        )
    }

    /// Scans newly finalized ambient segments for someone calling the user's name.
    func checkNameCalls(
        in doc: MeetingTranscriptDocument,
        targetNames: [String],
        now: Date = Date()
    ) -> AmbientAlertEvent? {
        let cleanedNames = Self.normalizedAlertNames(targetNames)
        guard !cleanedNames.isEmpty else { return nil }

        let youIds = Set(doc.speakers.filter(\.isYou).map(\.id))
        // Inspect only the newest 6 segments so we alert only on fresh speech.
        for seg in doc.segments.suffix(6).reversed() where !seg.isProvisional {
            let segKey = "\(doc.id)::\(seg.id)"
            lock.lock()
            let alreadySeen = !seenNameCallSegmentIDs.insert(segKey).inserted
            lock.unlock()
            if alreadySeen { continue }

            let isYou = seg.speakerId == "YOU" || youIds.contains(seg.speakerId)
            guard !isYou else { continue }
            guard Self.textCallsName(seg.text, names: cleanedNames) else { continue }

            lock.lock()
            let prev = lastAlertByKey["nameCall"]
            if let prev, now.timeIntervalSince(prev) < nameCallCooldown {
                lock.unlock()
                return nil
            }
            lastAlertByKey["nameCall"] = now
            lock.unlock()

            let resolved = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
            let caller = (resolved.isEmpty || VibeAnalytics.isUnlabeledSpeakerName(resolved))
                ? "Someone in the room"
                : resolved
            let snippet = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = snippet.count > 64 ? String(snippet.prefix(64)) + "…" : snippet
            return AmbientAlertEvent(
                kind: .nameCall,
                symbol: "person.wave.2.fill",
                title: "\(caller) called your name",
                detail: "“\(clipped)”",
                at: now
            )
        }
        return nil
    }

    static func normalizedAlertNames(_ raw: [String]) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for item in raw {
            for part in item.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" }) {
                let clean = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard clean.count >= 2, seen.insert(clean).inserted else { continue }
                out.append(clean)
            }
        }
        return out
    }

    static func textCallsName(_ text: String, names: [String]) -> Bool {
        let lower = text.lowercased()
        for name in names {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            let pattern = #"\b"# + escaped + #"\b"#
            if lower.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }
}

// MARK: - 2. Open Loops / Promises Tracker

struct AmbientOpenLoop: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let text: String
    let withSpeaker: String?
    let sessionId: String
    let sessionTitle: String
    let timestampSeconds: Double
    let createdAt: String
    var completed: Bool

    var createdDate: Date? {
        Self.iso.date(from: createdAt)
    }

    private static let iso = ISO8601DateFormatter()
}

enum AmbientOpenLoopStore {
    static var defaultURL: URL {
        Paths.support
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("open-loops.json")
    }

    /// High-precision local commitment extractor: pulls explicit actionable promises ("I'll send…",
    /// "Let me check…", "Remind me to…", "I need to follow up…") spoken by the user.
    static func extract(
        from doc: MeetingTranscriptDocument,
        youAliases: Set<String> = [],
        now: Date = Date()
    ) -> [AmbientOpenLoop] {
        let normalizedAliases = Set(youAliases.map { $0.lowercased() })
        let youIds = Set(doc.speakers.filter(\.isYou).map(\.id))
        let namedOthers: [String] = doc.speakers
            .filter { !$0.isYou }
            .map { doc.resolvedLabel(for: $0.id).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !VibeAnalytics.isUnlabeledSpeakerName($0) && !normalizedAliases.contains($0.lowercased()) }
        let primaryOther = namedOthers.first

        let isoNow = ISO8601DateFormatter().string(from: now)
        var out: [AmbientOpenLoop] = []
        var seenKeys: Set<String> = []

        for seg in doc.segments where !seg.isProvisional {
            let rawName = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
            let isYou = seg.speakerId == "YOU"
                || seg.channel == .mic
                || youIds.contains(seg.speakerId)
                || normalizedAliases.contains(rawName.lowercased())
            guard isYou else { continue }

            for clause in candidateClauses(from: seg.text) {
                guard let cleaned = extractCommitmentClause(clause) else { continue }
                let dedupeKey = "\(doc.id)::\(cleaned.lowercased())"
                guard seenKeys.insert(dedupeKey).inserted else { continue }
                out.append(AmbientOpenLoop(
                    id: "\(doc.id)-\(Int(seg.start.rounded()))-\(abs(cleaned.lowercased().hashValue % 100_000))",
                    text: cleaned,
                    withSpeaker: primaryOther,
                    sessionId: doc.id,
                    sessionTitle: doc.title,
                    timestampSeconds: seg.start,
                    createdAt: doc.createdAt.isEmpty ? isoNow : doc.createdAt,
                    completed: false
                ))
            }
        }
        return out
    }

    static func candidateClauses(from text: String) -> [String] {
        text
            .components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 }
    }

    static func extractCommitmentClause(_ raw: String) -> String? {
        let clean = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 12, clean.count <= 220 else { return nil }

        let pattern = #"(?i)\b(?:i['’]ll|i\s+will|let\s+me|remind\s+me\s+to|i\s+need\s+to|i\s+have\s+to|i\s+should|i\s+promised\s+to|don['’]t\s+forget\s+to|we\s+need\s+to)\s+(?:just\s+|quickly\s+|also\s+)?(?:send|share|check|email|message|ping|text|review|update|fix|ship|schedule|book|call|follow\s+up|look\s+into|add|push|deploy|create|prepare|write|reply|confirm|order|pay|buy|finish|merge|test|set\s+up|clean\s+up|reach\s+out|get\s+back)\b"#
        guard let match = clean.range(of: pattern, options: .regularExpression) else { return nil }

        // Trim leading filler before the commitment phrase so the task reads crisp.
        var snippet = String(clean[match.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard snippet.split(separator: " ").count >= 4 else { return nil }
        if let first = snippet.first {
            snippet = first.uppercased() + snippet.dropFirst()
        }
        if snippet.count > 120 {
            snippet = String(snippet.prefix(118)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return snippet
    }

    /// Serializes every read-modify-write of `open-loops.json` + its dismissed-keys sidecar
    /// (slice commits on the audio I/O queue race UI completes / dismisses on main).
    private static let lock = NSRecursiveLock()

    static func dedupeKey(sessionId: String, text: String) -> String {
        "\(sessionId)::\(text.lowercased())"
    }

    /// Sidecar holding keys the user dismissed so later slice commits never re-add them.
    static func dismissedURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("dismissed.json")
    }

    static func loadDismissedKeys(for url: URL = defaultURL) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: dismissedURL(for: url)),
              let keys = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(keys)
    }

    private static func saveDismissedKeys(_ keys: Set<String>, for url: URL) {
        let target = dismissedURL(for: url)
        if keys.isEmpty {
            try? FileManager.default.removeItem(at: target)
            return
        }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Bounded: keep the newest-sorted 500 keys (dismissals are rare).
        let bounded = Array(keys.sorted().suffix(500))
        guard let data = try? JSONEncoder().encode(bounded) else { return }
        try? data.write(to: target, options: .atomic)
    }

    static func load(from url: URL = defaultURL) -> [AmbientOpenLoop] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([AmbientOpenLoop].self, from: data)
        else { return [] }
        return decoded
    }

    static func save(_ items: [AmbientOpenLoop], to url: URL = defaultURL) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }

    @discardableResult
    static func ingest(
        document: MeetingTranscriptDocument,
        youAliases: Set<String> = [],
        in url: URL = defaultURL
    ) -> [AmbientOpenLoop] {
        let extracted = extract(from: document, youAliases: youAliases)
        lock.lock(); defer { lock.unlock() }
        guard !extracted.isEmpty else { return load(from: url) }
        var existing = load(from: url)
        let dismissed = loadDismissedKeys(for: url)
        var seen = Set(existing.map { dedupeKey(sessionId: $0.sessionId, text: $0.text) })
        var changed = false
        for item in extracted {
            let key = dedupeKey(sessionId: item.sessionId, text: item.text)
            guard !dismissed.contains(key) else { continue }
            if seen.insert(key).inserted {
                existing.insert(item, at: 0)
                changed = true
            }
        }
        if existing.count > 120 {
            existing = Array(existing.prefix(120))
            changed = true
        }
        if changed { save(existing, to: url) }
        return existing
    }

    @discardableResult
    static func setCompleted(id: String, completed: Bool, in url: URL = defaultURL) -> [AmbientOpenLoop] {
        lock.lock(); defer { lock.unlock() }
        var existing = load(from: url)
        if let idx = existing.firstIndex(where: { $0.id == id }) {
            existing[idx].completed = completed
            save(existing, to: url)
        }
        return existing
    }

    /// Dismisses an open loop: removed now and remembered so re-extraction never brings it back.
    @discardableResult
    static func delete(id: String, in url: URL = defaultURL) -> [AmbientOpenLoop] {
        lock.lock(); defer { lock.unlock() }
        var existing = load(from: url)
        let removed = existing.filter { $0.id == id }
        existing.removeAll { $0.id == id }
        save(existing, to: url)
        if !removed.isEmpty {
            var dismissed = loadDismissedKeys(for: url)
            for item in removed { dismissed.insert(dedupeKey(sessionId: item.sessionId, text: item.text)) }
            saveDismissedKeys(dismissed, for: url)
        }
        return existing
    }

    @discardableResult
    static func prune(sessionIds: Set<String> = [], since cutoff: Date? = nil, in url: URL = defaultURL) -> [AmbientOpenLoop] {
        lock.lock(); defer { lock.unlock() }
        var existing = load(from: url)
        let before = existing.count
        existing.removeAll { item in
            if sessionIds.contains(item.sessionId) { return true }
            if let cutoff, let dt = item.createdDate, dt >= cutoff { return true }
            return false
        }
        if existing.count != before {
            save(existing, to: url)
        }
        // Forgotten sessions leave nothing behind, not even their dismissed-keys entries.
        if !sessionIds.isEmpty {
            let dismissed = loadDismissedKeys(for: url)
            let kept = dismissed.filter { key in
                !sessionIds.contains(where: { key.hasPrefix("\($0)::") })
            }
            if kept.count != dismissed.count { saveDismissedKeys(kept, for: url) }
        }
        return existing
    }
}

// MARK: - 3. Opt-In Ambient Context Bridge for Coding Agents (~/.yap/ambient/recent.md)

enum AmbientAgentContextBridge {
    /// `recent.md` is removed once the room has been quiet this long.
    static let quietExpirySeconds: TimeInterval = 15 * 60

    static var recentMarkdownURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".yap", isDirectory: true)
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("recent.md")
    }

    /// Serializes writes against `clear()` so a Forget can never be undone by a late write.
    private static let lock = NSLock()

    /// Writes a clean, bounded Markdown rolling transcript of the last `windowMinutes` (default 15m)
    /// of ambient speech when the user has explicitly opted into Agent Context.
    /// `shouldWrite` is re-checked under the lock right before writing (e.g. "not forgotten").
    static func updateRecentContext(
        from doc: MeetingTranscriptDocument,
        windowMinutes: Double = 15,
        now: Date = Date(),
        to url: URL = recentMarkdownURL,
        shouldWrite: () -> Bool = { true }
    ) {
        let iso = ISO8601DateFormatter()
        let baseDate = iso.date(from: doc.createdAt) ?? now
        let cutoff = now.addingTimeInterval(-windowMinutes * 60)

        let recentSegments = doc.segments.filter { seg in
            guard !seg.isProvisional, !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let segDate = baseDate.addingTimeInterval(seg.end)
            return segDate >= cutoff
        }
        guard !recentSegments.isEmpty else { return }

        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "h:mm a"

        var lines: [String] = []
        lines.append("# Recent Ambient Context (Last \(Int(windowMinutes)) min · Local Only)")
        lines.append("")
        lines.append("_Updated \(timeFmt.string(from: now)) · Session: \(doc.title) (`\(doc.id)`)_")
        lines.append("")
        for seg in recentSegments.suffix(60) {
            let speaker = doc.resolvedLabel(for: seg.speakerId)
            let stamp = timeFmt.string(from: baseDate.addingTimeInterval(seg.start))
            lines.append("- **\(speaker)** (\(stamp)): \(seg.text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        lines.append("")

        lock.lock()
        defer { lock.unlock() }
        guard shouldWrite() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// Immediately scrubs `~/.yap/ambient/recent.md` whenever Privacy Mute, Forget, or opt-out is triggered.
    static func clear(at url: URL = recentMarkdownURL) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes `recent.md` when it hasn't been refreshed for `quietExpirySeconds`.
    /// Returns true when the file was expired.
    @discardableResult
    static func expireIfStale(now: Date = Date(), at url: URL = recentMarkdownURL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              now.timeIntervalSince(modified) >= quietExpirySeconds
        else { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }
}

// MARK: - 4. Minimal Open Loops Strip (Home)

struct HomeOpenLoopsStrip: View {
    @ObservedObject var store: AppStore
    let onOpenMeeting: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    private var openItems: [AmbientOpenLoop] {
        store.openLoops.filter { !$0.completed }
    }

    var body: some View {
        let items = openItems
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Palette.accent)
                            .frame(width: 5, height: 5)
                        Text("OPEN LOOPS")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .tracking(1.1)
                            .foregroundStyle(.secondary)
                        Text("\(items.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(Palette.accent)
                        if !expanded, let first = items.first {
                            Text("·  \(first.text)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary.opacity(0.75))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    Rectangle().fill(Surface.hairline(scheme)).frame(height: 0.5)
                        .padding(.horizontal, 10)
                    VStack(spacing: 0) {
                        ForEach(items.prefix(5)) { loop in
                            HStack(spacing: 8) {
                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        store.toggleOpenLoop(id: loop.id)
                                    }
                                } label: {
                                    Image(systemName: "circle")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Mark done")

                                Button {
                                    onOpenMeeting(loop.sessionId)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(loop.text)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 6)
                                        if let sp = loop.withSpeaker {
                                            Text("with \(sp)")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(MeetingFormatting.clock(loop.timestampSeconds))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Open in \(loop.sessionTitle)")

                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        store.deleteOpenLoop(id: loop.id)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Dismiss")
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5.5)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Surface.card(scheme).opacity(0.72))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                    )
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            .transition(.opacity)
        }
    }
}
