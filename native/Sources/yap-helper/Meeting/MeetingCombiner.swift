import FluidAudio
import Foundation

// MARK: - Combine Multiple Meetings Into One

extension MeetingStore {
    struct CombinedMeetingResult: Sendable {
        let document: MeetingTranscriptDocument
        let directory: URL
        let notes: String
        let moments: [MeetingMoment]
        let sourceIds: [String]
        let usedCustomTitle: Bool
        /// Where each source begins on the combined meeting's clock, by its id.
        var sourceOffsets: [String: Double] = [:]
    }

    /// Combines 2 or more completed meetings chronologically into a single longer meeting.
    ///
    /// - Stitches playback audio (`audio.m4a`) and 16 kHz PCM chunks (`mic/000000.wav`, …) using
    ///   exact sample-count offsets so playback seeking, bookmarks, pause markers, and resuming all
    ///   stay frame-accurate across parts.
    /// - Unifies speakers across meetings (matching `isYou`, `deviceId`, named speaker labels, or
    ///   voiceprint cosine similarity ≥ 0.72) and cleanly disambiguates distinct unnamed speakers.
    /// - Merges transcripts, notes (updating stamped bullet clocks), bookmarks (`moments.json`),
    ///   sound events, pause audit logs, and speaker embeddings.
    /// - Leaves originals untouched unless `moveOriginalsToTrash` is `true` (and only trashes them
    ///   after the combined meeting is atomically written to disk).
    static func combineSessions(
        ids: [String],
        title: String? = nil,
        moveOriginalsToTrash: Bool = false,
        root: URL = rootDirectory
    ) throws -> CombinedMeetingResult {
        var uniqueIds: [String] = []
        var seenIds: Set<String> = []
        for id in ids {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenIds.insert(trimmed).inserted else { continue }
            uniqueIds.append(trimmed)
        }
        guard uniqueIds.count >= 2 else {
            throw NSError(
                domain: "Yap", code: 51,
                userInfo: [NSLocalizedDescriptionKey: "Select at least two meetings to combine."])
        }

        struct SourcePart {
            let id: String
            let dir: URL
            let doc: MeetingTranscriptDocument
            let embeddings: [String: [Float]]
            let notes: String
            let moments: [MeetingMoment]
            let originalIndex: Int
        }

        var parts: [SourcePart] = []
        for (idx, id) in uniqueIds.enumerated() {
            let dir = sessionDirectory(id: id, root: root)
            if isSessionLocked(dir) {
                throw NSError(
                    domain: "Yap", code: 52,
                    userInfo: [NSLocalizedDescriptionKey: "Stop recording before combining an active meeting."])
            }
            guard let doc = loadTranscript(in: dir) else {
                throw NSError(
                    domain: "Yap", code: 53,
                    userInfo: [NSLocalizedDescriptionKey: "All selected meetings must be finalized before combining."])
            }
            parts.append(SourcePart(
                id: id,
                dir: dir,
                doc: doc,
                embeddings: loadSpeakerEmbeddings(in: dir),
                notes: loadNotes(in: dir),
                moments: loadMoments(in: dir),
                originalIndex: idx
            ))
        }

        // Order chronologically oldest-first so Part 1 -> Part 2 -> Part 3 flow naturally.
        let isoParser = ISO8601DateFormatter()
        parts.sort { a, b in
            let da = isoParser.date(from: a.doc.createdAt)
            let db = isoParser.date(from: b.doc.createdAt)
            if let da, let db, da != db { return da < db }
            if a.doc.createdAt != b.doc.createdAt { return a.doc.createdAt < b.doc.createdAt }
            return a.originalIndex < b.originalIndex
        }

        let trimmedCustomTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usedCustomTitle = !trimmedCustomTitle.isEmpty
        let resolvedTitle = usedCustomTitle
            ? trimmedCustomTitle
            : defaultCombinedTitle(for: parts.map(\.doc))

        let combinedCaptureMode: MeetingCaptureMode = parts.contains(where: { $0.doc.captureMode == .dualChannel })
            ? .dualChannel : .singleMic
        let combinedLanguageMode: MeetingLanguageMode = parts.contains(where: { $0.doc.languageMode == .multilingual })
            ? .multilingual : (parts.first?.doc.languageMode ?? .auto)

        let created = try createSession(
            title: resolvedTitle,
            captureMode: combinedCaptureMode,
            languageMode: combinedLanguageMode,
            root: root
        )
        let destDir = created.directory

        do {
            // 1. Stitch audio across all parts into `audio.m4a` and standard 60 s `mic/` WAV chunks.
            let sampleRate = 16_000.0
            let chunkMaxFrames = Int64(60 * 16_000)
            let micDir = destDir.appendingPathComponent("mic", isDirectory: true)
            let playbackWriter = MeetingPlaybackAudioWriter(sessionDir: destDir, sampleRate: Int(sampleRate))

            var activeWav: PCM16WAVFile?
            var activeChunkIndex = 0
            var activeChunkStartSample: Int64 = 0
            var activeChunkFrames: Int64 = 0
            var totalStitchedSamples: Int64 = 0

            func closeActiveMicChunk() throws {
                guard let wav = activeWav else { return }
                wav.close(sync: true)
                let filename = String(format: "%06d.wav", activeChunkIndex)
                let anchor = MeetingTimeAnchor(
                    sampleIndex: activeChunkStartSample,
                    hostTime: 0,
                    sessionSeconds: Double(activeChunkStartSample) / sampleRate
                )
                try appendManifestEvent(.chunkClosed(MeetingChunkRecord(
                    channel: .mic,
                    index: activeChunkIndex,
                    filename: filename,
                    startSampleIndex: activeChunkStartSample,
                    frameCount: activeChunkFrames,
                    sampleRate: sampleRate,
                    anchors: [anchor]
                )), in: destDir)
                activeWav = nil
                activeChunkIndex += 1
                activeChunkFrames = 0
            }

            func writeAudioSamples(_ samples: [Float]) throws {
                guard !samples.isEmpty else { return }
                var cursor = 0
                while cursor < samples.count {
                    if activeWav == nil {
                        let filename = String(format: "%06d.wav", activeChunkIndex)
                        activeWav = try PCM16WAVFile(creating: micDir.appendingPathComponent(filename), sampleRate: Int(sampleRate))
                        activeChunkStartSample = totalStitchedSamples
                        activeChunkFrames = 0
                    }
                    let roomInChunk = Int(max(1, chunkMaxFrames - activeChunkFrames))
                    let take = min(samples.count - cursor, min(16_000, roomInChunk))
                    let slice = Array(samples[cursor..<(cursor + take)])
                    try activeWav?.append(floats: slice)
                    try? playbackWriter?.append(slice)
                    activeChunkFrames += Int64(take)
                    totalStitchedSamples += Int64(take)
                    cursor += take
                    if activeChunkFrames >= chunkMaxFrames {
                        try closeActiveMicChunk()
                    }
                }
            }

            var partOffsets: [Double] = []
            var totalDurationSec = 0.0

            for part in parts {
                let offsetSec = totalDurationSec
                partOffsets.append(offsetSec)

                let samples = try loadCombinedAudioSamples(in: part.dir)
                if !samples.isEmpty {
                    // If an earlier part had no audio on disk, pad silence so this part lands at its
                    // exact timeline offset in the combined playback file.
                    let expectedSamples = Int64((offsetSec * sampleRate).rounded())
                    if expectedSamples > totalStitchedSamples {
                        let padFrames = Int(min(expectedSamples - totalStitchedSamples, Int64(sampleRate * 3600)))
                        if padFrames > 0 {
                            try writeAudioSamples([Float](repeating: 0, count: padFrames))
                        }
                    }
                    try writeAudioSamples(samples)
                    totalDurationSec = Double(totalStitchedSamples) / sampleRate
                } else {
                    let partDur = max(
                        part.doc.metrics.durationSeconds,
                        part.doc.segments.map(\.end).max() ?? 0
                    )
                    totalDurationSec = offsetSec + max(0, partDur)
                }
            }

            try closeActiveMicChunk()
            _ = playbackWriter?.finish()

            // 2. Unify speakers across parts.
            struct UnifiedSpeaker {
                var id: String
                var displayName: String
                var isYou: Bool
                var deviceId: String?
                var participantId: String?
                var embeddingSum: [Float]
                var embeddingWeight: Double
                var hadExplicitRename: Bool
            }

            var unified: [UnifiedSpeaker] = []
            var nextSpeakerNumber = 1
            var mergedSegments: [MeetingSegment] = []
            var mergedSoundEvents: [MeetingSoundEvent] = []
            var mergedPauseEvents: [MeetingPauseEvent] = []
            var mergedMicSwitches: [MicSwitchMark] = []
            var mergedMoments: [MeetingMoment] = []
            var noteSections: [(title: String, body: String)] = []

            for (partIdx, part) in parts.enumerated() {
                let offset = partOffsets[partIdx]
                var speakerMap: [String: Int] = [:] // source speakerId -> index in `unified`

                func matchOrCreateSpeaker(for spk: MeetingSpeaker) -> Int {
                    let resolvedName = part.doc.resolvedLabel(for: spk.id).trimmingCharacters(in: .whitespacesAndNewlines)
                    let isNamed = !MeetingSpeaker.isUnnamedLabel(resolvedName)
                    let emb = (spk.embedding?.isEmpty == false ? spk.embedding : nil) ?? part.embeddings[spk.id]
                    let weight = max(1.0, spk.totalSpeakingSeconds)
                    let wasRenamed = part.doc.speakerRenames[spk.id] != nil

                    // Priority 1: Local "You" speaker unifies across meetings.
                    var matchedIdx: Int?
                    if spk.isYou {
                        matchedIdx = unified.firstIndex(where: \.isYou)
                    }
                    // Priority 2: Matching collaborative deviceId.
                    if matchedIdx == nil, let dev = spk.deviceId, !dev.isEmpty {
                        matchedIdx = unified.firstIndex {
                            $0.deviceId?.caseInsensitiveCompare(dev) == .orderedSame
                        }
                    }
                    // Priority 3: Matching real person name (never unifying generic "Speaker 1" labels).
                    if matchedIdx == nil, isNamed {
                        matchedIdx = unified.firstIndex {
                            !MeetingSpeaker.isUnnamedLabel($0.displayName)
                                && $0.displayName.caseInsensitiveCompare(resolvedName) == .orderedSame
                        }
                    }
                    // Priority 4: Voiceprint embedding match (cosine ≥ 0.72) between non-You speakers.
                    if matchedIdx == nil, !spk.isYou, let emb, !emb.isEmpty {
                        var bestSim: Float = 0.72
                        var bestIdx: Int?
                        for (i, u) in unified.enumerated() where !u.isYou && !u.embeddingSum.isEmpty {
                            let candNorm = SpeakerVoiceprintStore.normalize(u.embeddingSum)
                            let embNorm = SpeakerVoiceprintStore.normalize(emb)
                            let sim = SpeakerVoiceprintStore.cosine(candNorm, embNorm)
                            if sim >= bestSim {
                                bestSim = sim
                                bestIdx = i
                            }
                        }
                        matchedIdx = bestIdx
                    }

                    if let idx = matchedIdx {
                        if MeetingSpeaker.isUnnamedLabel(unified[idx].displayName) && isNamed {
                            unified[idx].displayName = resolvedName
                        }
                        if wasRenamed { unified[idx].hadExplicitRename = true }
                        if unified[idx].deviceId == nil, let dev = spk.deviceId {
                            unified[idx].deviceId = dev
                            unified[idx].participantId = spk.participantId ?? dev
                        }
                        if let emb, !emb.isEmpty {
                            let unit = SpeakerVoiceprintStore.normalize(emb)
                            if unified[idx].embeddingSum.isEmpty {
                                unified[idx].embeddingSum = unit.map { $0 * Float(weight) }
                                unified[idx].embeddingWeight = weight
                            } else if unified[idx].embeddingSum.count == unit.count {
                                for k in 0..<unit.count {
                                    unified[idx].embeddingSum[k] += unit[k] * Float(weight)
                                }
                                unified[idx].embeddingWeight += weight
                            }
                        }
                        return idx
                    }

                    let canonicalId: String
                    if spk.isYou {
                        canonicalId = "YOU"
                    } else if let dev = spk.deviceId, !dev.isEmpty {
                        let candidate = "MIC_\(dev.lowercased())"
                        canonicalId = unified.contains(where: { $0.id == candidate })
                            ? "SPEAKER_\(String(format: "%02d", unified.count + 1))"
                            : candidate
                    } else {
                        canonicalId = "SPEAKER_\(String(format: "%02d", unified.count + 1))"
                    }

                    let displayLabel: String
                    if isNamed {
                        displayLabel = resolvedName
                    } else if spk.isYou {
                        displayLabel = "You"
                    } else {
                        displayLabel = "Speaker \(nextSpeakerNumber)"
                        nextSpeakerNumber += 1
                    }

                    let unitEmb = emb.map { SpeakerVoiceprintStore.normalize($0) } ?? []
                    let sumEmb = unitEmb.isEmpty ? [] : unitEmb.map { $0 * Float(weight) }
                    unified.append(UnifiedSpeaker(
                        id: canonicalId,
                        displayName: displayLabel,
                        isYou: spk.isYou,
                        deviceId: spk.deviceId,
                        participantId: spk.participantId,
                        embeddingSum: sumEmb,
                        embeddingWeight: unitEmb.isEmpty ? 0 : weight,
                        hadExplicitRename: wasRenamed || isNamed
                    ))
                    return unified.count - 1
                }

                for spk in part.doc.speakers {
                    speakerMap[spk.id] = matchOrCreateSpeaker(for: spk)
                }

                // Shift segments & words and map segment IDs so bookmarks still point to the right turn.
                var segmentIdMap: [String: String] = [:]
                for seg in part.doc.segments {
                    let uIdx: Int
                    if let mapped = speakerMap[seg.speakerId] {
                        uIdx = mapped
                    } else {
                        let synthetic = MeetingSpeaker(
                            id: seg.speakerId,
                            displayName: part.doc.resolvedLabel(for: seg.speakerId),
                            isYou: seg.speakerId == "YOU"
                        )
                        uIdx = matchOrCreateSpeaker(for: synthetic)
                        speakerMap[seg.speakerId] = uIdx
                    }
                    let target = unified[uIdx]
                    let newSegId = UUID().uuidString
                    segmentIdMap[seg.id] = newSegId

                    let shiftedWords = seg.words.map { w -> MeetingWord in
                        var copy = w
                        copy.start = max(0, w.start + offset)
                        copy.end = max(copy.start, w.end + offset)
                        copy.speakerId = target.id
                        // Someone heard only underneath another voice has no entry to map to.
                        copy.overlapWith = Set((w.overlapWith ?? []).compactMap { id in
                            speakerMap[id].map { unified[$0].id }
                        }).subtracting([target.id]).sorted()
                        if copy.overlapWith?.isEmpty == true { copy.overlapWith = nil }
                        return copy
                    }
                    mergedSegments.append(MeetingSegment(
                        id: newSegId,
                        speakerId: target.id,
                        speakerLabel: target.displayName,
                        start: max(0, seg.start + offset),
                        end: max(max(0, seg.start + offset), seg.end + offset),
                        text: seg.text,
                        words: shiftedWords,
                        channel: seg.channel,
                        isOverlap: seg.isOverlap,
                        isProvisional: seg.isProvisional
                    ))
                }

                for ev in part.doc.soundEvents {
                    mergedSoundEvents.append(MeetingSoundEvent(
                        id: UUID().uuidString,
                        label: ev.label,
                        category: ev.category,
                        start: max(0, ev.start + offset),
                        end: max(max(0, ev.start + offset), ev.end + offset),
                        confidence: ev.confidence,
                        channel: ev.channel
                    ))
                }

                for ev in part.doc.pauseEvents {
                    mergedPauseEvents.append(MeetingPauseEvent(
                        id: UUID().uuidString.lowercased(),
                        pausedBy: ev.pausedBy,
                        pausedByDeviceId: ev.pausedByDeviceId,
                        pausedAtSessionSeconds: max(0, ev.pausedAtSessionSeconds + offset),
                        pausedAt: ev.pausedAt,
                        resumedBy: ev.resumedBy,
                        resumedByDeviceId: ev.resumedByDeviceId,
                        resumedAtSessionSeconds: ev.resumedAtSessionSeconds.map { max(0, $0 + offset) },
                        resumedAt: ev.resumedAt
                    ))
                }

                for mark in part.doc.micSwitches ?? [] {
                    mergedMicSwitches.append(MicSwitchMark(
                        atSessionSeconds: max(0, mark.atSessionSeconds + offset), microphone: mark.microphone))
                }

                for m in part.moments {
                    mergedMoments.append(MeetingMoment(
                        id: UUID().uuidString.lowercased(),
                        timestampSeconds: max(0, m.timestampSeconds + offset),
                        windowStart: max(0, m.windowStart + offset),
                        windowEnd: max(0, m.windowEnd + offset),
                        userNote: m.userNote,
                        autoDraft: m.autoDraft,
                        finalSummary: m.finalSummary,
                        sourceQuote: m.sourceQuote,
                        speakerNames: m.speakerNames,
                        segmentId: m.segmentId.flatMap { segmentIdMap[$0] },
                        createdAt: m.createdAt
                    ))
                }

                let trimmedNote = part.notes.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedNote.isEmpty {
                    let shiftedNote = offset > 0.01 ? shiftStampedNoteLines(trimmedNote, by: offset) : trimmedNote
                    noteSections.append((title: part.doc.title, body: shiftedNote))
                }
            }

            // Re-sync segment speaker labels in case a later part upgraded an unnamed speaker's name.
            let labelById = Dictionary(uniqueKeysWithValues: unified.map { ($0.id, $0.displayName) })
            for i in mergedSegments.indices {
                if let label = labelById[mergedSegments[i].speakerId] {
                    mergedSegments[i].speakerLabel = label
                }
            }

            // Compute exact speaker stats from merged segments.
            var speakingSec: [String: Double] = [:]
            var turns: [String: Int] = [:]
            var wordsCount: [String: Int] = [:]
            for seg in mergedSegments {
                speakingSec[seg.speakerId, default: 0] += max(0, seg.end - seg.start)
                turns[seg.speakerId, default: 0] += 1
                let wc = seg.words.isEmpty
                    ? seg.text.split(whereSeparator: \.isWhitespace).count
                    : seg.words.count
                wordsCount[seg.speakerId, default: 0] += wc
            }

            var mergedSpeakers: [MeetingSpeaker] = []
            var mergedEmbeddings: [String: [Float]] = [:]
            var mergedRenames: [String: String] = [:]
            for u in unified {
                let normEmb: [Float]? = u.embeddingSum.isEmpty ? nil : SpeakerVoiceprintStore.normalize(u.embeddingSum)
                if let normEmb, !normEmb.isEmpty {
                    mergedEmbeddings[u.id] = normEmb
                }
                if u.hadExplicitRename && !MeetingSpeaker.isUnnamedLabel(u.displayName) {
                    mergedRenames[u.id] = u.displayName
                }
                mergedSpeakers.append(MeetingSpeaker(
                    id: u.id,
                    displayName: u.displayName,
                    isYou: u.isYou,
                    totalSpeakingSeconds: speakingSec[u.id] ?? 0,
                    turnCount: turns[u.id] ?? 0,
                    wordCount: wordsCount[u.id] ?? 0,
                    embedding: normEmb,
                    deviceId: u.deviceId,
                    participantId: u.participantId
                ))
            }

            let totalWords = mergedSegments.reduce(0) { partial, seg in
                partial + (seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count)
            }
            let overlapWords = mergedSegments.reduce(0) { partial, seg in
                if seg.words.isEmpty {
                    return partial + (seg.isOverlap ? seg.text.split(whereSeparator: \.isWhitespace).count : 0)
                }
                return partial + seg.words.filter(\.isOverlap).count
            }

            var metrics = MeetingQualityMetadata()
            metrics.durationSeconds = max(totalDurationSec, mergedSegments.map(\.end).max() ?? 0)
            metrics.wordCount = totalWords
            metrics.speakerCount = mergedSpeakers.count
            metrics.overlapWordRatio = totalWords > 0 ? Double(overlapWords) / Double(totalWords) : 0
            metrics.asrEngine = parts.first(where: { !$0.doc.metrics.asrEngine.isEmpty })?.doc.metrics.asrEngine ?? ""
            metrics.diarizerEngine = parts.first(where: { !$0.doc.metrics.diarizerEngine.isEmpty })?.doc.metrics.diarizerEngine ?? ""
            metrics.captureMode = combinedCaptureMode

            let firstCreatedAt = parts.first?.doc.createdAt ?? created.createdAt
            let lastEndedAt = parts.last?.doc.endedAt ?? parts.last?.doc.createdAt ?? created.createdAt

            var mergedDoc = MeetingTranscriptDocument(
                id: created.id,
                title: resolvedTitle,
                createdAt: firstCreatedAt,
                endedAt: lastEndedAt,
                status: .completed,
                captureMode: combinedCaptureMode,
                languageMode: combinedLanguageMode,
                speakers: mergedSpeakers,
                segments: mergedSegments,
                soundEvents: mergedSoundEvents.sorted { $0.start < $1.start },
                pauseEvents: mergedPauseEvents.sorted { $0.pausedAtSessionSeconds < $1.pausedAtSessionSeconds },
                metrics: metrics,
                speakerRenames: mergedRenames,
                collab: nil
            )
            if !mergedMicSwitches.isEmpty { mergedDoc.micSwitches = mergedMicSwitches }
            // Their audio comes along, and with it what was never for it. Not known of one, not known of all.
            let excluded = zip(parts, partOffsets).map { part, offset in
                RecordingExclusions.ofSound(in: part.doc, manifest: readManifest(in: part.dir))?
                    .map { [$0.lowerBound + offset, $0.upperBound + offset] }
            }
            if !excluded.contains(where: { $0 == nil }) { mergedDoc.excludedAudioSpans = excluded.flatMap { $0 ?? [] } }

            let combinedNotes: String
            if noteSections.count <= 1 {
                combinedNotes = noteSections.first?.body ?? ""
            } else {
                combinedNotes = noteSections.map { section in
                    "## \(section.title)\n\n\(section.body)"
                }.joined(separator: "\n\n")
            }

            if !combinedNotes.isEmpty {
                saveNotes(combinedNotes, in: destDir)
            }
            if !mergedMoments.isEmpty {
                saveMoments(mergedMoments, in: destDir)
            }
            if !mergedEmbeddings.isEmpty {
                saveSpeakerEmbeddings(mergedEmbeddings, in: destDir)
            }
            try appendManifestEvent(
                .sessionEnd(endedAt: lastEndedAt, durationSeconds: metrics.durationSeconds),
                in: destDir
            )
            // Save notes BEFORE saveTranscript so summary.json's searchIndexText indexes the merged notes too.
            try saveTranscript(mergedDoc, in: destDir)

            if moveOriginalsToTrash {
                for part in parts {
                    try? deleteSession(id: part.id, root: root)
                }
            }

            return CombinedMeetingResult(
                document: mergedDoc,
                directory: destDir,
                notes: combinedNotes,
                moments: mergedMoments,
                sourceIds: parts.map(\.id),
                usedCustomTitle: usedCustomTitle,
                sourceOffsets: Dictionary(
                    zip(parts.map(\.id), partOffsets), uniquingKeysWith: { first, _ in first })
            )
        } catch {
            discardSessionDirectory(destDir)
            throw error
        }
    }

