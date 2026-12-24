import Foundation

// MARK: - Speech & Formatting Models

public enum YapSpeechEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case parakeetLocal = "parakeet_local"
    case appleOnDevice = "apple_on_device"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .parakeetLocal:
            return "Parakeet Local (FluidAudio)"
        case .appleOnDevice:
            return "Apple On-Device Speech"
        }
    }

    public var shortName: String {
        switch self {
        case .parakeetLocal:
            return "Parakeet ANE"
        case .appleOnDevice:
            return "Apple Speech"
        }
    }

    public var detailSubtitle: String {
        switch self {
        case .parakeetLocal:
            return "Core ML Neural Engine via FluidAudio 0.18.7 · 100% offline"
        case .appleOnDevice:
            return "Built-in iOS on-device recognizer · zero extra model download"
        }
    }
}

public enum YapDictationSource: String, Codable, Sendable {
    case app
    case keyboard
    case simulatorDemo
    /// Captured through the Action Button "Dictate & Copy" App Intent.
    case actionButton
    /// Arrived from the paired Mac through Yap Sync.
    case mac

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = YapDictationSource(rawValue: raw) ?? .app
    }

    public var displayLabel: String {
        switch self {
        case .app, .simulatorDemo: return "Yap"
        case .keyboard: return "Keyboard"
        case .actionButton: return "Action Button"
        case .mac: return "Mac"
        }
    }

    public var symbolName: String {
        switch self {
        case .app, .simulatorDemo: return "mic"
        case .keyboard: return "keyboard"
        case .actionButton: return "button.horizontal.top.press"
        case .mac: return "macbook"
        }
    }
}

/// Whole-second timestamps for sync-tracked records, so a value survives the
/// ISO 8601 round-trip in `YapSharedStore` unchanged and last-write-wins stays stable.
public enum YapSyncClock {
    public static func now() -> Date {
        stamp(Date())
    }

    public static func stamp(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}

public struct YapDictationItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var rawText: String
    public var formattedText: String
    public var createdAt: Date
    public var durationSeconds: Double
    public var engineUsed: YapSpeechEngine
    public var source: YapDictationSource
    /// Where the audio was turned into text: "Mac Studio · Gemma 4 E2B", "This iPhone ·
    /// Parakeet". `nil` for a dictation from before this was kept, or one made on the Mac.
    public var processedBy: String?

    public init(
        id: UUID = UUID(),
        rawText: String,
        formattedText: String,
        createdAt: Date = Date(),
        durationSeconds: Double = 0,
        engineUsed: YapSpeechEngine = .parakeetLocal,
        source: YapDictationSource = .app,
        processedBy: String? = nil
    ) {
        self.id = id
        self.rawText = rawText
        self.formattedText = formattedText
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.engineUsed = engineUsed
        self.source = source
        self.processedBy = processedBy
    }

    public var wordCount: Int {
        formattedText
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .count
    }
}

public struct YapFormattingConfig: Codable, Equatable, Sendable {
    public var removeFillerWords: Bool
    public var smartPunctuation: Bool
    public var autoCapitalize: Bool
    public var cleanSelfRepairs: Bool

    public init(
        removeFillerWords: Bool = true,
        smartPunctuation: Bool = true,
        autoCapitalize: Bool = true,
        cleanSelfRepairs: Bool = true
    ) {
        self.removeFillerWords = removeFillerWords
        self.smartPunctuation = smartPunctuation
        self.autoCapitalize = autoCapitalize
        self.cleanSelfRepairs = cleanSelfRepairs
    }
}

public struct YapVocabularyEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var spokenForm: String
    public var replacement: String
    /// Last edit time, used for last-write-wins when syncing with the Mac.
    public var updatedAt: Date
    /// Tombstone: a deleted entry is kept so the deletion can reach other devices.
    public var isDeleted: Bool

    public init(
        id: UUID = UUID(),
        spokenForm: String,
        replacement: String,
        updatedAt: Date = YapSyncClock.now(),
        isDeleted: Bool = false
    ) {
        self.id = id
        self.spokenForm = spokenForm
        self.replacement = replacement
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        spokenForm = try c.decode(String.self, forKey: .spokenForm)
        replacement = try c.decode(String.self, forKey: .replacement)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }
}

public struct YapSnippet: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var label: String
    public var trigger: String
    public var expansion: String
    /// Last edit time, used for last-write-wins when syncing with the Mac.
    public var updatedAt: Date
    /// Tombstone: a deleted snippet is kept so the deletion can reach other devices.
    public var isDeleted: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        trigger: String,
        expansion: String,
        updatedAt: Date = YapSyncClock.now(),
        isDeleted: Bool = false
    ) {
        self.id = id
        self.label = label
        self.trigger = trigger
        self.expansion = expansion
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        trigger = try c.decode(String.self, forKey: .trigger)
        expansion = try c.decode(String.self, forKey: .expansion)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }
}

// MARK: - Ambient, Meetings & Quick Catch-Up Models

public enum YapTurnSource: String, Codable, Sendable {
    case ambient
    case meeting
}

/// A tag on a turn. The first seven say what kind of thing was said (a decision, a question);
/// the rest are sounds the on-device sound tagger heard while it was being said.
public enum YapSoundTag: String, Codable, CaseIterable, Identifiable, Sendable {
    case decision
    case actionItem
    case question
    case laughter
    case applause
    case music
    case focus
    // Sounds heard by the on-device sound tagger (CED-Tiny).
    case cough
    case sneeze
    case sigh
    case crying
    case phoneRing
    case alarm
    case doorbell
    case chime
    case typing
    case knock
    case door
    case footsteps
    case dogBark
    case cat
    case birds
    case weather
    case traffic
    case appliance
    case water
    case crowd

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .decision: return "Decision"
        case .actionItem: return "Action"
        case .question: return "Question"
        case .laughter: return "Laughter"
        case .applause: return "Applause"
        case .music: return "Music"
        case .focus: return "Key Point"
        case .cough: return "Cough"
        case .sneeze: return "Sneeze"
        case .sigh: return "Sigh"
        case .crying: return "Crying"
        case .phoneRing: return "Phone"
        case .alarm: return "Alarm"
        case .doorbell: return "Doorbell"
        case .chime: return "Chime"
        case .typing: return "Typing"
        case .knock: return "Knock"
        case .door: return "Door"
        case .footsteps: return "Footsteps"
        case .dogBark: return "Dog"
        case .cat: return "Cat"
        case .birds: return "Birds"
        case .weather: return "Rain"
        case .traffic: return "Traffic"
        case .appliance: return "Appliance"
        case .water: return "Water"
        case .crowd: return "Crowd"
        }
    }

    public var symbolName: String {
        switch self {
        case .decision: return "checkmark.seal.fill"
        case .actionItem: return "bolt.fill"
        case .question: return "questionmark.circle.fill"
        case .laughter: return "face.smiling"
        case .applause: return "hands.clap.fill"
        case .music: return "music.note"
        case .focus: return "sparkles"
        case .cough, .sneeze: return "lungs"
        case .sigh: return "wind"
        case .crying: return "drop"
        case .phoneRing: return "phone"
        case .alarm: return "light.beacon.max"
        case .doorbell: return "bell"
        case .chime: return "bell.badge"
        case .typing: return "keyboard"
        case .knock: return "hand.raised"
        case .door: return "door.left.hand.open"
        case .footsteps: return "figure.walk"
        case .dogBark: return "dog"
        case .cat: return "cat"
        case .birds: return "bird"
        case .weather: return "cloud.rain"
        case .traffic: return "car"
        case .appliance: return "hammer"
        case .water: return "drop.circle"
        case .crowd: return "person.3"
        }
    }

    /// Heard by the sound tagger, as opposed to worked out from the words.
    public var isAcoustic: Bool {
        switch self {
        case .decision, .actionItem, .question, .focus:
            return false
        default:
            return true
        }
    }
}

