import Darwin
import Foundation

/// `yap meeting panel …`: attach structured panels to a meeting. Writes go straight to disk
/// (no daemon round-trip, no IPC size cap); the open window picks them up live.
enum MeetingPanelCLI {
    static let usage = """
        usage: meeting panel <list|get|set|upsert|remove|check> <meeting-id> …
          list <id>
          get <id> [--panel <panel-id>]                 (user check-offs merged in)
          set <id> [--file <path> | --stdin] [--agent <name>]
          upsert <id> [--file <path> | --stdin] [--agent <name>]
          remove <id> (<panel-id> | --all)
          check <id> <panel-id> <item-id> [--done | --undone]
        """

    static func run(_ args: [String], resolveMeeting: (String) -> MeetingSessionRecord) {
        let sub = args.first ?? ""
        let rest = Array(args.dropFirst())
        guard !["", "help", "--help", "-h"].contains(sub) else {
            print(usage)
            return
        }
        guard let prefix = rest.first, !prefix.hasPrefix("--") else { fail(usage) }
        let record = resolveMeeting(prefix)
        let dir = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
        let after = Array(rest.dropFirst())
        let agent = value(of: "--agent", in: after) ?? agentFromEnvironment()

        do {
            switch sub {
            case "list", "ls":
                let surface = try MeetingAgentPanelStore.readSurfaceStrict(in: dir)
                printJSON([
                    "meetingId": record.id,
                    "panelsPath": MeetingAgentPanelStore.panelsURL(in: dir).path,
                    "updatedAt": surface?.updatedAt as Any,
                    "panels": (surface?.panels ?? []).map { panel -> [String: Any] in
                        [
                            "id": panel.id,
                            "title": panel.title,
                            "blockCount": panel.blocks.count,
                            "source": panel.source.map { HookCLI.jsonObject($0) } as Any,
                            "updatedAt": panel.source?.updatedAt as Any,
                        ]
                    },
                ])
            case "get", "show":
                let surface = try MeetingAgentPanelStore.readSurfaceStrict(in: dir) ?? MeetingAgentSurface(updatedAt: "")
                let state = MeetingAgentPanelStore.loadState(in: dir).pruned(against: surface)
                let merged = surface.merged(with: state)
                if let panelId = value(of: "--panel", in: after) {
                    guard let panel = merged.panels.first(where: { $0.id == panelId }) else {
                        fail("no panel \"\(panelId)\" in meeting \(record.id)")
                    }
                    printEncodable(panel)
                } else {
                    printEncodable(merged)
                }
            case "set":
                let data = try readInput(after)
                let surface = try decodeSurfaceInput(data)
                let written = try MeetingAgentPanelStore.set(surface, in: dir, agent: agent)
                printWriteResult(written, record: record, dir: dir)
            case "upsert":
                let panels = try MeetingAgentPanelStore.decodePanelsInput(try readInput(after))
                let written = try MeetingAgentPanelStore.upsert(panels, in: dir, agent: agent)
                printWriteResult(written, record: record, dir: dir, touched: panels.map(\.id))
            case "remove", "rm":
                if after.contains("--all") {
                    try MeetingAgentPanelStore.remove(panelId: nil, in: dir)
                    printJSON(["meetingId": record.id, "removed": "all"])
                } else {
                    guard let panelId = after.first, !panelId.hasPrefix("--") else {
                        fail("usage: meeting panel remove <id> (<panel-id> | --all)")
                    }
                    let left = try MeetingAgentPanelStore.remove(panelId: panelId, in: dir)
                    printJSON(["meetingId": record.id, "removed": panelId, "remainingPanels": left?.panels.count ?? 0])
                }
            case "check":
                guard after.count >= 2, !after[0].hasPrefix("--"), !after[1].hasPrefix("--") else {
                    fail("usage: meeting panel check <id> <panel-id> <item-id> [--done | --undone]")
                }
                let checked = !after.contains("--undone")
                let item = try MeetingAgentPanelStore.check(panelId: after[0], itemId: after[1], checked: checked, in: dir)
                printJSON(["meetingId": record.id, "panelId": after[0], "itemId": item.id, "checked": item.checked])
            default:
                fail(usage)
            }
        } catch let error as MeetingAgentSurface.ValidationError {
            fail(error.message)
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// `--agent` wins; a hook-run agent is labelled by its hook id.
    private static func agentFromEnvironment() -> String? {
        ProcessInfo.processInfo.environment["YAP_HOOK_ID"].map { "hook:\($0)" }
    }

    private static func readInput(_ args: [String]) throws -> Data {
        if let path = value(of: "--file", in: args) {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let data = FileManager.default.contents(atPath: url.path) else {
                throw MeetingAgentPanelStore.StoreError(message: "cannot read \(url.path)")
            }
            return data
        }
        guard args.contains("--stdin") || isatty(STDIN_FILENO) == 0 else {
            throw MeetingAgentPanelStore.StoreError(message: "pass --file <path> or pipe panel JSON on stdin (--stdin)")
        }
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 64 * 1024), !chunk.isEmpty {
            data.append(chunk)
            if data.count > MeetingAgentSurface.maxFileBytes {
                throw MeetingAgentPanelStore.StoreError(
                    message: "input is larger than \(MeetingAgentSurface.maxFileBytes) bytes")
            }
        }
        guard !data.isEmpty else { throw MeetingAgentPanelStore.StoreError(message: "no JSON on stdin") }
        return data
    }

    /// `set` accepts a whole surface (`{ "panels": [...] }`), an array of panels, or one panel.
    private static func decodeSurfaceInput(_ data: Data) throws -> MeetingAgentSurface {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["panels"] != nil {
            do {
                return try JSONDecoder().decode(MeetingAgentSurface.self, from: data)
            } catch let error as DecodingError {
                throw MeetingAgentPanelStore.StoreError(message: "invalid panel JSON: \(MeetingAgentPanelStore.describe(error))")
            }
        }
        return MeetingAgentSurface(panels: try MeetingAgentPanelStore.decodePanelsInput(data))
    }

    private static func printWriteResult(
        _ surface: MeetingAgentSurface, record: MeetingSessionRecord, dir: URL, touched: [String]? = nil
    ) {
        var out: [String: Any] = [
            "ok": true,
            "meetingId": record.id,
            "panelsPath": MeetingAgentPanelStore.panelsURL(in: dir).path,
            "updatedAt": surface.updatedAt,
            "panels": surface.panels.map(\.id),
        ]
        if let touched { out["upserted"] = touched }
        printJSON(out)
    }

    private static func printEncodable<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { fail("could not encode output") }
        print(String(decoding: data, as: UTF8.self))
    }
}
