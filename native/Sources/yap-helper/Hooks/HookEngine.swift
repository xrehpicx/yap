import CryptoKit
import Darwin
import Foundation

/// What the Settings UI shows about hooks. Published on the main thread.
struct HookEngineSnapshot: Equatable, Sendable {
    var document = HookStoreDocument()
    var approvals: [String: HookApprovalStatus] = [:]
    var failedClosed = false
    var loadError: String?
    var invalidEntryCount = 0
    var recentRuns: [HookRunRecord] = []
    var runningHookIds: Set<String> = []

    var pendingHooks: [EventHook] { document.hooks.filter { approvals[$0.id]?.isApproved != true } }
    var approvedHooks: [EventHook] { document.hooks.filter { approvals[$0.id]?.isApproved == true } }
    var activeHookCount: Int {
        approvedHooks.filter { $0.enabled && $0.autoDisabledReason == nil }.count
    }
    var hasAnything: Bool { !document.hooks.isEmpty || failedClosed || invalidEntryCount > 0 }
}

/// Runs local hook commands for Yap lifecycle events.
///
/// - Serial FIFO per hook (backlog ≤ 16), at most `maxConcurrent` hooks running at once. A queued
///   event with a `coalesceKey` replaces an older queued one with the same key.
/// - Per-hook `cooldownSeconds` (tracked per coalesce key) drops events quietly, before the breaker.
/// - Actionable hooks (sealed `actions`) may answer with a `{"yap": 1, …}` stdout line; Yap applies
///   the sanitized parts through the `on…` callbacks on the callback queue.
/// - Never runs an unapproved hook (HMAC seal), never runs past `YAP_HOOK_DEPTH` 3.
/// - Circuit breaker: > 12 starts in 60 s or 5 consecutive failures auto-disables the hook.
/// - `meeting.notes_updated` is debounced 10 s and de-duplicated by content hash.
/// - Reloads on `~/.config/yap/` changes and on `reload()` (SIGHUP).
final class HookEngine: @unchecked Sendable {
    static let maxConcurrent = 4
    static let maxBacklogPerHook = 16
    static let maxDepth = 3
    static let rateLimitRuns = 12
    static let rateLimitWindow: TimeInterval = 60
    static let maxConsecutiveFailures = 5
    /// One spoken response per hook per this many seconds.
    static let speakMinInterval: TimeInterval = 120

    let store: HookStore
    let history: HookRunHistory
    private let runner: HookProcessRunning
    private let yapBinaryPath: String
    private let configDirectory: URL
    private let notesDebounce: TimeInterval
    private let watchFilesystem: Bool
    private let callbackQueue: DispatchQueue
    private let clock: @Sendable () -> Date
    private let stateQueue = DispatchQueue(label: "yap.hooks.engine")
    private let workQueue = DispatchQueue(label: "yap.hooks.run", qos: .utility, attributes: .concurrent)

    // State below is touched only on `stateQueue`.
    private var load = HookStoreLoadResult(document: HookStoreDocument())
    private var approvals: [String: HookApprovalStatus] = [:]
    private var hooksEnabledSetting = true
    private var historyEnabledSetting = true
    private var queues: [String: [(hook: EventHook, event: HookEvent)]] = [:]
    /// Last accepted event per hook + coalesce key, for `cooldownSeconds`.
    private var lastAccepted: [String: Date] = [:]
    private var lastSpokeAt: [String: Date] = [:]
    private var running: Set<String> = []
    private var recentStarts: [String: [Date]] = [:]
    private var consecutiveFailures: [String: Int] = [:]
    private var notesPending: [String: (hash: String, notes: String, work: DispatchWorkItem)] = [:]
    private var notesLastHash: [String: String] = [:]
    private var watcher: DispatchSourceFileSystemObject?
    private var watchDebounce: DispatchWorkItem?
    private var lastFileSignature: FileSignature?
    private var inFlightTests = 0

    private let flagLock = NSLock()
    /// Event types with at least one runnable subscriber; read from any thread without touching
    /// `stateQueue` (which may be busy loading hooks or waiting on the Keychain).
    private var _subscribedTypes: Set<HookEventType> = []
    /// Event types with a runnable subscriber that also runs while History is off.
    private var _historyOffTypes: Set<HookEventType> = []

    /// Called on `callbackQueue` (main) whenever hooks, approvals, or recent runs change.
    var onSnapshot: ((HookEngineSnapshot) -> Void)?