public enum YapMoodTag: String, Codable, CaseIterable, Sendable {
    case focused
    case upbeat
    case calm
    case urgent
    case reflective
    case tense
    case energetic

    public var displayLabel: String {
        rawValue.capitalized
    }

    public var symbolName: String {
        switch self {
        case .focused: return "scope"
        case .upbeat: return "sun.max"
        case .calm: return "leaf"
        case .urgent: return "exclamationmark.circle"
        case .reflective: return "moon"
        case .tense: return "waveform.path.ecg"
        case .energetic: return "bolt"
        }
    }
}

/// Where a turn was recorded, when that is not this iPhone.
public enum YapTurnOrigin: String, Codable, Sendable {
    /// Arrived from the paired Mac through Yap Sync.
    case mac
}

public struct YapTranscriptTurn: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var speaker: String
    public var text: String
    public var timestamp: Date
    public var source: YapTurnSource
    public var sessionId: UUID?
    public var soundTags: [YapSoundTag]
    public var moodTag: YapMoodTag?
    /// How sure the mood analyzer was, 0 to 1. `nil` for a mood that was not measured (a
    /// turn from an older build, a sample conversation).
    public var moodConfidence: Double?
    /// `nil` for a turn heard on this iPhone. A turn the Mac sent is already counted in the
    /// Mac's own Vibes, so the iPhone's leave it out.
    public var origin: YapTurnOrigin?
    /// The clearer version of the same sentence, when the paired Mac and this iPhone both
    /// heard it: `YapOneRoomDeduplicator`. This turn is kept as it is, and left out where the
    /// two would be shown together (`withoutOneRoomDuplicates`). `nil` for every other turn.
    public var duplicateOfTurnID: UUID?

    public init(
        id: UUID = UUID(),
        speaker: String,
        text: String,
        timestamp: Date = Date(),
        source: YapTurnSource = .ambient,
        sessionId: UUID? = nil,
        soundTags: [YapSoundTag] = [],
        moodTag: YapMoodTag? = nil,
        moodConfidence: Double? = nil,
        origin: YapTurnOrigin? = nil,
        duplicateOfTurnID: UUID? = nil
    ) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.timestamp = timestamp
        self.source = source
        self.sessionId = sessionId
        self.soundTags = soundTags
        self.moodTag = moodTag
        self.moodConfidence = moodConfidence
        self.origin = origin
        self.duplicateOfTurnID = duplicateOfTurnID
    }

    /// Tolerant decoding: a turn saved by an older build has no confidence, and a turn
    /// saved by a newer one may carry a tag or mood this build does not know. Neither may
    /// cost the user their timeline, so unknown values are dropped one by one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        speaker = try c.decodeIfPresent(String.self, forKey: .speaker) ?? "Speaker"
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        source = (try? c.decodeIfPresent(YapTurnSource.self, forKey: .source)) ?? .ambient
        sessionId = try? c.decodeIfPresent(UUID.self, forKey: .sessionId)
        let rawTags = (try? c.decodeIfPresent([String].self, forKey: .soundTags)) ?? []
        soundTags = rawTags.compactMap(YapSoundTag.init(rawValue:))
        let rawMood = try? c.decodeIfPresent(String.self, forKey: .moodTag)
        moodTag = rawMood.flatMap(YapMoodTag.init(rawValue:))
        moodConfidence = try? c.decodeIfPresent(Double.self, forKey: .moodConfidence)
        origin = (try? c.decodeIfPresent(String.self, forKey: .origin)).flatMap(YapTurnOrigin.init(rawValue:))
        duplicateOfTurnID = try? c.decodeIfPresent(UUID.self, forKey: .duplicateOfTurnID)
    }
}

public struct YapMeetingSession: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var isActive: Bool
    public var participants: [String]
    public var notes: String
    /// How the speakers of this meeting were told apart. `nil` for a meeting recorded
    /// before Yap could, or one in which nobody's voice could be measured.
    public var speakerEngine: YapSpeakerEngine?
    /// Who gave the meeting the title it has. `nil` for the one it started with, and for a
    /// meeting from before Yap kept this.
    public var titleOrigin: YapMeetingTitleOrigin?
    /// How often somebody has given the meeting a title. A title Yap is still working out is
    /// dropped when this moves on, whatever was typed (`YapMeetingTitle.apply`).
    public private(set) var titleRevision = 0
    /// Who shared it from their Yap, by name. `nil` for one recorded here.
    public var sharedBy: String?

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        isActive: Bool = true,
        participants: [String] = ["You"],
        notes: String = "",
        speakerEngine: YapSpeakerEngine? = nil,
        titleOrigin: YapMeetingTitleOrigin? = nil,
        sharedBy: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.isActive = isActive
        self.participants = participants
        self.notes = notes
        self.speakerEngine = speakerEngine
        self.titleOrigin = titleOrigin
        self.sharedBy = sharedBy
    }

    /// A meeting saved by an older build has no speaker engine, and one saved by a newer
    /// build may name one this build does not know. Neither may cost the user the meeting.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        isActive = try c.decode(Bool.self, forKey: .isActive)
        participants = try c.decode([String].self, forKey: .participants)
        notes = try c.decode(String.self, forKey: .notes)
        speakerEngine = (try? c.decodeIfPresent(String.self, forKey: .speakerEngine)).flatMap(YapSpeakerEngine.init(rawValue:))
        titleOrigin = (try? c.decodeIfPresent(String.self, forKey: .titleOrigin)).flatMap(YapMeetingTitleOrigin.init(rawValue:))
        titleRevision = (try? c.decodeIfPresent(Int.self, forKey: .titleRevision)) ?? 0
        sharedBy = (try? c.decodeIfPresent(String.self, forKey: .sharedBy)) ?? nil
    }

    /// Gives the meeting a title somebody typed.
    public mutating func rename(to title: String) {
        self.title = title
        titleOrigin = .user
        titleRevision &+= 1
    }
}

public enum YapCatchUpWindow: Int, Codable, CaseIterable, Identifiable, Sendable {
    case fiveMinutes = 5
    case tenMinutes = 10
    case fifteenMinutes = 15

    public var id: Int { rawValue }
    public var minutes: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue * 60) }

    public var shortLabel: String {
        "\(rawValue)m"
    }

    public var displayTitle: String {
        "\(rawValue) min"
    }
}

public struct YapCatchUpSummary: Codable, Equatable, Sendable {
    public var window: YapCatchUpWindow
    public var generatedAt: Date
    public var headline: String
    public var bullets: [String]
    public var turnCount: Int
    public var speakerCount: Int
    public var speakers: [String]
    public var timeSpanDescription: String
    public var engineDescription: String
    public var isPrivacyLocked: Bool
    /// The same as a card: who said what, who wrote it, who spoke and what it does not cover. `nil`
    /// when nothing was said, under Privacy Lock, and from a Mac from before there were cards.
    public var digest: YapCatchUpDigest?
    /// Those of `bullets` that are about photos.
    public var photoBullets: [String]?

    public init(
        window: YapCatchUpWindow,
        generatedAt: Date = Date(),
        headline: String,
        bullets: [String],
        turnCount: Int,
        speakerCount: Int,
        speakers: [String],
        timeSpanDescription: String,
        engineDescription: String,
        isPrivacyLocked: Bool = false,
        digest: YapCatchUpDigest? = nil
    ) {
        self.window = window
        self.generatedAt = generatedAt
        self.headline = headline
        self.bullets = bullets
        self.turnCount = turnCount
        self.speakerCount = speakerCount
        self.speakers = speakers
        self.timeSpanDescription = timeSpanDescription
        self.engineDescription = engineDescription
        self.isPrivacyLocked = isPrivacyLocked
        self.digest = isPrivacyLocked ? nil : digest
    }

