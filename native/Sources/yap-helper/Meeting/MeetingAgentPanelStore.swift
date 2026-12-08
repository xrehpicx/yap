import Darwin
import Foundation

/// Reads and writes a meeting's agent panels.
///
/// - `agent_panels.json` is written only by the CLI (`yap meeting panel …`), under the sidecar
///   `.agent_panels.lock`, via temp file + `rename()`.
/// - `agent_panel_state.json` is written only by the app (check-offs, collapsed panels), under
///   `.agent_panel_state.lock`.
/// Lock files are never unlinked.
enum MeetingAgentPanelStore {
    static let panelsFileName = "agent_panels.json"
    static let panelsLockName = ".agent_panels.lock"
    static let stateFileName = "agent_panel_state.json"
    static let stateLockName = ".agent_panel_state.lock"

    struct StoreError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static func panelsURL(in dir: URL) -> URL { dir.appendingPathComponent(panelsFileName) }
    static func stateURL(in dir: URL) -> URL { dir.appendingPathComponent(stateFileName) }

    // MARK: Reading (app: lenient, clamped)

    /// The surface the app may draw, or nil when missing, oversized, or unreadable (zero chrome).
    static func loadSurface(in dir: URL) -> MeetingAgentSurface? {
        let url = panelsURL(in: dir)
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        guard Int(st.st_size) <= MeetingAgentSurface.maxFileBytes else {
            Log.info("agent panels: ignoring \(url.path) (\(st.st_size) bytes > \(MeetingAgentSurface.maxFileBytes))")
            return nil
        }
        guard let data = FileManager.default.contents(atPath: url.path), !data.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(MeetingAgentSurface.self, from: data).clamped()
        } catch {
            Log.info("agent panels: could not parse \(url.lastPathComponent) in \(dir.lastPathComponent)")
            return nil
        }
    }

    static func loadState(in dir: URL) -> MeetingAgentPanelState {
        let url = stateURL(in: dir)
        guard let data = FileManager.default.contents(atPath: url.path), !data.isEmpty,
              let state = try? JSONDecoder().decode(MeetingAgentPanelState.self, from: data)
        else { return MeetingAgentPanelState() }
        return state
    }

    // MARK: Agent writes (CLI)

    /// Replaces every panel. Validates limits and stamps `updatedAt` / `source.updatedAt`.
    static func set(_ surface: MeetingAgentSurface, in dir: URL, agent: String? = nil, now: String = HookClock.now()) throws
        -> MeetingAgentSurface
    {
        try requireMeetingFolder(dir)
        return try SidecarFileLock.withExclusiveLock(at: dir.appendingPathComponent(panelsLockName)) {
            var next = surface
            next.schemaVersion = MeetingAgentSurface.currentSchemaVersion
            next.updatedAt = now
            for i in next.panels.indices { stamp(&next.panels[i], agent: agent, now: now) }
            try next.validateForWrite()
            try writeSurface(next, in: dir)
            return next
        }
    }

    /// Updates panels in place by `id` and appends new ones.
    static func upsert(_ panels: [AgentPanel], in dir: URL, agent: String? = nil, now: String = HookClock.now()) throws
        -> MeetingAgentSurface
    {
        try requireMeetingFolder(dir)
        guard !panels.isEmpty else { throw StoreError(message: "no panels to upsert") }
        return try SidecarFileLock.withExclusiveLock(at: dir.appendingPathComponent(panelsLockName)) {
            var surface = try readSurfaceStrict(in: dir) ?? MeetingAgentSurface(updatedAt: now)
            for var panel in panels {
                stamp(&panel, agent: agent, now: now)
                if let idx = surface.panels.firstIndex(where: { $0.id == panel.id }) {
                    surface.panels[idx] = panel
                } else {
                    surface.panels.append(panel)
                }
            }
            surface.schemaVersion = MeetingAgentSurface.currentSchemaVersion
            surface.updatedAt = now
            try surface.validateForWrite()
            try writeSurface(surface, in: dir)
            return surface
        }
    }

    /// Removes one panel, or everything (both files) when `panelId` is nil or nothing is left.
    @discardableResult
    static func remove(panelId: String?, in dir: URL, now: String = HookClock.now()) throws -> MeetingAgentSurface? {
        try SidecarFileLock.withExclusiveLock(at: dir.appendingPathComponent(panelsLockName)) {
            guard let panelId else {
                removeAll(in: dir)
                return nil
            }
            guard var surface = try readSurfaceStrict(in: dir) else {
                throw StoreError(message: "this meeting has no agent panels")
            }
            guard surface.panels.contains(where: { $0.id == panelId }) else {
                throw StoreError(message: "no panel \"\(panelId)\" in this meeting")
            }
            surface.panels.removeAll { $0.id == panelId }
            if surface.panels.isEmpty {
                removeAll(in: dir)
                return nil
            }
            surface.updatedAt = now
            try writeSurface(surface, in: dir)
            return surface
        }
    }

    /// Sets an item's agent-side `checked` (which, by the 3-way rule, overrides older user state).
    static func check(panelId: String, itemId: String, checked: Bool, in dir: URL, now: String = HookClock.now()) throws
        -> ChecklistItem
    {
        try SidecarFileLock.withExclusiveLock(at: dir.appendingPathComponent(panelsLockName)) {
            guard var surface = try readSurfaceStrict(in: dir) else {
                throw StoreError(message: "this meeting has no agent panels")
            }
            guard let p = surface.panels.firstIndex(where: { $0.id == panelId }) else {
                throw StoreError(message: "no panel \"\(panelId)\" in this meeting")
            }
            for b in surface.panels[p].blocks.indices {
                guard case .checklist(var list) = surface.panels[p].blocks[b],
                      let i = list.items.firstIndex(where: { $0.id == itemId })
                else { continue }
                list.items[i].checked = checked
                let item = list.items[i]
                surface.panels[p].blocks[b] = .checklist(list)
                surface.panels[p].source?.updatedAt = now
                surface.updatedAt = now
                try writeSurface(surface, in: dir)
                return item
            }
            throw StoreError(message: "no checklist item \"\(itemId)\" in panel \"\(panelId)\"")
        }
    }

    private static func stamp(_ panel: inout AgentPanel, agent: String?, now: String) {
        let name = agent ?? panel.source?.agent ?? "agent"
        panel.source = AgentPanelSource(agent: name, updatedAt: now)
        panel.title = panel.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func requireMeetingFolder(_ dir: URL) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw StoreError(message: "meeting folder not found: \(dir.path)")
        }
    }

    /// Strict read for writers: a corrupt file is an error (never silently replaced by an upsert).
    static func readSurfaceStrict(in dir: URL) throws -> MeetingAgentSurface? {
        let url = panelsURL(in: dir)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw StoreError(message: "cannot read \(url.path)")
        }
        if data.isEmpty { return nil }
        do {
            return try JSONDecoder().decode(MeetingAgentSurface.self, from: data)
        } catch {
            throw StoreError(
                message: "\(url.lastPathComponent) is not valid (\(error.localizedDescription)); use `panel set` to replace it")
        }
    }

    private static func writeSurface(_ surface: MeetingAgentSurface, in dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(surface)
        data.append(0x0A)
        guard data.count <= MeetingAgentSurface.maxFileBytes else {
            throw StoreError(
                message: "agent_panels.json would be \(data.count) bytes (max \(MeetingAgentSurface.maxFileBytes))")
        }
        try AtomicFileWriter.write(data, to: panelsURL(in: dir), mode: 0o600)
    }

    private static func removeAll(in dir: URL) {
        unlink(panelsURL(in: dir).path)
        _ = try? SidecarFileLock.withExclusiveLock(at: dir.appendingPathComponent(stateLockName)) {
            unlink(stateURL(in: dir).path)
        }
    }

    // MARK: App writes (interactive state)

    /// Read-modify-write of `agent_panel_state.json` under its lock, so concurrent toggles merge.
    @discardableResult
    static func updateState(in dir: URL, _ body: (inout MeetingAgentPanelState) -> Void) throws -> MeetingAgentPanelState {
        try SidecarFileLock.withExclusiveLock(at: dir.appendingPathComponent(stateLockName)) {
            var state = loadState(in: dir)
            body(&state)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var data = try encoder.encode(state)
            data.append(0x0A)
            try AtomicFileWriter.write(data, to: stateURL(in: dir), mode: 0o600)
            return state
        }
    }

    // MARK: CLI input parsing

    /// Accepts a single panel object, `{ "panels": [...] }`, or `[panel, ...]`.
    static func decodePanelsInput(_ data: Data) throws -> [AgentPanel] {
        guard data.count <= MeetingAgentSurface.maxFileBytes else {
            throw StoreError(message: "input is \(data.count) bytes (max \(MeetingAgentSurface.maxFileBytes))")
        }
        let decoder = JSONDecoder()
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw StoreError(message: "input is not valid JSON")
        }
        do {
            if object is [Any] {
                return try decoder.decode([AgentPanel].self, from: data)
            }
            if let dict = object as? [String: Any], dict["panels"] != nil {
                return try decoder.decode(MeetingAgentSurface.self, from: data).panels
            }
            return [try decoder.decode(AgentPanel.self, from: data)]
        } catch let error as DecodingError {
            throw StoreError(message: "invalid panel JSON: \(describe(error))")
        }
    }

    static func describe(_ error: DecodingError) -> String {
        func path(_ ctx: DecodingError.Context) -> String {
            let p = ctx.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            return p.isEmpty ? "" : " at \(p)"
        }
        switch error {
        case .keyNotFound(let key, let ctx): return "missing \"\(key.stringValue)\"\(path(ctx))"
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx), .dataCorrupted(let ctx):
            return "\(ctx.debugDescription)\(path(ctx))"
        @unknown default: return error.localizedDescription
        }
    }
}

