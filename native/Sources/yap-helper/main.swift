import AppKit
import CoreML
import FluidAudio

// yap-helper is the native half of the `yap` npm package. With no arguments it runs as the
// menu bar dictation daemon; the subcommands below back the CLI and print JSON.

let arguments = Array(CommandLine.arguments.dropFirst())

func value(of flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func printJSON(_ object: Any) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("yap-helper: \(message)\n".utf8))
    exit(1)
}

func runAsync(_ work: @escaping () async throws -> Void) -> Never {
    Task {
        do {
            try await work()
            exit(0)
        } catch {
            fail(error.localizedDescription)
        }
    }
    dispatchMain()
}

func resolveModel(_ arguments: [String], config: Config = Config.load()) -> ModelID {
    let name = value(of: "--model", in: arguments) ?? config.model
    guard let model = ModelID(rawValue: name) else {
        fail("unknown model \"\(name)\". Available: \(ModelID.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    return model
}

switch arguments.first {
case "transcribe":
    // transcribe <audio-file> [--model id] [--compute ane|gpu] [--runs n] [--raw] [--vocab "a,b,c"] [--no-learned]
    //            [--lang <code>] [--translate-to <code>]   (canary-1b-v2 / lfm3-audio-2b)
    let rest = Array(arguments.dropFirst())
    guard let path = rest.first, !path.hasPrefix("--") else { fail("usage: transcribe <audio-file>") }
    let loadedConfig = Config.load()
    let model = resolveModel(rest, config: loadedConfig)
    let compute = value(of: "--compute", in: rest).flatMap(ComputeUnits.init(rawValue:)) ?? .ane
    let runs = max(1, value(of: "--runs", in: rest).flatMap { Int($0) } ?? 1)
    let asrOptions: ASROptions
    do { asrOptions = try ASROptions.parse(rest, model: model) } catch { fail(error.localizedDescription) }
    runAsync {
        let samples = try AudioConverter().resampleAudioFile(path: path)
        let transcriber = Transcriber(model: model, compute: compute, options: asrOptions)
        let loadStarted = Date()
        try await transcriber.load { message in Log.info(message) }
        let loadMs = Date().timeIntervalSince(loadStarted) * 1000

        let format = !rest.contains("--raw") && loadedConfig.format
        let localPolish =
            !rest.contains("--raw") && !rest.contains("--no-polish")
            && (rest.contains("--polish") || loadedConfig.localPolish)
        if localPolish {
            SpeechRewriter.setPreferredModel(loadedConfig.localLLMModel)
            _ = await DictationRewriter.warmUp()
        }
        let terms = (value(of: "--vocab", in: rest) ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        let profile = FileTranscription(config: loadedConfig, arguments: rest, extra: terms)
        var plan: VocabularyPlan?
        var vocabularyMs = 0.0
        if model.usesCtcVocabulary && !profile.specs.isEmpty {
            do {
                try await transcriber.loadVocabularySupport()
                let started = Date()
                plan = await transcriber.prepareVocabulary(
                    specs: profile.specs, classBTriggers: profile.learned.classBTriggers)
                vocabularyMs = (Date().timeIntervalSince(started) * 10_000).rounded() / 10
            } catch {
                // Optional acoustic rescoring should not prevent ordinary offline transcription.
                if !terms.isEmpty { throw error }
                Log.info("file transcription: acoustic vocabulary unavailable, using text corrections")
            }
        }
        var raw = ""
        var text = ""
        var fixes = 0
        var boosted: [String] = []
        var timings: [Double] = []
        for _ in 0..<runs {
            let started = Date()
            let transcript = try await transcriber.transcribe(samples, plan: plan, names: profile.names)
            raw = transcript.text
            fixes = transcript.fixes
            boosted = transcript.boostedTerms
            text = await Dictation.finalize(
                from: raw, format: format, localPolish: localPolish, screen: profile.vocabulary, learned: profile.learned,
                acoustic: transcript.acoustic, itn: loadedConfig.enableITN)
            text = profile.replacements.apply(to: text)
            timings.append((Date().timeIntervalSince(started) * 10_000).rounded() / 10)
        }
        if localPolish {
            await SpeechRewriter.shared.shutdown()
        }
        var output: [String: Any] = [
            "text": text,
            "raw": raw,
            "model": model.rawValue,
            "compute": compute.rawValue,
            "audioSeconds": Double(samples.count) / Recorder.targetSampleRate,
            "loadMs": loadMs.rounded(),
            "vocabularyTerms": profile.vocabulary?.terms.count ?? 0,
            "acousticVocabularyTerms": plan?.terms.count ?? 0,
            "vocabularyFixes": fixes,
            "vocabularyPrepareMs": vocabularyMs,
            "transcribeMs": timings,
        ]
        if model.isExperimental { output["experimental"] = true }
        if let language = asrOptions.language { output["language"] = language }
        if let target = asrOptions.translateTo { output["translateTo"] = target }
        if !boosted.isEmpty { output["boostedTerms"] = boosted }
        printJSON(output)
    }

case "batch-eval":
    // batch-eval [--model id] [--compute ane|gpu] [--raw] [--no-fdt] [--runs n]
    // Runs many takes through the same steps as the app, loading the model once. Reads one JSON
    // object per line from stdin and writes one per line to stdout:
    //   {"id": "a", "wav": "/path/a.wav", "screen": ["text on screen"], "vocabulary": ["always"]}
    // "screen" and "vocabulary" are optional. With "transcript" in place of "wav" only the text
    // steps run, which is enough to try a formatting rule on transcripts saved earlier.
    let rest = Array(arguments.dropFirst())
    let model = resolveModel(rest)
    let compute = value(of: "--compute", in: rest).flatMap(ComputeUnits.init(rawValue:)) ?? .ane
    let format = !rest.contains("--raw")
    let localPolish = rest.contains("--polish")
    let useFDT = !rest.contains("--no-fdt")
    let itn = rest.contains("--itn")
    let runs = max(1, value(of: "--runs", in: rest).flatMap { Int($0) } ?? 1)
    runAsync {
        let transcriber = Transcriber(model: model, compute: compute)
        var loaded = false
        Vocabulary.warmUp()
        if format && useFDT && DisfluencyCleaner.shared.isAvailable {
            DisfluencyCleaner.shared.warmUp()
        }
        if localPolish {
            _ = await DictationRewriter.warmUp()
        }
        func milliseconds(since start: Date) -> Double { (Date().timeIntervalSince(start) * 10_000).rounded() / 10 }

        while let line = readLine() {
            guard let data = line.data(using: .utf8), !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let take = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                fail("each line must be a JSON object")
            }
            let screenTexts = take["screen"] as? [String] ?? []
            let always = take["vocabulary"] as? [String] ?? []
            let bundleID = take["bundleId"] as? String
            var output: [String: Any] = ["id": take["id"] ?? NSNull()]

            var screen: ScreenVocabulary?
            if !screenTexts.isEmpty || !always.isEmpty {
                screen = ScreenVocabulary(texts: screenTexts, always: always)
                output["vocabularyTerms"] = screen?.terms.count ?? 0
            }

            if let transcript = take["transcript"] as? String {
                let started = Date()
                output["raw"] = transcript
                output["text"] = await Dictation.finalize(
                    from: transcript, format: format, localPolish: localPolish, useFDT: useFDT,
                    screen: screen, bundleIdentifier: bundleID, itn: itn)
                output["formatMs"] = milliseconds(since: started)
            } else if let path = take["wav"] as? String {
                if !loaded {
                    try await transcriber.load { message in Log.info(message) }
                    loaded = true
                }
                let samples = try AudioConverter().resampleAudioFile(path: path)
                if screen != nil {
                    // As in the app, this happens while the user is still talking.
                    try await transcriber.loadVocabularySupport()
                    let started = Date()
                    let plan = await transcriber.prepareVocabulary(screen?.terms ?? [])
                    screen?.plan = plan
                    output["vocabularyPrepareMs"] = milliseconds(since: started)
                }
                // What the app times: from the end of the take to the text being ready to paste.
                // The fastest of `--runs`, so that a busy machine does not pass for a slow change.
                var fastest = Double.infinity
                for _ in 0..<runs {
                    let started = Date()
                    let transcript = try await transcriber.transcribe(samples, plan: screen?.plan)
                    let formatStarted = Date()
                    let text = await Dictation.finalize(
                        from: transcript.text, format: format, localPolish: localPolish, useFDT: useFDT,
                        screen: screen, bundleIdentifier: bundleID, itn: itn)
                    output["formatMs"] = milliseconds(since: formatStarted)
                    fastest = min(fastest, milliseconds(since: started))
                    output["raw"] = transcript.text
                    output["text"] = text
                    output["vocabularyFixes"] = transcript.fixes
                    output["checkedVocabulary"] = transcript.checkedVocabulary
                    await transcriber.settle()
                }
                output["transcribeMs"] = fastest
                output["audioSeconds"] = Double(samples.count) / Recorder.targetSampleRate
            } else {
                fail("each line needs \"wav\" or \"transcript\"")
            }
            let encoded = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
            FileHandle.standardOutput.write(encoded + Data("\n".utf8))
        }
        if localPolish {
            await SpeechRewriter.shared.shutdown()
        }
    }

case "batch-transcribe":
    // batch-transcribe <manifest.json> [--model id] [--split dev|test|all] [--raw] [--no-fdt] [--use-vocab]
    let rest = Array(arguments.dropFirst())
    guard let manifestPath = rest.first, !manifestPath.hasPrefix("--") else {
        fail("usage: batch-transcribe <manifest.json> [--model id] [--split dev|test|all] [--raw] [--no-fdt] [--use-vocab]")
    }
    let model = resolveModel(rest)
    let splitFilter = value(of: "--split", in: rest) ?? "all"
    let rawOnly = rest.contains("--raw")
    let useFDT = !rest.contains("--no-fdt") && !rawOnly
    let useVocab = rest.contains("--use-vocab")
    runAsync {
        let data = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        let transcriber = Transcriber(model: model, compute: .ane)
        try await transcriber.load { message in Log.info(message) }
        if useVocab { try await transcriber.loadVocabularySupport() }
        if useFDT { DisfluencyCleaner.shared.warmUp() }

        var results: [[String: Any]] = []
        for row in rows {
            if splitFilter != "all", (row["split"] as? String) != splitFilter { continue }
            guard let wav = row["wavPath"] as? String else { continue }
            let samples = try AudioConverter().resampleAudioFile(path: wav)
            let vocabTerms = ((row["axContext"] as? [String]) ?? []) + ((row["dictionaryContext"] as? [String]) ?? [])
            let terms = Array(NSOrderedSet(array: vocabTerms).compactMap { $0 as? String }.prefix(50))
            let plan = (useVocab && !terms.isEmpty) ? await transcriber.prepareVocabulary(terms.filter { !$0.contains(where: \.isNumber) }) : nil

            let t0 = Date()
            let transcript = try await transcriber.transcribe(samples, plan: plan)
            let raw = transcript.text
            let screen = (useVocab && !terms.isEmpty)
                ? ScreenVocabulary(texts: terms, always: [], supportsInlineCode: false)
                : nil
            let text = Dictation.text(from: raw, format: !rawOnly, useFDT: useFDT, screen: screen)
            let ms = (Date().timeIntervalSince(t0) * 1000).rounded()
            results.append([
                "id": row["id"] ?? "",
                "split": row["split"] ?? "",
                "raw": raw,
                "text": text,
                "ms": ms,
            ])
        }
        printJSON(results)
    }

case "lab":
    labMain(Array(arguments.dropFirst()))

case "meeting-bench":
    // meeting-bench --audio <wav> [--mic <wav> --sys <wav>] [--asr <id>] [--diarizer <id>]
    //               [--strategy word-viterbi|turn-transcribe] [--diarize-only] [--asr-only]
    //               [--out-dir <dir>] [--id <uri>] [--compute ane|gpu]
    let rest = Array(arguments.dropFirst())
    let audioPath = value(of: "--audio", in: rest)
    let micPath = value(of: "--mic", in: rest)
    let sysPath = value(of: "--sys", in: rest)
    guard audioPath != nil || (micPath != nil && sysPath != nil) else {
        fail("usage: meeting-bench --audio <wav> | (--mic <wav> --sys <wav>) [--asr id] [--diarizer id] [--diarize-only] [--asr-only] [--out-dir dir]")
    }
    let asrName = value(of: "--asr", in: rest) ?? Config.load().meetingASRModel
    guard let asrEngine = MeetingASREngineID(rawValue: asrName) else {
        fail("unknown meeting ASR engine \"\(asrName)\"")
    }
    let diarizerName = value(of: "--diarizer", in: rest) ?? Config.load().meetingDiarizer
    guard let diarizerEngine = MeetingDiarizerID(rawValue: diarizerName) else {
        fail("unknown meeting diarizer \"\(diarizerName)\"")
    }
    let langMode = value(of: "--lang", in: rest).flatMap(MeetingLanguageMode.init(rawValue:)) ?? .auto
    let strategy = value(of: "--strategy", in: rest) ?? "word-viterbi"
    let compute = value(of: "--compute", in: rest).flatMap(ComputeUnits.init(rawValue:)) ?? .ane
    let diarizeOnly = rest.contains("--diarize-only")
    let asrOnly = rest.contains("--asr-only")
    let outDirPath = value(of: "--out-dir", in: rest)
    let uri = value(of: "--id", in: rest) ?? URL(fileURLWithPath: audioPath ?? sysPath!).deletingPathExtension().lastPathComponent

    runAsync {
        if diarizeOnly, let audioPath {
            let url = URL(fileURLWithPath: audioPath)
            let samples = try AudioConverter().resampleAudioFile(path: audioPath)
            let duration = Double(samples.count) / 16_000.0
            let out = try await MeetingDiarizerRunner.run(
                engine: diarizerEngine, audio: samples, audioFileURL: url, computeUnits: compute.coreML
            ) { msg in Log.info(msg) }
            let rttmLines = out.segments.map { seg in
                String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> %@ <NA> <NA>", uri, seg.start, max(0.01, seg.end - seg.start), seg.speakerId)
            }
            let rttm = rttmLines.joined(separator: "\n") + (rttmLines.isEmpty ? "" : "\n")
            if let outDirPath {
                let dir = URL(fileURLWithPath: outDirPath, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(rttm.utf8).write(to: dir.appendingPathComponent("\(uri).rttm"))
            }
            printJSON([
                "id": uri,
                "diarizer": diarizerEngine.rawValue,
                "durationSeconds": duration,
                "processingSeconds": out.processingSeconds,
                "rtfx": out.processingSeconds > 0 ? duration / out.processingSeconds : 0,
                "peakMemoryMB": ProcessMemory.peakPhysicalFootprintMB(),
                "speakerCount": Set(out.segments.map(\.speakerId)).count,
                "segmentCount": out.segments.count,
                "rttm": rttm,
            ])
        } else if asrOnly, let audioPath {
            let samples = try AudioConverter().resampleAudioFile(path: audioPath)
            let duration = Double(samples.count) / 16_000.0
            let res = try await MeetingASRRunner.transcribeLongForm(
                engine: asrEngine, audio: samples, channel: .mixed, computeUnits: compute.coreML
            ) { msg in Log.info(msg) }
            let text = MeetingSpeakerAttribution.joinWords(res.words.map(\.text))
            printJSON([
                "id": uri,
                "asr": asrEngine.rawValue,
                "durationSeconds": duration,
                "processingSeconds": res.processingSeconds,
                "rtfx": res.processingSeconds > 0 ? duration / res.processingSeconds : 0,
                "peakMemoryMB": ProcessMemory.peakPhysicalFootprintMB(),
                "wordCount": res.words.count,
                "text": text,
                "words": res.words.map { ["text": $0.text, "start": $0.start, "end": $0.end, "conf": $0.confidence] },
            ])
        } else {
            var opts = MeetingFinalizer.Options()
            opts.asrEngine = asrEngine
            opts.diarizerEngine = diarizerEngine
            opts.languageMode = langMode
            opts.strategy = strategy
            opts.computeUnits = compute.coreML
            let doc: MeetingTranscriptDocument
            if let micPath, let sysPath {
                doc = try await MeetingFinalizer.processDualChannel(
                    id: uri, title: uri,
                    micURL: URL(fileURLWithPath: micPath),
                    sysURL: URL(fileURLWithPath: sysPath),
                    options: opts
                ) { msg in Log.info(msg) }
            } else {
                doc = try await MeetingFinalizer.processSingleChannel(
                    id: uri, title: uri,
                    audioURL: URL(fileURLWithPath: audioPath!),
                    options: opts
                ) { msg in Log.info(msg) }
            }
            if let outDirPath {
                let dir = URL(fileURLWithPath: outDirPath, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(doc).write(to: dir.appendingPathComponent("\(uri).json"))
                try Data(doc.renderRTTM(fileID: uri).utf8).write(to: dir.appendingPathComponent("\(uri).rttm"))
                try Data(doc.renderCTM(fileID: uri).utf8).write(to: dir.appendingPathComponent("\(uri).ctm"))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(doc)
            print(String(decoding: data, as: UTF8.self))
        }
    }

case "meeting-setup":
    runAsync {
        try await MeetingFinalizer.prepareModels { msg in
            Log.info("meeting-setup: \(msg)")
        }
        printJSON([
            "ready": MeetingModelsSetup.isReady,
            "missing": MeetingModelsSetup.missingComponents,
        ])
    }

case "speaker-embed":
    // speaker-embed --wav <path>
    let rest = Array(arguments.dropFirst())
    guard let wavPath = value(of: "--wav", in: rest) else {
        fail("usage: speaker-embed --wav <path>")
    }
    runAsync {
        let emb = try await MeetingFinalizer.extractVoiceprintEmbedding(
            fromWAV: URL(fileURLWithPath: wavPath))
        struct EmbedOut: Encodable { let embedding: [Float] }
        let data = try JSONEncoder().encode(EmbedOut(embedding: emb))
        print(String(decoding: data, as: UTF8.self))
    }

case "meeting-finalize":
    // meeting-finalize --session <dir> [--asr id] [--diarizer id] [--lang auto|en|multilingual] [--include-dictation]
    let rest = Array(arguments.dropFirst())
    guard let sessionPath = value(of: "--session", in: rest) else {
        fail("usage: meeting-finalize --session <dir> [--asr id] [--diarizer id] [--denoise] [--emotion] [--embedder auto|campplus|wespeaker]")
    }
    var opts = MeetingFinalizer.Options()
    // Opt-in Core ML enhancements follow the user's config; flags can force them for evals.
    opts.applyEnhancements(from: Config.load())
    if rest.contains("--denoise") { opts.denoiseBeforeTranscribe = true }
    if rest.contains("--no-denoise") { opts.denoiseBeforeTranscribe = false }
    if rest.contains("--emotion") { opts.emotionTagging = true }
    if rest.contains("--no-emotion") { opts.emotionTagging = false }
    if let embedder = value(of: "--embedder", in: rest) {
        opts.speakerEmbedder = MeetingSpeakerEmbedderChoice(configValue: embedder)
    }
    if let asrName = value(of: "--asr", in: rest), let asr = MeetingASREngineID(rawValue: asrName) {
        opts.asrEngine = asr
    }
    if let diarName = value(of: "--diarizer", in: rest), let diar = MeetingDiarizerID(rawValue: diarName) {
        opts.diarizerEngine = diar
    }
    if let langName = value(of: "--lang", in: rest), let lang = MeetingLanguageMode(rawValue: langName) {
        opts.languageMode = lang
    }
    if rest.contains("--include-dictation") {
        opts.excludeDictationSpans = false
    }
    if let strat = value(of: "--strategy", in: rest) {
        opts.strategy = strat
    }
    opts.vocabularyContext = MeetingVocabularyContext.loadFromDisk()
    runAsync {
        // Q3: Reuse loaded Core ML models (ASR, Nemotron 3, WeSpeaker) across dual-channel,
        // multi-slice (> 12 min), and multi-mic tracks inside this one-shot finalize process.
        MeetingWarmModelCache.shared.isEnabled = true
        let doc = try await MeetingFinalizer.finalizeSession(at: URL(fileURLWithPath: sessionPath), options: opts) { msg in
            Log.info(msg)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(doc)
        print(String(decoding: data, as: UTF8.self))
    }

case "ambient-finalize":
    // Warm-TTL (.background QoS, off-ANE) incremental slice finalizer worker.
    let rest = Array(arguments.dropFirst())
    let ttl = value(of: "--idle-ttl", in: rest).flatMap(Double.init) ?? AmbientFinalizeWorker.defaultIdleTTLSeconds
    runAsync {
        await AmbientFinalizeWorker.runCLI(idleTTLSeconds: max(5, ttl))
    }

case "meeting-replay":
    // File-backed Swift replay through the real TwoStageSpeechGate + AmbientSliceStateMachine +
    // MeetingFinalizer + CrossSliceSpeakerStitcher + MeetingStorageTier pipeline.
    // Usage: meeting-replay --audio <wav> | (--sys <wav> --mic <wav>) [--silero] [--compute gpu|ane] [--out <json>]
    let rest = Array(arguments.dropFirst())
    let audioPath = value(of: "--audio", in: rest)
    let sysPath = value(of: "--sys", in: rest)
    let micPath = value(of: "--mic", in: rest)
    guard let primaryPath = audioPath ?? sysPath else {
        fail("usage: meeting-replay --audio <wav> | (--sys <wav> --mic <wav>) [--silero] [--compute gpu|ane] [--out <json>]")
    }
    let useSilero = rest.contains("--silero")
    let computeArg = value(of: "--compute", in: rest) ?? "gpu"
    let computeUnits: MLComputeUnits = (computeArg == "ane") ? .cpuAndNeuralEngine : .cpuAndGPU
    let outPath = value(of: "--out", in: rest)
    var cfg = AmbientSliceConfig.default
    if let s = value(of: "--silence", in: rest).flatMap(Double.init) { cfg.silenceSliceSeconds = s }
    if let g = value(of: "--episode-gap", in: rest).flatMap(Double.init) { cfg.episodeGapSeconds = g }
    if let soft = value(of: "--soft-max", in: rest).flatMap(Double.init) { cfg.softMaxSliceSeconds = soft }
    if let hard = value(of: "--hard-max", in: rest).flatMap(Double.init) { cfg.hardMaxSliceSeconds = hard }

    runAsync {
        let report = try await MeetingReplayRunner.run(
            primaryURL: URL(fileURLWithPath: primaryPath),
            micURL: micPath.map { URL(fileURLWithPath: $0) },
            useSilero: useSilero,
            computeUnits: computeUnits,
            config: cfg
        ) { msg in
            Log.info("meeting-replay: \(msg)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(report)
        if let outPath {
            try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
            let summary: [String: Any] = [
                "scenario": report.scenario,
                "slices": report.sliceCount,
                "episodes": report.episodeCount,
                "speakers": report.speakerCount,
                "words": report.wordCount,
                "processingSeconds": report.processingSeconds,
                "peakMemoryMB": report.peakMemoryMB,
                "rawPCMBytes": report.rawPCMBytes,
                "compactAudioBytes": report.compactAudioBytes,
                "out": outPath,
            ]
            printJSON(summary)
        } else {
            print(String(decoding: data, as: UTF8.self))
        }
    }

case "meeting-preview":
    // Isolated off-ANE (.cpuAndGPU / .cpuOnly) live preview + real-time diarization & Voice ID worker
    // spawned by MeetingController. Supports both:
    // - Legacy single-shot ASR: `{"wavPath":"..."}` -> `{"text":"..."}` (used by collaborative rooms)
    // - Streaming diarized live transcription:
    //   `{"op":"init","captureMode":"dual-channel"|"single-mic","localDisplayName":"You"}`
    //   `{"op":"audio","channel":"mic"|"system","wavPath":"...","startSeconds":1.5,"bleedWavPath":"..."}`
    //   `{"op":"reset"}`
    runAsync {
        struct PreviewReq: Decodable {
            let op: String?
            let wavPath: String?
            let bleedWavPath: String?
            let channel: String?
            let startSeconds: Double?
            let captureMode: String?
            let localDisplayName: String?
            let sensitivity: String?
        }
        struct LegacyResp: Encodable {
            let text: String
            /// When each word was said, for Quick Catch-Up.
            let words: [QuickRecapLiveASRWord]
        }
        struct StreamResp: Encodable {
            let ok: Bool
            let upserted: [MeetingSegment]
            let removedIds: [String]
            let diarizerActive: Bool
        }

        let asrManager = try await LiveMeetingPreviewEngine.loadLiveASRManager(computeUnits: .cpuAndGPU)
        var liveEngine: LiveMeetingPreviewEngine? = nil
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty,
                  let req = try? decoder.decode(PreviewReq.self, from: Data(line.utf8))
            else { continue }

            if let op = req.op {
                switch op {
                case "init":
                    var cfg = LiveMeetingPreviewEngine.Configuration()
                    if let m = req.captureMode, let parsed = MeetingCaptureMode(rawValue: m) {
                        cfg.captureMode = parsed
                    }
                    if let name = req.localDisplayName, !name.isEmpty {
                        cfg.localDisplayName = name
                    }
                    if let sens = req.sensitivity, let parsed = SpeakerMatchSensitivity(rawValue: sens) {
                        cfg.sensitivity = parsed
                    }
                    cfg.suppressMusic = Config.load().meetingMusicSuppression
                    // Load Nemotron3 `.fast` (.cpuOnly) + WeSpeaker (.cpuOnly) lazily on first init.
                    var nemotronModels: Nemotron3Models? = nil
                    nemotronModels = try? await Nemotron3Models.loadFromHuggingFace(
                        config: .fast, computeUnits: .cpuOnly)
                    var embedder: OfflineDiarizerManager? = nil
                    let mgr = OfflineDiarizerManager(config: .default)
                    let cpuCfg = MLModelConfiguration()
                    cpuCfg.computeUnits = .cpuOnly
                    if (try? await mgr.prepareModels(configuration: cpuCfg)) != nil {
                        embedder = mgr
                    }
                    liveEngine = LiveMeetingPreviewEngine(
                        config: cfg,
                        asrManager: asrManager,
                        nemotronModels: nemotronModels,
                        embedManager: embedder
                    )
                    if let data = try? encoder.encode(StreamResp(
                        ok: true, upserted: [], removedIds: [], diarizerActive: nemotronModels != nil))
                    {
                        print(String(decoding: data, as: UTF8.self))
                        fflush(stdout)
                    }

                case "reset":
                    liveEngine?.reset()
                    if let data = try? encoder.encode(StreamResp(
                        ok: true, upserted: [], removedIds: [], diarizerActive: liveEngine != nil))
                    {
                        print(String(decoding: data, as: UTF8.self))
                        fflush(stdout)
                    }

                case "audio":
                    var resp = StreamResp(ok: false, upserted: [], removedIds: [], diarizerActive: false)
                    if let engine = liveEngine,
                       let wavPath = req.wavPath,
                       let samples = try? PCM16WAVFile.readFloats(from: URL(fileURLWithPath: wavPath)),
                       !samples.isEmpty
                    {
                        let ch: MeetingChannel = (req.channel == "system") ? .system : .mic
                        let bleedSamples: [Float]? = req.bleedWavPath.flatMap {
                            try? PCM16WAVFile.readFloats(from: URL(fileURLWithPath: $0))
                        }
                        let reply = await engine.ingest(
                            channel: ch,
                            samples16k: samples,
                            chunkStartSeconds: req.startSeconds ?? 0,
                            systemAudioForBleed: bleedSamples
                        )
                        resp = StreamResp(
                            ok: true,
                            upserted: reply.upserted,
                            removedIds: reply.removedIds,
                            diarizerActive: reply.diarizerActive
                        )
                    }
                    if let data = try? encoder.encode(resp) {
                        print(String(decoding: data, as: UTF8.self))
                        fflush(stdout)
                    }

                default:
                    if let data = try? encoder.encode(StreamResp(ok: false, upserted: [], removedIds: [], diarizerActive: false)) {
                        print(String(decoding: data, as: UTF8.self))
                        fflush(stdout)
                    }
                }
                continue
            }

            // Legacy single-shot ASR path (`{"wavPath":"..."}`).
            var outText = ""
            var outWords: [QuickRecapLiveASRWord] = []
            if let wavPath = req.wavPath,
               let samples = try? PCM16WAVFile.readFloats(from: URL(fileURLWithPath: wavPath)),
               !samples.isEmpty
            {
                var padded = samples
                if padded.count < 16_000 {
                    padded.append(contentsOf: [Float](repeating: 0, count: 16_000 - padded.count))
                }
                var state = TdtDecoderState.make(decoderLayers: await asrManager.decoderLayerCount)
                if let res = try? await asrManager.transcribe(padded, decoderState: &state) {
                    outText = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    outWords = buildWordTimings(from: res.tokenTimings ?? []).map {
                        QuickRecapLiveASRWord(text: $0.word.trimmingCharacters(in: .whitespacesAndNewlines), start: $0.startTime, end: $0.endTime)
                    }
                }
            }
            if let data = try? encoder.encode(LegacyResp(text: outText, words: outWords)) {
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
            }
        }
    }

case "meeting":
    // meeting <start|stop|list|show|rename|recover|panel>
    let rest = Array(arguments.dropFirst())
    let sub = rest.first ?? ""
    // Set when a hook drives Yap, so the daemon can stop runaway hook → meeting → hook chains.
    let hookDepth = Int(ProcessInfo.processInfo.environment["YAP_HOOK_DEPTH"] ?? "")
    func resolveUniqueSession(_ prefix: String, in sessions: [MeetingSessionRecord]) -> MeetingSessionRecord {
        if let exact = sessions.first(where: { $0.id == prefix }) {
            return exact
        }
        let matches = sessions.filter { $0.id.hasPrefix(prefix) }
        if matches.isEmpty {
            fail("no meeting found matching \"\(prefix)\"")
        }
        if matches.count > 1 {
            let ids = matches.prefix(5).map(\.id).joined(separator: ", ")
            fail("ambiguous meeting prefix \"\(prefix)\" matches \(matches.count) sessions (\(ids))")
        }
        return matches[0]
    }
    switch sub {
    case "start":
        let req = MeetingIPCRequest(
            command: "start",
            title: value(of: "--title", in: rest),
            mode: value(of: "--mode", in: rest),
            lang: value(of: "--lang", in: rest),
            hookDepth: hookDepth
        )
        guard let resp = MeetingIPC.send(req) else {
            fail("Yap is not running. Launch Yap first (`yap start`) before starting a meeting.")
        }
        guard resp.ok else {
            fail(resp.error ?? "Yap refused to start meeting recording.")
        }
        printJSON([
            "started": true,
            "sessionId": resp.sessionId ?? "",
            "message": resp.message ?? "Started meeting recording.",
        ])

    case "stop":
        let req = MeetingIPCRequest(command: "stop", title: nil, mode: nil, lang: nil, hookDepth: hookDepth)
        guard let resp = MeetingIPC.send(req) else {
            fail("Yap is not running.")
        }
        guard resp.ok else {
            fail(resp.error ?? "No meeting is currently recording.")
        }
        printJSON([
            "stopped": true,
            "sessionId": resp.sessionId ?? "",
            "message": resp.message ?? "Stopped meeting recording and queued finalization.",
        ])

    case "list":
        let sessions = MeetingStore.listSessions()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try! encoder.encode(sessions)
        print(String(decoding: data, as: UTF8.self))

    case "show":
        let argsAfter = Array(rest.dropFirst())
        guard let prefix = argsAfter.first, !prefix.hasPrefix("--") else {
            fail("usage: meeting show <id> [--format markdown|json|rttm]")
        }
        let format = value(of: "--format", in: argsAfter) ?? "markdown"
        let sessions = MeetingStore.listSessions()
        let match = resolveUniqueSession(prefix, in: sessions)
        guard let doc = MeetingStore.loadTranscript(in: URL(fileURLWithPath: match.directoryPath)) else {
            fail("meeting \"\(match.id)\" has not been finalized yet (run `yap meeting recover`)")
        }
        if format == "json" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try! encoder.encode(doc)
            print(String(decoding: data, as: UTF8.self))
        } else if format == "rttm" {
            printJSON(["id": doc.id, "format": "rttm", "content": doc.renderRTTM()])
        } else {
            printJSON(["id": doc.id, "format": "markdown", "content": doc.renderMarkdown()])
        }

    case "rename":
        let argsAfter = Array(rest.dropFirst())
        guard argsAfter.count >= 3 else {
            fail("usage: meeting rename <id> <speaker-id> <new-name>")
        }
        let prefix = argsAfter[0]
        let speakerId = argsAfter[1]
        let newName = argsAfter.dropFirst(2).joined(separator: " ")
        let sessions = MeetingStore.listSessions()
        let match = resolveUniqueSession(prefix, in: sessions)
        do {
            _ = try MeetingStore.renameSpeaker(id: match.id, speakerId: speakerId, displayName: newName)
            printJSON(["id": match.id, "speakerId": speakerId, "displayName": newName])
        } catch {
            fail(error.localizedDescription)
        }

    case "recover":
        let cfg = Config.load()
        let dirs = MeetingStore.recoverInterruptedSessions()
        runAsync {
            var recovered: [String] = []
            var opts = MeetingFinalizer.Options()
            opts.asrEngine = MeetingASREngineID(rawValue: cfg.meetingASRModel) ?? .fluidPro
            opts.diarizerEngine = MeetingDiarizerID(rawValue: cfg.meetingDiarizer) ?? .nemotron3Rolling
            opts.languageMode = cfg.meetingLanguage
            opts.excludeDictationSpans = cfg.meetingExcludeDictation
            opts.applyEnhancements(from: cfg)
            for dir in dirs {
                _ = try await MeetingFinalizer.finalizeSession(at: dir, options: opts) { msg in Log.info(msg) }
                recovered.append(dir.lastPathComponent)
            }
            printJSON(["recovered": recovered])
        }

    case "panel", "panels":
        MeetingPanelCLI.run(Array(rest.dropFirst())) { prefix in
            resolveUniqueSession(prefix, in: MeetingStore.listSessions())
        }

    default:
        fail("usage: meeting <start|stop|list|show|rename|recover|panel>")
    }

case "ambient":
    // ambient <search|on|off|pause [minutes]|resume|forget [15m|1h|episode]|status>
    let sub = arguments.dropFirst().first ?? "status"
    let rest = Array(arguments.dropFirst(2))
    switch sub {
    case "search":
        do { try AmbientSearch.run(rest) } catch { fail(error.localizedDescription) }
    case "on":
        let req = MeetingIPCRequest(command: "ambient-on")
        if let resp = MeetingIPC.send(req) {
            if resp.ok { printJSON(["ok": true, "message": resp.message ?? "Ambient enabled."]) }
            else { fail(resp.error ?? "failed to enable ambient") }
        } else {
            Config.persist("ambientEnabled", true)
            printJSON(["ok": true, "message": "Ambient enabled in config (will start when Yap launches)."])
        }
    case "off":
        let req = MeetingIPCRequest(command: "ambient-off")
        if let resp = MeetingIPC.send(req) {
            if resp.ok { printJSON(["ok": true, "message": resp.message ?? "Ambient disabled."]) }
            else { fail(resp.error ?? "failed to disable ambient") }
        } else {
            Config.persist("ambientEnabled", false)
            printJSON(["ok": true, "message": "Ambient disabled in config."])
        }
    case "pause":
        let mins = rest.first.flatMap(Int.init)
        let req = MeetingIPCRequest(command: "ambient-pause", minutes: mins)
        guard let resp = MeetingIPC.send(req) else {
            fail("Yap daemon is not running. Start it with `yap start` first.")
        }
        if resp.ok { printJSON(["ok": true, "message": resp.message ?? "Ambient privacy-muted."]) }
        else { fail(resp.error ?? "failed to pause ambient") }
    case "resume":
        let req = MeetingIPCRequest(command: "ambient-resume")
        guard let resp = MeetingIPC.send(req) else {
            fail("Yap daemon is not running.")
        }
        if resp.ok { printJSON(["ok": true, "message": resp.message ?? "Ambient resumed."]) }
        else { fail(resp.error ?? "failed to resume ambient") }
    case "forget":
        let rawWin = rest.first ?? "15m"
        let req = MeetingIPCRequest(command: "ambient-forget", window: rawWin)
        if let resp = MeetingIPC.send(req, timeoutSeconds: 10.0) {
            if resp.ok { printJSON(["ok": true, "message": resp.message ?? "Forgot recent ambient audio."]) }
            else { fail(resp.error ?? "failed to forget ambient audio") }
        } else if MeetingIPC.isDaemonListening() {
            // The daemon is alive but slow: it owns the open episode, so never race it on disk.
            fail("Yap is busy and did not confirm the forget in time. Try again in a moment.")
        } else {
            // Offline forget (daemon not running): delete every ambient episode whose span
            // overlaps the window, then prune cues, open loops, and the agent context file.
            let win = AmbientRecordingController.ForgetWindow(rawValue: rawWin) ?? .last15Minutes
            let result = AmbientOfflineForget.run(window: win)
            printJSON(["ok": true, "message": "Permanently removed \(result) ambient episode(s) (\(win.label))."])
        }
    case "status":
        let req = MeetingIPCRequest(command: "ambient-status")
        if let resp = MeetingIPC.send(req) {
            printJSON(["ok": resp.ok, "status": resp.message ?? "", "activeEpisodeId": resp.sessionId as Any])
        } else {
            let cfg = Config.load()
            printJSON(["ok": true, "status": cfg.ambientEnabled ? "enabled (daemon not running)" : "off (daemon not running)"])
        }
    default:
        fail("usage: ambient <search|on|off|pause [minutes]|resume|forget [15m|1h|episode]|status>")
    }

case "download":
    let model = resolveModel(Array(arguments.dropFirst()))
    runAsync {
        try await Transcriber(model: model).load { message in Log.info(message) }
        printJSON(["model": model.rawValue, "ready": true])
    }

case "models":
    printJSON(ModelID.allCases.map { ["id": $0.rawValue, "summary": $0.summary, "experimental": $0.isExperimental] })

case "speak":
    // speak [text...] [--tts-engine phonon|kokoro|neutts|supertonic3|chatterbox-nano|chatterbox]
    //       [--emotion e] [--speaker s] [--lang code] [--speed 0.5..2.0] [--output file.wav] [--no-play]
    //       (text from stdin when none is given)
    let rest = Array(arguments.dropFirst())
    let speakOptions: SpeakOptions
    do {
        speakOptions = try SpeakOptions.parse(rest)
        try speakOptions.checkAvailability()
    } catch {
        fail(error.localizedDescription)
    }
    var speakText = speakOptions.text ?? ""
    if speakText.isEmpty || speakText == "-" {
        speakText = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    }
    guard !speakText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        fail(SpeakError.emptyText.localizedDescription)
    }
    if !speakOptions.play && speakOptions.output == nil {
        fail("--no-play needs --output <file.wav>, or there is nothing to do")
    }
    runAsync {
        let tts = ExpressiveTTS.shared
        let loadStarted = Date()
        try await tts.prepare(speakOptions)
        let loadMs = (Date().timeIntervalSince(loadStarted) * 1000).rounded()
        let player = speakOptions.play ? try PCMStreamPlayer(sampleRate: speakOptions.engine.sampleRate) : nil
        let synthStarted = Date()
        let firstAudio = OnceFlag()
        let firstAudioMs = LockedValue<Double?>(nil)
        let audio = try await tts.synthesize(
            speakText,
            options: speakOptions,
            speedProvider: { speakOptions.speed ?? 1.0 }
        ) { chunk in
            if firstAudio.claim() {
                firstAudioMs.set((Date().timeIntervalSince(synthStarted) * 1000).rounded())
            }
            player?.enqueue(chunk.samples)
            return true
        }
        let synthMs = (Date().timeIntervalSince(synthStarted) * 1000).rounded()
        var output: [String: Any] = [
            "engine": speakOptions.engine.rawValue,
            "sampleRate": audio.sampleRate,
            "audioSeconds": (audio.duration * 100).rounded() / 100,
            "loadMs": loadMs,
            "synthesizeMs": synthMs,
            "firstAudioMs": firstAudioMs.get() ?? synthMs,
            "played": speakOptions.play,
        ]
        if let speed = speakOptions.speed { output["speed"] = (Double(speed) * 100).rounded() / 100 }
        if speakOptions.engine.supportsEmotion { output["emotion"] = speakOptions.resolvedEmotion }
        if let speaker = speakOptions.resolvedSpeaker { output["speaker"] = speaker }
        if speakOptions.engine.supportsLanguageChoice { output["language"] = speakOptions.resolvedLanguage }
        if let path = speakOptions.output {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try WAVFile.data(samples: audio.samples, sampleRate: audio.sampleRate).write(to: url, options: .atomic)
            output["output"] = url.path
        }
        await player?.waitUntilDone()
        printJSON(output)
    }

case "tts-engines":
    let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    printJSON(TTSEngineID.allCases.map { engine -> [String: Any] in
        [
            "id": engine.rawValue,
            "name": engine.displayName,
            "summary": engine.summary,
            "sampleRate": engine.sampleRate,
            "default": engine == .default,
            "available": !(engine.requiresMacOS15 && major < 15),
            "emotions": engine.emotions,
            "speakers": engine.speakers,
            "languages": engine.languages,
        ]
    })

case "check-hotkey":
    do {
        let spec = try HotkeySpec.parse(arguments.dropFirst().first ?? "")
        printJSON(["hotkey": spec.description, "modifierOnly": spec.isModifierOnly])
    } catch {
        fail("\(error)")
    }

case "skill":
    let sub = arguments.dropFirst().first ?? "status"
    let rest = Array(arguments.dropFirst(2))
    let skillConfig = Config.load().agentSkills
    let manager = AgentSkillManager()
    let targetAgentID = value(of: "--agent", in: rest)
    let force = rest.contains("--force")

    func serializeStatuses(_ statuses: [AgentSkillManager.AgentStatus]) -> [[String: Any]] {
        statuses.map { status in
            [
                "id": status.id,
                "name": status.name,
                "isCustom": status.isCustom,
                "detected": status.detected,
                "detectedVia": status.detectedVia as Any,
                "isTargeted": status.isTargeted,
                "skillsDir": status.resolvedSkillsDir.path,
                "displaySkillsPath": status.displaySkillsPath,
                "installState": status.installState.rawValue,
                "installedVersion": status.installedVersion as Any,
                "isSymlink": status.isSymlink,
            ]
        }
    }

    func serializeResult(_ result: AgentSkillManager.ActionResult) -> [String: Any] {
        let entries: [[String: Any]] = result.entries.map { entry in
            let outcomeStr: String
            var detail: String? = nil
            switch entry.outcome {
            case .installed(let viaSymlink):
                outcomeStr = viaSymlink ? "linked" : "installed"
            case .removed:
                outcomeStr = "removed"
            case .skippedConflict:
                outcomeStr = "conflict"
            case .failed(let message):
                outcomeStr = "failed"
                detail = message
            }
            var dict: [String: Any] = [
                "agentID": entry.agentID,
                "agentName": entry.agentName,
                "targetPath": entry.targetPath,
                "outcome": outcomeStr,
            ]
            if let detail { dict["error"] = detail }
            return dict
        }
        return [
            "ok": result.failures.isEmpty,
            "installedCount": result.installedCount,
            "removedCount": result.removedCount,
            "conflictCount": result.conflictCount,
            "canonicalSkillFile": result.canonicalSkillFile?.path as Any,
            "entries": entries,
        ]
    }

    switch sub {
    case "status", "list":
        let statuses = manager.detectAll(config: skillConfig)
        let canonical = manager.canonicalStatus(config: skillConfig)
        printJSON([
            "skillVersion": AgentSkillManager.skillVersion,
            "installMethod": skillConfig.installMethod.rawValue,
            "canonicalDir": canonical.url.path,
            "canonicalState": canonical.state.rawValue,
            "agents": serializeStatuses(statuses),
        ])
    case "install":
        let result = targetAgentID.map {
            manager.installAgent(id: $0, config: skillConfig, forceOverwriteConflicts: force)
        } ?? manager.installAll(config: skillConfig, forceOverwriteConflicts: force)
        printJSON(serializeResult(result))
    case "uninstall":
        let result = targetAgentID.map {
            manager.uninstallAgent(id: $0, config: skillConfig)
        } ?? manager.uninstallAll(config: skillConfig)
        printJSON(serializeResult(result))
    default:
        fail("usage: skill <status|install|uninstall> [--agent <id>] [--force]")
    }

case "speakers", "speaker":
    SpeakersCLI.run(Array(arguments.dropFirst()))

case "sync":
    SyncCLI.run(Array(arguments.dropFirst()))

case "makima", "lyla":
    MakimaCLI.run(Array(arguments.dropFirst()))

case "journal":
    JournalCLI.run(Array(arguments.dropFirst()))

case "hook", "hooks":
    HookCLI.run(Array(arguments.dropFirst()))

case "loops", "loop":
    LoopsCLI.run(Array(arguments.dropFirst()))

case "intents":
    // intents: the Shortcuts actions this Yap.app lists, once each was found in it. For the build.
    do { printJSON(["actions": try SystemSurfaceIntents.listed(in: Bundle.main)]) } catch { fail("\(error)") }

case "send-time":
    // send-time [--reset]: how long dictations take from start to send, as JSON.
    let store = DictationSendLatencyStore()
    if arguments.dropFirst().first == "--reset" {
        do { try store.reset() } catch { fail("could not clear the send times: \(error)") }
    } else if arguments.count > 1 {
        fail("usage: send-time [--reset]")
    }
    let summary = try! JSONEncoder().encode(store.summary())
    var output = try! JSONSerialization.jsonObject(with: summary) as! [String: Any]
    // Privacy Mute is not in the config: only the running app knows of it.
    output["offBecause"] = Config.reasonNotToTimeSends()
    printJSON(output)

case "login-item":
    let action = arguments.dropFirst().first ?? "status"
    switch action {
    case "on":
        if let err = LoginItem.setEnabled(true) {
            fail("could not enable start at login: \(err.localizedDescription)")
        }
        printJSON(["enabled": LoginItem.isEnabled, "status": LoginItem.statusDescription])
    case "off":
        if let err = LoginItem.setEnabled(false) {
            fail("could not disable start at login: \(err.localizedDescription)")
        }
        printJSON(["enabled": LoginItem.isEnabled, "status": LoginItem.statusDescription])
    case "status":
        printJSON(["enabled": LoginItem.isEnabled, "status": LoginItem.statusDescription])
    default:
        fail("usage: login-item [on|off|status]")
    }

// `--background` is how the updater relaunches Yap after an automatic update: no window.
case nil, "daemon", "--background":
    Paths.ensureDirectories()
    Log.writesToFile = true
    let reopenNotification = Notification.Name("com.yap-dictate.app.reopen")
    if let bundleID = Bundle.main.bundleIdentifier {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            Log.info("Yap is already running (pid \(others[0].processIdentifier)); bringing window to front")
            DistributedNotificationCenter.default().postNotificationName(
                reopenNotification, object: nil, userInfo: nil, deliverImmediately: true)
            exit(0)
        }
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()

default:
    fail("unknown command \"\(arguments[0])\"")
}
