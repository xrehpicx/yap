import Foundation

// The part of sound detection that is plain logic: which of the tagger's 527 AudioSet
// classes Yap cares about, how sure it has to be, and how a few seconds of class
// probabilities become one or two tags on a turn. Ported from Yap for Mac's
// `MeetingSoundEventDetector`; the Core ML model itself runs in the app (`YapSoundEventDetector`).

/// One sound the tagger heard.
public struct YapDetectedSound: Equatable, Sendable {
    public var tag: YapSoundTag
    /// 0 to 1: the strongest probability seen for this sound.
    public var confidence: Double

    public init(tag: YapSoundTag, confidence: Double) {
        self.tag = tag
        self.confidence = confidence
    }
}

/// What the tagger made of one utterance.
public struct YapSoundReading: Equatable, Sendable {
    /// The sounds worth showing, strongest first.
    public var sounds: [YapDetectedSound]
    /// Somebody may be talking in there: something other than traffic and weather was at all
    /// likely (`YapSoundEventRules.mayHoldSpeech`). Said apart from `sounds`, which never
    /// reports speech and keeps only the strongest few. True too when part of the audio could
    /// not be read.
    public var mayHoldSpeech: Bool

    public init(sounds: [YapDetectedSound] = [], mayHoldSpeech: Bool = true) {
        self.sounds = sounds
        self.mayHoldSpeech = mayHoldSpeech
    }

    /// The only tags a road with nobody on it may carry. A siren is tagged as an alarm; any
    /// other alarm is caught by `mayHoldSpeech`, which looks at the classes themselves.
    private static let roadTags: Set<YapSoundTag> = [.traffic, .weather, .water, .alarm]

    /// A road, and no sign of anything else: traffic was heard, and nothing but traffic and
    /// weather was at all likely.
    public var isTrafficAlone: Bool {
        let tags = Set(sounds.map(\.tag))
        return !mayHoldSpeech && tags.contains(.traffic) && tags.isSubset(of: Self.roadTags)
    }
}

public enum YapSoundEventRules {
    public static let sampleRate = 16_000
    /// 2.55 s (256 mel frames at a 10 ms hop): what the model takes in one go.
    public static let windowSamples = 40_800
    /// 1.275 s, so windows overlap by half.
    public static let hopSamples = 20_400

    public struct CuratedRule: Sendable {
        public let canonicalLabel: String
        public let category: String
        public let threshold: Float
        public let rawLabels: Set<String>
        /// The tag a turn gets when this rule fires.
        public let tag: YapSoundTag
    }

