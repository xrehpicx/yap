import Foundation

// Hooks of a Mac fired from this iPhone, and the agent panels of that Mac.

// MARK: - Hooks

/// All this iPhone can say happened. What runs for it is up to the hooks set up and approved on
/// the Mac: no command, path or argument is ever sent.
public enum YapMacHookEvent: String, Codable, CaseIterable, Sendable {
    case meetingEnded, momentMarked, shareItemSaved, ambientStarted, ambientStopped

    /// What becomes of one that cannot be delivered now. Ambient going on or off is only news
    /// while it is true; the rest is as good an hour later.
    public var waitsForMac: Bool {
        switch self {
        case .meetingEnded, .momentMarked, .shareItemSaved: return true
        case .ambientStarted, .ambientStopped: return false
        }
    }
}

public enum YapMacHookMediaKind: String, Codable, CaseIterable, Sendable {
    case photo, video, audio, link, text, file
}

public struct YapMacHookTrigger: Codable, Equatable, Sendable {
    public struct Metadata: Codable, Equatable, Sendable {
        public var momentID: String?
        /// Seconds since 1970.
        public var timestamp: Double
        public var mediaKind: YapMacHookMediaKind?
    }

    /// Names one occurrence. The same one is never run twice, however often it is sent.
    public var eventID: String
    public var event: YapMacHookEvent
    public var metadata: Metadata

    public init(
        eventID: String = UUID().uuidString, event: YapMacHookEvent, momentID: String? = nil, timestamp: Date = Date(),
        mediaKind: YapMacHookMediaKind? = nil
    ) {
        self.eventID = eventID
        self.event = event
        metadata = Metadata(momentID: momentID, timestamp: timestamp.timeIntervalSince1970, mediaKind: mediaKind)
    }

    var isValid: Bool {
        YapParityText.id(eventID) != nil && metadata.timestamp.isFinite
            && (metadata.momentID == nil || YapParityText.id(metadata.momentID) != nil)
    }
}

public struct YapMacHookSummary: Decodable, Equatable, Sendable {
    public var eventID: String
    public var triggeredCount: Int
    public var skippedCount: Int
    /// The Mac had this event before, and ran nothing for it now.
    public var duplicate: Bool
}

/// Sends events to a Mac, each at most once, and holds on to the ones worth keeping while the Mac
/// is away. What it holds is in memory: opaque identifiers and times, nothing that was said.
public actor YapMacHookSender {
    public enum Outcome: Equatable, Sendable {
        case delivered(YapMacHookSummary)
        /// Already sent, or already waiting.
        case duplicate
        /// Waiting for the Mac.
        case queued
        case dropped(YapMacParityExtraFailure)
    }

    public static let maxQueued = 32
    public static let maxAge: TimeInterval = 6 * 60 * 60
    static let maxRemembered = 256

    private let client: YapMacParityClient
    private let now: @Sendable () -> Date
    private var queue: [YapMacHookTrigger] = []
    private var remembered: [String] = []
    private var isFlushing = false

    public init(client: YapMacParityClient, now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.now = now
    }

    public var queuedCount: Int { queue.count }

    /// Sends `trigger` to `mac`, nil when none is in reach.
    public func fire(_ trigger: YapMacHookTrigger, to mac: YapPairedMac?) async -> Outcome {
        // First of all: with the lock on, not even whether this was sent before is said. What is
        // remembered stays, or the same event would run twice once the lock is off.
        guard !client.privacyLocked else { return .dropped(.privacyLocked) }
        guard trigger.isValid else { return .dropped(.invalid) }
        guard !remembered.contains(trigger.eventID) else { return .duplicate }
        // Remembered before it is sent: a second tap while the first is on its way is the same tap.
        remember(trigger.eventID)
        guard let mac else { return keep(trigger, after: .unreachable) }
        do {
            return .delivered(try await client.fireHook(trigger, on: mac))
        } catch {
            let failure = error is CancellationError ? .timeout : YapMacParityExtraFailure(error)
            return failure.isTransient ? keep(trigger, after: failure) : drop(trigger, failure)
        }
    }

    /// Sends what is waiting, oldest first, until the Mac stops taking it. Returns how many went.
    @discardableResult
    public func flush(to mac: YapPairedMac) async -> Int {
        guard !isFlushing, !client.privacyLocked else { return 0 }
        isFlushing = true
        defer { isFlushing = false }
        forgetStale()
        var sent = 0
        while let next = queue.first {
            do {
                _ = try await client.fireHook(next, on: mac)
                sent += 1
            } catch {
                if error is CancellationError || YapMacParityExtraFailure(error).isTransient { return sent }
                // Refused for good. The Mac will not think differently about it in a minute.
                if YapMacParityExtraFailure(error) == .privacyLocked { return sent }
            }
            queue.removeAll { $0.eventID == next.eventID }
        }
        return sent
    }

    private func keep(_ trigger: YapMacHookTrigger, after failure: YapMacParityExtraFailure) -> Outcome {
        guard trigger.event.waitsForMac else { return drop(trigger, failure) }
        forgetStale()
        queue.append(trigger)
        if queue.count > Self.maxQueued { queue.removeFirst() }
        return .queued
    }

    /// What was dropped may be sent again under the same name.
    private func drop(_ trigger: YapMacHookTrigger, _ failure: YapMacParityExtraFailure) -> Outcome {
        remembered.removeAll { $0 == trigger.eventID }
        return .dropped(failure)
    }

    private func forgetStale() {
        let oldest = now().timeIntervalSince1970 - Self.maxAge
        queue.removeAll { $0.metadata.timestamp < oldest }
    }

    private func remember(_ id: String) {
        remembered.append(id)
        if remembered.count > Self.maxRemembered { remembered.removeFirst() }
    }
}

