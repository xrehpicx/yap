import AppKit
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

func resolveModel(_ arguments: [String]) -> ModelID {
    let name = value(of: "--model", in: arguments) ?? Config.load().model
    guard let model = ModelID(rawValue: name) else {
        fail("unknown model \"\(name)\". Available: \(ModelID.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    return model
}

switch arguments.first {
case "transcribe":
    // transcribe <audio-file> [--model id] [--compute ane|gpu] [--runs n] [--raw] [--vocab "a,b,c"]
    let rest = Array(arguments.dropFirst())
    guard let path = rest.first, !path.hasPrefix("--") else { fail("usage: transcribe <audio-file>") }
    let model = resolveModel(rest)
    let compute = value(of: "--compute", in: rest).flatMap(ComputeUnits.init(rawValue:)) ?? .ane
    let runs = max(1, value(of: "--runs", in: rest).flatMap { Int($0) } ?? 1)
    runAsync {
        let samples = try AudioConverter().resampleAudioFile(path: path)
        let transcriber = Transcriber(model: model, compute: compute)
        let loadStarted = Date()
        try await transcriber.load { message in Log.info(message) }
        let loadMs = Date().timeIntervalSince(loadStarted) * 1000

        let loadedConfig = Config.load()
        let format = !rest.contains("--raw") && loadedConfig.format
        let localPolish =
            !rest.contains("--raw") && !rest.contains("--no-polish")
            && (rest.contains("--polish") || loadedConfig.localPolish)
        if localPolish {
            _ = await DictationRewriter.warmUp()
        }
        let terms = (value(of: "--vocab", in: rest) ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        var plan: VocabularyPlan?
        var vocabularyMs = 0.0
        if !terms.isEmpty {
            try await transcriber.loadVocabularySupport()
            let started = Date()
            // Identifiers such as RE-727 are matched by text only, as in the app.
            plan = await transcriber.prepareVocabulary(terms.filter { !$0.contains(where: \.isNumber) })
            vocabularyMs = (Date().timeIntervalSince(started) * 10_000).rounded() / 10
        }
        let screen = terms.isEmpty ? nil : ScreenVocabulary(texts: [], always: terms)
        var raw = ""
        var text = ""
        var fixes = 0
        var timings: [Double] = []
        for _ in 0..<runs {
            let started = Date()
            let transcript = try await transcriber.transcribe(samples, plan: plan)
            raw = transcript.text
            fixes = transcript.fixes
            text = await Dictation.finalize(from: raw, format: format, localPolish: localPolish, screen: screen)
            timings.append((Date().timeIntervalSince(started) * 10_000).rounded() / 10)
        }
        if localPolish {
            await SpeechRewriter.shared.shutdown()
        }
        printJSON([
            "text": text,
            "raw": raw,
            "model": model.rawValue,
            "compute": compute.rawValue,
            "audioSeconds": Double(samples.count) / Recorder.targetSampleRate,
            "loadMs": loadMs.rounded(),
            "vocabularyTerms": terms.count,
            "vocabularyFixes": fixes,
            "vocabularyPrepareMs": vocabularyMs,
            "transcribeMs": timings,
        ])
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
                    screen: screen, bundleIdentifier: bundleID)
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
                        screen: screen, bundleIdentifier: bundleID)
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

case "download":
    let model = resolveModel(Array(arguments.dropFirst()))
    runAsync {
        try await Transcriber(model: model).load { message in Log.info(message) }
        printJSON(["model": model.rawValue, "ready": true])
    }

case "models":
    printJSON(ModelID.allCases.map { ["id": $0.rawValue, "summary": $0.summary] })

case "check-hotkey":
    do {
        let spec = try HotkeySpec.parse(arguments.dropFirst().first ?? "")
        printJSON(["hotkey": spec.description, "modifierOnly": spec.isModifierOnly])
    } catch {
        fail("\(error)")
    }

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
