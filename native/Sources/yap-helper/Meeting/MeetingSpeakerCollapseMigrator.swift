import Foundation

/// Safe, one-time, idempotent background migrator that upgrades pre-v0.1.41 meetings whose
/// transcripts may contain collapsed multi-speaker turns (long single-speaker segments in
/// collaborative rooms or single-mic/ambient recordings).
///
/// - Persists per-session status in `~/Library/Application Support/yap/Meetings/speaker-split-migration.json`
///   (`version = 1`), so each meeting is evaluated at most once.
/// - Newly finalized meetings on v0.1.41+ are stamped `"migrated"` automatically.
/// - Processes **one meeting at a time**, newest first, on `.utility` QoS after a short launch
///   grace period, backing off cleanly whenever the user is dictating, recording, or running an
///   interactive finalization.
enum MeetingSpeakerCollapseMigrator {
    static let ledgerVersion = 1
    static let ledgerFileName = "speaker-split-migration.json"
    static let collaborativeSegmentThresholdSeconds: Double = 10.0
    static let singleMicSegmentThresholdSeconds: Double = 14.0

    enum EntryStatus: String, Codable, Equatable, Sendable {
        case migrated
        case checkedClean = "checked_clean"
        case skippedNoAudio = "skipped_no_audio"
        case failed
    }

    struct LedgerEntry: Codable, Equatable, Sendable {
        var status: EntryStatus
        var timestamp: String
    }

    struct Ledger: Codable, Equatable, Sendable {
        var version: Int = MeetingSpeakerCollapseMigrator.ledgerVersion
        var entries: [String: LedgerEntry] = [:]
    }

    enum CandidateDecision: Equatable, Sendable {
        case alreadyHandled
        case deferActive
        case skipNoAudio
        case markClean
        case migrate(maxSegmentDuration: Double, threshold: Double, isCollaborative: Bool)
    }

    struct QueuedCandidate: Equatable, Sendable {
        let id: String
        let title: String
        let directory: URL
        let languageMode: MeetingLanguageMode
        let isCollaborative: Bool
        let maxSegmentDuration: Double
        let threshold: Double
    }

    struct ScanReport: Equatable, Sendable {
        var candidates: [QueuedCandidate] = []
        var cleanCount: Int = 0
        var skippedNoAudioCount: Int = 0
        var alreadyHandledCount: Int = 0
        var deferredActiveCount: Int = 0
    }

    private static let ledgerLock = NSLock()

    static func ledgerURL(root: URL = MeetingStore.rootDirectory) -> URL {
        root.appendingPathComponent(ledgerFileName)
    }

    static func loadLedger(root: URL = MeetingStore.rootDirectory) -> Ledger {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return loadLedgerUnlocked(root: root)
    }

    static func saveLedger(_ ledger: Ledger, root: URL = MeetingStore.rootDirectory) {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        saveLedgerUnlocked(ledger, root: root)
    }

    static func recordStatus(
        _ status: EntryStatus,
        for sessionId: String,
        root: URL = MeetingStore.rootDirectory,
        now: Date = Date()
    ) {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        var ledger = loadLedgerUnlocked(root: root)
        if ledger.version < ledgerVersion {
            ledger.version = ledgerVersion
        }
        let iso = ISO8601DateFormatter().string(from: now)
        ledger.entries[sessionId] = LedgerEntry(status: status, timestamp: iso)
        saveLedgerUnlocked(ledger, root: root)
    }

    /// Stamps a newly finalized v0.1.41+ meeting as `"migrated"` so the background migrator never
    /// re-processes it.
    static func stampFinalized(
        sessionId: String,
        root: URL = MeetingStore.rootDirectory,
        now: Date = Date()
    ) {
        recordStatus(.migrated, for: sessionId, root: root, now: now)
    }