    /// Nothing was said and nothing was photographed. A summary can be made of a whiteboard
    /// photo alone, with no turns.
    public var isEmpty: Bool {
        !isPrivacyLocked && turnCount == 0 && bullets.isEmpty
    }

    public var shareableText: String {
        if isPrivacyLocked {
            return "Quick Catch-Up (\(window.shortLabel)) is locked."
        }
        guard !bullets.isEmpty else {
            return "No spoken turns captured in the last \(window.displayTitle)."
        }
        let header = "Yap Catch-Up (Last \(window.shortLabel)) · \(headline)"
        guard let card = digest?.card, !card.isEmpty else {
            return "\(header)\n" + bullets.map { "• \($0)" }.joined(separator: "\n")
        }
        let lines = card.sections.flatMap(\.items).map(\.line) + (photoBullets ?? [])
        return ([header] + (card.gist.isEmpty ? [] : [card.gist]) + lines.map { "• \($0)" }).joined(separator: "\n")
    }

    /// What Read Aloud says: what was asked of the user and what happened, never how many turns
    /// there were.
    public var spokenText: String {
        if isPrivacyLocked || bullets.isEmpty { return shareableText }
        guard let card = digest?.card, !card.isEmpty else { return bullets.map(YapCatchUpText.sentence).joined(separator: " ") }
        return ([card.spokenText] + (photoBullets ?? []).map(YapCatchUpText.sentence)).joined(separator: " ")
    }
}

// MARK: - Settings

public struct YapSettings: Codable, Equatable, Sendable {
    public var speechEngine: YapSpeechEngine
    public var formatting: YapFormattingConfig
    public var defaultCatchUpWindow: YapCatchUpWindow
    public var privacyLockEnabled: Bool
    /// Goes up each time settings are saved with Privacy Lock on, and never down. Work that
    /// waited asks for it: the lock may have gone on and off again meanwhile. Only
    /// `YapSharedStore.saveSettings` counts, whatever a copy that is saved says here.
    public internal(set) var privacyLockGeneration: UInt64 = 0
    /// "While Locked, Allow Your Macs": send them what is dictated while Privacy Lock is on. Both of
    /// these are off until somebody turns them on, and count for nothing when settings cannot be
    /// read (`YapSharedStore.loadComputeLockGate`).
    public var lockAllowsPairedMacs = false
    /// The same for Linux servers.
    public var lockAllowsComputeServers = false
    public var ambientListeningEnabled: Bool
    /// Manual Tailscale / LAN host for Mac Sync. Empty when only Bonjour is used.
    public var macCompanionHost: String
    public var macCompanionPort: Int
    public var macCompanionConnected: Bool
    /// Sync automatically after dictations, vocabulary edits and when Yap comes forward.
    public var autoSyncEnabled: Bool
    /// Start listening as soon as Yap Keyboard appears, when the voice bridge is already warm.
    public var autoListenOnKeyboardAppear: Bool
    /// Also copy each inserted dictation to the clipboard.
    public var autoCopyDictations: Bool
    /// How long Yap keeps the microphone bridge warm after it was last used.
    public var bridgeKeepWarmMinutes: Int
    /// Paste an Action Button dictation into the focused field on the paired Mac.
    public var autoPasteToMacEnabled: Bool
    /// Which on-device model packs Yap keeps on this iPhone. Drives `speechEngine`.
    public var modelTier: YapModelTier
    /// Send diagnostic events (never transcripts) to the paired Mac's `iphone.log` with each sync.
    public var syncDiagnosticLogsToMac: Bool
    /// "Neural Formatting & Repair": run the bundled Core ML formatter and sentence repair
    /// models on each dictation.
    public var neuralFormattingEnabled: Bool
    /// "AI Dictation Polish": let the on-device language model lightly polish a dictation.
    /// Its answer is only used when the safety validator accepts it.
    public var smartRewriteEnabled: Bool
    /// "Use Apple Intelligence": let the on-device language model write Quick Catch-Up. Off, what
    /// was said is quoted.
    public var useAppleIntelligence: Bool
    /// Notifications for a name, a word or a sound heard during Ambient Listening.
    public var ambientAlerts: YapAmbientAlertSettings
    /// Start Ambient Listening when Yap is opened.
    public var autoStartAmbientOnLaunch: Bool
    /// Pick Ambient Listening up again once a call or a dictation gives the microphone back.
    public var autoResumeAmbientAfterInterruption: Bool
    /// Raise to Talk: lift the iPhone to the ear on the Dictation page to dictate.
    public var raiseToTalk: Bool
    /// Flip to Pause: Ambient Listening is paused while the iPhone lies face down.
    public var flipToPauseAmbient: Bool
    /// Show a Live Activity here while a paired computer is listening or recording a meeting.
    public var mirrorMacLiveActivity: Bool
    /// Let a photo taken in Yap be the cover of its day in Vibes.
    public var useRealPhotoDayCovers: Bool
    /// Read the text in whiteboard and slide photos.
    public var visualCaptureAutoOCR: Bool
    /// Send photos taken in Yap to the paired computer with each sync.
    public var syncVisualMediaToMac: Bool
    /// Also keep a copy of each photo taken in Yap in the Photos library.
    public var saveSnapsToPhotos: Bool
    /// Show photos and clips in the gentle colours of their day (`YapDayLook`).
    public var dayLookEnabled: Bool
    /// Show anything with writing on it as it was taken, until its look is turned on.
    public var lookOffForDocuments: Bool
    /// Keep a bit of motion round each photo.
    public var glimpseEnabled: Bool
    /// Note who was talking, and what about, as a photo was taken.
    public var snapContextEnabled: Bool
    /// Offer the text of a scan on Yap Keyboard for a short while.
    public var snapPasteEnabled: Bool
    /// Show the colours and the rhythm of a day under its date in Ambient (`YapDayChord`). Yap up to
    /// 0.1.88 saved a `dayChordEnabled` that nobody could see or change, and it is not read.
    public var showsDayChord: Bool
    /// Tag turns with the sounds heard around them, like laughter or applause.
    public var soundTaggingEnabled: Bool
    /// Read a mood off each turn.
    public var moodAnalysisEnabled: Bool
    /// Offer to open a QR code the camera sees while it is there to take a photo.
    public var cameraLiveQREnabled: Bool
    /// The payment app a UPI code is opened in.
    public var defaultUPIApp: YapUPIApp
    /// Which hardware the camera, Ambient, a live meeting and a saved conversation are
    /// drawn as. Chosen in Settings, under Appearance.
    public var hardwareDeckStyle: YapHardwareDeckStyle
    /// What the camera's own controls are drawn as. Classic is the hardware deck's camera.
    public var cameraTheme: YapCameraThemeID
    /// Keep the audio of each meeting on this iPhone, so its page can play it back. On
    /// unless it is switched off: a meeting is then kept as its transcript alone. The audio
    /// stays here: it is never synced or uploaded, and goes when the meeting is deleted.
    public var keepMeetingAudio: Bool
    /// Let a squeeze of an AirPods stem do something in Yap while a meeting is recorded. Off
    /// unless it is switched on: until then Yap does not listen for one.
    public var airPodsStemPinchEnabled: Bool
    /// What that squeeze does.
    public var airPodsStemPinchMode: YapAirPodsStemPinchMode
    /// Nod to Keep: with AirPods in, a nod marks something to do that was just said. Off unless it
    /// is switched on: until then Yap never reads head motion.
    public var nodToKeepEnabled: Bool
    /// Play a sound when a dictation or a meeting starts and stops.
    public var soundEffectsEnabled: Bool
    /// Which sounds those are.
    public var soundPack: YapSoundPack
    /// Includes tombstones. Use `activeVocabulary` for anything user-facing.
    public var vocabulary: [YapVocabularyEntry]
    /// Includes tombstones. Use `activeSnippets` for anything user-facing.
    public var snippets: [YapSnippet]

