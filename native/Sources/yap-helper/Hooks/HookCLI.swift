import Foundation

/// `yap hook …`: register, inspect and test local event hooks. Prints JSON on stdout.
/// Hooks added here are always pending until approved in Yap → Settings → Agents.
enum HookCLI {
    static let usage = """
        usage: hook <list|add|remove|enable|disable|on|off|test|logs>
          list
          add --id <id> --event <event> [--event <event> …] --cmd "<command>" [--name "…"] [--timeout <sec>]
              [--cwd <dir>] [--env KEY=VAL …] [--min-duration <sec>] [--min-words <n>] [--app <bundle-id> …]
              [--panel <panel-id> …] [--created-by <agent>] [--allow-when-history-off] [--disabled] [--replace]
              [--action notify|hud|speak|annotate|open …] [--allow-ambient-text] [--cooldown <sec>]
              [--kind <kind> …] [--speaker <name> …] [--min-confidence <0-1>] [--exclude-unsure]
              [--source ambient|meeting|collab|dictation …] [--hours <from>-<to>]
          remove <id>
          enable <id> | disable <id>
          on | off
          test <id> [--event <event>] [--meeting <id>] [--dry-run]
          logs [--limit <n>] [--hook <id>]
        events: \(HookEventType.allCases.map(\.rawValue).joined(separator: ", "))
        """

