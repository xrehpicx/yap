import Foundation

// MARK: - Disk Layout of a Collaborative Multi-Mic Session

/// Everything the out-of-process finalizer needs, read only from disk: `manifest.jsonl`, `mic/`,
/// `sys/` and validated `peers/<uuid>/` (`peers/<uuid>/sys/` for a peer's call audio).
struct MeetingCollabSessionLayout {
    var sessionID: String
    var title: String
    var createdAt: String
    var endedAt: String?
    var languageMode: MeetingLanguageMode
    var collab: MeetingCollabInfo
    var roomTracks: [MeetingFusionTrack]
    var systemTracks: [MeetingFusionTrack]
    var exclusions: [MeetingMultiMicFusion.Exclusion]
    var speakerRenames: [String: String]
    var peerTimelines: [CollabEpochTimeline]
    var pauseEvents: [MeetingPauseEvent] = []

    var localDeviceId: String { collab.localDeviceId.lowercased() }

    /// A collab session with peer participation AND readable raw WAV audio still on disk.
    /// Solo, plain dual-channel, peer-imported room packages (whose `audio.m4a` is the full mix),
    /// and already-archived collab sessions (where raw WAVs were deleted after compacting to
    /// `audio.m4a`) return `false` so finalization takes the archived single/bounded path.
    static func isMultiMicSession(_ sessionDir: URL, events: [MeetingManifestEvent]? = nil) -> Bool {
        let events = events ?? MeetingStore.readManifest(in: sessionDir)
        guard events.contains(where: { if case .collabStarted = $0 { return true } else { return false } }) else {
            return false
        }
        // Peer-imported room packages hold the host's full `audio.m4a`; never fuse partial local WAVs.
        if CollabSessionState.load(in: sessionDir)?.phase == .packageImported,
           MeetingStorageTier.hasUsablePlaybackAudio(in: sessionDir)
        {
            return false
        }
        if !peerDirectories(in: sessionDir).isEmpty {
            return true
        }
        if events.contains(where: { if case .peerChunk(let r) = $0 { return r.validatedPeerId != nil } else { return false } }) {
            return hasAnyRawWAVAudio(in: sessionDir)
        }
        return false
    }

    /// True when at least one readable raw `.wav` chunk with at least one audio frame exists in
    /// `mic/`, `sys/`, or `peers/<uuid>/(sys/)`.
    static func hasAnyRawWAVAudio(in sessionDir: URL) -> Bool {
        if hasReadableWAV(in: sessionDir.appendingPathComponent("mic", isDirectory: true)) {
            return true
        }
        if hasReadableWAV(in: sessionDir.appendingPathComponent("sys", isDirectory: true)) {
            return true
        }
        return !peerDirectories(in: sessionDir).isEmpty
    }

    /// True when `dir` holds at least one readable `.wav` file containing at least one PCM16 frame.
    static func hasReadableWAV(in dir: URL) -> Bool {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        else { return false }
        let minBytes = Int64(PCM16WAVFile.headerSize + PCM16WAVFile.bytesPerSample)
        return entries.contains { url in
            guard url.pathExtension.lowercased() == "wav",
                  fm.isReadableFile(atPath: url.path),
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value
            else { return false }
            return size >= minBytes
        }
    }

    /// `peers/<uuid>/` directories that actually hold readable WAV audio (non-UUID names are ignored).
    static func peerDirectories(in sessionDir: URL) -> [(peerId: String, url: URL)] {
        let root = sessionDir.appendingPathComponent("peers", isDirectory: true)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        return entries.compactMap { url -> (String, URL)? in
            let name = url.lastPathComponent
            guard UUID(uuidString: name) != nil,
                  let dir = MeetingStore.peerDirectory(sessionDirectory: sessionDir, peerId: name),
                  hasReadableWAV(in: dir) || hasReadableWAV(in: dir.appendingPathComponent("sys", isDirectory: true))
            else { return nil }
            return (name.lowercased(), dir)
        }.sorted { $0.0 < $1.0 }
    }