    /// "Stay Ready For", in minutes. Every dictation pushes the end out again, so a short
    /// window is enough: the microphone is not left open for an hour after one sentence.
    public static let keepWarmChoices: [Int] = [2, 5, 10, 15, 30]
    public static let defaultKeepWarmMinutes = 5

    /// The choice nearest to `minutes` that is not longer than it; the shortest when there
    /// is none. An hour, which older builds offered, becomes thirty minutes.
    public static func normalizedKeepWarmMinutes(_ minutes: Int) -> Int {
        keepWarmChoices.last(where: { $0 <= minutes }) ?? keepWarmChoices[0]
    }

    /// "2 minutes", "30 minutes".
    public static func keepWarmLabel(_ minutes: Int) -> String {
        minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    public init(
        speechEngine: YapSpeechEngine = .parakeetLocal,
        formatting: YapFormattingConfig = YapFormattingConfig(),
        defaultCatchUpWindow: YapCatchUpWindow = .tenMinutes,
        privacyLockEnabled: Bool = false,
        ambientListeningEnabled: Bool = false,
        macCompanionHost: String = "",
        macCompanionPort: Int = 48391,
        macCompanionConnected: Bool = false,
        autoSyncEnabled: Bool = true,
        autoListenOnKeyboardAppear: Bool = true,
        autoCopyDictations: Bool = false,
        bridgeKeepWarmMinutes: Int = YapSettings.defaultKeepWarmMinutes,
        autoPasteToMacEnabled: Bool = true,
        modelTier: YapModelTier? = nil,
        syncDiagnosticLogsToMac: Bool = true,
        neuralFormattingEnabled: Bool = true,
        smartRewriteEnabled: Bool = true,
        useAppleIntelligence: Bool = true,
        ambientAlerts: YapAmbientAlertSettings = YapAmbientAlertSettings(),
        autoStartAmbientOnLaunch: Bool = false,
        autoResumeAmbientAfterInterruption: Bool = true,
        raiseToTalk: Bool = false,
        flipToPauseAmbient: Bool = false,
        mirrorMacLiveActivity: Bool = true,
        useRealPhotoDayCovers: Bool = true,
        visualCaptureAutoOCR: Bool = true,
        syncVisualMediaToMac: Bool = true,
        saveSnapsToPhotos: Bool = false,
        dayLookEnabled: Bool = true,
        lookOffForDocuments: Bool = true,
        glimpseEnabled: Bool = true,
        snapContextEnabled: Bool = true,
        snapPasteEnabled: Bool = true,
        showsDayChord: Bool = true,
        soundTaggingEnabled: Bool = true,
        moodAnalysisEnabled: Bool = true,
        cameraLiveQREnabled: Bool = true,
        defaultUPIApp: YapUPIApp = .automatic,
        hardwareDeckStyle: YapHardwareDeckStyle = .default,
        cameraTheme: YapCameraThemeID = .default,
        keepMeetingAudio: Bool = true,
        airPodsStemPinchEnabled: Bool = false,
        airPodsStemPinchMode: YapAirPodsStemPinchMode = .privacyMute,
        nodToKeepEnabled: Bool = false,
        soundEffectsEnabled: Bool = true,
        soundPack: YapSoundPack = .default,
        vocabulary: [YapVocabularyEntry] = YapSettings.defaultVocabulary,
        snippets: [YapSnippet] = YapSettings.defaultSnippets
    ) {
        self.speechEngine = speechEngine
        self.formatting = formatting
        self.defaultCatchUpWindow = defaultCatchUpWindow
        self.privacyLockEnabled = privacyLockEnabled
        self.ambientListeningEnabled = ambientListeningEnabled
        self.macCompanionHost = macCompanionHost
        self.macCompanionPort = macCompanionPort
        self.macCompanionConnected = macCompanionConnected
        self.autoSyncEnabled = autoSyncEnabled
        self.autoListenOnKeyboardAppear = autoListenOnKeyboardAppear
        self.autoCopyDictations = autoCopyDictations
        self.bridgeKeepWarmMinutes = bridgeKeepWarmMinutes
        self.autoPasteToMacEnabled = autoPasteToMacEnabled
        self.modelTier = modelTier ?? YapModelTier(engine: speechEngine)
        self.syncDiagnosticLogsToMac = syncDiagnosticLogsToMac
        self.neuralFormattingEnabled = neuralFormattingEnabled
        self.smartRewriteEnabled = smartRewriteEnabled
        self.useAppleIntelligence = useAppleIntelligence
        self.ambientAlerts = ambientAlerts
        self.autoStartAmbientOnLaunch = autoStartAmbientOnLaunch
        self.autoResumeAmbientAfterInterruption = autoResumeAmbientAfterInterruption
        self.raiseToTalk = raiseToTalk
        self.flipToPauseAmbient = flipToPauseAmbient
        self.mirrorMacLiveActivity = mirrorMacLiveActivity
        self.useRealPhotoDayCovers = useRealPhotoDayCovers
        self.visualCaptureAutoOCR = visualCaptureAutoOCR
        self.syncVisualMediaToMac = syncVisualMediaToMac
        self.saveSnapsToPhotos = saveSnapsToPhotos
        self.dayLookEnabled = dayLookEnabled
        self.lookOffForDocuments = lookOffForDocuments
        self.glimpseEnabled = glimpseEnabled
        self.snapContextEnabled = snapContextEnabled
        self.snapPasteEnabled = snapPasteEnabled
        self.showsDayChord = showsDayChord
        self.soundTaggingEnabled = soundTaggingEnabled
        self.moodAnalysisEnabled = moodAnalysisEnabled
        self.cameraLiveQREnabled = cameraLiveQREnabled
        self.defaultUPIApp = defaultUPIApp
        self.hardwareDeckStyle = hardwareDeckStyle
        self.cameraTheme = cameraTheme
        self.keepMeetingAudio = keepMeetingAudio
        self.airPodsStemPinchEnabled = airPodsStemPinchEnabled
        self.airPodsStemPinchMode = airPodsStemPinchMode
        self.nodToKeepEnabled = nodToKeepEnabled
        self.soundEffectsEnabled = soundEffectsEnabled
        self.soundPack = soundPack
        self.vocabulary = vocabulary
        self.snippets = snippets
    }

    /// Tolerant decoding so settings saved by an older build keep the user's
    /// vocabulary and snippets instead of falling back to defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = YapSettings()
        speechEngine = try c.decodeIfPresent(YapSpeechEngine.self, forKey: .speechEngine) ?? d.speechEngine
        formatting = try c.decodeIfPresent(YapFormattingConfig.self, forKey: .formatting) ?? d.formatting
        defaultCatchUpWindow = try c.decodeIfPresent(YapCatchUpWindow.self, forKey: .defaultCatchUpWindow) ?? d.defaultCatchUpWindow
        privacyLockEnabled = try c.decodeIfPresent(Bool.self, forKey: .privacyLockEnabled) ?? d.privacyLockEnabled
        // Settings from before it was counted have none.
        privacyLockGeneration = (try? c.decodeIfPresent(UInt64.self, forKey: .privacyLockGeneration)) ?? 0
        lockAllowsPairedMacs = (try? c.decodeIfPresent(Bool.self, forKey: .lockAllowsPairedMacs)) ?? false
        lockAllowsComputeServers = (try? c.decodeIfPresent(Bool.self, forKey: .lockAllowsComputeServers)) ?? false
        ambientListeningEnabled = try c.decodeIfPresent(Bool.self, forKey: .ambientListeningEnabled) ?? d.ambientListeningEnabled
        let host = try c.decodeIfPresent(String.self, forKey: .macCompanionHost) ?? d.macCompanionHost
        // The first iOS build shipped a placeholder host; treat it as "not set".
        macCompanionHost = (host == "mac-studio.tailnet.ts.net") ? "" : host
        macCompanionPort = try c.decodeIfPresent(Int.self, forKey: .macCompanionPort) ?? d.macCompanionPort
        macCompanionConnected = try c.decodeIfPresent(Bool.self, forKey: .macCompanionConnected) ?? d.macCompanionConnected
        autoSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSyncEnabled) ?? d.autoSyncEnabled
        autoListenOnKeyboardAppear = try c.decodeIfPresent(Bool.self, forKey: .autoListenOnKeyboardAppear) ?? d.autoListenOnKeyboardAppear
        autoCopyDictations = try c.decodeIfPresent(Bool.self, forKey: .autoCopyDictations) ?? d.autoCopyDictations
        // Someone who chose a window keeps it; only a new install gets the new default.
        bridgeKeepWarmMinutes = Self.normalizedKeepWarmMinutes(
            try c.decodeIfPresent(Int.self, forKey: .bridgeKeepWarmMinutes) ?? d.bridgeKeepWarmMinutes
        )
        autoPasteToMacEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoPasteToMacEnabled) ?? d.autoPasteToMacEnabled
        // Settings saved before tiers existed keep the engine the user had picked.
        modelTier = try c.decodeIfPresent(YapModelTier.self, forKey: .modelTier) ?? YapModelTier(engine: speechEngine)
        syncDiagnosticLogsToMac = try c.decodeIfPresent(Bool.self, forKey: .syncDiagnosticLogsToMac) ?? d.syncDiagnosticLogsToMac
        neuralFormattingEnabled = try c.decodeIfPresent(Bool.self, forKey: .neuralFormattingEnabled) ?? d.neuralFormattingEnabled
        smartRewriteEnabled = try c.decodeIfPresent(Bool.self, forKey: .smartRewriteEnabled) ?? d.smartRewriteEnabled
        useAppleIntelligence = (try? c.decodeIfPresent(Bool.self, forKey: .useAppleIntelligence)) ?? d.useAppleIntelligence
        ambientAlerts = (try? c.decodeIfPresent(YapAmbientAlertSettings.self, forKey: .ambientAlerts)) ?? d.ambientAlerts
        // Added in 0.1.87. Settings saved before then have none of these: each reads as its
        // default, and one that is there but unreadable never costs the rest of the settings.
        func flag(_ key: CodingKeys, _ fallback: Bool) -> Bool {
            (try? c.decodeIfPresent(Bool.self, forKey: key)) ?? fallback
        }
        autoStartAmbientOnLaunch = flag(.autoStartAmbientOnLaunch, d.autoStartAmbientOnLaunch)
        autoResumeAmbientAfterInterruption = flag(.autoResumeAmbientAfterInterruption, d.autoResumeAmbientAfterInterruption)
        // Both off for someone who updates: neither gesture did anything before.
        raiseToTalk = flag(.raiseToTalk, d.raiseToTalk)
        flipToPauseAmbient = flag(.flipToPauseAmbient, d.flipToPauseAmbient)
        mirrorMacLiveActivity = flag(.mirrorMacLiveActivity, d.mirrorMacLiveActivity)
        useRealPhotoDayCovers = flag(.useRealPhotoDayCovers, d.useRealPhotoDayCovers)
        visualCaptureAutoOCR = flag(.visualCaptureAutoOCR, d.visualCaptureAutoOCR)
        syncVisualMediaToMac = flag(.syncVisualMediaToMac, d.syncVisualMediaToMac)
        saveSnapsToPhotos = flag(.saveSnapsToPhotos, d.saveSnapsToPhotos)
        dayLookEnabled = flag(.dayLookEnabled, d.dayLookEnabled)
        lookOffForDocuments = flag(.lookOffForDocuments, d.lookOffForDocuments)
        glimpseEnabled = flag(.glimpseEnabled, d.glimpseEnabled)
        snapContextEnabled = flag(.snapContextEnabled, d.snapContextEnabled)
        snapPasteEnabled = flag(.snapPasteEnabled, d.snapPasteEnabled)
        showsDayChord = flag(.showsDayChord, d.showsDayChord)
        soundTaggingEnabled = flag(.soundTaggingEnabled, d.soundTaggingEnabled)
        moodAnalysisEnabled = flag(.moodAnalysisEnabled, d.moodAnalysisEnabled)
        cameraLiveQREnabled = flag(.cameraLiveQREnabled, d.cameraLiveQREnabled)
        // An app that a later build knows and this one does not reads as Automatic.
        defaultUPIApp = (try? c.decodeIfPresent(YapUPIApp.self, forKey: .defaultUPIApp)) ?? d.defaultUPIApp
        // Added with the hardware decks. Settings from before have neither: the decks are
        // the default style, and the audio of meetings from then on is kept.
        hardwareDeckStyle = (try? c.decodeIfPresent(YapHardwareDeckStyle.self, forKey: .hardwareDeckStyle))
            ?? d.hardwareDeckStyle
        // Settings from before the themes have none: the camera stays the deck's.
        cameraTheme = (try? c.decodeIfPresent(YapCameraThemeID.self, forKey: .cameraTheme)) ?? d.cameraTheme
        keepMeetingAudio = flag(.keepMeetingAudio, d.keepMeetingAudio)
        airPodsStemPinchEnabled = flag(.airPodsStemPinchEnabled, d.airPodsStemPinchEnabled)
        airPodsStemPinchMode = (try? c.decodeIfPresent(YapAirPodsStemPinchMode.self, forKey: .airPodsStemPinchMode))
            ?? d.airPodsStemPinchMode
        nodToKeepEnabled = flag(.nodToKeepEnabled, d.nodToKeepEnabled)
        soundEffectsEnabled = flag(.soundEffectsEnabled, d.soundEffectsEnabled)
        soundPack = (try? c.decodeIfPresent(YapSoundPack.self, forKey: .soundPack)) ?? d.soundPack
        vocabulary = try c.decodeIfPresent([YapVocabularyEntry].self, forKey: .vocabulary) ?? d.vocabulary
        snippets = try c.decodeIfPresent([YapSnippet].self, forKey: .snippets) ?? d.snippets
    }

    public var activeVocabulary: [YapVocabularyEntry] {
        vocabulary.filter { !$0.isDeleted }
    }

    public var airPodsStemPinch: YapAirPodsStemPinchConfig {
        YapAirPodsStemPinchConfig(isEnabled: airPodsStemPinchEnabled, mode: airPodsStemPinchMode)
    }

    /// Switches tier and the speech engine that goes with it.
    public mutating func selectModelTier(_ tier: YapModelTier) {
        modelTier = tier
        speechEngine = tier.speechEngine
    }

    public var activeSnippets: [YapSnippet] {
        snippets.filter { !$0.isDeleted }
    }

    private static func seedID(_ suffix: String) -> UUID {
        UUID(uuidString: "59415000-0000-4000-8000-0000000000\(suffix)") ?? UUID()
    }

    private static let seedDate = Date(timeIntervalSince1970: 0)

    public static let defaultVocabulary: [YapVocabularyEntry] = [
        YapVocabularyEntry(id: seedID("A1"), spokenForm: "fluid audio", replacement: "FluidAudio", updatedAt: seedDate),
        YapVocabularyEntry(id: seedID("A2"), spokenForm: "parakeet", replacement: "Parakeet", updatedAt: seedDate),
        YapVocabularyEntry(id: seedID("A3"), spokenForm: "tail scale", replacement: "Tailscale", updatedAt: seedDate),
        YapVocabularyEntry(id: seedID("A4"), spokenForm: "xcode", replacement: "Xcode", updatedAt: seedDate)
    ]

    public static let defaultSnippets: [YapSnippet] = [
        YapSnippet(
            id: seedID("B1"),
            label: "On my way",
            trigger: "on my way note",
            expansion: "On my way now — should be there in about 10 minutes.",
            updatedAt: seedDate
        ),
        YapSnippet(
            id: seedID("B2"),
            label: "Follow-up",
            trigger: "quick follow up",
            expansion: "Thanks for the chat! Here are the next steps we agreed on:",
            updatedAt: seedDate
        ),
        YapSnippet(
            id: seedID("B3"),
            label: "Scheduling",
            trigger: "my availability",
            expansion: "I'm free tomorrow between 10:00 AM and 2:00 PM PT — let me know what works.",
            updatedAt: seedDate
        )
    ]
}