    private static func loadLedgerUnlocked(root: URL) -> Ledger {
        let url = ledgerURL(root: root)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Ledger.self, from: data),
              decoded.version >= ledgerVersion
        else {
            return Ledger(version: ledgerVersion, entries: [:])
        }
        return decoded
    }

    private static func saveLedgerUnlocked(_ ledger: Ledger, root: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(ledger) else { return }
        try? data.write(to: ledgerURL(root: root), options: .atomic)
    }

    // MARK: - Candidate Filtering

    /// Returns true if `directory` contains playable or raw audio suitable for re-finalization
    /// (`audio.m4a`/`.wav`, `mic.m4a`/`sys.m4a`, or raw chunks in `mic/`, `sys/`, or `peers/`).
    static func hasPlayableAudio(in directory: URL) -> Bool {
        let fm = FileManager.default
        let directFiles = ["audio.m4a", "audio.wav", "mic.m4a", "mic.wav", "sys.m4a", "sys.wav"]
        for name in directFiles {
            let url = directory.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 256
            {
                return true
            }
        }
        for sub in ["mic", "sys"] {
            let subDir = directory.appendingPathComponent(sub, isDirectory: true)
            if directoryContainsAudioFile(subDir, recursive: false) {
                return true
            }
        }
        let peersDir = directory.appendingPathComponent("peers", isDirectory: true)
        if directoryContainsAudioFile(peersDir, recursive: true) {
            return true
        }
        return false
    }

    private static func directoryContainsAudioFile(_ dir: URL, recursive: Bool) -> Bool {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])
        else { return false }
        for item in items {
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                if recursive && directoryContainsAudioFile(item, recursive: true) {
                    return true
                }
                continue
            }
            let ext = item.pathExtension.lowercased()
            if (ext == "wav" || ext == "m4a") && (values?.fileSize ?? 0) > 256 {
                return true
            }
        }
        return false
    }

    /// Evaluates a single session directory against the ledger, audio presence, and segment
    /// duration thresholds (`>= 10.0 s` for collaborative rooms, `>= 14.0 s` for single-mic /
    /// ambient meetings).
    static func evaluateCandidate(
        sessionId: String,
        document: MeetingTranscriptDocument?,
        summary: MeetingSessionRecord?,
        directory: URL,
        ledger: Ledger
    ) -> CandidateDecision {
        if ledger.version >= ledgerVersion, ledger.entries[sessionId] != nil {
            return .alreadyHandled
        }
        if MeetingStore.isSessionLocked(directory) {
            return .deferActive
        }
        if summary?.isEncrypted == true || AmbientVault.isSessionEncrypted(in: directory) {
            return .deferActive
        }
        // Peer-imported room packages only hold partial local raw chunks (host already finalized).
        if CollabSessionState.blocksLocalFinalize(directory) {
            return .skipNoAudio
        }
        guard let doc = document else {
            if let summary, summary.status != .completed {
                return .deferActive
            }
            return .skipNoAudio
        }
        if doc.status != .completed {
            return .deferActive
        }
        if !hasPlayableAudio(in: directory) {
            return .skipNoAudio
        }

        let isCollaborative = (summary?.isCollaborative == true) || (doc.collab != nil)
        let threshold = isCollaborative
            ? collaborativeSegmentThresholdSeconds
            : singleMicSegmentThresholdSeconds
        let maxSegDur = doc.segments.reduce(0.0) { best, seg in
            max(best, max(0.0, seg.end - seg.start))
        }
        if maxSegDur >= threshold {
            return .migrate(
                maxSegmentDuration: maxSegDur,
                threshold: threshold,
                isCollaborative: isCollaborative)
        }
        return .markClean
    }

    /// Convenience predicate returning `true` iff this meeting should be queued for speaker-collapse
    /// migration right now.
    static func needsSpeakerCollapseMigration(
        document: MeetingTranscriptDocument?,
        summary: MeetingSessionRecord?,
        directory: URL,
        ledger: Ledger = Ledger()
    ) -> Bool {
        let sessionId = document?.id ?? summary?.id ?? directory.lastPathComponent
        if case .migrate = evaluateCandidate(
            sessionId: sessionId,
            document: document,
            summary: summary,
            directory: directory,
            ledger: ledger)
        {
            return true
        }
        return false
    }

    /// Scans `root` newest-first, immediately marking clean and no-audio sessions in the ledger
    /// (zero compute), and returns the ordered list of sessions that need refinalization.
    static func scanAndQueue(
        root: URL = MeetingStore.rootDirectory,
        activeSessionId: String? = nil,
        activeFinalizingIds: Set<String> = [],
        now: Date = Date()
    ) -> ScanReport {
        let sessions = MeetingStore.listSessions(
            root: root,
            activeSessionId: activeSessionId,
            activeFinalizingIds: activeFinalizingIds)
        var ledger = loadLedger(root: root)
        var ledgerDirty = false
        let iso = ISO8601DateFormatter().string(from: now)
        var report = ScanReport()

        for summary in sessions {
            let id = summary.id
            if id == activeSessionId || activeFinalizingIds.contains(id) {
                report.deferredActiveCount += 1
                continue
            }
            let dir = URL(fileURLWithPath: summary.directoryPath, isDirectory: true)
            if ledger.version >= ledgerVersion, ledger.entries[id] != nil {
                report.alreadyHandledCount += 1
                continue
            }
            let doc = summary.isEncrypted ? nil : MeetingStore.loadTranscript(in: dir)
            let decision = evaluateCandidate(
                sessionId: id,
                document: doc,
                summary: summary,
                directory: dir,
                ledger: ledger)
            switch decision {
            case .alreadyHandled:
                report.alreadyHandledCount += 1
            case .deferActive:
                report.deferredActiveCount += 1
            case .skipNoAudio:
                ledger.entries[id] = LedgerEntry(status: .skippedNoAudio, timestamp: iso)
                ledgerDirty = true
                report.skippedNoAudioCount += 1
            case .markClean:
                ledger.entries[id] = LedgerEntry(status: .checkedClean, timestamp: iso)
                ledgerDirty = true
                report.cleanCount += 1
            case .migrate(let maxDur, let threshold, let isCollab):
                report.candidates.append(QueuedCandidate(
                    id: id,
                    title: doc?.title ?? summary.title,
                    directory: dir,
                    languageMode: doc?.languageMode ?? summary.languageMode,
                    isCollaborative: isCollab,
                    maxSegmentDuration: maxDur,
                    threshold: threshold))
            }
        }

        if ledgerDirty {
            saveLedger(ledger, root: root)
        }
        return report
    }
}