    static func run(_ args: [String], store: HookStore = HookStore(), history: HookRunHistory = HookRunHistory()) {
        let sub = args.first ?? "list"
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            list(store: store)
        case "add":
            add(rest, store: store)
        case "remove", "rm":
            let id = requireID(rest, "remove")
            mutate(store) { doc in
                guard doc.hooks.contains(where: { $0.id == id }) else { throw HookStoreError(message: "no hook \"\(id)\"") }
                doc.hooks.removeAll { $0.id == id }
            }
            printJSON(["removed": true, "id": id])
        case "enable", "disable":
            let id = requireID(rest, sub)
            let enabled = sub == "enable"
            mutate(store) { doc in
                guard let i = doc.hooks.firstIndex(where: { $0.id == id }) else {
                    throw HookStoreError(message: "no hook \"\(id)\"")
                }
                doc.hooks[i].enabled = enabled
                if enabled { doc.hooks[i].autoDisabledReason = nil }
            }
            printJSON(["id": id, "enabled": enabled])
        case "on", "off":
            let enabled = sub == "on"
            mutate(store) { $0.enabled = enabled }
            Config.persist("hooksEnabled", enabled)
            printJSON(["enabled": enabled, "hooksPath": store.url.path])
        case "test":
            test(rest, store: store, history: history)
        case "logs", "log":
            let limit = max(1, min(500, value(of: "--limit", in: rest).flatMap(Int.init) ?? 20))
            let records = history.recent(limit: limit, hookId: value(of: "--hook", in: rest))
            printJSON(records.map { jsonObject($0) })
        case "help", "--help", "-h":
            print(usage)
        default:
            fail(usage)
        }
    }

    // MARK: list

    private static func list(store: HookStore) {
        let result = store.load()
        var out: [String: Any] = [
            "enabled": result.document.enabled && Config.load().hooksEnabled,
            "hooksPath": store.url.path,
            "hooks": result.document.hooks.map { hook -> Any in
                var obj = jsonObject(hook) as? [String: Any] ?? [:]
                obj["approvalStatus"] = store.approvalStatus(for: hook).rawValue
                obj.removeValue(forKey: "approvalSeal")
                return obj
            },
        ]
        if result.failedClosed {
            out["failedClosed"] = true
            out["error"] = result.error ?? "hooks.json could not be read"
        }
        if result.invalidEntryCount > 0 { out["invalidEntryCount"] = result.invalidEntryCount }
        printJSON(out)
    }

    // MARK: add

    private static func add(_ rest: [String], store: HookStore) {
        guard let id = value(of: "--id", in: rest)?.trimmingCharacters(in: .whitespacesAndNewlines),
              EventHook.isValidID(id)
        else { fail("--id must be a slug of letters, digits, '-', '_' or '.' (max 64)") }
        let eventNames = values(of: "--event", in: rest)
        guard !eventNames.isEmpty else { fail("add needs at least one --event (\(HookEventType.allCases.map(\.rawValue).joined(separator: ", ")))") }
        var events: [HookEventType] = []
        for name in eventNames {
            guard let ev = HookEventType(rawValue: name) else {
                fail("unknown event \"\(name)\". Events: \(HookEventType.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            if !events.contains(ev) { events.append(ev) }
        }
        guard let command = value(of: "--cmd", in: rest) ?? value(of: "--command", in: rest),
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { fail("add needs --cmd \"<command>\"") }

        var env: [String: String] = [:]
        for pair in values(of: "--env", in: rest) {
            guard let eq = pair.firstIndex(of: "="), eq > pair.startIndex else { fail("--env expects KEY=VALUE, got \"\(pair)\"") }
            let key = String(pair[..<eq])
            guard !key.hasPrefix("YAP_") else { fail("--env cannot set YAP_* variables") }
            env[key] = String(pair[pair.index(after: eq)...])
        }
        // GUI apps get a minimal PATH; remember the caller's so `claude`, `codex`, … resolve later.
        if env["PATH"] == nil, let path = ProcessInfo.processInfo.environment["PATH"], !path.isEmpty {
            env["PATH"] = path
        }

        var filter = HookFilter()
        if let raw = value(of: "--min-duration", in: rest) {
            guard let d = Double(raw), d >= 0 else { fail("--min-duration expects seconds") }
            filter.minDurationSeconds = d
        }
        if let raw = value(of: "--min-words", in: rest) {
            guard let w = Int(raw), w >= 0 else { fail("--min-words expects a number") }
            filter.minWordCount = w
        }
        let apps = values(of: "--app", in: rest)
        if !apps.isEmpty { filter.appBundleIDs = apps }
        let panels = values(of: "--panel", in: rest)
        if !panels.isEmpty { filter.panelIds = panels }
        let kinds = values(of: "--kind", in: rest)
        if !kinds.isEmpty { filter.kinds = kinds }
        let speakers = values(of: "--speaker", in: rest)
        if !speakers.isEmpty { filter.speakers = speakers }
        if let raw = value(of: "--min-confidence", in: rest) {
            guard let c = Double(raw), (0...1).contains(c) else { fail("--min-confidence expects 0…1") }
            filter.minConfidence = c
        }
        if rest.contains("--exclude-unsure") { filter.includeUnsure = false }
        let sources = values(of: "--source", in: rest)
        for source in sources where HookEventSource(rawValue: source) == nil {
            fail("unknown --source \"\(source)\" (\(HookEventSource.allCases.map(\.rawValue).joined(separator: ", ")))")
        }
        if !sources.isEmpty { filter.sources = sources }
        if let raw = value(of: "--hours", in: rest) {
            guard let hours = HookHourRange.parse(raw) else { fail("--hours expects <from>-<to> in local hours 0-23, e.g. 23-6") }
            filter.hours = hours
        }

        var actions: [HookActionKind] = []
        for raw in values(of: "--action", in: rest) {
            guard let action = HookActionKind(rawValue: raw) else {
                fail("unknown --action \"\(raw)\" (\(HookActionKind.allCases.map(\.rawValue).joined(separator: ", ")))")
            }
            if !actions.contains(action) { actions.append(action) }
        }
        var cooldown: Double?
        if let raw = value(of: "--cooldown", in: rest) {
            guard let c = Double(raw), c >= 0, c.isFinite else { fail("--cooldown expects seconds") }
            cooldown = c
        }

        var timeout: Int?
        if let raw = value(of: "--timeout", in: rest) {
            guard let t = Int(raw), t > 0 else { fail("--timeout expects whole seconds") }
            let cap = events.map(\.maxTimeoutSeconds).min() ?? 1800
            timeout = min(t, cap)
        }

        let hook = EventHook(
            id: id,
            name: value(of: "--name", in: rest),
            enabled: !rest.contains("--disabled"),
            events: events,
            command: command,
            workingDirectory: value(of: "--cwd", in: rest),
            env: env.isEmpty ? nil : env,
            timeoutSeconds: timeout,
            filter: filter.isEmpty ? nil : filter,
            allowWhenHistoryOff: rest.contains("--allow-when-history-off"),
            actions: actions.isEmpty ? nil : actions,
            allowAmbientText: rest.contains("--allow-ambient-text"),
            cooldownSeconds: cooldown,
            createdBy: value(of: "--created-by", in: rest) ?? ProcessInfo.processInfo.environment["YAP_HOOK_ID"].map { "hook:\($0)" } ?? "cli",
            createdAt: HookClock.now(),
            approvalSeal: nil)
        let replace = rest.contains("--replace")
        mutate(store) { doc in
            if let i = doc.hooks.firstIndex(where: { $0.id == id }) {
                guard replace else {
                    throw HookStoreError(message: "a hook with id \"\(id)\" already exists (use --replace, or a new --id)")
                }
                doc.hooks[i] = hook
            } else {
                doc.hooks.append(hook)
            }
        }
        var obj = jsonObject(hook) as? [String: Any] ?? [:]
        obj.removeValue(forKey: "approvalSeal")
        obj["approvalStatus"] = HookApprovalStatus.pending.rawValue
        printJSON([
            "added": true,
            "hook": obj,
            "hooksPath": store.url.path,
            "message": "Hook \"\(id)\" is pending. Approve it in Yap → Settings → Agents → Event Hooks before it runs.",
        ])
    }

    // MARK: test

    private static func test(_ rest: [String], store: HookStore, history: HookRunHistory) {
        signal(SIGPIPE, SIG_IGN)
        let id = requireID(rest, "test")
        let loaded = store.load()
        if loaded.failedClosed { fail(loaded.error ?? "hooks.json could not be read") }
        guard let hook = loaded.document.hooks.first(where: { $0.id == id }) else { fail("no hook \"\(id)\"") }
        let type: HookEventType
        if let raw = value(of: "--event", in: rest) {
            guard let ev = HookEventType(rawValue: raw) else { fail("unknown event \"\(raw)\"") }
            type = ev
        } else {
            type = hook.events.first ?? .meetingFinalized
        }
        var meetingId: String?
        if let prefix = value(of: "--meeting", in: rest) {
            let sessions = MeetingStore.listSessions()
            let matches = sessions.filter { $0.id == prefix } + sessions.filter { $0.id != prefix && $0.id.hasPrefix(prefix) }
            guard let first = matches.first else { fail("no meeting found matching \"\(prefix)\"") }
            if matches.count > 1 && first.id != prefix { fail("ambiguous meeting prefix \"\(prefix)\"") }
            meetingId = first.id
        }
        let depth = Int(ProcessInfo.processInfo.environment["YAP_HOOK_DEPTH"] ?? "") ?? 0
        let event = HookEngine.makeTestEvent(type: type, meetingId: meetingId, depth: depth)
        let approval = store.approvalStatus(for: hook)
        let filterMatched = HookEngine.filterMatches(hook.filter, context: event.context)
        let yapBin = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let configDir = store.url.deletingLastPathComponent()

        if rest.contains("--dry-run") {
            let wouldRun = approval.isApproved && hook.enabled && hook.autoDisabledReason == nil
                && loaded.document.enabled && Config.load().hooksEnabled && filterMatched
                && hook.events.contains(type) && depth < HookEngine.maxDepth
            let env = HookEngine.environment(
                for: hook, event: event, isTest: true, yapBinaryPath: yapBin, configDirectory: configDir)
            let payload = (try? JSONSerialization.jsonObject(with: HookEnvelope(event: event, hook: hook, isTest: true).encoded())) ?? [:]
            printJSON([
                "wouldRun": wouldRun,
                "filterMatched": filterMatched,
                "subscribed": hook.events.contains(type),
                "approvalStatus": approval.rawValue,
                "event": type.rawValue,
                "env": env.filter { $0.key.hasPrefix("YAP_") || $0.key == "PATH" },
                "payload": payload,
            ])
            return
        }
        let (record, response) = HookEngine.run(
            hook: hook, event: event, isTest: true, runner: PosixHookProcessRunner.shared, yapBinaryPath: yapBin,
            configDirectory: configDir)
        history.append(record)
        var out: [String: Any] = [
            "status": record.status.rawValue,
            "durationMs": record.durationMs,
            "approvalStatus": approval.rawValue,
            "stdout": record.stdoutSnippet ?? "",
            "stderr": record.stderrSnippet ?? "",
        ]
        out["exitCode"] = record.exitCode.map { Int($0) } as Any
        if let hint = record.diagnosticHint { out["diagnosticHint"] = hint }
        if let response {
            // Test runs never act; this shows what a real run would have done.
            let allowed = hook.effectiveActions(for: type)
            out["response"] = [
                "requested": response.kinds.map(\.rawValue).sorted(),
                "wouldApply": response.restricted(to: allowed).kinds.map(\.rawValue).sorted(),
            ]
        }
        printJSON(out)
    }

    // MARK: helpers

    private static func requireID(_ rest: [String], _ verb: String) -> String {
        guard let id = rest.first, !id.hasPrefix("--") else { fail("usage: hook \(verb) <id>") }
        return id
    }

    private static func mutate(_ store: HookStore, _ body: (inout HookStoreDocument) throws -> Void) {
        do {
            try store.mutate(body)
        } catch {
            fail(error.localizedDescription)
        }
    }

    static func values(of flag: String, in args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == flag, i + 1 < args.count {
                out.append(args[i + 1])
                i += 2
            } else {
                i += 1
            }
        }
        return out
    }

    static func jsonObject<T: Encodable>(_ value: T) -> Any {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value), let obj = try? JSONSerialization.jsonObject(with: data) else {
            return [:]
        }
        return obj
    }
}