// MARK: - Settings That Are Not Saved Yet

public extension YapSettings {
    /// These settings with what someone else saved meanwhile. `YapSharedStore.saveSettings` can
    /// refuse, and what the user chose is then only here until it is saved.
    ///
    /// Every setting that is not as it was in `base`, the last ones known to be saved, was
    /// changed here and stays. The rest are taken from `stored`. Words and snippets are merged
    /// as a sync merges them.
    func keepingChanges(since base: YapSettings, over stored: YapSettings) -> YapSettings {
        guard let mine = fields, let before = base.fields, var merged = stored.fields else { return self }
        var changed = Set(mine.keys).union(before.keys).filter { mine[$0] != before[$0] }
        // It has a set in it, which is written in a different order each time.
        if ambientAlerts == base.ambientAlerts { changed.remove(CodingKeys.ambientAlerts.stringValue) }
        // One without the other would be an address, or an engine, that nobody chose.
        for pair: Set<String> in [
            [CodingKeys.macCompanionHost.stringValue, CodingKeys.macCompanionPort.stringValue],
            [CodingKeys.modelTier.stringValue, CodingKeys.speechEngine.stringValue]
        ] where !changed.isDisjoint(with: pair) {
            changed.formUnion(pair)
        }
        for key in changed { merged[key] = mine[key] }
        guard let data = try? JSONSerialization.data(withJSONObject: merged),
              var next = try? JSONDecoder().decode(YapSettings.self, from: data) else { return self }
        next.privacyLockGeneration = max(privacyLockGeneration, stored.privacyLockGeneration)
        next.vocabulary = YapSyncMerger.mergeVocabulary(
            vocabulary, stored.vocabulary.map(YapSyncVocabularyEntry.init)
        )
        next.snippets = YapSyncMerger.mergeSnippets(snippets, stored.snippets.map(YapSyncSnippet.init))
        return next
    }

