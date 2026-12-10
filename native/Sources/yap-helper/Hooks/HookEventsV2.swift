import Foundation

/// What happened to an open loop, for `open_loop.changed`.
enum OpenLoopChange: String, Codable, CaseIterable, Sendable {
    case created
    case completed
    case reopened
    case dismissed
}

// MARK: - P0 event builders

extension HookEvent {
    static func localHour(_ date: Date, calendar: Calendar = .current) -> Int {
        calendar.component(.hour, from: date)
    }

    /// `ambient` for ambient episodes, `collab` for shared rooms, else `meeting`.
    static func source(isAmbient: Bool, isCollaborative: Bool) -> HookEventSource {
        if isAmbient { return .ambient }
        return isCollaborative ? .collab : .meeting
    }

    /// `open_loop.changed`. Context lines from ambient sessions only reach hooks with
    /// `allowAmbientText`.
    static func openLoopChanged(
        loop: AmbientOpenLoop, change: OpenLoopChange, source: HookEventSource, transcriptPath: String?,
        now: Date = Date(), depth: Int = 0
    ) -> HookEvent {
        let dir = MeetingStore.sessionDirectory(id: loop.sessionId).path
        var data: [String: HookJSONValue] = [
            "change": .string(change.rawValue),
            "loopId": .string(loop.id),
            "text": .string(loop.text),
            "completed": .bool(loop.completed),
            "withSpeaker": .optional(loop.withSpeaker),
            "sessionId": .string(loop.sessionId),
            "sessionTitle": .string(loop.sessionTitle),
            "source": .string(source.rawValue),
            "spokenAt": .optional(loop.spokenAt.map(HookClock.string(from:))),
            "transcriptPath": .optional(transcriptPath),
        ]
        if let summary = loop.contextSummary { data["contextSummary"] = .string(summary) }
        if let original = loop.originalText { data["originalText"] = .string(original) }
        if let completionSource = loop.completionSource { data["completionSource"] = .string(completionSource.rawValue) }
        if let suggestedDoneAt = loop.suggestedDoneAt { data["suggestedDoneAt"] = .string(suggestedDoneAt) }
        if let suggestedDoneSessionId = loop.suggestedDoneSessionId {
            data["suggestedDoneSessionId"] = .string(suggestedDoneSessionId)
        }
        if let suggestedDoneTs = loop.suggestedDoneTimestampSeconds {
            data["suggestedDoneTimestampSeconds"] = .double(suggestedDoneTs)
        }
        if let suggestedDoneQuote = loop.suggestedDoneQuote {
            data["suggestedDoneQuote"] = .string(suggestedDoneQuote)
        }
        if let lines = loop.contextLines, !lines.isEmpty {
            data["contextLines"] = .array(lines.prefix(8).map {
                .object(["speaker": .string($0.speaker), "text": .string($0.text), "isMatch": .bool($0.isMatch)])
            })
        }
        let speaker = loop.withSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        var ambientKeys: Set<String> = source == .ambient ? ["contextLines"] : []
        if source == .ambient, loop.suggestedDoneQuote != nil {
            ambientKeys.insert("suggestedDoneQuote")
        }
        return HookEvent(
            type: .openLoopChanged, depth: depth, data: data,
            context: HookFilterContext(
                kinds: [change.rawValue], speakers: speaker.map { [$0] } ?? [],
                isUnsure: speaker.map { $0.hasSuffix("?") } ?? false, source: source, localHour: localHour(now)),
            meetingId: loop.sessionId, meetingDirectory: dir,
            coalesceKey: "\(change.rawValue):\(loop.id)",
            ambientTextKeys: ambientKeys)
    }