    /// Per-group thresholds and labels, the same as on the Mac, with one difference: the
    /// Mac files a doorbell under "Notification" with other dings and beeps, and the iPhone
    /// keeps it apart so "Doorbell" can be an alert of its own.
    public static let curatedRules: [CuratedRule] = [
        CuratedRule(
            canonicalLabel: "Laughter", category: "reaction", threshold: 0.30,
            rawLabels: ["Laughter", "Giggle", "Chuckle", "Belly laugh", "Snicker", "Baby laughter"],
            tag: .laughter
        ),
        CuratedRule(
            canonicalLabel: "Applause", category: "reaction", threshold: 0.30,
            rawLabels: ["Applause", "Clapping", "Cheering"],
            tag: .applause
        ),
        CuratedRule(
            canonicalLabel: "Cough", category: "reaction", threshold: 0.34,
            rawLabels: ["Cough", "Throat clearing"],
            tag: .cough
        ),
        CuratedRule(
            canonicalLabel: "Sneeze", category: "reaction", threshold: 0.35,
            rawLabels: ["Sneeze"],
            tag: .sneeze
        ),
        CuratedRule(
            canonicalLabel: "Sigh", category: "reaction", threshold: 0.40,
            rawLabels: ["Sigh", "Gasp"],
            tag: .sigh
        ),
        CuratedRule(
            canonicalLabel: "Crying", category: "reaction", threshold: 0.46,
            rawLabels: ["Crying", "Baby cry", "Whimper", "Wail"],
            tag: .crying
        ),
        CuratedRule(
            canonicalLabel: "Phone ring", category: "alert", threshold: 0.30,
            rawLabels: ["Telephone bell ringing", "Ringtone", "Telephone", "Telephone dialing"],
            tag: .phoneRing
        ),
        CuratedRule(
            canonicalLabel: "Alarm / Siren", category: "alert", threshold: 0.30,
            rawLabels: [
                "Alarm", "Alarm clock", "Smoke detector", "Fire alarm", "Buzzer",
                "Siren", "Police car (siren)", "Ambulance (siren)", "Fire engine",
                "Civil defense siren", "Reversing beeps",
            ],
            tag: .alarm
        ),
        CuratedRule(
            canonicalLabel: "Doorbell", category: "alert", threshold: 0.32,
            rawLabels: ["Doorbell", "Ding-dong"],
            tag: .doorbell
        ),
        CuratedRule(
            canonicalLabel: "Notification", category: "alert", threshold: 0.32,
            rawLabels: ["Ding", "Chime", "Bell", "Beep", "Bleep"],
            tag: .chime
        ),
        CuratedRule(
            canonicalLabel: "Keyboard typing", category: "workspace", threshold: 0.30,
            rawLabels: ["Typing", "Computer keyboard", "Typewriter"],
            tag: .typing
        ),
        CuratedRule(
            canonicalLabel: "Door knock", category: "workspace", threshold: 0.34,
            rawLabels: ["Knock", "Tap"],
            tag: .knock
        ),
        CuratedRule(
            canonicalLabel: "Door", category: "workspace", threshold: 0.36,
            rawLabels: ["Door", "Slam", "Sliding door", "Cupboard open or close", "Drawer open or close"],
            tag: .door
        ),
        CuratedRule(
            canonicalLabel: "Footsteps", category: "workspace", threshold: 0.38,
            rawLabels: ["Walk", "Run", "Shuffle"],
            tag: .footsteps
        ),
        CuratedRule(
            canonicalLabel: "Music", category: "music", threshold: 0.36,
            rawLabels: [
                "Music", "Singing", "Song", "Background music", "Musical instrument",
                "Guitar", "Acoustic guitar", "Electric guitar", "Piano", "Keyboard (musical)",
                "Drum", "Drum kit", "Pop music", "Rock music", "Jazz", "Classical music",
                "Electronic music", "Hip hop music", "Whistling", "Humming",
                "Scary music", "Sad music", "Happy music", "Exciting music", "Theme music",
                "Soundtrack music", "Lullaby", "Orchestra", "Synthesizer", "Timpani",
                "Brass instrument", "Bowed string instrument", "Flute", "Violin, fiddle",
                "Cello", "Choir", "Chant", "Mantra", "Soundtrack",
            ],
            tag: .music
        ),
        CuratedRule(
            canonicalLabel: "Dog barking", category: "animal", threshold: 0.32,
            rawLabels: ["Dog", "Bark", "Yip", "Howl", "Bow-wow", "Growling", "Whimper (dog)"],
            tag: .dogBark
        ),
        CuratedRule(
            canonicalLabel: "Cat", category: "animal", threshold: 0.35,
            rawLabels: ["Cat", "Meow", "Purr", "Hiss"],
            tag: .cat
        ),
        CuratedRule(
            canonicalLabel: "Birds", category: "animal", threshold: 0.35,
            rawLabels: ["Bird", "Bird vocalization", "Chirp", "Crow", "Caw", "Pigeon", "Squawk"],
            tag: .birds
        ),
        CuratedRule(
            canonicalLabel: "Rain / Thunder", category: "environment", threshold: 0.34,
            rawLabels: ["Rain", "Raindrop", "Rain on surface", "Thunder", "Thunderstorm", "Wind", "Wind noise (microphone)"],
            tag: .weather
        ),
        CuratedRule(
            canonicalLabel: "Traffic / Horn", category: "environment", threshold: 0.48,
            rawLabels: [
                "Vehicle horn", "Car", "Traffic noise", "Motorcycle", "Truck", "Bus",
                "Train", "Train horn", "Aircraft", "Helicopter", "Engine",
            ],
            tag: .traffic
        ),
        CuratedRule(
            canonicalLabel: "Tools / Appliance", category: "environment", threshold: 0.35,
            rawLabels: [
                "Drill", "Hammer", "Sawing", "Power tool", "Tools",
                "Vacuum cleaner", "Blender", "Hair dryer", "Microwave oven",
            ],
            tag: .appliance
        ),
        CuratedRule(
            canonicalLabel: "Water", category: "environment", threshold: 0.38,
            rawLabels: ["Water", "Water tap", "Toilet flush", "Splash", "Pour", "Stream"],
            tag: .water
        ),
        CuratedRule(
            canonicalLabel: "Crowd / Chatter", category: "environment", threshold: 0.40,
            rawLabels: ["Crowd", "Hubbub", "Chatter", "Children playing"],
            tag: .crowd
        ),
    ]