    // MARK: - Helpers

    /// Throws when there is a recording that cannot be read: the parts may be deleted once combined.
    private static func loadCombinedAudioSamples(in sessionDir: URL) throws -> [Float] {
        if let playbackURL = ensurePlaybackAudio(in: sessionDir) {
            if playbackURL.pathExtension.lowercased() == "wav",
               let floats = try? PCM16WAVFile.readFloats(from: playbackURL), !floats.isEmpty
            {
                return floats
            }
            if let floats = try? AudioConverter().resampleAudioFile(path: playbackURL.path), !floats.isEmpty {
                return floats
            }
        }
        let mic = try PCM16WAVFile.loadChunksDirectly(in: sessionDir.appendingPathComponent("mic", isDirectory: true))
        let sys = try PCM16WAVFile.loadChunksDirectly(in: sessionDir.appendingPathComponent("sys", isDirectory: true))
        return mixForPlayback(mic: mic, sys: sys)
    }

    private static func defaultCombinedTitle(for docs: [MeetingTranscriptDocument]) -> String {
        var distinctTitles: [String] = []
        for doc in docs {
            let t = doc.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !MeetingTitleGenerator.isDefaultTitle(t),
               !distinctTitles.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame })
            {
                distinctTitles.append(t)
            }
        }
        if distinctTitles.count == 1 {
            return distinctTitles[0]
        }
        if distinctTitles.count >= 2 {
            let base = "\(distinctTitles[0]) + \(distinctTitles[1])"
            if distinctTitles.count == 2 && base.count <= 60 {
                return base
            }
            let extra = distinctTitles.count - 1
            return "\(distinctTitles[0]) (+\(extra) more)"
        }
        if let first = docs.first, let date = ISO8601DateFormatter().date(from: first.createdAt) {
            return MeetingFormatting.defaultTitle(date: date)
        }
        return MeetingFormatting.defaultTitle()
    }

    /// Shifts `- [mm:ss]` / `- [h:mm:ss]` timestamp bullets inside `notes.md` by `+offsetSeconds`
    /// so clicking a stamped bullet in a combined meeting seeks to the exact stitched time.
    private static func shiftStampedNoteLines(_ notes: String, by offsetSeconds: Double) -> String {
        guard offsetSeconds > 0 else { return notes }
        return notes.components(separatedBy: "\n").map { line -> String in
            guard let parsed = parseMomentLine(line),
                  let seconds = parseClock(parsed.clock)
            else { return line }
            let shiftedClock = MeetingFormatting.clock(seconds + offsetSeconds)
            let range = line.range(of: "[\(parsed.clock)]")
            guard let range else { return line }
            return line.replacingCharacters(in: range, with: "[\(shiftedClock)]")
        }.joined(separator: "\n")
    }
}