    /// Every setting under its name, as it is saved. Without the words and snippets, of which
    /// there can be many.
    private var fields: [String: NSObject]? {
        var settings = self
        settings.vocabulary = []
        settings.snippets = []
        guard let data = try? JSONEncoder().encode(settings) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: NSObject]
    }
}

/// Settings as the shared store read them, and where from.
public struct YapStoredSettings: Equatable, Sendable {
    public enum Source: Sendable {
        /// Their file, which said all there is to know.
        case file
        /// There is no file: they are the copy in the defaults, or a new install's.
        case noFile
        /// The file cannot be read, or Yap's folder is a link. Privacy Lock is on for that
        /// reason alone, and the rest is the best there was.
        case unreadable
    }

    public let settings: YapSettings
    public let source: Source
}

/// What the settings in the app are measured from while they wait to be saved: whatever is
/// different there was changed in the app.
public struct YapSettingsBaseline: Sendable {
    public private(set) var settings: YapSettings

    public init(_ settings: YapSettings) {
        self.settings = settings
    }

    /// `settings` were saved.
    public mutating func saved(_ settings: YapSettings) {
        self.settings = settings
    }

    /// Privacy Lock was switched, and that could not be saved. It counts as changed even where
    /// the lock was on already only because the stored settings could not be read.
    public mutating func lockWaitsToBeSaved(_ enabled: Bool) {
        settings.privacyLockEnabled = !enabled
    }

    /// What `current` becomes now that `stored` was read. `isWaiting` says whether there are
    /// changes in it that are not saved yet.
    ///
    /// While there are, only the settings file moves the baseline. The copy in the defaults may
    /// have in it what `saveSettings` refused, Privacy Lock being on: measured from that, the
    /// lock would not be a change, and the file would turn it off once it is back.
    public mutating func adopt(
        _ stored: YapStoredSettings, over current: YapSettings, isWaiting: Bool
    ) -> YapSettings {
        guard isWaiting else {
            settings = stored.settings
            return stored.settings
        }
        guard stored.source != .file else {
            let merged = current.keepingChanges(since: settings, over: stored.settings)
            settings = stored.settings
            return merged
        }
        var next = current
        // The lock holds meanwhile. In both, as nobody here chose it: the file decides later.
        if stored.settings.privacyLockEnabled, current.privacyLockEnabled == settings.privacyLockEnabled {
            next.privacyLockEnabled = true
            settings.privacyLockEnabled = true
        }
        return next
    }
}

/// Tries again to save what could not be saved, less and less often.
public enum YapSaveRetry {
    /// Returns once `isDone` says so, or the task is cancelled.
    @MainActor
    public static func run(
        firstWait: TimeInterval = 0.5, longestWait: TimeInterval = 30, until isDone: @MainActor () -> Bool
    ) async {
        var wait = firstWait
        while true {
            try? await Task.sleep(for: .seconds(wait))
            if Task.isCancelled || isDone() { return }
            wait = min(wait * 2, longestWait)
        }
    }
}

// MARK: - Keyboard IPC Bridge Models

public enum YapKeyboardCommandAction: String, Codable, Sendable {
    case startDictation
    case stopDictation
    /// Stop listening and throw the audio away without inserting anything. With a `noteID`, which is
    /// where Undo would put it, Yap first holds the audio in memory for a few seconds, in case
    /// `restoreDictation` comes (`YapCancelledTake`).
    case cancelDictation
    /// Undo on a cancelled dictation: `cancelledRequestId` is read after all, into `noteID`.
    case restoreDictation
    /// The dictation being taken goes into `noteID` from here on, and not into the field.
    case retargetDictation
    case insertText
    case triggerCatchUp
    case heartbeat
}

/// How a keyboard dictation was started. The host app uses it to decide when to stop on its own.
public enum YapDictationTrigger: String, Codable, Sendable {
    /// Quick tap: hands-free until the mic key is tapped again.
    case tap
    /// Press and hold: listening lasts as long as the key is held.
    case hold
    /// Started automatically when the keyboard appeared; given up quietly if nobody speaks.
    case autoListen
}

