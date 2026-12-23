import Foundation

/// Where a command was typed. Only somebody sitting at a terminal can be taken for the user.
struct CLICaller {
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var isInteractiveTTY: () -> Bool = { isatty(STDIN_FILENO) == 1 }

    /// `YAP_AGENT=1`, or no terminal to type at, means a program is asking, whatever it says of itself.
    var mayBeUser: Bool {
        let mark = (environment["YAP_AGENT"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return ["", "0", "false", "no"].contains(mark) && isInteractiveTTY()
    }
}

/// Reads `--flag value`, `--flag` and plain words.
struct CLIArguments {
    let words: [String]
    private var values: [String: [String]] = [:]

    /// `lists`: flags that take every word up to the next flag, or a comma-separated one.
    init(_ arguments: [String], switches: Set<String> = ["--json", "--all", "--enroll-voice", "--apply-profiles"], lists: Set<String> = []) throws {
        var words: [String] = []
        var i = 0
        while i < arguments.count {
            let argument = arguments[i]
            i += 1
            guard argument.hasPrefix("--") else {
                words.append(argument)
                continue
            }
            if switches.contains(argument) {
                values[argument] = []
                continue
            }
            guard i < arguments.count, !arguments[i].hasPrefix("--") else {
                throw SpeakerSort.Failure(.usage, "\(argument) needs a value")
            }
            if lists.contains(argument) {
                while i < arguments.count, !arguments[i].hasPrefix("--") {
                    values[argument, default: []] += arguments[i].split(separator: ",").map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }.filter { !$0.isEmpty }
                    i += 1
                }
            } else {
                values[argument] = [arguments[i]]
                i += 1
            }
        }
        self.words = words
    }

    func has(_ flag: String) -> Bool { values[flag] != nil }
    func list(_ flag: String) -> [String]? { values[flag] }
    subscript(flag: String) -> String? { values[flag]?.first }

    /// A flag nobody reads is a mistake, and one that is ignored may be the one that mattered.
    func allowing(_ flags: Set<String>) throws -> CLIArguments {
        if let unknown = values.keys.filter({ !flags.contains($0) && $0 != "--json" }).sorted().first {
            throw SpeakerSort.Failure(.usage, "unknown option \(unknown)")
        }
        return self
    }

    /// Who is asking. An agent, with all that comes with being one, unless the user says
    /// `--by user` at a terminal. Leaving `--by` out never gives more rights than using it.
    func actor(_ caller: CLICaller) throws -> SpeakerOperation.Actor {
        guard has("--by") else { return .cli }
        let name = (self["--by"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw SpeakerSort.Failure(.usage, "--by needs a name") }
        if name.lowercased() == "user" { return caller.mayBeUser ? .user : .cli }
        return .agent(String(name.prefix(80)))
    }

    /// Whether a switch that only the user may use was given. Refused, not ignored, for anybody else.
    func userSwitch(_ flag: String, _ actor: SpeakerOperation.Actor) throws -> Bool {
        guard has(flag) else { return false }
        guard !actor.isAgent else {
            throw SpeakerSort.Failure(.refused, "refused: \(flag) is for the user, who has to run this with --by user at a terminal")
        }
        return true
    }
}

struct CLIOutput {
    var json: String
    var text: String

    init<T: Encodable>(_ value: T, text: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        json = String(decoding: try encoder.encode(value), as: UTF8.self)
        self.text = text
    }
}

private func runCLI(_ arguments: [String], _ work: () throws -> CLIOutput) {
    do {
        let output = try work()
        print(arguments.contains("--json") ? output.json : output.text)
        // The running app keeps the open transcripts, words and settings in memory.
        let isRead = ["pending", "queue", "show", "samples", "history", "review", "help", "--help", "-h"].contains(arguments.first ?? "queue")
        if !isRead { _ = MeetingIPC.send(MeetingIPCRequest(command: "reload-data")) }
    } catch {
        fail(error.localizedDescription)
    }
}

// MARK: - yap speakers

enum SpeakersCLI {
    static let usage = """
        usage: speakers <subcommand>
          pending [--all] [--json]                 voices nobody has named yet, in every session
          queue [<session>] [--all] [--json]       the same, or for one session
          show <session>:<cluster> [--json]        one voice, its turns and what was done to it
          samples <session> --cluster <id> [--limit <n>] [--json]
          assign <session>:<cluster> --to "<person>" [--by <agent>|user] [--enroll-voice] [--reason <text>]
                 (or <cluster> --session <session>, or <session> --cluster <id>; --profile <profileId> for --to)
          merge <session> --keep <id> --drop <id> [--by <agent>|user] [--reason <text>]
          skip <session>:<cluster> [--by <agent>|user]
          undo <operationId> [--by <agent>|user]
        Without --by, or without a terminal, an agent is assumed to be asking. What it does waits for the
        user's approval behind a "?" and never trains a Voice ID. "--by user" at a terminal gives a name for
        good, and only --enroll-voice adds the voice to that person's Voice ID. Nobody can say here that a
        voice is the user's own; that is confirmed in Yap.
        """

    static func run(_ arguments: [String]) {
        runCLI(arguments) { try execute(arguments, sort: SpeakerSort(), caller: CLICaller()) }
    }

    private struct QueueReply: Codable {
        var count: Int
        var speakers: [SpeakerQueueItem]
    }

    private struct SamplesReply: Codable {
        var id: String
        var audioPath: String?
        var audioOffsetSeconds: Double?
        var transcriptHash: String
        var samples: [SpeakerQueueItem.Interval]
    }

    /// What a command did, without the transcript its undo keeps.
    struct OperationReply: Codable, Equatable {
        var operationId: String
        var kind: SpeakerOperation.Kind
        var actor: SpeakerOperation.Actor
        var approval: SpeakerOperation.Approval
        var sessionId: String
        var clusterIds: [String]
        var baseTranscriptHash: String
        var transcriptHash: String
        var before: [SpeakerOperation.SpeakerState]
        var after: [SpeakerOperation.SpeakerState]
        var undoes: String?
        var note: String?

        init(_ operation: SpeakerOperation) {
            operationId = operation.operationId
            kind = operation.kind
            actor = operation.actor
            approval = operation.approval
            sessionId = operation.sessionId
            clusterIds = operation.clusterIds
            baseTranscriptHash = operation.baseTranscriptHash
            transcriptHash = operation.resultTranscriptHash
            before = operation.before
            after = operation.after
            undoes = operation.undoes
            note = operation.note
        }
    }

    static func execute(_ arguments: [String], sort: SpeakerSort, caller: CLICaller) throws -> CLIOutput {
        let sub = arguments.first ?? "queue"
        let rest = Array(arguments.dropFirst())
        switch sub {
        case "pending", "queue", "list":
            let args = try CLIArguments(rest).allowing(["--all", "--session"])
            let items = try sort.queue(session: args["--session"] ?? args.words.first, all: args.has("--all"))
            let lines = items.map { item in
                let guess = item.candidates.first.map { " · sounds like \($0.name) (\(Int($0.score * 100))%)" } ?? ""
                return "\(item.id)  \(item.label) [\(item.state.rawValue)]  \(item.turnCount) turns, "
                    + "\(Int(item.cleanSeconds)) s clean\(guess)  — \(item.sessionTitle)"
            }
            return try CLIOutput(
                QueueReply(count: items.count, speakers: items),
                text: lines.isEmpty ? "Every voice has a name." : lines.joined(separator: "\n"))

        case "show":
            let args = try CLIArguments(rest).allowing(["--session", "--cluster"])
            let detail = try sort.show(args.words.first, session: args["--session"], cluster: args["--cluster"])
            let turns = detail.samples.map { "  [\(MeetingFormatting.clock($0.start))] \($0.text ?? "")" }
            return try CLIOutput(
                detail, text: (["\(detail.speaker.id)  \(detail.speaker.label) [\(detail.speaker.state.rawValue)]"] + turns)
                    .joined(separator: "\n"))

        case "samples":
            let args = try CLIArguments(rest).allowing(["--session", "--cluster", "--limit"])
            let limit = args["--limit"].flatMap(Int.init) ?? 20
            let detail = try sort.show(
                args.words.first, session: args["--session"], cluster: args["--cluster"], sampleLimit: max(1, min(500, limit)))
            let reply = SamplesReply(
                id: detail.speaker.id, audioPath: detail.speaker.audioPath, audioOffsetSeconds: detail.speaker.audioOffsetSeconds,
                transcriptHash: detail.speaker.transcriptHash, samples: detail.samples)
            return try CLIOutput(reply, text: detail.samples.map {
                "\(String(format: "%.2f–%.2f", $0.start, $0.end))  \($0.text ?? "")"
            }.joined(separator: "\n"))

        case "assign":
            let args = try CLIArguments(rest).allowing(["--to", "--profile", "--session", "--cluster", "--by", "--reason", "--enroll-voice"])
            let actor = try args.actor(caller)
            return try reply(sort.assign(
                args.words.first, to: args["--to"], profileId: args["--profile"], session: args["--session"],
                cluster: args["--cluster"], by: actor, enrollingVoice: args.userSwitch("--enroll-voice", actor),
                reason: args["--reason"]))

        case "merge":
            let args = try CLIArguments(rest).allowing(["--keep", "--drop", "--session", "--by", "--reason"])
            guard let session = args.words.first ?? args["--session"], let keep = args["--keep"], let drop = args["--drop"] else {
                throw SpeakerSort.Failure(.usage, "usage: speakers merge <session> --keep <id> --drop <id>")
            }
            return try reply(sort.merge(session: session, keep: keep, drop: drop, by: args.actor(caller), reason: args["--reason"]))

        case "skip":
            let args = try CLIArguments(rest).allowing(["--session", "--cluster", "--by", "--reason"])
            return try reply(sort.skip(
                args.words.first, session: args["--session"], cluster: args["--cluster"], by: args.actor(caller),
                reason: args["--reason"]))

        case "undo":
            let args = try CLIArguments(rest).allowing(["--by", "--reason"])
            guard let id = args.words.first else { throw SpeakerSort.Failure(.usage, "usage: speakers undo <operationId>") }
            return try reply(sort.undo(id, by: args.actor(caller), reason: args["--reason"]))

        case "help", "--help", "-h":
            return try CLIOutput(["usage": usage], text: usage)
        default:
            throw SpeakerSort.Failure(.usage, usage)
        }
    }

    private static func reply(_ operation: SpeakerOperation) throws -> CLIOutput {
        let who = operation.after.map(\.label).joined(separator: ", ")
        let note = (operation.approval == .pendingApproval ? " Waiting for the user's approval in Yap." : "")
            + (operation.note.map { " " + $0 } ?? "")
        // An undo is not undone. The same thing is simply done again.
        let by = operation.actor.isAgent ? "" : " --by user"
        let back = operation.kind == .undo ? "" : "\nUndo with: yap speakers undo \(operation.operationId)\(by)"
        return try CLIOutput(
            OperationReply(operation),
            text: "\(operation.kind.rawValue): \(operation.clusterIds.joined(separator: ", ")) → \(who).\(note)\(back)")
    }
}

// MARK: - yap sync

enum SyncCLI {
    static let usage = """
        usage: sync <subcommand>
          history [--json]                          what other devices changed on this Mac
          show <syncId> [--json]                    one sync, item by item (also: review)
          keep <syncId> --items <ids...> [--base-hash <hash>] [--by <agent>|user] [--apply-profiles]
                                                    (also: accept --item <id>)
          revert <syncId> [--items <ids...>] [--reason <text>] [--by <agent>|user]     (also: reject --item <id>)
        --items all takes every item. Without --by, or without a terminal, an agent is assumed to be asking:
        what it thinks of a person is noted for the user, who still decides. The user takes a person's voice
        with "--by user --apply-profiles" at a terminal.
        """

    static func run(_ arguments: [String]) {
        runCLI(arguments) {
            try execute(arguments, ledger: SyncProvenanceLedger(), targets: .files(), caller: CLICaller())
        }
    }

    private struct ItemReply: Codable {
        var item: SyncLedgerItem
        /// Hash of the value on this Mac right now, for `--base-hash`. Nil when it cannot be read.
        var currentHash: String?
    }

    private struct HistoryReply: Codable {
        struct Entry: Codable {
            var syncId: String
            var at: Date
            var peer: SyncPeer
            var trust: SyncTrustTier
            var direction: SyncReceipt.Direction
            var protocolVersion: String
            var status: SyncLedgerItem.Status
            var counts: [String: Int]
            var needsReview: Int
        }

        var count: Int
        var syncs: [Entry]
    }

    private struct ShowReply: Codable {
        var sync: SyncReceipt
        var status: SyncLedgerItem.Status
        var items: [ItemReply]
    }

    static func execute(
        _ arguments: [String], ledger: SyncProvenanceLedger, targets: SyncLedgerTargets, caller: CLICaller
    ) throws -> CLIOutput {
        let sub = arguments.first ?? "history"
        let rest = Array(arguments.dropFirst())
        let lists: Set<String> = ["--items", "--item"]
        switch sub {
        case "history", "list":
            _ = try CLIArguments(rest).allowing([])
            let syncs = try ledger.history().map { sync in
                HistoryReply.Entry(
                    syncId: sync.syncId, at: sync.at, peer: sync.peer, trust: sync.trust, direction: sync.direction,
                    protocolVersion: sync.protocolVersion, status: sync.status,
                    counts: Dictionary(grouping: sync.items, by: \.kind.rawValue).mapValues(\.count),
                    needsReview: sync.items.filter { $0.status == .needsReview }.count)
            }
            let clock = ISO8601DateFormatter()
            let lines = syncs.map { sync in
                let what = sync.counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
                return "\(sync.syncId)  \(clock.string(from: sync.at))  \(sync.peer.name) [\(sync.trust.rawValue)]  \(what)  \(sync.status.rawValue)"
            }
            return try CLIOutput(
                HistoryReply(count: syncs.count, syncs: syncs),
                text: lines.isEmpty ? "No sync has changed anything on this Mac." : lines.joined(separator: "\n"))

        case "show", "review":
            // Never writes, whoever asks.
            let args = try CLIArguments(rest).allowing([])
            let sync = try ledger.show(try syncId(args, sub))
            let items = sync.items.map { ItemReply(item: $0, currentHash: try? SyncProvenanceLedger.hash(targets.current($0))) }
            let lines = sync.items.map { "  \($0.id)  \($0.change.rawValue) \($0.kind.rawValue) \($0.key ?? "(expired)")  \($0.status.rawValue)"
                + ($0.interruptedBy == nil ? "" : " (a decision about it was cut short: decide again)") }
            return try CLIOutput(
                ShowReply(sync: sync, status: sync.status, items: items),
                text: (["\(sync.syncId)  \(sync.peer.name) [\(sync.trust.rawValue)]"] + lines).joined(separator: "\n"))

        case "keep", "accept":
            let args = try CLIArguments(rest, lists: lists).allowing(
                ["--items", "--item", "--base-hash", "--by", "--reason", "--apply-profiles"])
            guard let items = items(args) else {
                throw SpeakerSort.Failure(.usage, "which items? Give --items <ids...>, or --items all")
            }
            let actor = try args.actor(caller)
            return try reply(ledger.keep(
                syncId(args, sub), items: items == ["all"] ? nil : items, by: actor.name, expectedBase: args["--base-hash"],
                reason: args["--reason"], applyingProfiles: args.userSwitch("--apply-profiles", actor), targets: targets))

        case "revert", "reject":
            let args = try CLIArguments(rest, lists: lists).allowing(["--items", "--item", "--base-hash", "--by", "--reason"])
            let items = items(args)
            if sub == "reject", items == nil { throw SpeakerSort.Failure(.usage, "which item? Give --item <id>") }
            return try reply(ledger.revert(
                syncId(args, sub), items: items == ["all"] ? nil : items, by: args.actor(caller).name,
                expectedBase: args["--base-hash"], reason: args["--reason"], targets: targets))

        case "help", "--help", "-h":
            return try CLIOutput(["usage": usage], text: usage)
        default:
            throw SpeakerSort.Failure(.usage, usage)
        }
    }

    private static func syncId(_ args: CLIArguments, _ sub: String) throws -> String {
        guard let id = args.words.first else { throw SpeakerSort.Failure(.usage, "usage: sync \(sub) <syncId>") }
        return id
    }

    private static func items(_ args: CLIArguments) -> [String]? {
        let given = (args.list("--items") ?? []) + (args.list("--item") ?? [])
        return given.isEmpty ? nil : given
    }

    private static func reply(_ outcome: SyncProvenanceLedger.Outcome) throws -> CLIOutput {
        // Asked for something, and none of it happened: that is a failure, with the reason.
        if outcome.applied.isEmpty, outcome.awaitingUser.isEmpty, let why = outcome.skipped.sorted(by: { $0.key < $1.key }).first?.value {
            throw SpeakerSort.Failure(.refused, why)
        }
        var lines = ["\(outcome.syncId): \(outcome.applied.count) done (\(outcome.operationId))"]
        if !outcome.awaitingUser.isEmpty { lines.append("\(outcome.awaitingUser.count) noted; the user still has to approve") }
        lines += outcome.skipped.sorted { $0.key < $1.key }.map { "\($0.key) left alone: \($0.value)" }
        return try CLIOutput(outcome, text: lines.joined(separator: "\n"))
    }
}