    /// Only `NNNNNN.wav`-style names are accepted from records (never paths from the wire).
    static func safeChunkFilename(_ raw: String) -> String? {
        let name = URL(fileURLWithPath: raw).lastPathComponent
        guard name.range(of: #"^[0-9]{1,9}\.wav$"#, options: .regularExpression) != nil else { return nil }
        return name
    }

    static func load(
        sessionDir: URL,
        excludeDictationSpans: Bool = true,
        sampleRate: Double = 16_000
    ) -> MeetingCollabSessionLayout? {
        let events = MeetingStore.readManifest(in: sessionDir)
        var sessionID = sessionDir.lastPathComponent
        var title = MeetingFormatting.defaultTitle()
        var createdAt = ISO8601DateFormatter().string(from: Date())
        var endedAt: String?
        var languageMode = MeetingLanguageMode.auto
        var collab: MeetingCollabInfo?
        var joined: [String: CollabParticipantInfo] = [:]
        var localChunks: [MeetingChannel: [MeetingChunkRecord]] = [:]
        var peerChunks: [String: [MeetingChannel: [MeetingChunkRecord]]] = [:]
        var clockAnchors: [String: [MeetingClockSyncAnchor]] = [:]
        var muteSpans: [(deviceId: String, start: Double, end: Double)] = []
        var absenceSpans: [(deviceId: String, start: Double, end: Double)] = []
        var openLeftAt: [String: Double] = [:]
        var privateSpans: [(start: Double, end: Double)] = []
        var rawPauseEvents: [MeetingPauseEvent] = []
        var renames: [String: String] = [:]

        for ev in events {
            switch ev {
            case .sessionStart(let id, let t, let c, _, let lang, _):
                sessionID = id
                title = t
                createdAt = c
                languageMode = lang
            case .chunkClosed(let rec):
                localChunks[rec.channel, default: []].append(rec)
            case .dictationSpan(let span):
                if excludeDictationSpans { privateSpans.append((span.startSessionSeconds, span.endSessionSeconds)) }
            case .speakerRenamed(let spk, let name):
                renames[spk] = name
            case .speakerMarkedUnknown(let spk):
                renames.removeValue(forKey: spk)
            case .sessionEnd(let end, _):
                endedAt = end
            case .collabStarted(let info):
                collab = info
            case .peerJoined(let p, let at):
                guard UUID(uuidString: p.deviceId) != nil else { continue }
                var copy = p
                copy.deviceId = p.deviceId.lowercased()
                if copy.joinedAtSessionSeconds == nil { copy.joinedAtSessionSeconds = at }
                if let leftAt = openLeftAt.removeValue(forKey: copy.deviceId), at > leftAt + 0.1 {
                    absenceSpans.append((copy.deviceId, leftAt, at))
                }
                if joined[copy.deviceId] == nil {
                    joined[copy.deviceId] = copy
                }
            case .peerLeft(let devId, let at, _):
                guard UUID(uuidString: devId) != nil else { continue }
                let low = devId.lowercased()
                if openLeftAt[low] == nil { openLeftAt[low] = at }
            case .peerMuteSpan(let device, let s, let e):
                muteSpans.append((device.lowercased(), s, e))
            case .dictationMutedSpan(_, let span):
                // Any room mic may have heard a private dictation: exclude it from all of them.
                privateSpans.append((span.startSessionSeconds, span.endSessionSeconds))
            case .clockSyncAnchor(let a):
                guard UUID(uuidString: a.peerId) != nil else { continue }
                clockAnchors[a.peerId.lowercased(), default: []].append(a)
            case .peerChunk(let rec):
                guard let pid = rec.validatedPeerId else { continue }
                peerChunks[pid, default: [:]][rec.channel, default: []].append(rec)
            case .pauseEvent(let ev):
                rawPauseEvents.append(ev)
            case .gap, .hostHandoff, .systemSleep, .systemWake, .micSwitched:
                break
            }
        }
        guard var info = collab else { return nil }
        if let override = MeetingStore.loadTitleOverride(in: sessionDir) { title = override }

        // Roster: collabStarted participants, updated/extended by peerJoined.
        var participants = info.participants.map { p -> CollabParticipantInfo in
            var c = p
            c.deviceId = p.deviceId.lowercased()
            return c
        }
        for (id, p) in joined {
            if let i = participants.firstIndex(where: { $0.deviceId == id }) {
                if participants[i].joinedAtSessionSeconds == nil { participants[i].joinedAtSessionSeconds = p.joinedAtSessionSeconds }
                if participants[i].displayName.isEmpty { participants[i].displayName = p.displayName }
            } else {
                participants.append(p)
            }
        }
        info.participants = participants
        let localId = info.localDeviceId.lowercased()
        func name(for device: String) -> String {
            participants.first { $0.deviceId == device }?.displayName ?? "Mac \(device.prefix(4).uppercased())"
        }

        // Local tracks (this Mac).
        var room: [MeetingFusionTrack] = []
        var system: [MeetingFusionTrack] = []
        for (channel, sub, kind) in [(MeetingChannel.mic, "mic", MeetingFusionTrack.Kind.room), (.system, "sys", .system)] {
            let dir = sessionDir.appendingPathComponent(sub, isDirectory: true)
            if let piece = localPiece(directory: dir, records: localChunks[channel] ?? [], sampleRate: sampleRate) {
                let track = MeetingFusionTrack(
                    id: "\(sub):\(localId)", kind: kind, ownerDeviceId: localId,
                    displayName: kind == .room ? name(for: localId) : "Call audio (\(name(for: localId)))",
                    pieces: [piece])
                if kind == .room { room.append(track) } else { system.append(track) }
            }
        }

        // Peer tracks: per-epoch clock fits, chunk files streamed from validated `peers/<uuid>/`.
        var timelines: [CollabEpochTimeline] = []
        var peerIds = Set(peerChunks.keys)
        for (pid, _) in peerDirectories(in: sessionDir) { peerIds.insert(pid) }
        for pid in peerIds.sorted() where pid != localId {
            guard let peerDir = MeetingStore.peerDirectory(sessionDirectory: sessionDir, peerId: pid) else { continue }
            let joinedAt = participants.first { $0.deviceId == pid }?.joinedAtSessionSeconds ?? 0
            for (channel, kind) in [(MeetingChannel.mic, MeetingFusionTrack.Kind.room), (.system, .system)] {
                let dir = channel == .system ? peerDir.appendingPathComponent("sys", isDirectory: true) : peerDir
                let records = peerChunks[pid]?[channel] ?? []
                var pieces: [MeetingFusionTrack.Piece] = []
                if records.isEmpty {
                    // Audio arrived without records: lay it out from the join time on the nominal clock.
                    let src = MeetingChunkedWAVSampleSource.scanning(directory: dir)
                    if src.sampleCount > 0 {
                        pieces.append(.init(source: src, sessionStartSeconds: joinedAt, secondsPerSample: 1.0 / sampleRate))
                    }
                } else {
                    let timeline = CollabEpochTimeline.build(
                        deviceId: pid, channel: channel, chunks: records, clockAnchors: clockAnchors[pid] ?? [],
                        sampleRate: sampleRate, fallbackStartSessionSeconds: joinedAt)
                    timelines.append(timeline)
                    for epoch in timeline.epochs {
                        let chunks = epoch.chunks.compactMap { rec -> MeetingChunkedWAVSampleSource.Chunk? in
                            guard let fname = safeChunkFilename(rec.filename) else { return nil }
                            let url = dir.appendingPathComponent(fname)
                            let frames = MeetingChunkedWAVSampleSource.frameCount(of: url)
                            guard frames > 0 else { return nil }
                            return .init(url: url, startIndex: rec.startSampleIndex - epoch.startSampleIndex, frames: frames)
                        }
                        let src = MeetingChunkedWAVSampleSource(chunks: chunks)
                        guard src.sampleCount > 0 else { continue }
                        pieces.append(.init(
                            source: src,
                            sessionStartSeconds: epoch.sessionSeconds(forSampleIndex: epoch.startSampleIndex),
                            secondsPerSample: epoch.sampleToSession.slope))
                    }
                }
                guard !pieces.isEmpty else { continue }
                let sub = channel == .system ? "sys" : "mic"
                let track = MeetingFusionTrack(
                    id: "\(sub):\(pid)", kind: kind, ownerDeviceId: pid,
                    displayName: kind == .room ? name(for: pid) : "Call audio (\(name(for: pid)))",
                    pieces: pieces)
                if kind == .room { room.append(track) } else { system.append(track) }
            }
        }

        let pauseEvents = MeetingPauseEvent.merge(rawPauseEvents)
        var exclusions: [MeetingMultiMicFusion.Exclusion] = privateSpans.map {
            .init(trackIds: nil, startSeconds: $0.start, endSeconds: $0.end)
        }
        for ev in pauseEvents {
            if let endSec = ev.resumedAtSessionSeconds, endSec > ev.pausedAtSessionSeconds {
                exclusions.append(.init(trackIds: nil, startSeconds: ev.pausedAtSessionSeconds, endSeconds: endSec))
            }
        }
        for span in muteSpans + absenceSpans {
            let ids = Set(room.filter { $0.ownerDeviceId == span.deviceId }.map(\.id))
            guard !ids.isEmpty else { continue }
            exclusions.append(.init(trackIds: ids, startSeconds: span.start, endSeconds: span.end))
        }

        return MeetingCollabSessionLayout(
            sessionID: sessionID, title: title, createdAt: createdAt, endedAt: endedAt,
            languageMode: languageMode, collab: info, roomTracks: room, systemTracks: system,
            exclusions: exclusions, speakerRenames: renames, peerTimelines: timelines,
            pauseEvents: pauseEvents)
    }

    /// This Mac's own `mic/` or `sys/` chunks, mapped through the chunk anchors (OLS, unclamped).
    private static func localPiece(directory: URL, records: [MeetingChunkRecord], sampleRate: Double) -> MeetingFusionTrack.Piece? {
        var chunks: [MeetingChunkedWAVSampleSource.Chunk] = []
        for rec in records {
            guard let fname = safeChunkFilename(rec.filename) else { continue }
            let url = directory.appendingPathComponent(fname)
            let frames = MeetingChunkedWAVSampleSource.frameCount(of: url)
            if frames > 0 { chunks.append(.init(url: url, startIndex: rec.startSampleIndex, frames: frames)) }
        }
        let source = chunks.isEmpty
            ? MeetingChunkedWAVSampleSource.scanning(directory: directory)
            : MeetingChunkedWAVSampleSource(chunks: chunks)
        guard source.sampleCount > 0 else { return nil }
        let anchors = records.flatMap(\.anchors)
        let fit = CollabLinearFit.fit(
            xs: anchors.map { Double($0.sampleIndex) }, ys: anchors.map(\.sessionSeconds), nominalSlope: 1.0 / sampleRate)
            ?? CollabLinearFit(meanX: 0, meanY: 0, slope: 1.0 / sampleRate)
        return .init(source: source, sessionStartSeconds: fit.y(atX: 0), secondsPerSample: fit.slope)
    }

    /// Fine acoustic stage: estimates each peer room mic's constant device latency against this
    /// Mac's mic (median over speech windows) and applies it when confident (|lag| ≤ 250 ms when
    /// network clock sync was active, or ±5 s fallback when a peer had no clock-sync anchors).
    mutating func refineDeviceLags(windowSeconds: Double = 8, maxWindows: Int = 10) {
        guard let reference = roomTracks.first(where: { $0.ownerDeviceId == localDeviceId }),
              let r0 = reference.startSessionSeconds, let r1 = reference.endSessionSeconds
        else { return }
        for i in roomTracks.indices where roomTracks[i].ownerDeviceId != localDeviceId {
            guard let p0 = roomTracks[i].startSessionSeconds, let p1 = roomTracks[i].endSessionSeconds else { continue }
            let owner = roomTracks[i].ownerDeviceId
            let hasClockSync = owner.map { dev in
                peerTimelines.contains { $0.deviceId == dev && $0.channel == .mic && $0.epochs.contains(where: \.usedClockSync) }
            } ?? false
            let maxLag: Double = hasClockSync ? 0.25 : 5.0
            let winSec = hasClockSync ? windowSeconds : max(windowSeconds, 16)
            let s = max(r0, p0)
            let e = min(r1, p1)
            guard e - s >= winSec else { continue }
            let available = Int((e - s) / winSec)
            let count = min(hasClockSync ? maxWindows : 4, available)
            let stride = (e - s - winSec) / Double(max(1, count - 1))
            var windows: [(reference: [Float], other: [Float])] = []
            for k in 0..<count {
                let t = s + Double(k) * (count > 1 ? stride : 0)
                windows.append((
                    reference.readSessionRange(startSeconds: t, endSeconds: t + winSec),
                    roomTracks[i].readSessionRange(startSeconds: t, endSeconds: t + winSec)))
            }
            if let lag = CollabAcousticRoomCheck.estimateDeviceLag(windows: windows, maxLagSeconds: maxLag),
               abs(lag.lagSeconds) <= maxLag
            {
                roomTracks[i].lagCorrectionSeconds += lag.lagSeconds
                Log.info("meeting collab: \(roomTracks[i].id) device lag \(String(format: "%.1f", lag.lagSeconds * 1000)) ms over \(lag.windowsUsed) windows (clockSync=\(hasClockSync))")
            }
        }
    }

    /// Room participants with their Voice IDs from `voiceprints.json`: this Mac's own Voice ID for
    /// the local device (falling back to a same-named local profile), and for peers the profile
    /// bound to their Mac (`linkedDeviceId`) plus synced / same-named profiles not bound elsewhere.
    func participants(voiceprintEntries entries: [SpeakerVoiceprintStore.Entry]) -> [MeetingMultiMicFusion.RoomParticipant] {
        var devices = collab.participants.map(\.deviceId)
        for t in roomTracks { if let o = t.ownerDeviceId, !devices.contains(o) { devices.append(o) } }
        return devices.map { device in
            let name = collab.participants.first { $0.deviceId == device }?.displayName ?? "Mac \(device.prefix(4).uppercased())"
            var vectors: [[Float]] = []
            let matches: [SpeakerVoiceprintStore.Entry]
            if device == localDeviceId {
                if let selfProfile = SpeakerVoiceprintStore.selfEntry(in: entries) {
                    matches = [selfProfile]
                } else {
                    matches = entries.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                }
            } else {
                matches = entries.filter { e in
                    guard !e.isSelfProfile else { return false }
                    if let linked = e.linkedDeviceId { return linked == device.lowercased() }
                    // Room-shared samples name who *shared* them, not whose voice they are.
                    return e.name.caseInsensitiveCompare(name) == .orderedSame
                        || e.samples.contains {
                            $0.source == nil && $0.syncedFrom?.caseInsensitiveCompare(name) == .orderedSame
                        }
                }
            }
            for e in matches where e.hasVoiceprint {
                if !e.centroid.isEmpty { vectors.append(e.centroid) }
                vectors.append(contentsOf: e.samples.map(\.embedding).filter { !$0.isEmpty })
            }
            return .init(deviceId: device, displayName: name, voiceprints: vectors)
        }
    }
}

// MARK: - Multi-Mic Playback (shared by finalize and lazy UI regeneration)

extension MeetingMultiMicFusion {
    /// Re-runs the (model-free) DSP analysis from disk and streams the crossfaded multi-mic mix to
    /// `audio.m4a`. Used whenever a collab session's playback file must be (re)built, so the UI's
    /// lazy regeneration never overwrites a room mix with a host-only mix.
    @discardableResult
    static func writePlaybackAudio(in sessionDir: URL, config: Config = .default) -> URL? {
        guard var layout = MeetingCollabSessionLayout.load(sessionDir: sessionDir) else { return nil }
        layout.refineDeviceLags()
        let compacted = compactDeadGaps(
            room: layout.roomTracks, system: layout.systemTracks,
            exclusions: layout.exclusions, pauseEvents: layout.pauseEvents, config: config)
        guard let grid = makeGrid(tracks: compacted.room + compacted.system, config: config) else { return nil }
        let analysis = analyze(
            room: compacted.room, system: compacted.system, grid: grid,
            exclusions: compacted.exclusions, config: config)
        return writePlaybackAudio(in: sessionDir, room: compacted.room, system: compacted.system, analysis: analysis, config: config)
    }