    /// `ambient.alert` for a room sound or name call. The snippet of what was said only reaches
    /// hooks with `allowAmbientText`.
    static func ambientAlert(_ alert: AmbientAlertEvent, depth: Int = 0) -> HookEvent {
        let kind = alert.kind.hookName
        let label = alert.hookLabel
        var data: [String: HookJSONValue] = [
            "kind": .string(kind),
            "label": .string(label),
            "title": .string(alert.title),
            "at": .string(HookClock.string(from: alert.at)),
            "sessionId": .optional(alert.sessionId),
            "caller": .optional(alert.caller),
            "snippet": .optional(alert.snippet),
        ]
        data["confidence"] = alert.confidence.map { .double(($0 * 1000).rounded() / 1000) } ?? .null
        return HookEvent(
            type: .ambientAlert, depth: depth, data: data,
            context: HookFilterContext(
                kinds: [kind, label], speakers: alert.caller.map { [$0] }, confidence: alert.confidence,
                source: .ambient, localHour: localHour(alert.at)),
            coalesceKey: "\(kind):\(label)",
            ambientTextKeys: ["snippet"])
    }

    /// `voice.command`: a trailing spoken phrase bound to a hook rule, after the paste.
    static func voiceCommand(
        rule: VoiceCommandRule, remainingText: String, appBundleID: String?, delivered: Bool, now: Date = Date()
    ) -> HookEvent {
        let words = remainingText.split(whereSeparator: { $0.isWhitespace }).count
        let data: [String: HookJSONValue] = [
            "ruleId": .string(rule.id),
            "phrase": .string(rule.phrase),
            "remainingText": .string(remainingText),
            "appBundleID": .optional(appBundleID),
            "delivered": .bool(delivered),
        ]
        return HookEvent(
            type: .voiceCommand, data: data,
            context: HookFilterContext(
                wordCount: words, appBundleID: appBundleID, hasAppDimension: true, kinds: [rule.id],
                source: .dictation, localHour: localHour(now)))
    }

    /// `dictation.analyzed`: mood and Voice ID tags, after they land (never on the paste path).
    static func dictationAnalyzed(
        historyAt: String?, text: String, appBundleID: String?, emotion: String?, emotionScore: Double?,
        isYou: Bool?, otherSpeaker: String?, sent: Bool, now: Date = Date()
    ) -> HookEvent {
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        let hour = localHour(now)
        var data: [String: HookJSONValue] = [
            "historyAt": .optional(historyAt),
            "text": .string(text),
            "appBundleID": .optional(appBundleID),
            "emotion": .optional(emotion),
            "isYou": .bool(isYou ?? true),
            "otherSpeaker": .optional(otherSpeaker),
            "wordCount": .int(words),
            "localHour": .int(hour),
            "sent": .bool(sent),
        ]
        data["emotionScore"] = emotionScore.map { .double(($0 * 1000).rounded() / 1000) } ?? .null
        return HookEvent(
            type: .dictationAnalyzed, data: data,
            context: HookFilterContext(
                wordCount: words, appBundleID: appBundleID, hasAppDimension: true,
                kinds: emotion.map { [$0] }, speakers: [otherSpeaker ?? "You"], isUnsure: isYou == nil,
                source: .dictation, localHour: hour))
    }

    /// `privacy.forgotten`: identifiers only, never what was said.
    static func privacyForgotten(sessionIds: [String], loopIds: [String], window: String, at: Date = Date()) -> HookEvent {
        let data: [String: HookJSONValue] = [
            "sessionIds": .array(sessionIds.sorted().prefix(200).map { .string($0) }),
            "loopIds": .array(loopIds.sorted().prefix(500).map { .string($0) }),
            "window": .string(window),
            "at": .string(HookClock.string(from: at)),
        ]
        return HookEvent(
            type: .privacyForgotten, data: data,
            context: HookFilterContext(source: .ambient, localHour: localHour(at)))
    }
}

extension AmbientAlertEvent.Kind {
    /// `room_sound` / `name_call`.
    var hookName: String {
        switch self {
        case .roomSound: return "room_sound"
        case .nameCall: return "name_call"
        }
    }
}

