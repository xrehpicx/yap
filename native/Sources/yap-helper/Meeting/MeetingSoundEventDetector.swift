import Accelerate
import CoreML
import Foundation

/// Native Core ML audio event tagger powered by Xiaomi's open-source Apache-2.0 **CED-Tiny**
/// (`mispeech/ced-tiny`, 48.0 mAP on AudioSet-527, ~11 MB FP16, ~2 ms per 2.55 s window).
///
/// Detects non-speech acoustic events (laughter, applause, keyboard typing, door knocks, phone
/// rings, alarms, music, barking, traffic, etc.) with timestamps on 16 kHz mono meeting audio so
/// users can pinpoint and jump directly to background or reaction sounds on the Multitrack timeline.
///
/// All class groupings and confidence thresholds are defined in Swift (`curatedRules`) and the
/// model can be re-exported or fine-tuned at any time via `scripts/export-sound-tagger.py`.
final class MeetingSoundEventDetector: @unchecked Sendable {
    static let shared = MeetingSoundEventDetector()
    /// Off-ANE instance for the Always-On Ambient worker so it never contends with dictation.
    static let offANE = MeetingSoundEventDetector(computeUnits: .cpuAndGPU)
    /// Pure CPU instance (0% ANE, 0% GPU, tiny RSS) for low-power Ambient live room alerts.
    static let cpuOnly = MeetingSoundEventDetector(computeUnits: .cpuOnly)

    let computeUnits: MLComputeUnits

    /// The only place to look for the model, when given.
    private let directory: URL?

    init(computeUnits: MLComputeUnits = .cpuAndNeuralEngine, directory: URL? = nil) {
        self.computeUnits = computeUnits
        self.directory = directory
    }

    static let sampleRate = 16_000
    static let windowSamples = 40_800 // 2.55 s (256 mel frames @ 10 ms hop)
    static let hopSamples = 20_400    // 1.275 s (50% overlap)