    @discardableResult
    static func writePlaybackAudio(
        in sessionDir: URL,
        room: [MeetingFusionTrack],
        system: [MeetingFusionTrack],
        analysis: Analysis,
        config: Config = .default
    ) -> URL? {
        guard let writer = MeetingPlaybackAudioWriter(
            sessionDir: sessionDir, sampleRate: config.sampleRate, expectedTotalFrames: analysis.grid.totalSamples
        ) else { return nil }
        do {
            try renderPlaybackMix(room: room, system: system, analysis: analysis, config: config) { block in
                try writer.append(block)
            }
        } catch {
            Log.info("meeting collab: playback mix failed: \(error.localizedDescription)")
        }
        return writer.finish()
    }
}

// MARK: - Out-of-Process Finalizer Entry Point

extension MeetingFinalizer {
    /// Finalizes a collaborative multi-Mac room meeting entirely from disk and writes
    /// `transcript.json` / `.md` / `.rttm`, `embeddings.json` and the crossfaded `audio.m4a`.
    ///
    /// Providers default to the production Core ML stack and are injectable for deterministic tests.
    static func processMultiMicSession(
        at sessionDir: URL,
        options: Options = Options(),
        asr: MeetingASRProvider? = nil,
        embedder: MeetingEmbeddingProvider? = nil,
        diarizer: MeetingDiarizationProvider? = nil,
        useDefaultProviders: Bool = true,
        voiceprintRoot: URL? = nil,
        fusionConfig: MeetingMultiMicFusion.Config = .default,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let totalStart = Date()
        // Keep Core ML models warm across room tracks & system track within this finalization,
        // then purge on exit if the caller didn't already enable the warm cache.
        let wasWarmCacheEnabled = MeetingWarmModelCache.shared.isEnabled
        if useDefaultProviders && !wasWarmCacheEnabled {
            MeetingWarmModelCache.shared.isEnabled = true
        }
        defer {
            if useDefaultProviders && !wasWarmCacheEnabled {
                MeetingWarmModelCache.shared.isEnabled = false
                MeetingWarmModelCache.shared.purge()
            }
        }
        guard var layout = MeetingCollabSessionLayout.load(
            sessionDir: sessionDir, excludeDictationSpans: options.excludeDictationSpans)
        else {
            throw NSError(domain: "Yap", code: 41, userInfo: [NSLocalizedDescriptionKey: "Not a collaborative room meeting."])
        }
        progress?("Aligning \(layout.roomTracks.count) room mics…")
        layout.refineDeviceLags()

        let asrProvider: MeetingASRProvider = asr ?? MeetingASRRunnerProvider(engine: options.asrEngine, computeUnits: options.computeUnits)
        let embedProvider: MeetingEmbeddingProvider? = embedder ?? (useDefaultProviders ? MeetingWeSpeakerEmbeddingProvider() : nil)
        let diarizeProvider: MeetingDiarizationProvider? = diarizer
            ?? (useDefaultProviders ? MeetingDiarizerRunnerProvider(engine: options.diarizerEngine, computeUnits: options.computeUnits, progress: progress) : nil)

        let voiceRoot = voiceprintRoot ?? sessionDir.deletingLastPathComponent()
        let entries = SpeakerVoiceprintStore.load(root: voiceRoot)
        let participants = layout.participants(voiceprintEntries: entries)

        // Q4: Collapse > 60 s dead gaps where zero tracks captured audio so joining a 4-hour room
        // briefly with partial backfill never allocates a 4-hour empty master grid.
        let compacted = MeetingMultiMicFusion.compactDeadGaps(
            room: layout.roomTracks, system: layout.systemTracks,
            exclusions: layout.exclusions, pauseEvents: layout.pauseEvents, config: fusionConfig)
        let roomTracks = compacted.room
        let systemTracks = compacted.system
        if compacted.collapsedSeconds > 0 {
            Log.info(String(format: "meeting collab: collapsed %.1f s of empty dead gap(s) across all tracks", compacted.collapsedSeconds))
        }

        let priorDoc = MeetingStore.loadTranscript(in: sessionDir)
        let generatedTitle = MeetingStore.loadGeneratedTitle(in: sessionDir)
        let overrideTitle = MeetingStore.loadTitleOverride(in: sessionDir)
        var resolvedTitle = layout.title
        var resolvedTitleSource: MeetingTitleSource? = priorDoc?.titleSource
        if let overrideTitle {
            resolvedTitle = overrideTitle
            resolvedTitleSource = .user
        } else if let generatedTitle {
            resolvedTitle = generatedTitle.title
            resolvedTitleSource = generatedTitle.source
        } else if let prior = priorDoc, !prior.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = prior.title
        }