extension AmbientAlertEvent {
    /// The sound label (`Door knock`) for room sounds, `Name call` for name calls.
    var hookLabel: String {
        if let label, !label.isEmpty { return label }
        return kind == .nameCall ? "Name call" : title
    }
}

// MARK: - Test fixtures for the P0 events

extension HookEvent {
    static func testFixture(for type: HookEventType) -> HookEvent? {
        let now = Date()
        switch type {
        case .openLoopChanged:
            let loop = AmbientOpenLoop(
                id: "test-loop", text: "Send this to Priya", withSpeaker: "Priya", sessionId: "test-meeting",
                sessionTitle: "Q4 planning", timestampSeconds: 42, createdAt: HookClock.string(from: now),
                completed: false,
                contextLines: [
                    .init(speaker: "Priya", text: "Can you share the Q4 benchmark deck?", isMatch: false),
                    .init(speaker: "You", text: "Yes, I'll send this to Priya after the call.", isMatch: true),
                ])
            return .openLoopChanged(loop: loop, change: .created, source: .meeting, transcriptPath: nil, now: now)
        case .ambientAlert:
            var alert = AmbientAlertEvent(
                kind: .roomSound, symbol: "door.left.hand.closed", title: "Door knock",
                detail: "Heard in room · 91%", at: now, confidence: 0.91)
            alert.label = "Door knock"
            return .ambientAlert(alert)
        case .voiceCommand:
            let rule = VoiceCommandRule(id: "test-rule", phrase: "log that", action: .hook)
            return .voiceCommand(
                rule: rule, remainingText: "This is a test dictation from Yap.", appBundleID: "com.apple.TextEdit",
                delivered: true, now: now)
        case .dictationAnalyzed:
            return .dictationAnalyzed(
                historyAt: HookClock.string(from: now), text: "This is a test dictation from Yap.",
                appBundleID: "com.apple.TextEdit", emotion: "neutral", emotionScore: 0.82, isYou: true,
                otherSpeaker: nil, sent: false, now: now)
        case .privacyForgotten:
            return .privacyForgotten(sessionIds: ["test-meeting"], loopIds: ["test-loop"], window: "15m", at: now)
        default:
            return nil
        }
    }
}

// MARK: - Open-loop plumbing for the app

enum OpenLoopHookBridge {
    /// Loops in `current` that were not there before (new commitments from an ingest).
    static func createdLoops(previousIds: Set<String>, current: [AmbientOpenLoop]) -> [AmbientOpenLoop] {
        current.filter { !previousIds.contains($0.id) }
    }

    /// Builds `open_loop.changed` events, reading each session's transcript once to tell ambient,
    /// meeting, and collab sessions apart. Blocking disk reads: call off the main thread, and only
    /// when a hook subscribes.
    static func events(
        for changes: [(loop: AmbientOpenLoop, change: OpenLoopChange)], depth: Int = 0,
        meetingsRoot: URL? = nil
    ) -> [HookEvent] {
        var sources: [String: (HookEventSource, String?)] = [:]
        return changes.map { item in
            let sid = item.loop.sessionId
            if sources[sid] == nil {
                let dir = meetingsRoot.map { $0.appendingPathComponent(sid, isDirectory: true) }
                    ?? MeetingStore.sessionDirectory(id: sid)
                let doc = MeetingStore.loadTranscript(in: dir)
                // Unknown sessions are treated as ambient: the stricter text rules apply.
                let source = doc.map { HookEvent.source(isAmbient: $0.isAmbient, isCollaborative: $0.collab != nil) }
                    ?? .ambient
                let path = dir.appendingPathComponent("transcript.json").path
                sources[sid] = (source, FileManager.default.fileExists(atPath: path) ? path : nil)
            }
            let (source, path) = sources[sid] ?? (.ambient, nil)
            return HookEvent.openLoopChanged(
                loop: item.loop, change: item.change, source: source, transcriptPath: path, depth: depth)
        }
    }
}