    /// Prefer bundled `Contents/Resources/yap-sound-tagger-coreml` inside Yap.app, falling back
    /// to the user cache directory populated by `scripts/export-sound-tagger.py`.
    static var bundledDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("yap-sound-tagger-coreml", isDirectory: true)
    }
    static let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/yap-sound-tagger-coreml", isDirectory: true)

    struct CuratedRule: Sendable {
        let canonicalLabel: String
        let category: String
        let threshold: Float
        let rawLabels: Set<String>
    }

    /// Tunable per-sound-group thresholds and canonical labels. Adjust thresholds here (or fine-tune
    /// CED-Tiny via `scripts/export-sound-tagger.py`) to tailor precision/recall for specific rooms.
    static let curatedRules: [CuratedRule] = [
        CuratedRule(
            canonicalLabel: "Laughter",
            category: "reaction",
            threshold: 0.30,
            rawLabels: ["Laughter", "Giggle", "Chuckle", "Belly laugh", "Snicker", "Baby laughter"]
        ),
        CuratedRule(
            canonicalLabel: "Applause",
            category: "reaction",
            threshold: 0.30,
            rawLabels: ["Applause", "Clapping", "Cheering"]
        ),
        CuratedRule(
            canonicalLabel: "Cough",
            category: "reaction",
            threshold: 0.34,
            rawLabels: ["Cough", "Throat clearing"]
        ),
        CuratedRule(
            canonicalLabel: "Sneeze",
            category: "reaction",
            threshold: 0.35,
            rawLabels: ["Sneeze"]
        ),
        CuratedRule(
            canonicalLabel: "Sigh",
            category: "reaction",
            threshold: 0.40,
            rawLabels: ["Sigh", "Gasp"]
        ),
        CuratedRule(
            canonicalLabel: "Crying",
            category: "reaction",
            threshold: 0.46,
            rawLabels: ["Crying", "Baby cry", "Whimper", "Wail"]
        ),
        CuratedRule(
            canonicalLabel: "Phone ring",
            category: "alert",
            threshold: 0.30,
            rawLabels: ["Telephone bell ringing", "Ringtone", "Telephone", "Telephone dialing"]
        ),
        CuratedRule(
            canonicalLabel: "Alarm / Siren",
            category: "alert",
            threshold: 0.30,
            rawLabels: [
                "Alarm", "Alarm clock", "Smoke detector", "Fire alarm", "Buzzer",
                "Siren", "Police car (siren)", "Ambulance (siren)", "Fire engine",
                "Civil defense siren", "Reversing beeps",
            ]
        ),
        CuratedRule(
            canonicalLabel: "Notification",
            category: "alert",
            threshold: 0.32,
            rawLabels: ["Ding", "Ding-dong", "Chime", "Doorbell", "Bell", "Beep", "Bleep"]
        ),
        CuratedRule(
            canonicalLabel: "Keyboard typing",
            category: "workspace",
            threshold: 0.30,
            rawLabels: ["Typing", "Computer keyboard", "Typewriter"]
        ),
        CuratedRule(
            canonicalLabel: "Door knock",
            category: "workspace",
            threshold: 0.34,
            rawLabels: ["Knock", "Tap"]
        ),
        CuratedRule(
            canonicalLabel: "Door",
            category: "workspace",
            threshold: 0.36,
            rawLabels: ["Door", "Slam", "Sliding door", "Cupboard open or close", "Drawer open or close"]
        ),
        CuratedRule(
            canonicalLabel: "Footsteps",
            category: "workspace",
            threshold: 0.38,
            rawLabels: ["Walk", "Run", "Shuffle"]
        ),
        CuratedRule(
            canonicalLabel: "Music",
            category: "music",
            threshold: 0.36,
            rawLabels: [
                "Music", "Singing", "Song", "Background music", "Musical instrument",
                "Guitar", "Acoustic guitar", "Electric guitar", "Piano", "Keyboard (musical)",
                "Drum", "Drum kit", "Pop music", "Rock music", "Jazz", "Classical music",
                "Electronic music", "Hip hop music", "Whistling", "Humming",
                "Scary music", "Sad music", "Happy music", "Exciting music", "Theme music",
                "Soundtrack music", "Lullaby", "Orchestra", "Synthesizer", "Timpani",
                "Brass instrument", "Bowed string instrument", "Flute", "Violin, fiddle",
                "Cello", "Choir", "Chant", "Mantra", "Soundtrack",
            ]
        ),
        CuratedRule(
            canonicalLabel: "Dog barking",
            category: "animal",
            threshold: 0.32,
            rawLabels: ["Dog", "Bark", "Yip", "Howl", "Bow-wow", "Growling", "Whimper (dog)"]
        ),
        CuratedRule(
            canonicalLabel: "Cat",
            category: "animal",
            threshold: 0.35,
            rawLabels: ["Cat", "Meow", "Purr", "Hiss"]
        ),
        CuratedRule(
            canonicalLabel: "Birds",
            category: "animal",
            threshold: 0.35,
            rawLabels: ["Bird", "Bird vocalization", "Chirp", "Crow", "Caw", "Pigeon", "Squawk"]
        ),
        CuratedRule(
            canonicalLabel: "Rain / Thunder",
            category: "environment",
            threshold: 0.34,
            rawLabels: ["Rain", "Raindrop", "Rain on surface", "Thunder", "Thunderstorm", "Wind", "Wind noise (microphone)"]
        ),
        CuratedRule(
            canonicalLabel: "Traffic / Horn",
            category: "environment",
            threshold: 0.48,
            rawLabels: [
                "Vehicle horn", "Car", "Traffic noise", "Motorcycle", "Truck", "Bus",
                "Train", "Train horn", "Aircraft", "Helicopter", "Engine",
            ]
        ),
        CuratedRule(
            canonicalLabel: "Tools / Appliance",
            category: "environment",
            threshold: 0.35,
            rawLabels: [
                "Drill", "Hammer", "Sawing", "Power tool", "Tools",
                "Vacuum cleaner", "Blender", "Hair dryer", "Microwave oven",
            ]
        ),
        CuratedRule(
            canonicalLabel: "Water",
            category: "environment",
            threshold: 0.38,
            rawLabels: ["Water", "Water tap", "Toilet flush", "Splash", "Pour", "Stream"]
        ),
        CuratedRule(
            canonicalLabel: "Crowd / Chatter",
            category: "environment",
            threshold: 0.40,
            rawLabels: ["Crowd", "Hubbub", "Chatter", "Children playing"]
        ),
    ]

    /// Speech, silence, and overly generic acoustic environment tags suppressed so the Sounds lane
    /// highlights meaningful non-voice events rather than tagging every spoken turn.
    static let ignoredRawLabels: Set<String> = [
        "Speech", "Male speech", "Female speech", "Child speech", "Conversation", "Narration",
        "Babbling", "Speech synthesizer", "Whispering", "Shout", "Yell", "Bellow", "Screaming",
        "Breathing", "Silence", "Noise", "White noise", "Pink noise", "Static", "Hum", "Buzz",
        "Inside, small room", "Inside, large room or hall", "Inside, public space",
        "Outside, urban or manmade", "Outside, rural or natural",
        "Reverberation", "Echo", "Cacophony", "Sound effect", "Environmental noise",
        "Generic impact sounds", "Mechanisms", "Animal", "Domestic animals", "Wild animals",
        "Vehicle", "Motor vehicle (road)", "Plucked string instrument", "Percussion",
        "Television", "Radio", "Sidetone", "Mains hum", "Vibration", "Throbbing",
        "Rumble", "Rustle", "Crack", "Crackle", "Snap", "Click", "Clicking", "Pop",
        "Thump", "Thunk", "Tick", "Hiss", "Whoosh",
    ]

    /// Allowlisted high-signal non-speech AudioSet classes outside `curatedRules`.
    /// Arbitrary unfiltered AudioSet-527 classes (e.g. "Fart", "Owl", "Sine wave", "Timpani") are
    /// intentionally blocked because room acoustics and TV/anime SFX trigger high-confidence false hits.
    static let allowlistedGenericRawLabels: Set<String> = [
        "Fireworks", "Glass", "Shatter", "Snoring", "Camera", "Explosion",
    ]

    /// High-confidence threshold for `allowlistedGenericRawLabels`.
    static let fallbackGenericThreshold: Float = 0.58

    private let lock = NSLock()
    private var model: MLModel?
    private var labels: [String] = []
    private var loaded = false
    private var loadFailed = false

    private static let rawLabelToRule: [String: CuratedRule] = {
        var map: [String: CuratedRule] = [:]
        for rule in curatedRules {
            for raw in rule.rawLabels {
                map[raw] = rule
            }
        }
        return map
    }()

    static func hasValidModel(in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("YapSoundTagger.mlmodelc").path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent("labels.json").path)
    }

    var activeDirectory: URL? {
        if let directory { return Self.hasValidModel(in: directory) ? directory : nil }
        if let bundled = Self.bundledDirectory, Self.hasValidModel(in: bundled) {
            return bundled
        }
        if Self.hasValidModel(in: Self.cacheDirectory) {
            return Self.cacheDirectory
        }
        return nil
    }

    var isAvailable: Bool {
        activeDirectory != nil
    }

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return model != nil
    }

    /// Releases the Core ML `MLModel` from memory so idle Ambient RSS returns to baseline.
    func unload() {
        lock.lock()
        model = nil
        loaded = false
        loadFailed = false
        lock.unlock()
    }

    /// Classifies a single `<= 2.55 s` window and returns both curated events AND top raw AudioSet
    /// `(label, prob)` pairs (used by AmbientRoomAwareness for steady-noise self-suppression).
    func classifySingleWindow(
        samples16k: [Float],
        channel: MeetingChannel
    ) -> (events: [MeetingSoundEvent], topRaw: [(label: String, prob: Float)]) {
        guard !samples16k.isEmpty, ensureLoaded(), let model, !labels.isEmpty else {
            return ([], [])
        }
        let count = min(samples16k.count, Self.windowSamples)
        guard let probs = predictWindow(samples16k, offset: 0, count: count, model: model) else {
            return ([], [])
        }
        let dur = Double(count) / Double(Self.sampleRate)
        let rawHits = Self.extractWindowEvents(probs: probs, labels: labels, start: 0, end: dur)
        let events = Self.mergeWindowHits(rawHits, channel: channel)
        let n = min(probs.count, labels.count)
        var top: [(label: String, prob: Float)] = []
        for i in 0..<n where probs[i] >= 0.05 {
            top.append((labels[i], probs[i]))
        }
        top.sort { $0.prob > $1.prob }
        return (events, Array(top.prefix(8)))
    }

    private static let speechRawLabels: Set<String> = [
        "Speech", "Male speech", "Male speech, man speaking", "Female speech",
        "Female speech, woman speaking", "Child speech", "Child speech, kid speaking", "Conversation",
        "Narration", "Narration, monologue", "Speech synthesizer",
    ]
    private static let musicRawLabels: Set<String> = [
        "Music", "Singing", "Song", "Choir", "Chant", "Vocal music", "A capella", "Male singing",
        "Female singing", "Child singing", "Synthetic singing", "Rapping", "Humming",
    ]

    private let musicWork = BoundedWork()

    /// Judges every half-overlapped 2.55 s window as "music with nobody talking" or not. Nil when
    /// there is no answer to rely on: the model is not installed or would not load, or it ran out of
    /// `patience`. Windows too short, too quiet or unreadable count as not music.
    func musicVerdicts(
        in track: MeetingAudioTrack, patience: MusicSuppressor.Patience
    ) -> [MusicSuppressor.Verdict]? {
        guard isAvailable else { return nil }
        return musicWork.run(stallSeconds: patience.stallSeconds, totalSeconds: patience.totalSeconds) { [self] run in
            guard ensureLoaded(), let model, run.step() else { return nil }
            return Self.musicVerdicts(in: track, labels: labels, isWanted: run.step) { window in
                predictWindow(window, offset: 0, count: window.count, model: model)
            }
        }
    }

    func musicVerdicts(samples16k: [Float], patience: MusicSuppressor.Patience) -> [MusicSuppressor.Verdict]? {
        musicVerdicts(in: MeetingAudioTrack(samples: samples16k), patience: patience)
    }

    static func musicVerdicts(
        samples16k: [Float], labels: [String], classify: ([Float]) -> [Float]?
    ) -> [MusicSuppressor.Verdict]? {
        musicVerdicts(in: MeetingAudioTrack(samples: samples16k), labels: labels, classify: classify)
    }

    /// The judging itself, with the model passed in. Reads one window at a time. `isWanted` is asked
    /// after every window; nil when it says no, or when the audio cannot be read.
    static func musicVerdicts(
        in track: MeetingAudioTrack, labels: [String], isWanted: () -> Bool = { true },
        classify: ([Float]) -> [Float]?
    ) -> [MusicSuppressor.Verdict]? {
        let speechIdx = labels.indices.filter { speechRawLabels.contains(labels[$0]) }
        let musicIdx = labels.indices.filter { musicRawLabels.contains(labels[$0]) }
        guard !speechIdx.isEmpty, !musicIdx.isEmpty else { return nil }
        var out: [MusicSuppressor.Verdict] = []
        var offset = 0
        while offset < track.count {
            let end = min(track.count, offset + windowSamples)
            guard let window = try? track.read(offset..<end) else { return nil }
            var isMusic = false
            var rms: Float = 0
            vDSP_rmsqv(window, 1, &rms, vDSP_Length(window.count))
            // Quiet windows are turned up to -30 dB first. The model hears less speech in quiet audio,
            // and someone across the room would otherwise be taken for part of the music.
            let gain = min(40, max(1, 0.0316 / max(rms, 1e-6)))
            if end - offset >= sampleRate, rms.isFinite, rms >= 0.0008,
               let probs = classify(window.map { $0 * gain }),
               isReadable(probs, classes: labels.count)
            {
                let speech = speechIdx.reduce(Float(0)) { max($0, probs[$1]) }
                let music = musicIdx.reduce(Float(0)) { max($0, probs[$1]) }
                isMusic = MusicSuppressor.isMusicOnly(speech: speech, music: music)
            }
            out.append(.init(start: offset, end: end, isMusicOnly: isMusic))
            guard isWanted() else { return nil }
            if end == track.count { break }
            offset += hopSamples
        }
        return out
    }

    /// One probability for every class. A short or broken answer must not read as "no speech here".
    static func isReadable(_ probs: [Float], classes: Int) -> Bool {
        classes > 0 && probs.count == classes && probs.allSatisfy { $0 >= -0.001 && $0 <= 1.001 }
    }

    /// Detects non-voice acoustic events across 16 kHz mono audio and merges adjacent hits into
    /// clean timestamped `MeetingSoundEvent` spans.
    func detect(
        samples16k: [Float],
        channel: MeetingChannel,
        mapper: MeetingTimelineMapper? = nil,
        excludedSpans: [(start: Double, end: Double)] = []
    ) -> [MeetingSoundEvent] {
        detect(
            in: MeetingAudioTrack(samples: samples16k), channel: channel, mapper: mapper, excludedSpans: excludedSpans)
    }

    /// The same for a track that may be on disk, one window at a time.
    func detect(
        in track: MeetingAudioTrack,
        channel: MeetingChannel,
        mapper: MeetingTimelineMapper? = nil,
        excludedSpans: [(start: Double, end: Double)] = []
    ) -> [MeetingSoundEvent] {
        guard !track.isEmpty, ensureLoaded(), let model, !labels.isEmpty else {
            return []
        }

        let total = track.count
        let win = Self.windowSamples
        let hop = Self.hopSamples
        var rawHits: [(label: String, category: String, start: Double, end: Double, confidence: Double)] = []

        var offset = 0
        while offset < total {
            let endIdx = min(total, offset + win)
            let count = endIdx - offset
            // Skip tiny tail fragments (< 0.4 s) and pure silence (check both RMS and peak so brief
            // transients like sneezes, coughs, and door knocks inside a quiet 2.55 s window pass).
            if count >= Int(0.4 * Double(Self.sampleRate)) {
                guard let window = try? track.read(offset..<endIdx) else { break }
                var rms: Float = 0
                var peak: Float = 0
                vDSP_rmsqv(window, 1, &rms, vDSP_Length(count))
                vDSP_maxmgv(window, 1, &peak, vDSP_Length(count))
                if rms >= 0.0015 || peak >= 0.015 {
                    let nominalStart = Double(offset) / Double(Self.sampleRate)
                    let nominalEnd = Double(endIdx) / Double(Self.sampleRate)
                    let t0 = mapper?.sessionTime(forNominalSeconds: nominalStart) ?? nominalStart
                    let t1 = mapper?.sessionTime(forNominalSeconds: nominalEnd) ?? nominalEnd
                    let mid = 0.5 * (t0 + t1)
                    let isExcluded = excludedSpans.contains { mid >= $0.start && mid <= $0.end }
                    if !isExcluded, let probs = predictWindow(window, offset: 0, count: count, model: model) {
                        let windowHits = Self.extractWindowEvents(
                            probs: probs,
                            labels: labels,
                            start: t0,
                            end: t1
                        )
                        rawHits.append(contentsOf: windowHits)
                    }
                }
            }
            if endIdx >= total { break }
            offset += hop
        }

        return Self.mergeWindowHits(rawHits, channel: channel)
    }

    /// Detects sound events on dual-channel meeting audio (`mic` + `sys`), deduplicating overlapping
    /// same-label hits across channels (keeps the higher-confidence channel to avoid speaker-bleed duplicates).
    func detectDualChannel(
        micSamples: [Float],
        sysSamples: [Float],
        micMapper: MeetingTimelineMapper? = nil,
        sysMapper: MeetingTimelineMapper? = nil,
        excludedSpans: [(start: Double, end: Double)] = []
    ) -> [MeetingSoundEvent] {
        detectDualChannel(
            mic: MeetingAudioTrack(samples: micSamples), sys: MeetingAudioTrack(samples: sysSamples),
            micMapper: micMapper, sysMapper: sysMapper, excludedSpans: excludedSpans)
    }

    func detectDualChannel(
        mic: MeetingAudioTrack,
        sys: MeetingAudioTrack,
        micMapper: MeetingTimelineMapper? = nil,
        sysMapper: MeetingTimelineMapper? = nil,
        excludedSpans: [(start: Double, end: Double)] = []
    ) -> [MeetingSoundEvent] {
        let micEvents = detect(in: mic, channel: .mic, mapper: micMapper, excludedSpans: excludedSpans)
        let sysEvents = detect(in: sys, channel: .system, mapper: sysMapper, excludedSpans: [])
        return Self.deduplicateAcrossChannels(micEvents + sysEvents)
    }

    // MARK: - Pure Filtering, Merging & Deduplication (Unit-Testable)

    static func extractWindowEvents(
        probs: [Float],
        labels: [String],
        start: Double,
        end: Double
    ) -> [(label: String, category: String, start: Double, end: Double, confidence: Double)] {
        let n = min(probs.count, labels.count)
        guard n > 0 else { return [] }

        // Measure dominant speech presence in this window so harmonic speech resonance doesn't
        // falsely trigger Music or Whimper tags during normal conversation.
        var speechProb: Float = 0
        for i in 0..<n {
            let raw = labels[i]
            if raw == "Speech" || raw == "Conversation" || raw == "Male speech" || raw == "Female speech" {
                if probs[i] > speechProb { speechProb = probs[i] }
            }
        }
        let speechDominant = speechProb >= 0.70

        // Keep the strongest probability per canonical label within this window.
        var bestByLabel: [String: (category: String, prob: Float)] = [:]
        for i in 0..<n {
            let p = probs[i]
            guard p >= 0.28 else { continue }
            let raw = labels[i]
            if ignoredRawLabels.contains(raw) { continue }

            if let rule = rawLabelToRule[raw] {
                let effectiveThreshold: Float
                if speechDominant && (rule.canonicalLabel == "Music" || rule.canonicalLabel == "Crying") {
                    effectiveThreshold = max(rule.threshold, 0.62)
                } else {
                    effectiveThreshold = rule.threshold
                }
                guard p >= effectiveThreshold else { continue }
                if let prev = bestByLabel[rule.canonicalLabel] {
                    if p > prev.prob { bestByLabel[rule.canonicalLabel] = (rule.category, p) }
                } else {
                    bestByLabel[rule.canonicalLabel] = (rule.category, p)
                }
            } else if allowlistedGenericRawLabels.contains(raw), p >= fallbackGenericThreshold {
                if let prev = bestByLabel[raw] {
                    if p > prev.prob { bestByLabel[raw] = ("other", p) }
                } else {
                    bestByLabel[raw] = ("other", p)
                }
            }
        }

        // Cap to top 2 distinct non-speech sounds per 2.55 s window to avoid clutter.
        return bestByLabel
            .sorted { $0.value.prob > $1.value.prob }
            .prefix(2)
            .map { (label: $0.key, category: $0.value.category, start: start, end: end, confidence: Double($0.value.prob)) }
    }

    static func mergeWindowHits(
        _ hits: [(label: String, category: String, start: Double, end: Double, confidence: Double)],
        channel: MeetingChannel,
        mergeGapSeconds: Double = 1.6
    ) -> [MeetingSoundEvent] {
        guard !hits.isEmpty else { return [] }
        let byLabel = Dictionary(grouping: hits, by: \.label)
        var merged: [MeetingSoundEvent] = []

        for (label, group) in byLabel {
            let sorted = group.sorted { $0.start < $1.start }
            let category = sorted[0].category
            // Coalesce continuous background music over brief spoken/quiet gaps so soundtracks
            // become clean spans instead of dozens of 3-second fragments.
            let effectiveGap = category == "music" ? max(mergeGapSeconds, 12.0) : mergeGapSeconds
            var curStart = sorted[0].start
            var curEnd = sorted[0].end
            var curConf = sorted[0].confidence

            for item in sorted.dropFirst() {
                if item.start <= curEnd + effectiveGap {
                    curEnd = max(curEnd, item.end)
                    curConf = max(curConf, item.confidence)
                } else {
                    merged.append(MeetingSoundEvent(
                        label: label, category: category,
                        start: curStart, end: curEnd,
                        confidence: curConf, channel: channel
                    ))
                    curStart = item.start
                    curEnd = item.end
                    curConf = item.confidence
                }
            }
            merged.append(MeetingSoundEvent(
                label: label, category: category,
                start: curStart, end: curEnd,
                confidence: curConf, channel: channel
            ))
        }
        return merged.sorted {
            if abs($0.start - $1.start) > 0.05 { return $0.start < $1.start }
            return $0.confidence > $1.confidence
        }
    }

    static func deduplicateAcrossChannels(_ events: [MeetingSoundEvent]) -> [MeetingSoundEvent] {
        let sorted = events.sorted {
            if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
            return $0.start < $1.start
        }
        var kept: [MeetingSoundEvent] = []
        for ev in sorted {
            let overlapsSameLabel = kept.contains { existing in
                existing.label.caseInsensitiveCompare(ev.label) == .orderedSame
                    && ev.start <= existing.end + 1.0
                    && ev.end >= existing.start - 1.0
            }
            if !overlapsSameLabel {
                kept.append(ev)
            }
        }
        return kept.sorted {
            if abs($0.start - $1.start) > 0.05 { return $0.start < $1.start }
            return $0.confidence > $1.confidence
        }
    }

    // MARK: - Core ML Inference & Loading

    private func predictWindow(
        _ samples: [Float],
        offset: Int,
        count: Int,
        model: MLModel
    ) -> [Float]? {
        autoreleasepool {
            let win = Self.windowSamples
            guard let array = try? MLMultiArray(shape: [1, NSNumber(value: win)], dataType: .float32) else {
                return nil
            }
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: win)
            let copyCount = min(count, win)
            samples.withUnsafeBufferPointer { buf in
                ptr.update(from: buf.baseAddress! + offset, count: copyCount)
            }
            if copyCount < win {
                ptr.advanced(by: copyCount).initialize(repeating: 0, count: win - copyCount)
            }
            guard
                let provider = try? MLDictionaryFeatureProvider(dictionary: [
                    "audio": MLFeatureValue(multiArray: array)
                ]),
                let out = try? model.prediction(from: provider),
                let probsArr = out.featureValue(for: "probs")?.multiArrayValue
            else {
                return nil
            }
            let numClasses = probsArr.count
            var probs = [Float](repeating: 0, count: numClasses)
            switch probsArr.dataType {
            case .float32:
                let p = probsArr.dataPointer.bindMemory(to: Float.self, capacity: numClasses)
                for i in 0..<numClasses { probs[i] = p[i] }
            case .float16:
                let p = probsArr.dataPointer.bindMemory(to: Float16.self, capacity: numClasses)
                for i in 0..<numClasses { probs[i] = Float(p[i]) }
            default:
                for i in 0..<numClasses { probs[i] = probsArr[i].floatValue }
            }
            return probs
        }
    }

    private func ensureLoaded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if loaded && model != nil { return true }
        if loadFailed { return false }

        guard let dir = activeDirectory else {
            loadFailed = true
            return false
        }
        let modelURL = dir.appendingPathComponent("YapSoundTagger.mlmodelc")
        let labelsURL = dir.appendingPathComponent("labels.json")

        do {
            let labelData = try Data(contentsOf: labelsURL)
            let decodedLabels = try JSONDecoder().decode([String].self, from: labelData)
            guard !decodedLabels.isEmpty else {
                loadFailed = true
                return false
            }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = computeUnits
            let loadedModel = try MLModel(contentsOf: modelURL, configuration: cfg)
            self.model = loadedModel
            self.labels = decodedLabels
            self.loaded = true
            return true
        } catch {
            Log.info("meeting-sound-tagger: failed to load model from \(dir.path): \(error.localizedDescription)")
            loadFailed = true
            return false
        }
    }
}