public extension YapMacParityClient {
    func fireHook(_ trigger: YapMacHookTrigger, on mac: YapPairedMac) async throws -> YapMacHookSummary {
        guard trigger.isValid else { throw YapMacParityExtraFailure.invalid }
        let summary: YapMacHookSummary = try await post(.fireHook, trigger, to: mac)
        guard summary.eventID == trigger.eventID else { throw YapMacParityExtraFailure.badResponse }
        return summary
    }
}

// MARK: - Agent panels

public struct YapMacAgentPanel: Decodable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Decodable, Sendable {
        /// Yap's own, written by the Mac's language model. The only kind that can be run from here.
        case builtIn
        /// Written into the meeting on the Mac by the user's agent.
        case agent
    }

    public var id: String
    public var title: String
    public var kind: Kind
    public var isRunning: Bool
}

public struct YapMacAgentPanelOutput: Decodable, Equatable, Sendable {
    public struct Item: Decodable, Equatable, Sendable {
        public var text: String
        public var detail: String?
        public var checked: Bool?
    }

    public struct Block: Decodable, Equatable, Sendable {
        /// `markdown`, `checklist`, `list`, `facts` or `callout`. Skip what you do not know.
        public var type: String
        public var title: String?
        public var text: String?
        public var items: [Item]
    }

    public var panelID: String
    public var title: String
    public var blocks: [Block]
    public var updatedAt: Double

    public static let maxBlocks = 24
    public static let maxItems = 100
    public static let maxTextCharacters = 8_000

    /// Bounded, whatever a Mac sent.
    var bounded: YapMacAgentPanelOutput {
        var output = self
        output.title = YapParityText.line(title, limit: 120) ?? "Panel"
        output.blocks = blocks.prefix(Self.maxBlocks).map { block in
            var block = block
            block.text = block.text.map { String($0.prefix(Self.maxTextCharacters)) }
            block.items = Array(block.items.prefix(Self.maxItems))
            return block
        }
        return output
    }
}

public struct YapMacAgentPanels: Equatable, Sendable {
    public var panels: [YapMacAgentPanel]
    /// Nil when only the list was asked for, and for a panel with nothing in it yet.
    public var output: YapMacAgentPanelOutput?
}

struct YapMacAgentPanelsRequest: Encodable {
    enum Action: String, Encodable { case list, run, fetch }
    var action: Action
    var meetingID: String?
    var panelID: String?
    var turns: [YapMeetingIntelTurn]?
}

struct YapMacAgentPanelsResponse: Decodable {
    var panels: YapParityLossyList<YapMacAgentPanel>
    var output: YapMacAgentPanelOutput?
}

public extension YapMacParityClient {
    static let maxPanelTurns = 200

    /// The panels of `mac`, with the ones an agent wrote into this meeting when it is named.
    func agentPanels(meetingID: String? = nil, on mac: YapPairedMac) async throws -> [YapMacAgentPanel] {
        try await panels(YapMacAgentPanelsRequest(action: .list, meetingID: meetingID), on: mac).panels
    }

    /// Has the Mac write a panel from the last of what was said: at most `maxPanelTurns` turns.
    func runAgentPanel(
        _ panelID: String, meetingID: String, turns: [YapMeetingIntelTurn], on mac: YapPairedMac
    ) async throws -> YapMacAgentPanelOutput {
        let recent = Array(turns.suffix(Self.maxPanelTurns))
        try YapMeetingIntelRequest(meetingId: meetingID, mode: .quickRecap, turns: recent).validate()
        let answer = try await panels(
            YapMacAgentPanelsRequest(action: .run, meetingID: meetingID, panelID: panelID, turns: recent), on: mac)
        guard let output = answer.output, output.panelID == panelID else { throw YapMacParityExtraFailure.badResponse }
        return output
    }

    /// What was last written in a panel, nil when nothing was.
    func agentPanelOutput(
        _ panelID: String, meetingID: String, on mac: YapPairedMac
    ) async throws -> YapMacAgentPanelOutput? {
        let output = try await panels(
            YapMacAgentPanelsRequest(action: .fetch, meetingID: meetingID, panelID: panelID), on: mac).output
        guard output == nil || output?.panelID == panelID else { throw YapMacParityExtraFailure.badResponse }
        return output
    }

    private func panels(_ request: YapMacAgentPanelsRequest, on mac: YapPairedMac) async throws -> YapMacAgentPanels {
        guard request.action == .list && request.meetingID == nil || YapParityText.id(request.meetingID) != nil,
              request.action == .list || YapParityText.id(request.panelID) != nil
        else { throw YapMacParityExtraFailure.invalid }
        let answer: YapMacAgentPanelsResponse = try await post(.agentPanels, request, to: mac)
        return YapMacAgentPanels(panels: answer.panels.elements, output: answer.output?.bounded)
    }
}