/// Coordinates gentle, one-at-a-time background migration on `.utility` QoS after app launch.
final class MeetingSpeakerCollapseMigrationRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var _isActivelyRefinalizing = false

    /// True only while a background `meeting-finalize` refinalization is actively executing.
    var isActivelyRefinalizing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isActivelyRefinalizing
    }

    private func setActivelyRefinalizing(_ active: Bool) -> Bool {
        lock.lock()
        let changed = _isActivelyRefinalizing != active
        _isActivelyRefinalizing = active
        lock.unlock()
        return changed
    }

    func start(
        root: URL = MeetingStore.rootDirectory,
        initialDelaySeconds: TimeInterval = 8.0,
        busyBackoffSeconds: TimeInterval = 10.0,
        betweenMeetingsDelaySeconds: TimeInterval = 2.0,
        configProvider: @escaping @Sendable () async -> Config,
        isBusy: @escaping @Sendable () async -> Bool,
        activeSessionIDs: @escaping @Sendable () async -> (active: String?, finalizing: Set<String>),
        onSessionMigrated: @escaping @Sendable (String) async -> Void,
        onActivityChange: (@Sendable (Bool) async -> Void)? = nil,
        refinalize: (@Sendable (MeetingSpeakerCollapseMigrator.QueuedCandidate, Config) async -> Bool)? = nil
    ) {
        lock.lock()
        if task != nil {
            lock.unlock()
            return
        }
        let runnerTask = Task.detached(priority: .utility) { [weak self] in
            if initialDelaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(initialDelaySeconds * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }

            let activeInfo = await activeSessionIDs()
            let report = MeetingSpeakerCollapseMigrator.scanAndQueue(
                root: root,
                activeSessionId: activeInfo.active,
                activeFinalizingIds: activeInfo.finalizing)
            Log.info(
                "migration: speaker-split scan complete — \(report.candidates.count) queued, "
                + "\(report.cleanCount) checked_clean, \(report.skippedNoAudioCount) skipped_no_audio, "
                + "\(report.alreadyHandledCount) already_handled, \(report.deferredActiveCount) deferred"
            )
            guard !report.candidates.isEmpty else {
                self?.clearTask()
                return
            }

            let executor = refinalize ?? Self.runUtilityMeetingFinalize
            var migrated = 0
            var failed = 0

            for (idx, candidate) in report.candidates.enumerated() {
                guard !Task.isCancelled else { break }

                // Re-check ledger in case user manually refinalized or deleted the meeting while queued.
                let latestLedger = MeetingSpeakerCollapseMigrator.loadLedger(root: root)
                if latestLedger.entries[candidate.id] != nil {
                    continue
                }
                guard FileManager.default.fileExists(atPath: candidate.directory.path) else {
                    continue
                }

                // Wait cleanly while user is dictating, recording, or finalizing interactively.
                var loggedBusy = false
                while !Task.isCancelled {
                    let busy = await isBusy()
                    let locked = MeetingStore.isSessionLocked(candidate.directory)
                    if !busy && !locked { break }
                    if !loggedBusy {
                        Log.info("migration: speaker-split pausing before \(candidate.id) (app busy), backing off \(Int(busyBackoffSeconds))s")
                        loggedBusy = true
                    }
                    try? await Task.sleep(nanoseconds: UInt64(max(0.01, busyBackoffSeconds) * 1_000_000_000))
                }
                guard !Task.isCancelled else { break }

                let cfg = await configProvider()
                let t0 = Date()
                Log.info(
                    "migration: speaker-split [\(idx + 1)/\(report.candidates.count)] refinalizing "
                    + "\(candidate.id) (\"\(candidate.title)\", collab=\(candidate.isCollaborative), "
                    + "maxSeg=\(String(format: "%.1fs", candidate.maxSegmentDuration)) >= \(String(format: "%.0fs", candidate.threshold)))"
                )
                if self?.setActivelyRefinalizing(true) == true {
                    await onActivityChange?(true)
                }
                let ok = await executor(candidate, cfg)
                if self?.setActivelyRefinalizing(false) == true {
                    await onActivityChange?(false)
                }
                let elapsed = Date().timeIntervalSince(t0)

                if ok {
                    MeetingSpeakerCollapseMigrator.recordStatus(.migrated, for: candidate.id, root: root)
                    migrated += 1
                    let updated = MeetingStore.loadTranscript(in: candidate.directory)
                    let spkCount = updated?.speakers.count ?? 0
                    let segCount = updated?.segments.count ?? 0
                    Log.info(
                        "migration: speaker-split migrated \(candidate.id) -> \(spkCount) speaker(s), "
                        + "\(segCount) segment(s) in \(String(format: "%.1fs", elapsed))"
                    )
                    await onSessionMigrated(candidate.id)
                } else {
                    MeetingSpeakerCollapseMigrator.recordStatus(.failed, for: candidate.id, root: root)
                    failed += 1
                    Log.info("migration: speaker-split failed \(candidate.id) after \(String(format: "%.1fs", elapsed))")
                }

                if idx + 1 < report.candidates.count && betweenMeetingsDelaySeconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(betweenMeetingsDelaySeconds * 1_000_000_000))
                }
            }

            Log.info("migration: speaker-split batch finished — migrated=\(migrated), failed=\(failed)")
            self?.clearTask()
        }
        task = runnerTask
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        task?.cancel()
        task = nil
        _isActivelyRefinalizing = false
        lock.unlock()
    }

    private func clearTask() {
        lock.lock()
        task = nil
        _isActivelyRefinalizing = false
        lock.unlock()
    }

    /// Runs Yap's isolated `yap-helper meeting-finalize` child process at `.utility` QoS so all
    /// Core ML / GPU buffers are reclaimed by the OS immediately after each migrated meeting.
    private static func runUtilityMeetingFinalize(
        candidate: MeetingSpeakerCollapseMigrator.QueuedCandidate,
        config: Config
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
                let asrModel: String = candidate.languageMode == .multilingual
                    ? MeetingASREngineID.mlxQwen3ASR.rawValue
                    : config.meetingASRModel
                var args = [
                    "meeting-finalize",
                    "--session", candidate.directory.path,
                    "--asr", asrModel,
                    "--diarizer", config.meetingDiarizer,
                    "--lang", candidate.languageMode.rawValue,
                ]
                if !config.meetingExcludeDictation {
                    args.append("--include-dictation")
                }

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = args
                proc.qualityOfService = .utility
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                // Drain stderr continuously to prevent pipe deadlock on long meetings.
                PipeDrain.install(on: errPipe.fileHandleForReading)

                do {
                    try proc.run()
                    let hold = DictationPriority.shared.hold(proc)
                    defer { DictationPriority.shared.release(hold) }
                    _ = outPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let ok = proc.terminationStatus == 0
                        && MeetingStore.loadTranscript(in: candidate.directory) != nil
                    continuation.resume(returning: ok)
                } catch {
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    Log.info("migration: speaker-split spawn error for \(candidate.id): \(error.localizedDescription)")
                    continuation.resume(returning: false)
                }
            }
        }
    }
}
