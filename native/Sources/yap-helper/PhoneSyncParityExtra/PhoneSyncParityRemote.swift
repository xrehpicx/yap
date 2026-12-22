import Foundation

// Hooks fired from an iPhone, and the meeting agent panels of this Mac.

// MARK: - Hooks

/// All an iPhone can say happened. There is no field anywhere in a request for a command, a path,
/// an argument or a hook to run: which hooks run is up to the ones set up and approved on this Mac.
enum PhoneSyncHookEvent: String, Codable, CaseIterable, Sendable {
    case meetingEnded, momentMarked, shareItemSaved, ambientStarted, ambientStopped
}

enum PhoneSyncHookMediaKind: String, Codable, CaseIterable, Sendable {
    case photo, video, audio, link, text, file
}

struct PhoneSyncHookTrigger: Equatable, Sendable {
    /// Names one occurrence. Sent again after an answer that was lost, it runs nothing twice.
    var eventID: String
    var event: PhoneSyncHookEvent
    var momentID: String?
    /// Seconds since 1970.
    var timestamp: Double
    var mediaKind: PhoneSyncHookMediaKind?

    static let maxAge: Double = 24 * 60 * 60
    static let maxClockSkew: Double = 5 * 60

    /// Reads a `POST /v1/remote/hooks/fire` body. A field this does not know refuses the whole
    /// request: a `command` that is quietly ignored today is one somebody reads tomorrow.
    static func parse(_ body: Data, now: Double) -> PhoneSyncHookTrigger? {
        guard let top = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              Set(top.keys).isSubset(of: ["eventID", "event", "metadata"]),
              let eventID = PhoneSyncParityText.id(top["eventID"] as? String),
              let event = (top["event"] as? String).flatMap(PhoneSyncHookEvent.init(rawValue:)),
              let metadata = top["metadata"] as? [String: Any],
              Set(metadata.keys).isSubset(of: ["momentID", "timestamp", "mediaKind"]),
              let timestamp = metadata["timestamp"] as? Double, timestamp.isFinite,
              (now - maxAge...now + maxClockSkew).contains(timestamp)
        else { return nil }
        var trigger = PhoneSyncHookTrigger(eventID: eventID, event: event, timestamp: timestamp)
        if let raw = metadata["momentID"] {
            guard let id = PhoneSyncParityText.id(raw as? String) else { return nil }
            trigger.momentID = id
        }
        if let raw = metadata["mediaKind"] {
            guard let kind = (raw as? String).flatMap(PhoneSyncHookMediaKind.init(rawValue:)) else { return nil }
            trigger.mediaKind = kind
        }
        return trigger
    }
}

struct PhoneSyncHookCounts: Equatable, Sendable {
    var triggered = 0
    /// Hooks that listen for this and may not run: not approved, or switched off.
    var skipped = 0
}

/// `POST /v1/remote/hooks/fire` reply. Counts only: no hook's name, command or output.
struct PhoneSyncHookResponse: Codable, Equatable, Sendable {
    var eventID: String
    var triggeredCount: Int
    var skippedCount: Int
    /// This Mac has already had this event, and ran nothing for it now.
    var duplicate: Bool
}

extension PhoneSyncParityHandler {
    func fireHook(_ body: Data, device: PhoneSyncDevice) async throws -> PhoneSyncHTTPResponse {
        guard let trigger = PhoneSyncHookTrigger.parse(body, now: host.now().timeIntervalSince1970) else {
            throw PhoneSyncParityFailure.invalid
        }
        guard await host.allowedHookEvents().contains(trigger.event) else {
            return .computeError(403, "This event is not allowed on this Mac", code: "not_allowed")
        }
        let key = device.deviceId + "/" + trigger.eventID
        guard claimHookEvent(key) else {
            return .json(200, PhoneSyncHookResponse(
                eventID: trigger.eventID, triggeredCount: 0, skippedCount: 0, duplicate: true))
        }
        do {
            let counts = try await host.fireHook(trigger)
            return .json(200, PhoneSyncHookResponse(
                eventID: trigger.eventID, triggeredCount: max(0, counts.triggered), skippedCount: max(0, counts.skipped),
                duplicate: false))
        } catch {
            // Nothing ran, so it may be sent again.
            releaseHookEvent(key)
            throw error
        }
    }
}

// MARK: - Agent panels

enum PhoneSyncAgentPanelAction: String, Codable, Sendable {
    /// Which panels there are.
    case list
    /// Writes one, from the turns sent.
    case run
    /// What was last written.
    case fetch
}

/// `POST /v1/remote/agent-panels` body.
struct PhoneSyncAgentPanelsRequest: Decodable, Sendable {
    var action: PhoneSyncAgentPanelAction
    var meetingID: String?
    var panelID: String?
    /// The last of what was said. Only `run` reads it.
    var turns: [PhoneSyncIntelTurn]?
}

struct PhoneSyncAgentPanel: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Yap's own, written by the local language model.
        case builtIn
        /// Written into the meeting on this Mac by the user's agent.
        case agent
    }

    var id: String
    var title: String
    var kind: Kind
    var isRunning = false
}

