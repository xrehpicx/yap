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
        let record = HookEngine.execute(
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