        var doc = MeetingTranscriptDocument(
            id: layout.sessionID, title: resolvedTitle, createdAt: layout.createdAt, endedAt: layout.endedAt,
            status: .completed, captureMode: systemTracks.isEmpty ? .singleMic : .dualChannel,
            languageMode: layout.languageMode, pauseEvents: compacted.pauseEvents, collab: layout.collab)
        if let resolvedTitleSource { doc.titleSource = resolvedTitleSource }
        if let prior = priorDoc {
            doc.isPinned = prior.isPinned
            doc.isAmbient = prior.isAmbient
            doc.ambientClockVersion = prior.ambientClockVersion
            doc.audioStartOffsetSeconds = prior.audioStartOffsetSeconds
        }

        guard let grid = MeetingMultiMicFusion.makeGrid(tracks: roomTracks + systemTracks, config: fusionConfig) else {
            // Raw WAV tracks are gone or empty (e.g. already compacted into Tier 2 `audio.m4a`).
            // Fall back to transcribing from archived audio instead of wiping the transcript to 0 words.
            if MeetingStorageTier.hasArchivedAudio(in: sessionDir) {
                if asr == nil && embedder == nil && diarizer == nil && useDefaultProviders {
                    Log.info("meeting collab: raw WAV tracks empty but archived audio exists; delegating to archived single/bounded finalizer")
                    return try await finalizeSession(
                        at: sessionDir,
                        options: options,
                        allowMultiMicRouting: false,
                        progress: progress
                    )
                }
                let archivedMic = try MeetingStorageTier.openChannel(.mic, in: sessionDir).readAll()
                let archivedSys = archivedMic.isEmpty
                    ? try MeetingStorageTier.openChannel(.system, in: sessionDir).readAll()
                    : []
                let archivedSamples = !archivedMic.isEmpty ? archivedMic : archivedSys
                if !archivedSamples.isEmpty {
                    let durationSeconds = Double(archivedSamples.count) / Double(fusionConfig.sampleRate)
                    let defaultSpeakerId = "SPEAKER_00"
                    let request = MeetingASRRequest(
                        trackId: "archived:\(layout.localDeviceId)",
                        audio: archivedSamples,
                        startSeconds: 0,
                        channel: archivedMic.isEmpty ? .system : .mic,
                        speakerId: defaultSpeakerId
                    )
                    var words = try await asrProvider.transcribe(request)
                    var speakerEmbeddings: [String: [Float]] = [:]
                    if let diarizeProvider {
                        let diar = try await diarizeProvider.diarize(audio: archivedSamples)
                        speakerEmbeddings = diar.speakerEmbeddings
                        if !diar.segments.isEmpty {
                            for i in words.indices {
                                let mid = 0.5 * (words[i].start + words[i].end)
                                if let turn = diar.segments.first(where: { mid >= $0.start && mid <= $0.end }) {
                                    words[i].speakerId = turn.speakerId
                                }
                            }
                        }
                    }
                    var (segments, speakers) = MeetingSpeakerAttribution.buildSegmentsAndSpeakers(
                        from: words,
                        speakerLabels: [:],
                        speakerEmbeddings: speakerEmbeddings,
                        youSpeakerId: nil,
                        config: options.attributionConfig
                    )
                    var renames = layout.speakerRenames
                    if let prior = priorDoc {
                        for (spk, name) in prior.speakerRenames where renames[spk] == nil {
                            renames[spk] = name
                        }
                    }
                    doc.speakerRenames = renames
                    for i in speakers.indices { if let r = renames[speakers[i].id] { speakers[i].displayName = r } }
                    for i in segments.indices { if let r = renames[segments[i].speakerId] { segments[i].speakerLabel = r } }
                    doc.speakers = speakers
                    doc.segments = segments
                    var metrics = MeetingQualityMetadata()
                    metrics.durationSeconds = durationSeconds
                    metrics.processingSeconds = Date().timeIntervalSince(totalStart)
                    metrics.wordCount = words.count
                    metrics.speakerCount = speakers.count
                    metrics.captureMode = doc.captureMode
                    doc.metrics = metrics
                    try MeetingStore.saveTranscript(doc, in: sessionDir)
                    if !speakerEmbeddings.isEmpty {
                        MeetingStore.saveSpeakerEmbeddings(speakerEmbeddings, in: sessionDir)
                    }
                    progress?(MeetingFinalizeProgressProtocol.transcriptReadyMarker)
                    return doc
                }
            }
            if let prior = priorDoc, !prior.segments.isEmpty {
                throw NSError(
                    domain: "Yap",
                    code: 42,
                    userInfo: [NSLocalizedDescriptionKey: "No audio tracks found on disk for re-transcription; keeping existing transcript intact."]
                )
            }
            try MeetingStore.saveTranscript(doc, in: sessionDir)
            return doc
        }
        // Any pause still open when recording ended excludes audio through the end of the grid.
        var allExclusions = compacted.exclusions
        let gridEnd = grid.originSeconds + grid.durationSeconds
        for ev in compacted.pauseEvents where ev.resumedAtSessionSeconds == nil {
            if gridEnd > ev.pausedAtSessionSeconds {
                allExclusions.append(.init(trackIds: nil, startSeconds: ev.pausedAtSessionSeconds, endSeconds: gridEnd))
            }
        }
        // Kept here since the manifest's are on the session's clock, from before the dead gaps went.
        doc.excludedAudioSpans = options.excludeDictationSpans ? allExclusions.map { [$0.startSeconds, $0.endSeconds] } : nil
        progress?("Analyzing room mics & call audio…")
        let analysis = MeetingMultiMicFusion.analyze(
            room: roomTracks, system: systemTracks, grid: grid,
            exclusions: allExclusions, config: fusionConfig)
        let result = try await MeetingMultiMicFusion.transcribe(
            room: roomTracks, system: systemTracks, analysis: analysis,
            participants: participants, exclusions: allExclusions,
            asr: asrProvider, embedder: embedProvider, diarizer: diarizeProvider,
            config: fusionConfig, progress: progress)