    // Response actions, called on `callbackQueue`. Set these before `start`.
    var onNotify: ((HookResponse.Notify, HookActionOrigin) -> Void)?
    var onHUD: ((HookResponse.HUD, HookActionOrigin) -> Void)?
    /// Already rate-limited to once per `speakMinInterval` per hook; the app still decides
    /// whether now is a good moment (not dictating, speaking, recording, or playing audio).
    var onSpeak: ((String, HookActionOrigin) -> Void)?
    /// `loopId` always comes from the event, never from the hook.
    var onAnnotateOpenLoop: ((_ loopId: String, _ contextSummary: String, HookActionOrigin) -> Void)?
    var onOpenURL: ((URL, HookActionOrigin) -> Void)?

    init(
        store: HookStore = HookStore(),
        history: HookRunHistory = HookRunHistory(),
        runner: HookProcessRunning = PosixHookProcessRunner.shared,
        yapBinaryPath: String = Bundle.main.executablePath ?? CommandLine.arguments[0],
        configDirectory: URL? = nil,
        notesDebounce: TimeInterval = 10,
        watchFilesystem: Bool = true,
        callbackQueue: DispatchQueue = .main,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.history = history
        self.runner = runner
        self.yapBinaryPath = yapBinaryPath
        self.configDirectory = configDirectory ?? store.url.deletingLastPathComponent()
        self.notesDebounce = notesDebounce
        self.watchFilesystem = watchFilesystem
        self.callbackQueue = callbackQueue
        self.clock = clock
    }

    deinit {
        watcher?.cancel()
    }

    // MARK: - Lifecycle

    /// Loads `hooks.json` and starts watching the config folder.
    func start(hooksEnabled: Bool, historyEnabled: Bool) {
        stateQueue.async {
            self.hooksEnabledSetting = hooksEnabled
            self.historyEnabledSetting = historyEnabled
            self.reloadLocked()
            if self.watchFilesystem { self.startWatcherLocked() }
        }
    }

    func stop() {
        stateQueue.sync {
            watcher?.cancel()
            watcher = nil
        }
    }

    /// Re-reads `hooks.json` (SIGHUP, file change, or after a write).
    func reload() {
        stateQueue.async { self.reloadLocked() }
    }

    func updateSettings(hooksEnabled: Bool, historyEnabled: Bool) {
        stateQueue.async {
            let changed = self.hooksEnabledSetting != hooksEnabled
            self.hooksEnabledSetting = hooksEnabled
            self.historyEnabledSetting = historyEnabled
            if changed { self.refreshSubscriberCacheLocked() }
        }
    }

    /// Cheap, lock-guarded read used on the dictation hot path before building any payload.
    var hasApprovedDictationHooks: Bool { hasActiveSubscriber(for: .dictationCompleted) }