public struct YapKeyboardCommand: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var action: YapKeyboardCommandAction
    public var payload: String?
    public var windowMinutes: Int?
    public var timestamp: Date
    /// Identifies one dictation so the keyboard only inserts results it asked for.
    public var requestId: UUID?
    public var trigger: YapDictationTrigger?
    /// When the finger touched the key, as `ProcessInfo.systemUptime`: the same clock in
    /// every process. Nothing said before it is ever recovered. `nil` from a keyboard that
    /// does not send it, and the dictation then begins where the microphone does.
    public var touchDownUptime: TimeInterval?
    /// The note the dictation is for. Yap writes it there itself, and hands no words back.
    /// `nil` for one that is to be typed.
    public var noteID: UUID?
    /// That note is a Scratchpad draft, and is begun as one when it is not there yet.
    public var isDraft: Bool?
    /// The dictation that Undo brings back.
    public var cancelledRequestId: UUID?

    public init(
        id: UUID = UUID(),
        action: YapKeyboardCommandAction,
        payload: String? = nil,
        windowMinutes: Int? = nil,
        timestamp: Date = Date(),
        requestId: UUID? = nil,
        trigger: YapDictationTrigger? = nil,
        touchDownUptime: TimeInterval? = nil,
        noteID: UUID? = nil,
        isDraft: Bool? = nil,
        cancelledRequestId: UUID? = nil
    ) {
        self.isDraft = isDraft
        self.cancelledRequestId = cancelledRequestId
        self.noteID = noteID
        self.id = id
        self.action = action
        self.payload = payload
        self.windowMinutes = windowMinutes
        self.timestamp = timestamp
        self.requestId = requestId
        self.trigger = trigger
        self.touchDownUptime = touchDownUptime
    }
}

public enum YapKeyboardSessionStatus: String, Codable, Sendable {
    case idle
    case connecting
    case listening
    case processing
    case completed
    case error
}

public struct YapKeyboardSessionState: Codable, Equatable, Sendable {
    public var status: YapKeyboardSessionStatus
    public var partialText: String
    public var finalText: String?
    public var finalTextId: UUID?
    public var audioLevel: Double
    public var errorMessage: String?
    public var engineLabel: String
    public var updatedAt: Date
    /// Echo of the keyboard request this state belongs to; `nil` for dictations started inside Yap.
    public var requestId: UUID?

    public init(
        status: YapKeyboardSessionStatus = .idle,
        partialText: String = "",
        finalText: String? = nil,
        finalTextId: UUID? = nil,
        audioLevel: Double = 0,
        errorMessage: String? = nil,
        engineLabel: String = YapSpeechEngine.parakeetLocal.shortName,
        updatedAt: Date = Date(),
        requestId: UUID? = nil
    ) {
        self.status = status
        self.partialText = partialText
        self.finalText = finalText
        self.finalTextId = finalTextId
        self.audioLevel = audioLevel
        self.errorMessage = errorMessage
        self.engineLabel = engineLabel
        self.updatedAt = updatedAt
        self.requestId = requestId
    }
}

// MARK: - Warm Voice Bridge

/// Written by the host app every `YapBridgeTiming.heartbeatInterval` seconds while its
/// audio engine is running, so the keyboard can tell a live bridge from a suspended app.
/// Times are raw epoch seconds to keep sub-second precision across processes.
public struct YapBridgeStatus: Codable, Equatable, Sendable {
    public var heartbeatAt: TimeInterval
    public var warmUntil: TimeInterval
    public var isCapturing: Bool

    public init(heartbeatAt: TimeInterval, warmUntil: TimeInterval, isCapturing: Bool = false) {
        self.heartbeatAt = heartbeatAt
        self.warmUntil = warmUntil
        self.isCapturing = isCapturing
    }

    public init(heartbeatAt: Date, warmUntil: Date, isCapturing: Bool = false) {
        self.init(
            heartbeatAt: heartbeatAt.timeIntervalSince1970,
            warmUntil: warmUntil.timeIntervalSince1970,
            isCapturing: isCapturing
        )
    }
}

public enum YapBridgeTiming {
    /// How often the host app stamps `bridgeHeartbeatAt`.
    public static let heartbeatInterval: TimeInterval = 2.0
    /// A heartbeat older than this means the host app is suspended or gone.
    public static let heartbeatFreshness: TimeInterval = 5.0
    /// How long the keyboard waits for the host app to acknowledge before offering a retry.
    public static let wakeAckTimeout: TimeInterval = 2.5
    /// Delay before auto-listening, so cycling past Yap with the Globe key never starts the mic.
    public static let autoListenDelay: TimeInterval = 0.22
    /// Presses shorter than this are taps (hands-free); longer ones are hold-to-dictate.
    public static let holdThreshold: TimeInterval = 0.2
    /// A start command older than this is ignored by the host app.
    public static let staleCommandAge: TimeInterval = 6.0
    /// How long the keyboard waits for text after asking the host app to finish, when Yap says
    /// nothing meanwhile. While Yap says that it is working on it: `YapFinishWatch`.
    public static let finishTimeout: TimeInterval = 12.0
    /// How often Yap says that it is still working on a dictation that was stopped.
    public static let progressInterval: TimeInterval = 2.0
}

// MARK: - Finishing a Dictation

/// How far Yap is with a dictation that was stopped.
public enum YapFinishStage: String, Codable, Sendable {
    /// The rest of the audio is on its way to a paired Mac, which then reads it.
    case mac
    /// This iPhone reads it, alone or beside the Mac.
    case local
    case formatting
}

/// Yap is at work on a dictation the keyboard waits for. Written every
/// `YapBridgeTiming.progressInterval` seconds and at every new stage. It holds nothing of what
/// was said, only for which request it is, how far it is and when that was.
public struct YapKeyboardProgress: Codable, Equatable, Sendable {
    public var requestId: UUID
    public var stage: YapFinishStage
    /// Seconds since 1970, to the fraction, as in `YapBridgeStatus`.
    public var stampedAt: TimeInterval
    /// About how long the recording is.
    public var audioSeconds: Double

    public init(requestId: UUID, stage: YapFinishStage, audioSeconds: Double, stampedAt: Date = Date()) {
        self.requestId = requestId
        self.stage = stage
        self.audioSeconds = audioSeconds
        self.stampedAt = stampedAt.timeIntervalSince1970
    }

    /// Yap was at work on `request` a moment ago. One from the future means a clock change.
    public func isFresh(for request: UUID, now: Date, maxAge: TimeInterval = YapFinishWatch.staleAfter) -> Bool {
        let age = now.timeIntervalSince1970 - stampedAt
        return requestId == request && age >= -1 && age < maxAge
    }
}

/// How long the keyboard waits for the text of a dictation it has asked Yap to finish.
public enum YapFinishWatch {
    /// Yap says something every two seconds. After this long without a word it is gone.
    public static let staleAfter: TimeInterval = 8
    /// Nobody is kept waiting for longer, whatever Yap says.
    public static let ceiling: TimeInterval = 28
    /// When the keyboard first looks. No word of Yap's can be `staleAfter` old before.
    public static let firstLook: TimeInterval = min(staleAfter, YapBridgeTiming.finishTimeout)

    /// How long a dictation of `audioSeconds` may take while Yap says that it is at work.
    public static func limit(audioSeconds: Double) -> TimeInterval {
        min(ceiling, 16 + 0.1 * max(0, audioSeconds))
    }

    public enum Verdict: Equatable, Sendable {
        /// Look again after this many seconds.
        case wait(TimeInterval)
        /// Yap has gone quiet.
        case gone
        /// Yap is still at it, and it has been long enough.
        case tooLong
    }

    public static func verdict(
        request: UUID, askedAt: Date, progress: YapKeyboardProgress?, now: Date = Date()
    ) -> Verdict {
        let waited = now.timeIntervalSince(askedAt)
        let quiet = YapBridgeTiming.finishTimeout - waited
        // One from the future means a clock change: it says nothing.
        guard let progress, progress.requestId == request,
              case let age = now.timeIntervalSince1970 - progress.stampedAt, age >= -1 else {
            // Not a word so far. One may come right after this look, and go stale before the end.
            return quiet > 0 ? .wait(min(quiet, staleAfter)) : .gone
        }
        // It did say something, and has stopped: the twelve seconds are for one that never did.
        let untilStale = staleAfter - age
        guard untilStale > 0 else { return .gone }
        let left = limit(audioSeconds: progress.audioSeconds) - waited
        guard left > 0 else { return .tooLong }
        return .wait(min(untilStale, quiet > 0 ? quiet : min(left, YapBridgeTiming.progressInterval)))
    }
}

