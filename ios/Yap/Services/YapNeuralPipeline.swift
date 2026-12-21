import Foundation
import YapCore

/// Runs a dictation through the five-stage pipeline with the app's models plugged in: the
/// two bundled Core ML models for Stages 2 and 3 and Apple's on-device language model for
/// Stage 5. The order and every decision are in YapCore (`YapDictationPipeline`).
///
/// Yap app target only. The keyboard and Live Activity extensions never see this file, so
/// they link neither Core ML nor the models.
enum YapNeuralPipeline {
    /// Where the models are loaded. One at a time, never on the main thread.
    private static let warmQueue = DispatchQueue(label: "com.yap-dictate.ios.neural-warm", qos: .utility)

    /// The model-backed stages. Each model no-ops by returning its input when it is not in
    /// the bundle, so this is always safe to hand to the pipeline.
    static let stages = YapDictationStages(
        cleanDisfluencies: { YapDisfluencyCleaner.shared.clean($0) },
        repairSentences: { YapSentenceRepairer.shared.repair($0) },
        rewrite: { await YapOnDeviceRewriter.respond(to: $0) }
    )

    /// Called when the microphone starts taking in a dictation: loads the two formatting
    /// models and wakes the language model in the background, so none of that is paid for
    /// when the dictation ends. Returns immediately.
    static func prewarmForDictation(settings: YapSettings) {
        let options = YapDictationOptions(settings: settings)
        // Each model only if its stage will run: "Remove Filler Words" and "Clean Up
        // Restarts" can be off on their own.
        if options.runsDisfluencyCleaner || options.runsSentenceRepair {
            scheduleFormatterRelease(after: YapModelRelease.formatterPrewarmTime)
            warmQueue.async {
                if options.runsDisfluencyCleaner, YapDisfluencyCleaner.shared.isAvailable, !YapDisfluencyCleaner.shared.isLoaded {
                    YapDisfluencyCleaner.shared.warmUp()
                }
                if options.runsSentenceRepair, YapSentenceRepairer.shared.isAvailable, !YapSentenceRepairer.shared.isLoaded {
                    YapSentenceRepairer.shared.warmUp()
                }
            }
        }
        if options.runsRewrite {
            YapOnDeviceRewriter.prewarm(style: options.style)
        }
    }

    // MARK: - Letting Go Of The Formatting Models

    /// Only touched on `warmQueue`.
    nonisolated(unsafe) private static var formatterRelease: DispatchWorkItem?

    /// The formatting models go once no dictation has used them for a while
    /// (`YapModelRelease.formatterIdleTime`). They used to stay from the first dictation
    /// until Yap was ended, through hours of Ambient Listening that never needs them.
    private static func scheduleFormatterRelease(after delay: TimeInterval) {
        warmQueue.async {
            formatterRelease?.cancel()
            let release = DispatchWorkItem { unloadFormatters() }
            formatterRelease = release
            warmQueue.asyncAfter(deadline: .now() + delay, execute: release)
        }
    }

    /// Lets go of the formatting models now: memory is short.
    static func releaseFormatters() {
        warmQueue.async {
            formatterRelease?.cancel()
            formatterRelease = nil
            unloadFormatters()
        }
    }

    private static func unloadFormatters() {
        YapDisfluencyCleaner.shared.unload()
        YapSentenceRepairer.shared.unload()
    }

    // MARK: - A Conversation

    /// Called when Ambient Listening or a meeting starts.
    ///
    /// - Parameter tagsSounds: somebody will use what the sound tagger hears. Without
    ///   that it is not loaded.
    static func prewarmForConversation(tagsSounds: Bool) {
        warmQueue.async {
            YapLexicon.warmUp()
            if tagsSounds {
                YapSoundEventDetector.shared.warmUp()
            }
        }
    }

    /// Called when both are off again.
    static func releaseConversationModels() {
        warmQueue.async {
            YapSoundEventDetector.shared.unload()
        }
    }

    /// All five stages, off the main thread. Writes one line to the diagnostic log saying
    /// how long each stage took and what became of the polish: numbers and states only.
    static func finish(
        _ rawText: String,
        options: YapDictationOptions,
        source: String
    ) async -> YapDictationResult {
        let result = await Task.detached(priority: .userInitiated) {
            await YapDictationPipeline.run(rawText, options: options, stages: stages)
        }.value
        if options.runsDisfluencyCleaner || options.runsSentenceRepair {
            scheduleFormatterRelease(after: YapModelRelease.formatterIdleTime)
        }
        yapLog(.app, "pipeline.finished", [
            "source": source,
            "s1_ms": result.stage1Ms,
            "s2_ms": result.ranDisfluencyCleaner ? result.stage2Ms : nil,
            "s3_ms": result.ranSentenceRepair ? result.stage3Ms : nil,
            "s4_ms": result.stage4Ms,
            "s5_ms": result.rewrite == .off || result.rewrite == .skipped ? nil : result.stage5Ms,
            "neural_changed": result.neuralChangedText,
            "learned": result.learnedApplied,
            "hints": result.hintCount,
            "rewrite": result.rewrite.logValue,
            "words": YapLiveActivityFormat.wordCount(result.text)
        ])
        return result
    }

    /// Stages 1 to 4 for an Ambient or meeting turn: the timeline never waits on the language
    /// model. Runs on the caller's thread; call it off the main actor.
    static func cleanTurn(_ rawText: String, options: YapDictationOptions) -> String {
        YapDictationPipeline.runWithoutRewrite(rawText, options: options, stages: stages).text
    }

    // MARK: - Self-Test (Debug Builds)