    /// Speech, silence and overly generic classes, never reported: the point is the sounds
    /// that are not somebody talking.
    public static let ignoredRawLabels: Set<String> = [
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

    private static let rawLabelToRule: [String: CuratedRule] = {
        var map: [String: CuratedRule] = [:]
        for rule in curatedRules {
            for raw in rule.rawLabels {
                map[raw] = rule
            }
        }
        return map
    }()

    /// How likely a class has to be before a window may hold speech. Well under what "clearly
    /// talking" takes: a voice behind an engine scores low, and missing one costs words.
    public static let speechThreshold: Float = 0.20

    /// Whether one window of class probabilities leaves room for somebody talking.
    ///
    /// Speech is ruled out only by an answer that can be trusted: one probability for every
    /// label, each a number from 0 to 1, with speech among the labels and unlikely.
    /// Anything else (none, too few, `NaN`, infinite) leaves room for it.
    ///
    /// So does every class that is not in `roadLabels`: a cough, music, a door, or a class
    /// nobody has thought about. All of them are looked at here, not the few `sounds` keeps:
    /// loud traffic and rain would push a crowd off that list.
    public static func mayHoldSpeech(probs: [Float], labels: [String]) -> Bool {
        guard !probs.isEmpty, probs.count == labels.count,
              probs.allSatisfy({ $0.isFinite && (0...1).contains($0) })
        else { return true }
        guard labels.contains(where: speechLabels.contains) else { return true }
        return zip(probs, labels).contains { $0 >= speechThreshold && !roadLabels.contains($1) }
    }

    /// The tagger's classes for a voice saying something, as its `labels.json` names them.
    private static let speechLabels: Set<String> = [
        "Speech", "Male speech", "Female speech", "Child speech", "Conversation", "Narration", "Babbling",
        "Speech synthesizer", "Whispering", "Shout", "Yell", "Bellow", "Screaming", "Children shouting",
    ]

    /// The only classes that say nothing about a person being there: traffic, weather and plain
    /// noise, as the tagger's `labels.json` names them. Leave a class out when in doubt; the
    /// cost is a second read, not lost words. Left out on purpose: vehicles moved by a person
    /// (bicycle, skateboard, rowing boat), the ice cream truck, which plays music, and "Noise".
    static let roadLabels: Set<String> = [
        "Vehicle", "Motor vehicle (road)", "Traffic noise", "Car", "Car passing by", "Race car", "Car alarm",
        "Truck", "Bus", "Motorcycle", "Skidding", "Tire squeal", "Air brake", "Reversing beeps",
        "Vehicle horn", "Toot", "Air horn",
        "Emergency vehicle", "Police car (siren)", "Ambulance (siren)", "Fire engine", "Siren", "Civil defense siren",
        "Rail transport", "Train", "Train whistle", "Train horn", "Railroad car", "Train wheels squealing", "Subway",
        "Aircraft", "Aircraft engine", "Jet engine", "Propeller", "Helicopter", "Fixed-wing aircraft",
        "Engine", "Light engine (high frequency)", "Medium engine (mid frequency)", "Heavy engine (low frequency)",
        "Engine knocking", "Engine starting", "Idling", "Accelerating",
        "Wind", "Wind noise (microphone)", "Rain", "Raindrop", "Rain on surface", "Thunder", "Thunderstorm", "Water",
        "Silence", "White noise", "Pink noise", "Static",
    ]

    /// The most distinct sounds reported for one 2.55 s window.
    public static let maxSoundsPerWindow = 2
    /// The most sound tags one turn carries.
    public static let maxSoundsPerTurn = 3

    /// The sounds in one window of class probabilities, strongest first.
    ///
    /// When somebody is clearly talking, Music and Crying need much more evidence: the
    /// harmonics of an ordinary voice look a little like both.
    public static func sounds(probs: [Float], labels: [String]) -> [YapDetectedSound] {
        let n = min(probs.count, labels.count)
        guard n > 0 else { return [] }

        var speechProb: Float = 0
        for i in 0..<n {
            let raw = labels[i]
            if raw == "Speech" || raw == "Conversation" || raw == "Male speech" || raw == "Female speech" {
                if probs[i] > speechProb { speechProb = probs[i] }
            }
        }
        let speechDominant = speechProb >= 0.70

        // The strongest probability per rule within this window.
        var best: [YapSoundTag: Float] = [:]
        for i in 0..<n {
            let p = probs[i]
            guard p >= 0.28 else { continue }
            let raw = labels[i]
            if ignoredRawLabels.contains(raw) { continue }
            guard let rule = rawLabelToRule[raw] else { continue }

            let threshold: Float
            if speechDominant && (rule.tag == .music || rule.tag == .crying) {
                threshold = max(rule.threshold, 0.62)
            } else {
                threshold = rule.threshold
            }
            guard p >= threshold else { continue }
            if let previous = best[rule.tag], previous >= p { continue }
            best[rule.tag] = p
        }

        return best
            .sorted { ($0.value, $1.key.rawValue) > ($1.value, $0.key.rawValue) }
            .prefix(maxSoundsPerWindow)
            .map { YapDetectedSound(tag: $0.key, confidence: Double($0.value)) }
    }

    /// Folds the sounds of every window of one utterance into the few worth showing: each
    /// sound once, at its strongest, most confident first.
    public static func merge(_ windows: [[YapDetectedSound]], limit: Int = maxSoundsPerTurn) -> [YapDetectedSound] {
        var best: [YapSoundTag: Double] = [:]
        for window in windows {
            for sound in window {
                best[sound.tag] = max(best[sound.tag] ?? 0, sound.confidence)
            }
        }
        return best
            .sorted { ($0.value, $1.key.rawValue) > ($1.value, $0.key.rawValue) }
            .prefix(max(0, limit))
            .map { YapDetectedSound(tag: $0.key, confidence: $0.value) }
    }

    /// Where each window starts in `sampleCount` samples of 16 kHz audio. A tail shorter than
    /// 0.4 s is not worth a pass of its own.
    public static func windowOffsets(sampleCount: Int) -> [Int] {
        guard sampleCount > 0 else { return [] }
        let minimumTail = Int(0.4 * Double(sampleRate))
        var offsets: [Int] = []
        var offset = 0
        while offset < sampleCount {
            let end = min(sampleCount, offset + windowSamples)
            if end - offset >= minimumTail {
                offsets.append(offset)
            }
            if end >= sampleCount { break }
            offset += hopSamples
        }
        return offsets
    }

    /// Too quiet to be worth running the model on. Both the average and the peak are
    /// checked, so a single knock in an otherwise quiet window still gets through.
    public static func isAudible(rms: Float, peak: Float) -> Bool {
        rms >= 0.0015 || peak >= 0.015
    }
}

/// What the microphone picked up alongside the words of one utterance.
public struct YapTurnAcoustics: Equatable, Sendable {
    /// Sounds the tagger heard, strongest first.
    public var sounds: [YapDetectedSound]
    /// How the words were said; `nil` when it was not measured.
    public var prosody: YapProsody?
    /// What the voice sounded like, for telling the speakers of a meeting apart. Only
    /// measured while a meeting is being recorded; `nil` for an utterance too short to say.
    public var voiceprint: YapVoiceprint?

    public init(sounds: [YapDetectedSound] = [], prosody: YapProsody? = nil, voiceprint: YapVoiceprint? = nil) {
        self.sounds = sounds
        self.prosody = prosody
        self.voiceprint = voiceprint
    }

    public static let none = YapTurnAcoustics()

    public var soundTags: [YapSoundTag] {
        sounds.map(\.tag)
    }
}
