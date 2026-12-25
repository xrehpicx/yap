import Foundation

enum MakimaCLI {
    static let usage = """
    yap makima status    (local listener and recent outcomes, no transcripts)
    yap makima list
    yap makima speakers    (enrolled Voice IDs)
    yap makima add --id ID --phrase "open calendar" --app Calendar [--match exact|semantic] [--threshold 0.90] [--require-wake] [--speaker me|ID|anyone] [--replace]
        Choose one fixed action: --app NAME, --shortcut NAME, --url HTTPS_URL, --narrate-screen, --speak "text" or --cmd "shell command".
    yap makima test "launch calendar"    (match only, includes pending proposals)
    yap makima enable|disable|remove ID
    Say the whole phrase alone. Add --require-wake to require “Hey Makima” for this command.
    Approve new or changed commands in Settings → Read Aloud & MAKIMA → Manage Commands.
    """

    static func run(_ args: [String]) {
        if ["help", "-h", "--help"].contains(args.first ?? "") { print(usage); return }
        do { printJSON(try perform(args, store: .makimaCommands)) }
        catch { fail(error.localizedDescription) }
    }

    static func perform(_ args: [String], store: HookStore,
                        profiles: () -> [MakimaSpeaker.Profile] = { SpeakerVoiceprintStore.load() }) throws -> [String: Any] {
        let sub = args.first ?? "list"
        let rest = Array(args.dropFirst())
        let badUsage = HookStoreError(message: usage)
        if sub == "speakers" {
            guard rest.isEmpty else { throw badUsage }
            return ["speakers": MakimaSpeaker.available(in: profiles()).map { entry -> [String: Any] in
                ["id": entry.id, "name": entry.name, "isSelf": entry.isSelfProfile]
            }]
        }
        if sub == "status" {
            guard rest.isEmpty else { throw badUsage }
            guard let reply = MeetingIPC.send(.init(command: "makima-status")), reply.ok,
                  let data = reply.message?.data(using: .utf8),
                  let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw HookStoreError(message: "MAKIMA status unavailable. Start or update Yap.")
            }
            return status
        }
        let current = store.load()
        guard !current.failedClosed, current.invalidEntryCount == 0 else {
            throw HookStoreError(message: current.error ?? "Fix invalid MAKIMA commands before continuing.")
        }
        let hooks = current.document.hooks
        switch sub {
        case "list":
            guard rest.isEmpty else { throw badUsage }
            return ["commands": hooks.compactMap { hook -> [String: Any]? in
                guard let t = hook.makima else { return nil }
                var row: [String: Any] = ["id": hook.id, "phrase": t.phrase, "match": t.mode.rawValue, "threshold": t.threshold,
                        "requiresWake": t.requiresWake, "action": t.action.rawValue, "value": t.value,
                        "enabled": hook.enabled && hook.autoDisabledReason == nil,
                        "approval": store.approvalStatus(for: hook).rawValue]
                if let speaker = t.speaker {
                    row["speaker"] = ["id": speaker.id, "isSelf": speaker.isSelf] as [String: Any]
                }
                return row
            }]
        case "test":
            guard rest.count == 1 else { throw badUsage }
            guard let match = MakimaMatcher.match(rest[0], rules: MakimaTrigger.rules(hooks)),
                  let selected = hooks.first(where: { $0.id == match.id }) else {
                return ["dryRun": true, "matched": false]
            }
            return ["dryRun": true, "matched": true, "id": match.id, "score": match.score,
                    "speakerRequired": selected.makima?.speaker != nil, "speakerVerified": false,
                    "approval": store.approvalStatus(for: selected).rawValue]
        case "add":
            var options: [String: String] = [:]
            var iter = rest.makeIterator()
            let flags: [String: MakimaTrigger.Action] = ["--app": .app, "--shortcut": .shortcut, "--url": .url, "--cmd": .shell,
                                                       "--narrate-screen": .narrateScreen, "--speak": .speak]
            while let flag = iter.next() {
                guard options[flag] == nil else { throw badUsage }
                if flag == "--narrate-screen" { options[flag] = ""; continue }
                if flag == "--replace" || flag == "--require-wake" { options[flag] = "yes"; continue }
                guard flags[flag] != nil || ["--id", "--phrase", "--match", "--threshold", "--speaker"].contains(flag),
                      let value = iter.next() else { throw badUsage }
                options[flag] = value
            }
            let actions = flags.compactMap { key, kind in options[key].map { (kind, $0) } }
            guard actions.count == 1, let action = actions.first,
                  let id = options["--id"], let phrase = options["--phrase"],
                  let mode = MakimaTrigger.Mode(rawValue: options["--match"] ?? "exact"),
                  let threshold = Double(options["--threshold"] ?? String(MakimaMatcher.defaultThreshold)),
                  mode == .semantic || options["--threshold"] == nil else { throw badUsage }
            let prior = hooks.first { $0.id == id }
            guard prior == nil || options["--replace"] != nil else {
                throw HookStoreError(message: "ID already exists. Use --replace to propose an edit.")
            }
            var speaker = prior?.makima?.speaker
            if let choice = options["--speaker"] {
                if choice == "anyone" { speaker = nil }
                else {
                    let candidates = MakimaSpeaker.available(in: profiles()).filter {
                        choice == "me" ? $0.isSelfProfile : $0.id == choice
                    }
                    guard candidates.count == 1, let profile = candidates.first else {
                        throw HookStoreError(message: "Choose an enrolled Voice ID from yap makima speakers.")
                    }
                    speaker = MakimaSpeaker(profile)
                }
            }
            let trigger = MakimaTrigger(phrase: phrase, mode: mode, threshold: threshold,
                                      requiresWake: options["--require-wake"] != nil, action: action.0,
                                      value: action.1, speaker: speaker)
            try store.saveMakima(trigger, id: id, replacing: prior, approve: false)
            return ["id": id, "approval": "pending", "review": "Settings → Read Aloud & MAKIMA → Manage Commands"]
        case "enable", "disable", "remove":
            guard rest.count == 1, let id = rest.first else { throw badUsage }
            try store.mutate { doc in
                guard let index = doc.hooks.firstIndex(where: { $0.id == id }) else {
                    throw HookStoreError(message: "Unknown MAKIMA command.")
                }
                if sub == "remove" { doc.hooks.remove(at: index) }
                else {
                    doc.hooks[index].enabled = sub == "enable"
                    if sub == "enable" { doc.hooks[index].autoDisabledReason = nil }
                }
            }
            return ["id": id, "operation": sub]
        default: throw badUsage
        }
    }
}