/// A dictation whose text came after the keyboard had stopped waiting for it.
public enum YapLateDelivery {
    /// It is still offered this long after the keyboard gave up, and this long after it was done.
    public static let window: TimeInterval = 120

    /// The keyboard still looks out for it.
    public static func isAwaited(_ request: YapKeyboardPendingRequest, now: Date = Date()) -> Bool {
        guard let gaveUpAt = request.gaveUpAt else { return false }
        let age = now.timeIntervalSince1970 - gaveUpAt
        return age >= -1 && age <= window
    }

    /// Whether text that was done at `completedAt` is still worth offering.
    public static func isOffered(
        _ request: YapKeyboardPendingRequest, completedAt: Date, now: Date = Date()
    ) -> Bool {
        guard let gaveUpAt = request.gaveUpAt else { return false }
        // `completedAt` is kept to the second.
        let age = now.timeIntervalSince(completedAt)
        return completedAt.timeIntervalSince1970 - gaveUpAt <= window && age >= -1 && age <= window
    }

    /// Whether it may still go in by itself. The user was told that it did not work and may have
    /// written it by hand: so only where nothing at all has changed, down to the text before the
    /// cursor, and never with Privacy Lock on. Otherwise it waits behind Insert.
    public static func insertsByItself(
        _ request: YapKeyboardPendingRequest, current: YapDocumentAnchor?, completedAt: Date,
        isPrivacyLocked: Bool, now: Date = Date()
    ) -> Bool {
        guard !isPrivacyLocked, let anchor = request.anchor, let current, anchor.isSameDocument(as: current),
              anchor.hasIdenticalContext(as: current) else { return false }
        return YapPendingDeliveryLogic.decide(
            anchor: anchor, current: current, completedAt: completedAt, now: now) == .insert
    }
}

public enum YapBridgeStartDecision: Equatable, Sendable {
    /// Full Access is off, so the keyboard cannot reach the shared container at all.
    case needsFullAccess
    /// The host app is running with a live audio engine: start without leaving the current app.
    case startWarm
    /// The host app is suspended: it has to come forward once to take the microphone.
    case wakeHost
}

/// Pure decision logic for the keyboard ↔ host app voice bridge.
public enum YapBridgeLogic {
    public static func isWarm(
        _ status: YapBridgeStatus?,
        now: Date = Date(),
        maxAge: TimeInterval = YapBridgeTiming.heartbeatFreshness
    ) -> Bool {
        guard let status else { return false }
        let t = now.timeIntervalSince1970
        let age = t - status.heartbeatAt
        // A heartbeat from the future means a clock change; do not trust it.
        guard age >= -1, age < maxAge else { return false }
        return t < status.warmUntil
    }

    public static func decideStart(
        hasFullAccess: Bool,
        status: YapBridgeStatus?,
        now: Date = Date()
    ) -> YapBridgeStartDecision {
        guard hasFullAccess else { return .needsFullAccess }
        return isWarm(status, now: now) ? .startWarm : .wakeHost
    }

    /// True once a start request has gone unanswered long enough that the keyboard
    /// must stop showing a connecting state and offer a retry instead.
    public static func hasTimedOut(
        requestedAt: Date,
        now: Date = Date(),
        acknowledged: Bool,
        timeout: TimeInterval = YapBridgeTiming.wakeAckTimeout
    ) -> Bool {
        guard !acknowledged else { return false }
        return now.timeIntervalSince(requestedAt) >= timeout
    }

    /// Whether Yap Keyboard starts listening by itself as it appears.
    ///
    /// - Parameters:
    ///   - isQwerty: the letter keys are showing. Someone who switched to typing gets to type.
    ///   - hostIsCapturing: Yap is already taking a dictation (in the app, from the Action
    ///     Button). A second one would cut it off.
    public static func shouldAutoListen(
        hasFullAccess: Bool,
        autoListenEnabled: Bool,
        isWarm: Bool,
        isBusy: Bool,
        isQwerty: Bool = false,
        hostIsCapturing: Bool = false
    ) -> Bool {
        hasFullAccess && autoListenEnabled && isWarm && !isBusy && !isQwerty && !hostIsCapturing
    }

    public static func isStale(
        _ command: YapKeyboardCommand,
        now: Date = Date(),
        maxAge: TimeInterval = YapBridgeTiming.staleCommandAge
    ) -> Bool {
        now.timeIntervalSince(command.timestamp) > maxAge
    }
}

/// The dictation the keyboard is currently waiting on. Persisted so a keyboard process
/// recreated after the hop to Yap can pick the session back up.
public struct YapKeyboardPendingRequest: Codable, Equatable, Sendable {
    public var id: UUID
    public var startedAt: TimeInterval
    public var trigger: YapDictationTrigger
    /// The field the dictation was asked for in, so its text is never inserted into another
    /// one. `nil` for a request saved by a build that did not record it.
    public var anchor: YapDocumentAnchor?
    /// Set when the dictation was started by opening Yap from a cold keyboard: the trip
    /// there and back, which decides how its text is placed on return.
    public var wake: YapWakeReturn?
    /// The words are to come from Silent Lip-Reading in Yap, not from the microphone. `nil`
    /// for a dictation.
    public var isLipReading: Bool?
    /// The note it is spoken into, from the keyboard's note card. None of it is typed. `nil` for
    /// a dictation into the field.
    public var noteID: UUID?
    /// That note is a Scratchpad draft: once it is done the bar offers to paste it.
    public var isDraft: Bool?
    /// The draft is there already, or goes on in Yap (`YapKeyboardWakeLink.continueURL`): the keyboard
    /// comes back to it, and may have nothing to wait for.
    public var isContinued: Bool?
    /// Why there is no `anchor`, for the log.
    public var anchorLoss: AnchorLoss?
    /// When the keyboard stopped waiting for its text, in seconds since 1970. It is kept so that
    /// text that comes after all is still offered (`YapLateDelivery`). `nil` while it is awaited.
    public var gaveUpAt: TimeInterval?

    public enum AnchorLoss: String, Codable, Sendable {
        /// The cursor has been in another field since: another app, or another box in this one.
        case fieldChanged = "field_changed"
        /// Some of the words are in the field already.
        case inkLeft = "ink_left"
        /// It was started in Yap, and Yap was left for the app the keyboard is in.
        case startedInYap = "started_in_yap"
    }

    /// The field it was asked for in no longer stands for where the text goes.
    public mutating func dropAnchor(_ why: AnchorLoss) {
        anchor = nil
        anchorLoss = anchorLoss ?? why
    }

    public init(
        id: UUID = UUID(),
        startedAt: Date = Date(),
        trigger: YapDictationTrigger = .tap,
        anchor: YapDocumentAnchor? = nil,
        wake: YapWakeReturn? = nil,
        isLipReading: Bool? = nil,
        noteID: UUID? = nil,
        isDraft: Bool? = nil,
        isContinued: Bool? = nil
    ) {
        self.isDraft = isDraft
        self.isContinued = isContinued
        self.noteID = noteID
        self.isLipReading = isLipReading
        self.id = id
        self.startedAt = startedAt.timeIntervalSince1970
        self.trigger = trigger
        self.anchor = anchor
        self.wake = wake
    }
}