        // Transcript time 0 = start of playback file (`grid.originSeconds`), so playback and words
        // share one clock (pre-origin peer audio is shifted, and trimmed > 60 s leading dead silence
        // shifts cleanly to 0 as well).
        let shift = grid.originSeconds
        let words = result.words.map { w -> MeetingTimedWord in
            var c = w
            c.start -= shift
            c.end -= shift
            return c
        }
        doc.pauseEvents = compacted.pauseEvents.map { ev in
            var c = ev
            c.pausedAtSessionSeconds = max(0, ev.pausedAtSessionSeconds - shift)
            if let endSec = ev.resumedAtSessionSeconds {
                c.resumedAtSessionSeconds = max(c.pausedAtSessionSeconds, endSec - shift)
            }
            return c
        }

        let localSpeaker = MeetingMultiMicFusion.speakerId(forDevice: layout.localDeviceId)
        let attrStart = Date()
        var (segments, speakers) = MeetingSpeakerAttribution.buildSegmentsAndSpeakers(
            from: words, speakerLabels: result.speakerLabels, speakerEmbeddings: result.speakerEmbeddings,
            youSpeakerId: localSpeaker, config: options.attributionConfig)
        for i in speakers.indices {
            if let device = result.speakerDevices[speakers[i].id] {
                speakers[i].deviceId = device
                speakers[i].participantId = device
            }
            speakers[i] = speakers[i].resolvingIsYou(localDeviceId: layout.localDeviceId)
        }
        let attrSeconds = Date().timeIntervalSince(attrStart)