struct PhoneSyncAgentPanelOutput: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var text: String
        var detail: String?
        var checked: Bool?
    }

    struct Block: Codable, Equatable, Sendable {
        /// `markdown`, `checklist`, `list`, `facts` or `callout`.
        var type: String
        var title: String?
        var text: String?
        var items: [Item] = []
    }

    var panelID: String
    var title: String
    var blocks: [Block]
    var updatedAt: Double

    static let maxBlocks = 24
    static let maxItems = 100
    static let maxTextCharacters = 8_000

    /// Bounded, whatever wrote it.
    var bounded: PhoneSyncAgentPanelOutput {
        var output = self
        output.title = PhoneSyncParityText.line(title, limit: 120) ?? "Panel"
        output.updatedAt = updatedAt.isFinite ? updatedAt : 0
        output.blocks = blocks.prefix(Self.maxBlocks).map { block in
            Block(
                type: block.type, title: PhoneSyncParityText.line(block.title, limit: 120),
                text: block.text.map { String($0.prefix(Self.maxTextCharacters)) },
                items: block.items.prefix(Self.maxItems).compactMap { item in
                    PhoneSyncParityText.line(item.text, limit: 1_000).map {
                        Item(text: $0, detail: PhoneSyncParityText.line(item.detail, limit: 400), checked: item.checked)
                    }
                })
        }
        return output
    }
}

struct PhoneSyncAgentPanelsResponse: Codable, Equatable, Sendable {
    var panels: [PhoneSyncAgentPanel]
    /// Nil for `list`, and for a panel nothing has been written in.
    var output: PhoneSyncAgentPanelOutput?
}

struct PhoneSyncAgentPanelRun: Equatable, Sendable {
    var meetingID: String
    var panelID: String
    var turns: [PhoneSyncIntelTurn]
}

struct PhoneSyncAgentPanelSource {
    /// The panels that are on, with the ones an agent wrote into this meeting when it is named.
    var list: (_ meetingID: String?) async -> [PhoneSyncAgentPanel] = { _ in [] }
    var run: (PhoneSyncAgentPanelRun) async throws -> PhoneSyncAgentPanelOutput = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    var fetch: (_ meetingID: String, _ panelID: String) async -> PhoneSyncAgentPanelOutput? = { _, _ in nil }
}

enum PhoneSyncAgentPanels {
    static let maxPanels = 24
    static let maxTurns = 200
}

extension PhoneSyncParityHandler {
    func agentPanels(
        _ request: PhoneSyncAgentPanelsRequest, device: PhoneSyncDevice
    ) async throws -> PhoneSyncHTTPResponse {
        let meetingID = PhoneSyncParityText.id(request.meetingID)
        guard meetingID != nil || (request.meetingID == nil && request.action == .list) else {
            throw PhoneSyncParityFailure.invalid
        }
        // One iPhone's panels are its own. Another that guesses a meeting's name finds nothing.
        func key(_ panel: String) -> String { [device.deviceId, meetingID ?? "", panel].joined(separator: "/") }
        func listed() async -> [PhoneSyncAgentPanel] {
            await host.panels.list(meetingID).prefix(PhoneSyncAgentPanels.maxPanels).compactMap { panel in
                guard let id = PhoneSyncParityText.id(panel.id) else { return nil }
                return PhoneSyncAgentPanel(
                    id: id, title: PhoneSyncParityText.line(panel.title, limit: 120) ?? id, kind: panel.kind,
                    isRunning: panel.isRunning || isPanelRunning(key(id)))
            }
        }

        let panels = await listed()
        guard request.action != .list, let meetingID else {
            return .json(200, PhoneSyncAgentPanelsResponse(panels: panels))
        }
        guard let panelID = PhoneSyncParityText.id(request.panelID) else { throw PhoneSyncParityFailure.invalid }
        // Only what is on this Mac's own list, never whatever name was sent.
        guard let panel = panels.first(where: { $0.id == panelID }) else {
            return .computeError(404, "No such panel on this Mac", code: "unknown_panel")
        }

        if request.action == .fetch {
            var output = panelOutput(for: key(panelID))
            if output == nil { output = await host.panels.fetch(meetingID, panelID)?.bounded }
            return .json(200, PhoneSyncAgentPanelsResponse(panels: panels, output: output))
        }

        guard panel.kind == .builtIn else {
            return .computeError(403, "This panel is written by an agent on this Mac", code: "not_allowed")
        }
        let run = PhoneSyncAgentPanelRun(
            meetingID: meetingID, panelID: panelID,
            turns: try PhoneSyncIntelMeeting.checked(request.turns ?? [], maxTurns: PhoneSyncAgentPanels.maxTurns))
        guard beginPanel(key(panelID)) else { throw PhoneSyncParityFailure.busy }
        defer { endPanel(key(panelID)) }
        let write = host.panels.run
        var output = try await inComputeSlot(.recap) { try await write(run) }.bounded
        output.panelID = panelID
        keepPanelOutput(output, for: key(panelID))
        return .json(200, PhoneSyncAgentPanelsResponse(panels: panels, output: output))
    }
}