    /// Like `hasActiveSubscriber(for:)`, but for History-gated events while History may be off.
    func wantsEvent(_ type: HookEventType, historyEnabled: Bool) -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        if historyEnabled || !type.followsHistorySetting { return _subscribedTypes.contains(type) }
        return _historyOffTypes.contains(type)
    }

    /// Blocks until queued and running hooks finish (tests and quit). Returns false on timeout.
    @discardableResult
    func waitUntilIdle(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let idle = stateQueue.sync { running.isEmpty && queues.values.allSatisfy(\.isEmpty) && inFlightTests == 0 }
            if idle { return true }
            usleep(10_000)
        }
        return false
    }

    var currentSnapshot: HookEngineSnapshot {
        stateQueue.sync { makeSnapshotLocked() }
    }

    // MARK: - Emitting events

    func emit(_ event: HookEvent) {
        stateQueue.async { self.dispatchLocked(event) }
    }

    private var isGloballyEnabled: Bool {
        hooksEnabledSetting && load.document.enabled && !load.failedClosed
    }

    private func admitMakimaLocked(_ expected: EventHook, matching commands: [EventHook],
                                 permit: MakimaRunPermit, start: TimeInterval) -> Bool {
        guard isGloballyEnabled, expected.makima != nil, commands.contains(expected),
              running.count < Self.maxConcurrent, !running.contains(expected.id) else { return false }
        // Re-read under the same policy as startup, even inside watcher debounce.
        let fresh = store.load()
        return !fresh.failedClosed && fresh.invalidEntryCount == 0 && fresh.document.enabled &&
            fresh.document == load.document &&
            HookEngineSnapshot(document: fresh.document, approvals: approvals).activeMakimaCommands == commands &&
            store.approvalStatus(for: expected).isApproved && !MakimaTrigger.rules([expected]).isEmpty &&
            (expected.makima?.speaker == nil || permit.voiceProof?.allows(expected.makima?.speaker) == true) &&
            ProcessInfo.processInfo.systemUptime - start < 1 && permit.consume()
    }

    /// Check before accessing the window and again before speaking. Only playback
    /// spends the cooldown. Neither the text nor the window enters a shell job.
    func authorizeMakimaNarration(_ expected: EventHook, matching commands: [EventHook],
                                 permit: MakimaRunPermit, step: MakimaNarrationStep) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        return await withCheckedContinuation { result in
            stateQueue.async {
                guard expected.makima?.action.isNarration == true,
                      self.admitMakimaLocked(expected, matching: commands, permit: permit, start: start),
                      self.checkCooldownLocked(expected, coalesceKey: nil, commit: step == .play) else {
                    result.resume(returning: false)
                    return
                }
                result.resume(returning: step == .scan || !self.tripRateLimitIfNeededLocked(expected))
            }
        }
    }

    /// Only the one sealed command selected for this utterance can run. Never
    /// queue a voice action behind another job, or deliver it to dictation hooks.
    func emitMakima(_ expected: EventHook, matching commands: [EventHook], permit: MakimaRunPermit) {
        let start = ProcessInfo.processInfo.systemUptime
        stateQueue.async {
            guard expected.makima?.action.isNarration == false,
                  self.admitMakimaLocked(expected, matching: commands, permit: permit, start: start) else { return }
            self.dispatchLocked(HookEvent(type: .voiceCommand, data: [
                "ruleId": .string(expected.id), "source": .string("makima")
            ]), makima: expected)
        }
    }

    private func checkCooldownLocked(_ hook: EventHook, coalesceKey: String?, commit: Bool) -> Bool {
        guard let cooldown = hook.cooldownSeconds, cooldown > 0 else { return true }
        let key = hook.id + "\u{1F}" + (coalesceKey ?? "")
        let now = clock()
        if let last = lastAccepted[key], now.timeIntervalSince(last) < cooldown { return false }
        if commit { lastAccepted[key] = now }
        return true
    }

    private func dispatchLocked(_ event: HookEvent, makima: EventHook? = nil) {
        guard isGloballyEnabled else { return }
        for hook in load.document.hooks where hook.enabled && hook.autoDisabledReason == nil
            && hook.events.contains(event.type)
        {
            if let makima {
                guard hook == makima else { continue }
            } else if hook.makima != nil { continue }
            guard Self.filterMatches(hook.filter, context: event.context) else { continue }
            if event.type.followsHistorySetting && !historyEnabledSetting && !hook.allowWhenHistoryOff { continue }
            guard approvals[hook.id]?.isApproved == true else {
                recordSkipLocked(hook: hook, event: event, status: .skippedUnapproved)
                continue
            }
            guard event.depth < Self.maxDepth else {
                recordSkipLocked(hook: hook, event: event, status: .skippedDepth)
                continue
            }
            guard checkCooldownLocked(hook, coalesceKey: event.coalesceKey, commit: true) else { continue }
            var queue = queues[hook.id] ?? []
            if let key = event.coalesceKey, let idx = queue.firstIndex(where: { $0.event.coalesceKey == key }) {
                // Still waiting: the newer occurrence replaces it instead of piling up behind it.
                queue.remove(at: idx)
            }
            guard queue.count < Self.maxBacklogPerHook else {
                recordSkipLocked(hook: hook, event: event, status: .skippedQueueFull)
                continue
            }
            queue.append((hook, event))
            queues[hook.id] = queue
        }
        pumpLocked()
    }

    static func filterMatches(_ filter: HookFilter?, context: HookFilterContext) -> Bool {
        guard let filter else { return true }
        if let min = filter.minDurationSeconds, let duration = context.durationSeconds, duration < min { return false }
        if let min = filter.minWordCount, let words = context.wordCount, words < min { return false }
        if let apps = filter.appBundleIDs, !apps.isEmpty, context.hasAppDimension {
            guard let app = context.appBundleID,
                  apps.contains(where: { $0.caseInsensitiveCompare(app) == .orderedSame })
            else { return false }
        }
        if let panels = filter.panelIds, !panels.isEmpty, let panel = context.panelId, !panels.contains(panel) {
            return false
        }
        if let kinds = filter.kinds, !kinds.isEmpty, let have = context.kinds {
            guard have.contains(where: { k in kinds.contains { $0.caseInsensitiveCompare(k) == .orderedSame } })
            else { return false }
        }
        if let speakers = filter.speakers, !speakers.isEmpty, let have = context.speakers {
            let wanted = Set(speakers.map(normalizedSpeaker))
            guard have.contains(where: { wanted.contains(normalizedSpeaker($0)) }) else { return false }
        }
        if let min = filter.minConfidence, let confidence = context.confidence, confidence < min { return false }
        if filter.includeUnsure == false, context.isUnsure == true { return false }
        if let sources = filter.sources, !sources.isEmpty, let source = context.source {
            guard sources.contains(where: { $0.caseInsensitiveCompare(source.rawValue) == .orderedSame }) else {
                return false
            }
        }
        if let hours = filter.hours {
            let hour = context.localHour ?? Calendar.current.component(.hour, from: Date())
            guard hours.contains(hour: hour) else { return false }
        }
        return true
    }

    /// `Mayank ?` and `mayank` match the same filter entry.
    private static func normalizedSpeaker(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "?")))
            .lowercased()
    }

    private func pumpLocked() {
        while running.count < Self.maxConcurrent {
            // Oldest waiting event first, one run per hook at a time.
            let candidates = queues.filter { !$0.value.isEmpty && !running.contains($0.key) }
            guard let next = candidates.min(by: { $0.value[0].event.timestamp < $1.value[0].event.timestamp }) else {
                return
            }
            var queue = next.value
            let item = queue.removeFirst()
            queues[next.key] = queue
            // Re-check against the latest definition: it may have been edited, disabled or removed.
            guard isGloballyEnabled,
                  let current = load.document.hooks.first(where: { $0.id == item.hook.id }),
                  current.enabled, current.autoDisabledReason == nil, current.events.contains(item.event.type),
                  current.makima == item.hook.makima,
                  approvals[current.id]?.isApproved == true
            else { continue }
            if tripRateLimitIfNeededLocked(current) { continue }
            running.insert(current.id)
            publishLocked()
            let runner = self.runner
            let yapBin = yapBinaryPath
            let configDir = configDirectory
            let history = self.history
            workQueue.async {
                var (record, response) = Self.run(
                    hook: current, event: item.event, isTest: false, runner: runner, yapBinaryPath: yapBin,
                    configDirectory: configDir)
                let allowed = record.status == .succeeded ? current.effectiveActions(for: item.event.type) : []
                let applied = response?.restricted(to: allowed)
                if let applied, !applied.isEmpty { record.responseActions = applied.kinds.map(\.rawValue).sorted() }
                history.append(record)
                self.stateQueue.async {
                    self.finishLocked(hook: current, record: record)
                    if let applied, !applied.isEmpty { self.applyLocked(applied, hook: current, event: item.event) }
                }
            }
        }
    }

    private func finishLocked(hook: EventHook, record: HookRunRecord) {
        running.remove(hook.id)
        Log.info(
            "hook \(hook.id) (\(record.event.rawValue)) → \(record.status.rawValue)"
                + (record.exitCode.map { " exit \($0)" } ?? "") + " in \(record.durationMs) ms")
        if record.status.isFailure {
            let count = (consecutiveFailures[hook.id] ?? 0) + 1
            consecutiveFailures[hook.id] = count
            if count >= Self.maxConsecutiveFailures {
                autoDisableLocked(
                    hookId: hook.id, reason: "Failed \(count) times in a row (last: \(record.status.label.lowercased()))")
            }
        } else if record.status == .succeeded {
            consecutiveFailures[hook.id] = 0
        }
        publishLocked()
        pumpLocked()
    }

    /// Hands a sanitized, approved response to the app. Annotations only ever target the loop the
    /// event was about.
    private func applyLocked(_ response: HookResponse, hook: EventHook, event: HookEvent) {
        let origin = HookActionOrigin(
            hookId: hook.id, hookName: hook.displayName, event: event.type, eventId: event.id)
        if let notify = response.notify, let cb = onNotify { callbackQueue.async { cb(notify, origin) } }
        if let hud = response.hud, let cb = onHUD { callbackQueue.async { cb(hud, origin) } }
        if let text = response.speak, let cb = onSpeak {
            let now = clock()
            if let last = lastSpokeAt[hook.id], now.timeIntervalSince(last) < Self.speakMinInterval {
                Log.info("hook \(hook.id): speak skipped (once per \(Int(Self.speakMinInterval)) s)")
            } else {
                lastSpokeAt[hook.id] = now
                callbackQueue.async { cb(text, origin) }
            }
        }
        if let note = response.annotate, event.type == .openLoopChanged,
           let loopId = event.data["loopId"]?.stringValue, let cb = onAnnotateOpenLoop
        {
            callbackQueue.async { cb(loopId, note.contextSummary, origin) }
        }
        if let url = response.open, let cb = onOpenURL { callbackQueue.async { cb(url, origin) } }
    }

    private func tripRateLimitIfNeededLocked(_ hook: EventHook) -> Bool {
        let now = Date()
        var starts = (recentStarts[hook.id] ?? []).filter { now.timeIntervalSince($0) < Self.rateLimitWindow }
        if starts.count >= Self.rateLimitRuns {
            recentStarts[hook.id] = starts
            autoDisableLocked(hookId: hook.id, reason: "Ran more than \(Self.rateLimitRuns) times in a minute")
            return true
        }
        starts.append(now)
        recentStarts[hook.id] = starts
        return false
    }

    private func autoDisableLocked(hookId: String, reason: String) {
        Log.info("hook \(hookId): circuit breaker tripped (\(reason)); disabled until re-enabled")
        queues[hookId] = []
        if let idx = load.document.hooks.firstIndex(where: { $0.id == hookId }) {
            load.document.hooks[idx].autoDisabledReason = reason
        }
        do {
            try store.mutate { doc in
                if let idx = doc.hooks.firstIndex(where: { $0.id == hookId }) {
                    doc.hooks[idx].autoDisabledReason = reason
                }
            }
            lastFileSignature = FileSignature(url: store.url)
        } catch {
            Log.info("hook \(hookId): could not persist auto-disable (\(error.localizedDescription))")
        }
        refreshSubscriberCacheLocked()
    }

    private func recordSkipLocked(hook: EventHook, event: HookEvent, status: HookRunStatus) {
        let record = HookRunRecord(
            id: UUID().uuidString, hookId: hook.id, hookName: hook.displayName, event: event.type, eventId: event.id,
            startedAt: HookClock.now(), durationMs: 0, exitCode: nil, status: status, stdoutSnippet: nil,
            stderrSnippet: nil,
            diagnosticHint: status == .skippedDepth
                ? "YAP_HOOK_DEPTH reached \(event.depth); hooks triggered by hooks stop at depth \(Self.maxDepth)."
                : (status == .skippedUnapproved ? "Approve this hook in Yap → Settings → Agents." : nil),
            isTestRun: false)
        history.append(record)
        publishLocked()
    }

    // MARK: - Running one hook

    /// Builds the request, runs it, and turns the outcome into a run record. Blocking.
    static func execute(
        hook: EventHook, event: HookEvent, isTest: Bool, runner: HookProcessRunning, yapBinaryPath: String,
        configDirectory: URL
    ) -> HookRunRecord {
        run(
            hook: hook, event: event, isTest: isTest, runner: runner, yapBinaryPath: yapBinaryPath,
            configDirectory: configDirectory
        ).record
    }

    /// `execute`, plus the parsed `{"yap": 1, …}` response of a successful run of a hook that
    /// declares `actions` (unfiltered: callers restrict it to what is approved).
    static func run(
        hook: EventHook, event: HookEvent, isTest: Bool, runner: HookProcessRunning, yapBinaryPath: String,
        configDirectory: URL
    ) -> (record: HookRunRecord, response: HookResponse?) {
        let startedAt = HookClock.now()
        let env = environment(
            for: hook, event: event, isTest: isTest, yapBinaryPath: yapBinaryPath, configDirectory: configDirectory)
        let stdin = HookEnvelope(event: event, hook: hook, isTest: isTest).encoded()
        let request = HookProcessRequest(
            command: hook.command,
            workingDirectory: expandTilde(hook.workingDirectory) ?? Paths.home.path,
            environment: env,
            stdin: stdin,
            timeoutSeconds: Double(event.type.clampedTimeout(hook.timeoutSeconds)))
        let result = runner.run(request)
        let status: HookRunStatus
        if result.launchError != nil {
            status = .launchError
        } else if result.timedOut {
            status = .timedOut
        } else if result.exitCode == 0 {
            status = .succeeded
        } else {
            status = .failed
        }
        var hint: String?
        if let launch = result.launchError {
            hint = launch
        } else if result.timedOut {
            hint = "Killed after \(event.type.clampedTimeout(hook.timeoutSeconds)) s (timeoutSeconds)."
        } else if result.exitCode == 127 {
            hint = "Command not found (exit 127). PATH was: \(env["PATH"] ?? "")"
        } else if let sig = result.terminatingSignal {
            hint = "Terminated by signal \(sig)."
        }
        // Real output for sensitive events may echo what someone said, so it is never stored. Test
        // runs use fixed sample text, so their output is kept to help debugging.
        let dropStdout = event.type.isSensitive && !isTest
        let response = status == .succeeded && !(hook.actions ?? []).isEmpty
            ? HookResponse.parse(stdout: result.stdoutTail.isEmpty ? result.stdout : result.stdoutTail) : nil
        var record = HookRunRecord(
            id: UUID().uuidString, hookId: hook.id, hookName: hook.displayName, event: event.type, eventId: event.id,
            startedAt: startedAt, durationMs: result.durationMs, exitCode: result.exitCode, status: status,
            stdoutSnippet: dropStdout ? nil : (result.stdout.isEmpty ? nil : result.stdout),
            stderrSnippet: hook.makima != nil || result.stderr.isEmpty ? nil : result.stderr,
            diagnosticHint: hint, isTestRun: isTest)
        if isTest, let response, !response.isEmpty {
            record.responseActions = response.kinds.map(\.rawValue).sorted()
        }
        return (record, response)
    }

    /// Environment for a hook: a minimal login-ish base, the hook's static env, a robust PATH, and
    /// `YAP_*` identifiers/paths (set last so a hook's env can never spoof them). No human- or
    /// model-authored text (titles, transcripts) is ever put in the environment.
    static func environment(
        for hook: EventHook, event: HookEvent, isTest: Bool, yapBinaryPath: String, configDirectory: URL,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"] {
            if let v = processEnvironment[key] { env[key] = v }
        }
        if env["HOME"] == nil { env["HOME"] = Paths.home.path }
        for (k, v) in hook.env ?? [:] where !k.hasPrefix("YAP_") && k != "PATH" { env[k] = v }

        var path: [String] = []
        func add(_ entries: [String]) {
            for e in entries where !e.isEmpty && !path.contains(e) { path.append(e) }
        }
        add((hook.env?["PATH"] ?? "").split(separator: ":").map(String.init))
        add(AgentSkillManager.defaultBinarySearchPaths(home: Paths.home))
        add(["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        env["PATH"] = path.joined(separator: ":")

        env["YAP_EVENT"] = event.type.rawValue
        env["YAP_EVENT_ID"] = event.id
        env["YAP_HOOK_ID"] = hook.id
        env["YAP_HOOK_DEPTH"] = String(event.depth + 1)
        env["YAP_BIN"] = yapBinaryPath
        env["YAP_CONFIG_DIR"] = configDirectory.path
        env["YAP_IS_TEST"] = isTest ? "1" : "0"
        if let id = event.meetingId { env["YAP_MEETING_ID"] = id }
        if let dir = event.meetingDirectory { env["YAP_MEETING_DIR"] = dir }
        if let p = event.transcriptPath { env["YAP_TRANSCRIPT_PATH"] = p }
        if let p = event.notesPath { env["YAP_NOTES_PATH"] = p }
        if let p = event.panelsPath { env["YAP_PANELS_PATH"] = p }
        return env
    }

    static func expandTilde(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw == "~" { return Paths.home.path }
        if raw.hasPrefix("~/") { return Paths.home.appendingPathComponent(String(raw.dropFirst(2))).path }
        return raw
    }

    // MARK: - Manual tests (Settings "Test" button)

    /// Runs one hook now against the latest meeting (or a fixture), even when it is pending
    /// approval, with `YAP_IS_TEST=1`. Result is delivered on the callback queue.
    func test(hookId: String, eventType: HookEventType? = nil, completion: @escaping (HookRunRecord?) -> Void) {
        stateQueue.async {
            guard let hook = self.load.document.hooks.first(where: { $0.id == hookId }) else {
                self.callbackQueue.async { completion(nil) }
                return
            }
            self.inFlightTests += 1
            let type = eventType ?? hook.events.first ?? .meetingFinalized
            let runner = self.runner
            let yapBin = self.yapBinaryPath
            let configDir = self.configDirectory
            let history = self.history
            self.workQueue.async {
                let event = Self.makeTestEvent(type: type, meetingId: nil)
                let record = Self.execute(
                    hook: hook, event: event, isTest: true, runner: runner, yapBinaryPath: yapBin,
                    configDirectory: configDir)
                history.append(record)
                self.stateQueue.async {
                    self.inFlightTests -= 1
                    self.publishLocked()
                }
                self.callbackQueue.async { completion(record) }
            }
        }
    }

    /// A realistic event for `type`: built from `meetingId` (or the latest finished meeting) when
    /// one exists, else from a fixed fixture.
    static func makeTestEvent(type: HookEventType, meetingId: String?, depth: Int = 0) -> HookEvent {
        var doc: MeetingTranscriptDocument?
        if type.isMeetingScoped {
            if let meetingId {
                doc = MeetingStore.loadTranscript(in: MeetingStore.sessionDirectory(id: meetingId))
            } else if let latest = MeetingStore.listSessions().first(where: { $0.status == .completed }) {
                doc = MeetingStore.loadTranscript(in: URL(fileURLWithPath: latest.directoryPath, isDirectory: true))
            }
        }
        let fixture = doc ?? MeetingTranscriptDocument(
            id: meetingId ?? "test-meeting", title: "Test Meeting", createdAt: HookClock.now(),
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            metrics: MeetingQualityMetadata(durationSeconds: 120, wordCount: 240, speakerCount: 1))
        if let fixture = HookEvent.testFixture(for: type) {
            var event = fixture
            event.depth = depth
            return event
        }
        var event: HookEvent
        switch type {
        case .meetingStarted:
            event = .meetingStarted(
                meetingId: fixture.id, title: fixture.title, captureMode: fixture.captureMode.rawValue,
                languageMode: fixture.languageMode.rawValue, isCollaborative: fixture.collab != nil, resumed: false)
        case .meetingStopped:
            event = .meetingStopped(
                meetingId: fixture.id, title: fixture.title, elapsedSeconds: fixture.metrics.durationSeconds,
                hasNotes: false, queuedForFinalization: true)
        case .meetingFinalized:
            event = .meetingFinalized(doc: fixture, reason: .initial, hasNotes: false, momentCount: 0)
        case .ambientEpisodeFinalized:
            event = .meetingFinalized(doc: fixture, reason: .initial, hasNotes: false, momentCount: 0, ambient: true)
        case .meetingMomentAdded:
            event = .meetingMomentAdded(
                meetingId: fixture.id, momentId: "test-moment", timestampSeconds: 42, clockLabel: "00:42",
                userNote: "Test moment", merged: false, isNoteUpdate: false)
        case .meetingNotesUpdated:
            event = .meetingNotesUpdated(meetingId: fixture.id, notes: "Test notes\n")
        case .dictationCompleted:
            event = .dictationCompleted(
                text: "This is a test dictation from Yap.", appBundleID: "com.apple.TextEdit", delivery: "pasted",
                audioSeconds: 2.4, sent: false)
        case .meetingTodoToggled:
            let item = ChecklistItem(id: "item-test", text: "Test to-do", checked: true)
            event = .meetingTodoToggled(
                meetingId: fixture.id, panelId: "test-panel", blockId: "test-block", item: item, checked: true,
                previousChecked: false)
        case .openLoopChanged, .ambientAlert, .voiceCommand, .dictationAnalyzed, .privacyForgotten:
            preconditionFailure("handled by HookEvent.testFixture")
        }
        event.depth = depth
        return event
    }

    // MARK: - meeting.notes_updated debouncer

    /// Called on every notes save. Hashing and timing happen off the main thread; nothing at all
    /// happens unless an approved, enabled hook subscribes to `meeting.notes_updated`.
    func notesChanged(meetingId: String, notes: String) {
        stateQueue.async {
            guard self.isGloballyEnabled, self.hasActiveSubscriberLocked(.meetingNotesUpdated) else { return }
            let hash = Self.sha256Hex(notes)
            if let pending = self.notesPending[meetingId] {
                pending.work.cancel()
                self.notesPending[meetingId] = nil
            }
            guard self.notesLastHash[meetingId] != hash else { return }
            let work = DispatchWorkItem { [weak self] in self?.fireNotesLocked(meetingId: meetingId) }
            self.notesPending[meetingId] = (hash, notes, work)
            self.stateQueue.asyncAfter(deadline: .now() + self.notesDebounce, execute: work)
        }
    }

    /// Fires a pending `meeting.notes_updated` now (meeting closed or app quitting).
    func flushNotes(meetingId: String? = nil) {
        stateQueue.async {
            let ids = meetingId.map { [$0] } ?? Array(self.notesPending.keys)
            for id in ids where self.notesPending[id] != nil {
                self.notesPending[id]?.work.cancel()
                self.fireNotesLocked(meetingId: id)
            }
        }
    }

    private func fireNotesLocked(meetingId: String) {
        guard let pending = notesPending.removeValue(forKey: meetingId) else { return }
        guard notesLastHash[meetingId] != pending.hash else { return }
        notesLastHash[meetingId] = pending.hash
        dispatchLocked(.meetingNotesUpdated(meetingId: meetingId, notes: pending.notes))
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True when hooks are on and an approved, enabled hook subscribes to `type`. Lets callers skip
    /// building payloads (disk reads) nobody will receive.
    func hasActiveSubscriber(for type: HookEventType) -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return _subscribedTypes.contains(type)
    }

    private func hasActiveSubscriberLocked(_ type: HookEventType) -> Bool {
        load.document.hooks.contains {
            $0.enabled && $0.autoDisabledReason == nil && $0.events.contains(type) && approvals[$0.id]?.isApproved == true
        }
    }

    // MARK: - Mutations from Yap's UI

    func setGloballyEnabled(_ enabled: Bool, completion: ((Error?) -> Void)? = nil) {
        mutate(completion: completion) { $0.enabled = enabled }
    }

    func approve(id: String, completion: ((Error?) -> Void)? = nil) {
        stateQueue.async {
            do {
                try self.store.approve(id: id)
                self.consecutiveFailures[id] = 0
                self.reloadLocked()
                self.callbackQueue.async { completion?(nil) }
            } catch {
                self.callbackQueue.async { completion?(error) }
            }
        }
    }

    func setHookEnabled(id: String, enabled: Bool, completion: ((Error?) -> Void)? = nil) {
        mutate(completion: completion) { doc in
            guard let idx = doc.hooks.firstIndex(where: { $0.id == id }) else { return }
            doc.hooks[idx].enabled = enabled
            if enabled { doc.hooks[idx].autoDisabledReason = nil }
        }
        if enabled {
            stateQueue.async {
                self.consecutiveFailures[id] = 0
                self.recentStarts[id] = []
            }
        }
    }

    func remove(id: String, completion: ((Error?) -> Void)? = nil) {
        mutate(completion: completion) { doc in doc.hooks.removeAll { $0.id == id } }
    }

    func clearHistory() {
        stateQueue.async {
            self.history.clear()
            self.publishLocked()
        }
    }

    private func mutate(completion: ((Error?) -> Void)?, _ body: @escaping (inout HookStoreDocument) -> Void) {
        stateQueue.async {
            do {
                try self.store.mutate { body(&$0) }
                self.reloadLocked()
                self.callbackQueue.async { completion?(nil) }
            } catch {
                self.callbackQueue.async { completion?(error) }
            }
        }
    }

    // MARK: - Loading & publishing

    private func reloadLocked() {
        load = store.load()
        lastFileSignature = FileSignature(url: store.url)
        var next: [String: HookApprovalStatus] = [:]
        for hook in load.document.hooks { next[hook.id] = store.approvalStatus(for: hook) }
        approvals = next
        // Forget breaker state for hooks that no longer exist.
        let ids = Set(load.document.hooks.map(\.id))
        consecutiveFailures = consecutiveFailures.filter { ids.contains($0.key) }
        recentStarts = recentStarts.filter { ids.contains($0.key) }
        lastSpokeAt = lastSpokeAt.filter { ids.contains($0.key) }
        lastAccepted = lastAccepted.filter { entry in ids.contains(where: { entry.key.hasPrefix($0 + "\u{1F}") }) }
        queues = queues.filter { ids.contains($0.key) }
        refreshSubscriberCacheLocked()
        publishLocked()
    }

    private func refreshSubscriberCacheLocked() {
        let types: Set<HookEventType> = isGloballyEnabled
            ? Set(HookEventType.allCases.filter { hasActiveSubscriberLocked($0) }) : []
        let historyOff: Set<HookEventType> = isGloballyEnabled
            ? Set(HookEventType.allCases.filter { type in
                load.document.hooks.contains {
                    $0.enabled && $0.autoDisabledReason == nil && $0.events.contains(type) && $0.allowWhenHistoryOff
                        && approvals[$0.id]?.isApproved == true
                }
            }) : []
        flagLock.lock()
        _subscribedTypes = types
        _historyOffTypes = historyOff
        flagLock.unlock()
    }

    private func makeSnapshotLocked() -> HookEngineSnapshot {
        var doc = load.document
        if !hooksEnabledSetting { doc.enabled = false }
        return HookEngineSnapshot(
            document: doc, approvals: approvals, failedClosed: load.failedClosed, loadError: load.error,
            invalidEntryCount: load.invalidEntryCount, recentRuns: history.recent(limit: 30), runningHookIds: running)
    }

    private func publishLocked() {
        guard let onSnapshot else { return }
        let snapshot = makeSnapshotLocked()
        callbackQueue.async { onSnapshot(snapshot) }
    }

    // MARK: - Watching ~/.config/yap/

    private struct FileSignature: Equatable {
        var inode: UInt64
        var mtimeSec: Int
        var mtimeNsec: Int
        var size: Int64
        var mode: UInt16

        init?(url: URL) {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            inode = UInt64(st.st_ino)
            mtimeSec = st.st_mtimespec.tv_sec
            mtimeNsec = st.st_mtimespec.tv_nsec
            size = Int64(st.st_size)
            mode = UInt16(st.st_mode)
        }
    }

    private func startWatcherLocked() {
        watcher?.cancel()
        try? FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let fd = open(configDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend, .attrib], queue: stateQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.watchDebounce?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let sig = FileSignature(url: self.store.url)
                if sig != self.lastFileSignature {
                    Log.info("hooks: \(self.store.url.lastPathComponent) changed on disk; reloading")
                    self.reloadLocked()
                }
            }
            self.watchDebounce = work
            self.stateQueue.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }
}