// MARK: - Live watcher

/// Watches one meeting folder while its review is on screen and publishes panel/state changes.
/// `notes.md` autosaves also touch the folder; a `stat()` signature check on the two panel files
/// means those never cause a JSON decode.
final class MeetingPanelWatcher: @unchecked Sendable {
    typealias Handler = (_ meetingId: String, _ surface: MeetingAgentSurface?, _ state: MeetingAgentPanelState) -> Void

    private let ioQueue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let directoryForId: (String) -> URL
    private let debounce: TimeInterval
    private let handler: Handler
    private let lock = NSLock()

    // Guarded by `ioQueue`.
    private var source: DispatchSourceFileSystemObject?
    private var meetingId: String?
    private var signature: [FileSig?] = [nil, nil]
    private var pending: DispatchWorkItem?
    /// Written on `ioQueue`, read from the callback queue; guarded by `lock`.
    private var _generation: UInt64 = 0
    private var _decodeCount = 0

    private var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }

    private func bumpGeneration() {
        lock.lock()
        _generation &+= 1
        lock.unlock()
    }

    private struct FileSig: Equatable {
        var inode: UInt64
        var sec: Int
        var nsec: Int
        var size: Int64

        init?(_ url: URL) {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            inode = UInt64(st.st_ino)
            sec = st.st_mtimespec.tv_sec
            nsec = st.st_mtimespec.tv_nsec
            size = Int64(st.st_size)
        }
    }

    /// Number of JSON decodes performed (tests use it to prove `notes.md` writes are ignored).
    var decodeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _decodeCount
    }

    init(
        ioQueue: DispatchQueue = DispatchQueue(label: "yap.meeting.panels.watch", qos: .utility),
        callbackQueue: DispatchQueue = .main,
        debounce: TimeInterval = 0.15,
        directoryForId: @escaping (String) -> URL = { MeetingStore.sessionDirectory(id: $0) },
        handler: @escaping Handler
    ) {
        self.ioQueue = ioQueue
        self.callbackQueue = callbackQueue
        self.debounce = debounce
        self.directoryForId = directoryForId
        self.handler = handler
    }

    deinit { source?.cancel() }

    var watchedMeetingId: String? { ioQueue.sync { meetingId } }

    /// Starts watching `id` (publishing its current panels once), or stops when nil.
    func watch(meetingId id: String?) {
        ioQueue.async {
            guard id != self.meetingId || (id != nil && self.source == nil) else { return }
            self.source?.cancel()
            self.source = nil
            self.pending?.cancel()
            self.bumpGeneration()
            self.meetingId = id
            self.signature = [nil, nil]
            guard let id else { return }
            let dir = self.directoryForId(id)
            self.checkLocked(force: true)
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { return }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: self.ioQueue)
            let gen = self.generation
            src.setEventHandler { [weak self] in
                guard let self, self.generation == gen else { return }
                self.pending?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.generation == gen else { return }
                    self.checkLocked(force: false)
                }
                self.pending = work
                self.ioQueue.asyncAfter(deadline: .now() + self.debounce, execute: work)
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            self.source = src
        }
    }

    /// Re-reads now (e.g. after the app itself wrote the state file).
    func refresh() {
        ioQueue.async { self.checkLocked(force: true) }
    }

    private func checkLocked(force: Bool) {
        guard let id = meetingId else { return }
        let dir = directoryForId(id)
        let next = [
            FileSig(MeetingAgentPanelStore.panelsURL(in: dir)), FileSig(MeetingAgentPanelStore.stateURL(in: dir)),
        ]
        guard force || next != signature else { return }
        signature = next
        lock.lock()
        _decodeCount += 1
        lock.unlock()
        let surface = MeetingAgentPanelStore.loadSurface(in: dir)
        var state = MeetingAgentPanelStore.loadState(in: dir)
        if let surface { state.prune(against: surface) }
        let handler = self.handler
        let gen = generation
        callbackQueue.async { [weak self] in
            guard let self, self.generation == gen else { return }
            handler(id, surface, state)
        }
    }
}