        // Preserve explicit local speaker renames; room participants are already named from the
        // room roster above, while unknown guests & remote callers stay neutral on the host so
        // personal contacts from the host's voiceprint library are never leaked to peers.
        var renames = layout.speakerRenames
        if let prior = priorDoc {
            for (spk, name) in prior.speakerRenames where renames[spk] == nil {
                renames[spk] = name
            }
        }
        doc.speakerRenames = renames
        for i in speakers.indices { if let r = renames[speakers[i].id] { speakers[i].displayName = r } }
        for i in segments.indices { if let r = renames[segments[i].speakerId] { segments[i].speakerLabel = r } }
        doc.speakers = speakers
        doc.segments = segments

        let total = Date().timeIntervalSince(totalStart)
        var metrics = MeetingQualityMetadata()
        metrics.durationSeconds = grid.durationSeconds
        metrics.processingSeconds = total
        metrics.asrSeconds = max(0, result.asrSeconds)
        metrics.diarizationSeconds = result.diarizationSeconds
        metrics.attributionSeconds = attrSeconds
        metrics.rtfx = total > 0 ? grid.durationSeconds / total : 0
        metrics.peakMemoryMB = ProcessMemory.peakPhysicalFootprintMB()
        metrics.wordCount = words.count
        metrics.speakerCount = speakers.count
        metrics.overlapWordRatio = words.isEmpty ? 0 : Double(words.filter(\.isOverlap).count) / Double(words.count)
        let activeRoomFrames = analysis.room.reduce(0) { $0 + $1.bleedMask.filter { $0 }.count + $1.activeMask.filter { $0 }.count }
        let bleedFrames = analysis.room.reduce(0) { $0 + $1.bleedMask.filter { $0 }.count }
        metrics.bleedSuppressedRatio = activeRoomFrames > 0 ? Double(bleedFrames) / Double(activeRoomFrames) : 0
        metrics.excludedDictationSeconds = layout.exclusions.filter { $0.trackIds == nil }.reduce(0.0) { $0 + max(0, $1.endSeconds - $1.startSeconds) }
        metrics.asrEngine = (options.asrEngine.isNativeCoreML ? options.asrEngine : .fluidPro).rawValue
        metrics.diarizerEngine = options.diarizerEngine.rawValue
        metrics.captureMode = doc.captureMode
        doc.metrics = metrics

        try MeetingStore.saveTranscript(doc, in: sessionDir)
        MeetingStore.saveSpeakerEmbeddings(result.speakerEmbeddings, in: sessionDir)
        // Q6: Notify UI immediately that the full speaker-labeled transcript is on disk while
        // the room audio mix (`audio.m4a` + `waveform.json`) and WAV cleanup complete.
        progress?(MeetingFinalizeProgressProtocol.transcriptReadyMarker)
        if !doc.segments.isEmpty || analysis.room.contains(where: { !$0.regions.isEmpty }) {
            progress?("Saving room audio mix…")
            MeetingMultiMicFusion.writePlaybackAudio(
                in: sessionDir, room: roomTracks, system: systemTracks,
                analysis: analysis, config: fusionConfig)
            MeetingStorageTier.archiveCollabToCompactTier(
                in: sessionDir,
                deleteRawWAVs: options.archiveToCompactTier
            )
        }
        if sessionDir.deletingLastPathComponent().standardizedFileURL == MeetingStore.rootDirectory.standardizedFileURL {
            MeetingSpeakerCollapseMigrator.stampFinalized(sessionId: doc.id)
        }
        return doc
    }
}