    #if DEBUG
    /// Runs each bundled model once on a fixed input and writes what happened to the
    /// diagnostic log: whether it loaded, how long it took, and whether the answer is the one
    /// the same model gives on the Mac. Opened with `yap://neural-self-test`, so a Simulator
    /// or device build can be checked without a microphone. Debug builds only.
    static func runSelfTest() {
        warmQueue.async {
            func timed<T>(_ work: () -> T) -> (T, Int) {
                let start = CFAbsoluteTimeGetCurrent()
                let value = work()
                return (value, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000).rounded()))
            }

            // Stage 2: fillers out, the words kept.
            let spoken = "so um I think we should uh ship it today you know"
            let (cleaned, cleanMs) = timed { YapDisfluencyCleaner.shared.clean(spoken) }
            let cleanedWords = cleaned.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            yapLog(.app, "selftest.formatter65m", [
                "available": YapDisfluencyCleaner.shared.isAvailable,
                "loaded": YapDisfluencyCleaner.shared.isLoaded,
                "ms": cleanMs,
                "changed": cleaned != spoken,
                "fillers_left": cleanedWords.filter { $0 == "um" || $0 == "uh" }.count,
                "kept_ship": cleanedWords.contains("ship"),
                "words_in": spoken.split(separator: " ").count,
                "words_out": cleanedWords.count
            ])

            // Stage 3: the abandoned first sentence goes; two real steps both stay.
            let restart = "Open the settings tab. Open the history tab."
            let twoSteps = "Open the settings tab. Then close the window."
            let (repaired, repairMs) = timed { YapSentenceRepairer.shared.repair(restart) }
            let keptBoth = YapSentenceRepairer.shared.repair(twoSteps) == twoSteps
            yapLog(.app, "selftest.repair22m", [
                "available": YapSentenceRepairer.shared.isAvailable,
                "loaded": YapSentenceRepairer.shared.isLoaded,
                "ms": repairMs,
                "dropped_restart": repaired == "Open the history tab.",
                "kept_two_steps": keptBoth
            ])

            // The sound tagger: three seconds of a beeping tone, then three of silence.
            let rate = Double(YapSoundEventRules.sampleRate)
            let beeps: [Float] = (0..<Int(rate * 3)).map { index in
                let t = Double(index) / rate
                let on = t.truncatingRemainder(dividingBy: 0.5) < 0.25
                return on ? Float(sin(2 * Double.pi * 1_000 * t) * 0.4) : 0
            }
            let (beepSounds, beepMs) = timed { YapSoundEventDetector.shared.detect(samples16k: beeps) }
            let silence = [Float](repeating: 0, count: Int(rate * 3))
            let (silentSounds, _) = timed { YapSoundEventDetector.shared.detect(samples16k: silence) }
            yapLog(.app, "selftest.sound_tagger", [
                "available": YapSoundEventDetector.shared.isAvailable,
                "loaded": YapSoundEventDetector.shared.isLoaded,
                "ms": beepMs,
                "windows": YapSoundEventRules.windowOffsets(sampleCount: beeps.count).count,
                "beep_sounds": beepSounds.count,
                "beep_top": beepSounds.first?.tag.rawValue,
                "beep_conf": beepSounds.first.map { Int(($0.confidence * 100).rounded()) },
                "silence_sounds": silentSounds.count
            ])
            yapLog(.app, "selftest.polish", ["availability": YapOnDeviceRewriter.availability.logValue])
        }
    }
    #endif

    // MARK: - What Settings Shows

    private static let measuredSizes = SizeCache()

    static func isBundled(_ model: YapBundledModel) -> Bool {
        model.isBundled(in: Bundle.main.resourceURL)
    }

    /// The rows of Settings → Speech Models → On-Device Neural Pipeline.
    static func engineStatuses(settings: YapSettings) -> [YapNeuralEngineStatus] {
        let polish = YapOnDeviceRewriter.availability
        let tagger = isBundled(.soundTagger)
        return [
            .bundled(
                .formatter,
                isBundled: isBundled(.formatter),
                measuredBytes: measuredSizes.bytes(for: .formatter),
                isEnabled: settings.neuralFormattingEnabled
            ),
            .bundled(
                .repair,
                isBundled: isBundled(.repair),
                measuredBytes: measuredSizes.bytes(for: .repair),
                isEnabled: settings.neuralFormattingEnabled
            ),
            .bundled(
                .soundTagger,
                isBundled: tagger,
                measuredBytes: measuredSizes.bytes(for: .soundTagger),
                isEnabled: true
            ),
            YapNeuralEngineStatus(
                id: "polish",
                title: "AI Dictation Polish",
                modelName: nil,
                summary: "Light punctuation and cleanup, checked before it is used",
                detail: polish.detail(isEnabled: settings.smartRewriteEnabled),
                state: polish.state(isEnabled: settings.smartRewriteEnabled)
            ),
            YapNeuralEngineStatus(
                id: "mood",
                title: "Mood Analysis",
                modelName: nil,
                summary: "Reads the tone of Ambient and meeting turns",
                detail: "On-device · Active",
                state: .active
            )
        ]
    }

    /// Measures each bundled model's folder once; the answer cannot change while Yap runs.
    private final class SizeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var sizes: [YapBundledModel: Int64] = [:]

        func bytes(for model: YapBundledModel) -> Int64? {
            lock.lock()
            defer { lock.unlock() }
            if let known = sizes[model] { return known }
            guard let directory = Bundle.main.resourceURL?.appendingPathComponent(model.directoryName, isDirectory: true),
                  let enumerator = FileManager.default.enumerator(
                      at: directory,
                      includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
                  ) else {
                return nil
            }
            // The size of the files themselves, which is what the model is said to weigh,
            // not the blocks the file system rounds them up to.
            var total: Int64 = 0
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                total += Int64(values.fileSize ?? 0)
            }
            guard total > 0 else { return nil }
            sizes[model] = total
            return total
        }
    }
}