/// `yap loops …`: list open loops (commitments heard in meetings and ambient), and complete,
/// reopen, or dismiss them. Goes through the running daemon when it is up, so the change shows
/// at once and fires `open_loop.changed`; edits the store directly otherwise.
enum LoopsCLI {
    static let usage = """
        usage: loops <list|complete|reopen|dismiss>
          list [--all] [--limit <n>]
          complete <id> | reopen <id> | dismiss <id>     (an unambiguous id prefix is enough)
        """

    static func run(_ args: [String], url: URL = AmbientOpenLoopStore.defaultURL) {
        let sub = args.first ?? "list"
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            let all = rest.contains("--all")
            let limit = max(1, min(500, value(of: "--limit", in: rest).flatMap(Int.init) ?? 50))
            let loops = AmbientOpenLoopStore.load(from: url).filter { all || !$0.completed }.prefix(limit)
            printJSON(["loops": loops.map(json), "count": loops.count, "path": url.path])
        case "complete", "done", "reopen", "dismiss":
            guard let prefix = rest.first, !prefix.hasPrefix("--") else { fail("usage: loops \(sub) <id>") }
            let loops = AmbientOpenLoopStore.load(from: url)
            let id: String
            switch resolve(prefix, in: loops) {
            case .success(let found): id = found
            case .failure(let error): fail(error.message)
            }
            let change: OpenLoopChange = sub == "reopen" ? .reopened : (sub == "dismiss" ? .dismissed : .completed)
            let command = change == .completed ? "loops-complete" : (change == .reopened ? "loops-reopen" : "loops-dismiss")
            let depth = Int(ProcessInfo.processInfo.environment["YAP_HOOK_DEPTH"] ?? "") ?? 0
            if let resp = MeetingIPC.send(MeetingIPCRequest(command: command, hookDepth: depth, loopId: id)) {
                guard resp.ok else { fail(resp.error ?? "could not update open loop") }
                printJSON(["ok": true, "id": id, "change": change.rawValue, "message": resp.message ?? ""])
                return
            }
            if MeetingIPC.isDaemonListening() { fail("Yap is busy and did not confirm the change. Try again in a moment.") }
            switch change {
            case .completed, .reopened: AmbientOpenLoopStore.setCompleted(id: id, completed: change == .completed, in: url)
            case .dismissed: AmbientOpenLoopStore.delete(id: id, in: url)
            case .created: break
            }
            printJSON(["ok": true, "id": id, "change": change.rawValue, "message": "Updated (Yap is not running)."])
        case "help", "--help", "-h":
            print(usage)
        default:
            fail(usage)
        }
    }

    struct LookupError: Error { var message: String }

    /// Exact id, else a unique prefix.
    static func resolve(_ prefix: String, in loops: [AmbientOpenLoop]) -> Result<String, LookupError> {
        if loops.contains(where: { $0.id == prefix }) { return .success(prefix) }
        let matches = loops.filter { $0.id.hasPrefix(prefix) }
        if matches.count == 1 { return .success(matches[0].id) }
        if matches.isEmpty { return .failure(LookupError(message: "no open loop matching \"\(prefix)\"")) }
        return .failure(LookupError(message: "ambiguous open loop prefix \"\(prefix)\" (\(matches.count) matches)"))
    }

    static func json(_ loop: AmbientOpenLoop) -> [String: Any] {
        var out: [String: Any] = [
            "id": loop.id, "text": loop.text, "completed": loop.completed, "sessionId": loop.sessionId,
            "sessionTitle": loop.sessionTitle, "createdAt": loop.createdAt,
        ]
        if let v = loop.withSpeaker { out["withSpeaker"] = v }
        if let v = loop.spokenAt { out["spokenAt"] = HookClock.string(from: v) }
        if let v = loop.contextSummary { out["contextSummary"] = v }
        if let v = loop.originalText { out["originalText"] = v }
        if let v = loop.completionSource { out["completionSource"] = v.rawValue }
        if let v = loop.suggestedDoneAt { out["suggestedDoneAt"] = v }
        if let v = loop.suggestedDoneSessionId { out["suggestedDoneSessionId"] = v }
        if let v = loop.suggestedDoneTimestampSeconds { out["suggestedDoneTimestampSeconds"] = v }
        if let v = loop.suggestedDoneQuote { out["suggestedDoneQuote"] = v }
        return out
    }
}
