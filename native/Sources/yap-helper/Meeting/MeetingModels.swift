import Accelerate
import Darwin
import AVFoundation
import Foundation

// MARK: - Meeting Enums & Configuration

enum MeetingCaptureMode: String, Codable, CaseIterable, Sendable {
    /// Captures both local microphone ("You") and system/meeting audio (remote speakers) as
    /// separate time-anchored streams.
    case dualChannel = "dual-channel"
    /// Captures a single microphone for in-person room meetings (all speakers diarized together).
    case singleMic = "single-mic"

    var label: String {
        switch self {
        case .dualChannel: return "Online Call (Mic + System Audio)"
        case .singleMic: return "Room Meeting (Microphone Only)"
        }
    }
}

enum MeetingLanguageMode: String, Codable, CaseIterable, Sendable {
    case auto = "auto"
    case english = "en"
    case multilingual = "multilingual"

    var label: String {
        switch self {
        case .auto: return "Auto (English + Multilingual)"
        case .english: return "English (Fast Core ML)"
        case .multilingual: return "Multilingual / Code-Switched (Hindi + English + 99 langs)"
        }
    }
}

enum MeetingDiarizerID: String, Codable, CaseIterable, Sendable {
    case pyannoteVBx = "pyannote-vbx"
    case nemotron3Offline = "nemotron3-offline"
    case nemotron3Rolling = "nemotron3-rolling"
    case sortformerOffline = "sortformer-offline"
    case lseend = "lseend"

    var displayName: String {
        switch self {
        case .pyannoteVBx: return "PyAnnote Community-1 + VBx (Unlimited Speakers)"
        case .nemotron3Offline: return "NVIDIA Nemotron 3 Diarizer (Up to 8 Speakers)"
        case .nemotron3Rolling: return "Nemotron 3 Rolling + Global Clustering"
        case .sortformerOffline: return "NVIDIA Sortformer v2.1 (Up to 4 Speakers)"
        case .lseend: return "LS-EEND Streaming Diarizer"
        }
    }
}

enum MeetingChannel: String, Codable, Sendable {
    case mic
    case system
    case mixed
}

enum MeetingSessionStatus: String, Codable, Sendable {
    case recording
    case finalizing
    case completed
    case interrupted
    case failed
}

// MARK: - Words, Segments, Speakers & Metrics

struct MeetingWord: Codable, Equatable, Sendable {
    var text: String
    var start: Double
    var end: Double
    var confidence: Float
    var speakerId: String
    var channel: MeetingChannel
    var isOverlap: Bool
    var language: String?
    /// Who else was talking over this word, when known. Only set on overlapped words; absent in
    /// older transcripts. Read it through `attribution`.
    var overlapWith: [String]?
    /// True when the recognizer itself said when this word began and ended. False when a whole piece
    /// of text was spread over the time it took, so the word can be anywhere in that piece
    /// (`MeetingASRRunner.longestPieceSeconds`). Absent when it is not known, as in older transcripts.
    /// Only true is good enough to tell what was said during a stretch that must not get out.
    var isTimed: Bool?

    init(
        text: String,
        start: Double,
        end: Double,
        confidence: Float = 1.0,
        speakerId: String = "SPEAKER_00",
        channel: MeetingChannel = .mixed,
        isOverlap: Bool = false,
        language: String? = nil,
        overlapWith: [String]? = nil,
        isTimed: Bool? = nil
    ) {
        self.text = text
        self.start = start
        self.end = max(start, end)
        self.confidence = confidence
        self.speakerId = speakerId
        self.channel = channel
        self.isOverlap = isOverlap
        self.language = language
        self.overlapWith = overlapWith
        self.isTimed = isTimed
    }
}

struct MeetingSegment: Codable, Equatable, Identifiable, Sendable {
    /// Original mixed cluster before a per-turn correction.
    var excludedFromSpeakerID: String? = nil
    var id: String
    var speakerId: String
    var speakerLabel: String
    var start: Double
    var end: Double
    var text: String
    var words: [MeetingWord]
    var channel: MeetingChannel
    var isOverlap: Bool
    var isProvisional: Bool
    /// SenseVoice emotion for this turn (`happy`, `angry`, `sad`, `surprised`, `neutral`), or nil
    /// when the turn was never analyzed. Absent in transcripts written before emotion tagging.
    var emotion: String?
    /// Model confidence for `emotion`, 0…1.
    var emotionScore: Float?
    /// True when this turn is a zero-text, zero-audio redacted placeholder for a nearby self-muted
    /// peer (`"<Name> spoke · muted themselves"`). Optional for backward compatibility with older JSON.
    var isPeerMutedRedaction: Bool? = nil

    init(
        id: String = UUID().uuidString,
        speakerId: String,
        speakerLabel: String? = nil,
        start: Double,
        end: Double,
        text: String,
        words: [MeetingWord] = [],
        channel: MeetingChannel = .mixed,
        isOverlap: Bool = false,
        isProvisional: Bool = false,
        emotion: String? = nil,
        emotionScore: Float? = nil,
        isPeerMutedRedaction: Bool? = nil
    ) {
        self.id = id
        self.speakerId = speakerId
        self.speakerLabel = speakerLabel ?? speakerId
        self.start = start
        self.end = max(start, end)
        self.text = text
        self.words = words
        self.channel = channel
        self.isOverlap = isOverlap
        self.isProvisional = isProvisional
        self.emotion = emotion
        self.emotionScore = emotionScore
        self.isPeerMutedRedaction = isPeerMutedRedaction
    }

    /// True when this turn is a redacted placeholder for a nearby peer who muted themselves.
    var isPeerMuted: Bool { isPeerMutedRedaction == true }

    /// Creates a zero-text, zero-audio redacted placeholder segment for a nearby self-muted peer.
    static func peerMutedPlaceholder(
        id: String = UUID().uuidString,
        peerName: String,
        start: Double,
        end: Double,
        channel: MeetingChannel = .mic
    ) -> MeetingSegment {
        let cleanName = peerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanName.isEmpty ? "Nearby peer" : cleanName
        return MeetingSegment(
            id: id,
            speakerId: "MUTED-\(label.lowercased())",
            speakerLabel: label,
            start: start,
            end: max(start, end),
            text: "",
            words: [],
            channel: channel,
            isProvisional: false,
            emotion: nil,
            emotionScore: nil,
            isPeerMutedRedaction: true
        )
    }

    /// The parsed emotion tag, ignoring values this build does not know.
    var moodEmotion: MeetingEmotion? {
        guard !isPeerMuted else { return nil }
        return emotion.flatMap(MeetingEmotion.init(rawValue:))
    }
}

struct MeetingSpeaker: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var displayName: String
    var isYou: Bool
    var totalSpeakingSeconds: Double
    var turnCount: Int
    var wordCount: Int
    /// Optional speaker embedding fingerprint (never stores raw audio).
    var embedding: [Float]?
    /// Collaborative rooms: the Yap Mac whose microphone owns this speaker (nil for solo meetings).
    var deviceId: String?
    /// Collaborative rooms: the room participant this speaker was resolved to, if any.
    var participantId: String?
    /// How sure the diarizer was that this voice was the one talking, averaged over its words
    /// (0…1). nil when it was not measured, and in transcripts written before it was.
    var diarizerConfidence: Float? = nil

    init(
        id: String,
        displayName: String,
        isYou: Bool = false,
        totalSpeakingSeconds: Double = 0,
        turnCount: Int = 0,
        wordCount: Int = 0,
        embedding: [Float]? = nil,
        deviceId: String? = nil,
        participantId: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.isYou = isYou
        self.totalSpeakingSeconds = totalSpeakingSeconds
        self.turnCount = turnCount
        self.wordCount = wordCount
        self.embedding = embedding
        self.deviceId = deviceId
        self.participantId = participantId
    }

    /// `isYou` is stored from the recording Mac's point of view; a merged room transcript opened
    /// on another Mac re-derives it from that Mac's own device id. Solo meetings keep the stored value.
    func resolvingIsYou(localDeviceId: String?) -> MeetingSpeaker {
        guard let deviceId, let localDeviceId else { return self }
        var copy = self
        copy.isYou = deviceId.caseInsensitiveCompare(localDeviceId) == .orderedSame
        return copy
    }

    /// True when `raw` is a system-generated placeholder (e.g. `"Speaker 1"`, `"Person 2"`,
    /// `"Guest 1"`, `"Remote"`) rather than an identified person's name.
    static func isUnnamedLabel(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        if lower == "remote" || lower == "unknown" || lower == "speaker" || lower == "person" || lower == "guest" {
            return true
        }
        return lower.range(
            of: #"^(speaker|person|guest|participant|remote|unknown)[\s_-]*\d+$"#,
            options: .regularExpression
        ) != nil
            || trimmed.range(of: #"^(SYS|MIC|GUEST|SPEAKER)_[0-9A-Za-z-]+$"#, options: .regularExpression) != nil
    }
}

struct MeetingQualityMetadata: Codable, Equatable, Sendable {
    var durationSeconds: Double = 0
    var processingSeconds: Double = 0
    var asrSeconds: Double = 0
    var diarizationSeconds: Double = 0
    var attributionSeconds: Double = 0
    var rtfx: Double = 0
    var peakMemoryMB: Double = 0
    var wordCount: Int = 0
    var speakerCount: Int = 0
    var overlapWordRatio: Double = 0
    var bleedSuppressedRatio: Double = 0
    var excludedDictationSeconds: Double = 0
    var detectedLanguages: [String] = []
    var asrEngine: String = ""
    var diarizerEngine: String = ""
    var captureMode: MeetingCaptureMode = .dualChannel
}

struct MeetingSoundEvent: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var category: String
    var start: Double
    var end: Double
    var confidence: Double
    var channel: MeetingChannel

    init(
        id: String = UUID().uuidString,
        label: String,
        category: String = "other",
        start: Double,
        end: Double,
        confidence: Double,
        channel: MeetingChannel = .mixed
    ) {
        self.id = id
        self.label = label
        self.category = category
        self.start = start
        self.end = end
        self.confidence = confidence
        self.channel = channel
    }

    var symbolName: String {
        switch category {
        case "reaction":
            if label == "Applause" { return "hands.clap.fill" }
            if label == "Laughter" { return "face.smiling" }
            return "waveform.path.ecg"
        case "alert":
            if label == "Phone ring" { return "phone.and.waveform.fill" }
            return "bell.badge.fill"
        case "workspace":
            if label == "Keyboard typing" { return "keyboard" }
            if label == "Door knock" || label == "Door" { return "door.left.hand.closed" }
            return "figure.walk"
        case "music":
            return "music.note"
        case "animal":
            return "pawprint.fill"
        case "environment":
            if label.contains("Rain") { return "cloud.rain.fill" }
            if label.contains("Traffic") { return "car.fill" }
            if label.contains("Water") { return "drop.fill" }
            return "wind"
        default:
            return "sparkles"
        }
    }
}

struct MeetingSessionRecord: Codable, Equatable, Identifiable, Sendable {
    /// v4: saved moments (`momentCount`, moment notes and quotes) are part of the search corpus.
    static let currentSearchSchemaVersion = 4

    var id: String
    var title: String
    var createdAt: String
    var endedAt: String?
    var status: MeetingSessionStatus
    var captureMode: MeetingCaptureMode
    var languageMode: MeetingLanguageMode
    var durationSeconds: Double
    var speakerCount: Int
    var wordCount: Int
    var asrEngine: String
    var diarizerEngine: String
    var previewText: String
    var directoryPath: String
    var speakerNames: [String]
    var soundLabels: [String]
    var searchIndexText: String
    var searchSchemaVersion: Int
    var isPinned: Bool
    var isAmbient: Bool
    var isCollaborative: Bool
    var collabParticipantCount: Int
    /// Saved moments / bookmarked turns in `moments.json`. Any moment protects the session's
    /// audio from LRU eviction.
    var momentCount: Int
    /// True when this Ambient moment is encrypted at rest with the Mac's Secure Enclave (`vault.json`).
    var isEncrypted: Bool = false

    var createdDate: Date? {
        PageLoading.parseISO8601Date(createdAt)
    }

    init(
        id: String,
        title: String,
        createdAt: String,
        endedAt: String? = nil,
        status: MeetingSessionStatus,
        captureMode: MeetingCaptureMode,
        languageMode: MeetingLanguageMode,
        durationSeconds: Double,
        speakerCount: Int,
        wordCount: Int,
        asrEngine: String,
        diarizerEngine: String,
        previewText: String,
        directoryPath: String,
        speakerNames: [String] = [],
        soundLabels: [String] = [],
        searchIndexText: String = "",
        searchSchemaVersion: Int = MeetingSessionRecord.currentSearchSchemaVersion,
        isPinned: Bool = false,
        isAmbient: Bool = false,
        isCollaborative: Bool = false,
        collabParticipantCount: Int = 0,
        momentCount: Int = 0,
        isEncrypted: Bool = false
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.endedAt = endedAt
        self.status = status
        self.captureMode = captureMode
        self.languageMode = languageMode
        self.durationSeconds = durationSeconds
        self.momentCount = momentCount
        self.speakerCount = speakerCount
        self.wordCount = wordCount
        self.asrEngine = asrEngine
        self.diarizerEngine = diarizerEngine
        self.previewText = previewText
        self.directoryPath = directoryPath
        self.speakerNames = speakerNames
        self.soundLabels = soundLabels
        self.searchIndexText = searchIndexText
        self.searchSchemaVersion = searchSchemaVersion
        self.isPinned = isPinned
        self.isAmbient = isAmbient
        self.isCollaborative = isCollaborative
        self.collabParticipantCount = collabParticipantCount
        self.isEncrypted = isEncrypted
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, endedAt, status, captureMode, languageMode
        case durationSeconds, speakerCount, wordCount, asrEngine, diarizerEngine
        case previewText, directoryPath, speakerNames, soundLabels, searchIndexText, searchSchemaVersion
        case isPinned, isAmbient, isCollaborative, collabParticipantCount, momentCount, isEncrypted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt)
        status = try c.decode(MeetingSessionStatus.self, forKey: .status)
        captureMode = try c.decode(MeetingCaptureMode.self, forKey: .captureMode)
        languageMode = try c.decode(MeetingLanguageMode.self, forKey: .languageMode)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        speakerCount = try c.decode(Int.self, forKey: .speakerCount)
        wordCount = try c.decode(Int.self, forKey: .wordCount)
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine) ?? ""
        diarizerEngine = try c.decodeIfPresent(String.self, forKey: .diarizerEngine) ?? ""
        previewText = try c.decodeIfPresent(String.self, forKey: .previewText) ?? ""
        directoryPath = try c.decodeIfPresent(String.self, forKey: .directoryPath) ?? ""
        speakerNames = try c.decodeIfPresent([String].self, forKey: .speakerNames) ?? []
        soundLabels = try c.decodeIfPresent([String].self, forKey: .soundLabels) ?? []
        searchIndexText = try c.decodeIfPresent(String.self, forKey: .searchIndexText) ?? ""
        searchSchemaVersion = try c.decodeIfPresent(Int.self, forKey: .searchSchemaVersion) ?? 1
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isAmbient = try c.decodeIfPresent(Bool.self, forKey: .isAmbient) ?? false
        isCollaborative = try c.decodeIfPresent(Bool.self, forKey: .isCollaborative) ?? false
        collabParticipantCount = try c.decodeIfPresent(Int.self, forKey: .collabParticipantCount) ?? 0
        momentCount = try c.decodeIfPresent(Int.self, forKey: .momentCount) ?? 0
        isEncrypted = try c.decodeIfPresent(Bool.self, forKey: .isEncrypted) ?? false
    }

    /// Saved (pinned) or holding at least one saved moment: audio is protected from eviction.
    var isAudioProtected: Bool { isPinned || momentCount > 0 }
}

struct MeetingPauseEvent: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var pausedBy: String
    var pausedByDeviceId: String?
    var pausedAtSessionSeconds: Double
    var pausedAt: String
    var resumedBy: String?
    var resumedByDeviceId: String?
    var resumedAtSessionSeconds: Double?
    var resumedAt: String?

    init(
        id: String = UUID().uuidString.lowercased(),
        pausedBy: String,
        pausedByDeviceId: String? = nil,
        pausedAtSessionSeconds: Double,
        pausedAt: String,
        resumedBy: String? = nil,
        resumedByDeviceId: String? = nil,
        resumedAtSessionSeconds: Double? = nil,
        resumedAt: String? = nil
    ) {
        self.id = id
        self.pausedBy = pausedBy
        self.pausedByDeviceId = pausedByDeviceId
        self.pausedAtSessionSeconds = max(0, pausedAtSessionSeconds)
        self.pausedAt = pausedAt
        self.resumedBy = resumedBy
        self.resumedByDeviceId = resumedByDeviceId
        self.resumedAtSessionSeconds = resumedAtSessionSeconds.map { max(max(0, pausedAtSessionSeconds), $0) }
        self.resumedAt = resumedAt
    }

    var durationSeconds: Double? {
        guard let end = resumedAtSessionSeconds else { return nil }
        return max(0, end - pausedAtSessionSeconds)
    }

    /// Merges append-only manifest pause events by `id` (collapsing an open pause + its resumed
    /// update into one chronological audit record).
    static func merge(_ events: [MeetingPauseEvent]) -> [MeetingPauseEvent] {
        var byId: [String: MeetingPauseEvent] = [:]
        for ev in events {
            if var existing = byId[ev.id] {
                if !ev.pausedBy.isEmpty { existing.pausedBy = ev.pausedBy }
                if ev.pausedByDeviceId != nil { existing.pausedByDeviceId = ev.pausedByDeviceId }
                if let rb = ev.resumedBy, !rb.isEmpty { existing.resumedBy = rb }
                if ev.resumedByDeviceId != nil { existing.resumedByDeviceId = ev.resumedByDeviceId }
                if let rs = ev.resumedAtSessionSeconds {
                    existing.resumedAtSessionSeconds = max(existing.pausedAtSessionSeconds, rs)
                }
                if let ra = ev.resumedAt { existing.resumedAt = ra }
                byId[ev.id] = existing
            } else {
                byId[ev.id] = ev
            }
        }
        return byId.values.sorted {
            if $0.pausedAtSessionSeconds != $1.pausedAtSessionSeconds {
                return $0.pausedAtSessionSeconds < $1.pausedAtSessionSeconds
            }
            return $0.pausedAt < $1.pausedAt
        }
    }
}

struct MeetingTranscriptDocument: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var createdAt: String
    var endedAt: String?
    var status: MeetingSessionStatus
    var captureMode: MeetingCaptureMode
    var languageMode: MeetingLanguageMode
    var speakers: [MeetingSpeaker]
    var segments: [MeetingSegment]
    var soundEvents: [MeetingSoundEvent]
    var pauseEvents: [MeetingPauseEvent]
    var metrics: MeetingQualityMetadata
    var speakerRenames: [String: String]
    /// Present only for collaborative multi-Mac room meetings.
    var collab: MeetingCollabInfo?
    /// Protected from LRU audio eviction by `MeetingRetentionManager`.
    var isPinned: Bool
    /// True when captured automatically by Always-On Ambient mode.
    var isAmbient: Bool
    /// Ambient clock layout: nil = legacy (absolute daemon clock), 2 = zero-anchored episode clock.
    var ambientClockVersion: Int?
    /// Legacy ambient repair: transcript time `t` plays at `t - audioStartOffsetSeconds` in
    /// `audio.m4a` (old ambient archives only kept the last slice's audio). nil = aligned.
    var audioStartOffsetSeconds: Double?
    /// Where `title` came from (`default | early | final | user`); nil on legacy transcripts.
    var titleSource: MeetingTitleSource?
    /// Unsure voiceprint guesses, by speaker id: the speaker shows the assumed name with a `?`
    /// until the user confirms, switches, or marks them unknown. nil when there are none.
    var speakerSuggestions: [String: SpeakerMatchSuggestion]? {
        didSet { if speakerSuggestions?.isEmpty == true { speakerSuggestions = nil } }
    }
    /// Explicit user decisions about auto-identification, by speaker id (`unknown` = never
    /// guess this speaker again). nil when there are none.
    var speakerMatchDecisions: [String: SpeakerMatchDecision]? {
        didSet { if speakerMatchDecisions?.isEmpty == true { speakerMatchDecisions = nil } }
    }
    /// Mood-scan schema version completed on this session (`nil` = never scanned or legacy).
    /// Prevents sessions with deleted audio or low-confidence/unclassifiable turns from staying
    /// stuck forever in Vibes' "N meetings haven't been read yet — Scan now" banner.
    var moodScanVersion: Int?
    /// When nobody was at the Mac, and which turns were far away (`AmbientSelfPolicy`). nil on
    /// meetings and on Ambient episodes recorded before it was kept.
    var ambientPresence: AmbientPresenceLog?
    /// Moments when Yap moved to a better microphone on its own. nil when it never did.
    var micSwitches: [MicSwitchMark]?
    /// How an Ambient episode was heard: phase timings, noise cleanup and speaker quarantine, slice
    /// by slice. Hashes and numbers, never words. nil on meetings and on older episodes.
    var ambientDiagnostics: AmbientEpisodeDiagnostics?
    /// What a coding agent did to a speaker and the user has not confirmed yet, by speaker id. None
    /// of these speakers may teach a Voice ID (`mixedVoiceIDs`). nil when there are none.
    var agentSpeakerEdits: [String: AgentSpeakerEdit]? {
        didSet { if agentSpeakerEdits?.isEmpty == true { agentSpeakerEdits = nil } }
    }
    /// Speakers the user named from the command line without `--enroll-voice`: the name stands, and
    /// no Voice ID learns from it (`mixedVoiceIDs`) until they are named in Yap. nil when there are none.
    var voiceOptOutSpeakers: [String]? {
        didSet { if voiceOptOutSpeakers?.isEmpty == true { voiceOptOutSpeakers = nil } }
    }
    /// Stretches of the kept audio that were never for the recording (dictation, Yap's own voice,
    /// people who muted themselves), as `[start, end]` on the transcript's clock. Empty when there
    /// were none. nil when they were not kept here: see `RecordingExclusions`.
    var excludedAudioSpans: [[Double]]?
    /// Who shared it from their Yap, by name. nil for one recorded here.
    var sharedBy: String?

    static let currentAmbientClockVersion = 2
    static let currentMoodScanVersion = 1

    init(
        id: String,
        title: String,
        createdAt: String,
        endedAt: String? = nil,
        status: MeetingSessionStatus = .completed,
        captureMode: MeetingCaptureMode = .dualChannel,
        languageMode: MeetingLanguageMode = .auto,
        speakers: [MeetingSpeaker] = [],
        segments: [MeetingSegment] = [],
        soundEvents: [MeetingSoundEvent] = [],
        pauseEvents: [MeetingPauseEvent] = [],
        metrics: MeetingQualityMetadata = MeetingQualityMetadata(),
        speakerRenames: [String: String] = [:],
        collab: MeetingCollabInfo? = nil,
        isPinned: Bool = false,
        isAmbient: Bool = false
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.endedAt = endedAt
        self.status = status
        self.captureMode = captureMode
        self.languageMode = languageMode
        self.speakers = speakers
        self.segments = segments
        self.soundEvents = soundEvents
        self.pauseEvents = pauseEvents
        self.metrics = metrics
        self.speakerRenames = speakerRenames
        self.collab = collab
        self.isPinned = isPinned
        self.isAmbient = isAmbient
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, endedAt, status, captureMode, languageMode
        case speakers, segments, soundEvents, pauseEvents, metrics, speakerRenames, collab
        case isPinned, isAmbient, ambientClockVersion, audioStartOffsetSeconds, titleSource
        case speakerSuggestions, speakerMatchDecisions, moodScanVersion, ambientPresence, micSwitches
        case ambientDiagnostics, agentSpeakerEdits, voiceOptOutSpeakers, excludedAudioSpans, sharedBy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt)
        status = try c.decode(MeetingSessionStatus.self, forKey: .status)
        captureMode = try c.decode(MeetingCaptureMode.self, forKey: .captureMode)
        languageMode = try c.decode(MeetingLanguageMode.self, forKey: .languageMode)
        speakers = try c.decodeIfPresent([MeetingSpeaker].self, forKey: .speakers) ?? []
        segments = try c.decodeIfPresent([MeetingSegment].self, forKey: .segments) ?? []
        soundEvents = try c.decodeIfPresent([MeetingSoundEvent].self, forKey: .soundEvents) ?? []
        pauseEvents = try c.decodeIfPresent([MeetingPauseEvent].self, forKey: .pauseEvents) ?? []
        metrics = try c.decodeIfPresent(MeetingQualityMetadata.self, forKey: .metrics) ?? MeetingQualityMetadata()
        speakerRenames = try c.decodeIfPresent([String: String].self, forKey: .speakerRenames) ?? [:]
        // A damaged collab block must never make the whole transcript unreadable.
        collab = try? c.decodeIfPresent(MeetingCollabInfo.self, forKey: .collab)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isAmbient = try c.decodeIfPresent(Bool.self, forKey: .isAmbient) ?? false
        ambientClockVersion = try c.decodeIfPresent(Int.self, forKey: .ambientClockVersion)
        audioStartOffsetSeconds = try c.decodeIfPresent(Double.self, forKey: .audioStartOffsetSeconds)
        titleSource = try? c.decodeIfPresent(MeetingTitleSource.self, forKey: .titleSource)
        // Damaged or future-format guesses are dropped, never fatal.
        let suggestions = (try? c.decodeIfPresent([String: SpeakerMatchSuggestion].self, forKey: .speakerSuggestions)) ?? nil
        speakerSuggestions = suggestions?.isEmpty == false ? suggestions : nil
        let decisions = (try? c.decodeIfPresent([String: SpeakerMatchDecision].self, forKey: .speakerMatchDecisions)) ?? nil
        speakerMatchDecisions = decisions?.isEmpty == false ? decisions : nil
        moodScanVersion = try? c.decodeIfPresent(Int.self, forKey: .moodScanVersion)
        ambientPresence = (try? c.decodeIfPresent(AmbientPresenceLog.self, forKey: .ambientPresence)) ?? nil
        micSwitches = (try? c.decodeIfPresent([MicSwitchMark].self, forKey: .micSwitches)) ?? nil
        ambientDiagnostics = (try? c.decodeIfPresent(AmbientEpisodeDiagnostics.self, forKey: .ambientDiagnostics)) ?? nil
        let edits = (try? c.decodeIfPresent([String: AgentSpeakerEdit].self, forKey: .agentSpeakerEdits)) ?? nil
        agentSpeakerEdits = edits?.isEmpty == false ? edits : nil
        let optOuts = (try? c.decodeIfPresent([String].self, forKey: .voiceOptOutSpeakers)) ?? nil
        voiceOptOutSpeakers = optOuts?.isEmpty == false ? optOuts : nil
        excludedAudioSpans = (try? c.decodeIfPresent([[Double]].self, forKey: .excludedAudioSpans)) ?? nil
        sharedBy = (try? c.decodeIfPresent(String.self, forKey: .sharedBy)) ?? nil
    }

    /// The unsure guess currently shown for `speakerId`: present only while the speaker still
    /// carries the assumed name (a later rename or confirmation retires it).
    func activeSuggestion(for speakerId: String) -> SpeakerMatchSuggestion? {
        guard let suggestion = speakerSuggestions?[speakerId],
              let renamed = speakerRenames[speakerId],
              renamed.caseInsensitiveCompare(suggestion.assumedName) == .orderedSame
        else { return nil }
        return suggestion
    }

    /// True when the user said "don't guess this speaker".
    func isMarkedUnknown(_ speakerId: String) -> Bool {
        speakerMatchDecisions?[speakerId] == .unknown
    }

    /// The placeholder (`Speaker 3`) a speaker falls back to with no name: the label recorded
    /// when it was guessed, else its own placeholder name, else the first free `Speaker N`.
    func placeholderLabel(for speakerId: String) -> String {
        if let original = speakerSuggestions?[speakerId]?.originalLabel, MeetingSpeaker.isUnnamedLabel(original) {
            return original
        }
        if let own = speakers.first(where: { $0.id == speakerId })?.displayName, MeetingSpeaker.isUnnamedLabel(own),
           !own.trimmingCharacters(in: .whitespaces).isEmpty
        {
            return own
        }
        let taken = Set(speakers.filter { $0.id != speakerId }.map { resolvedLabel(for: $0.id).lowercased() })
        let others = speakers.filter { !$0.isYou }
        var n = (others.firstIndex(where: { $0.id == speakerId }) ?? others.count) + 1
        while taken.contains("speaker \(n)") { n += 1 }
        return "Speaker \(n)"
    }

    /// Speakers with `isYou` re-derived for the Mac that is viewing this transcript.
    func speakersResolved(localDeviceId: String?) -> [MeetingSpeaker] {
        speakers.map { $0.resolvingIsYou(localDeviceId: localDeviceId) }
    }

    func resolvedLabel(for speakerId: String) -> String {
        if let renamed = speakerRenames[speakerId], !renamed.isEmpty {
            return renamed
        }
        if let speaker = speakers.first(where: { $0.id == speakerId }) {
            return speaker.displayName
        }
        return speakerId
    }

    /// Clean, human-readable Markdown export with metadata header, speaker summary, and timestamped turns.
    /// True when at most one person speaks in this recording, so nothing can overlap.
    var hasAtMostOneSpeaker: Bool {
        if speakers.count <= 1 { return true }
        return Set(segments.lazy.filter { !$0.isPeerMuted }.map(\.speakerId)).count <= 1
    }

    /// A single-speaker recording never carries overlap flags (one voice can't talk over itself):
    /// clears segment / word `isOverlap` and the overlap ratio.
    mutating func clearOverlapIfSingleSpeaker() {
        guard hasAtMostOneSpeaker else { return }
        for i in segments.indices {
            segments[i].isOverlap = false
            for w in segments[i].words.indices { segments[i].words[w].clearOverlap() }
        }
        metrics.overlapWordRatio = 0
    }

    func renderMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("")
        lines.append("- **Started:** \(createdAt)")
        if let endedAt { lines.append("- **Ended:** \(endedAt)") }
        lines.append("- **Duration:** \(MeetingFormatting.clock(metrics.durationSeconds))")
        lines.append("- **Capture:** \(captureMode.label)")
        lines.append("- **Speakers:** \(speakers.count)")
        lines.append("- **Words:** \(metrics.wordCount)")
        if !metrics.asrEngine.isEmpty || !metrics.diarizerEngine.isEmpty {
            lines.append("- **Pipeline:** ASR=`\(metrics.asrEngine)`, Diarizer=`\(metrics.diarizerEngine)` (RTFx \(String(format: "%.1f×", metrics.rtfx)))")
        }
        lines.append("")
        if !speakers.isEmpty {
            lines.append("## Speakers")
            lines.append("")
            for spk in speakers {
                let name = resolvedLabel(for: spk.id)
                let dur = MeetingFormatting.clock(spk.totalSpeakingSeconds)
                lines.append("- **\(name)** (`\(spk.id)`): \(dur), \(spk.turnCount) turns, \(spk.wordCount) words")
            }
            lines.append("")
        }
        if !soundEvents.isEmpty {
            lines.append("## Sound Events")
            lines.append("")
            for ev in soundEvents {
                let s0 = MeetingFormatting.clock(ev.start)
                let s1 = MeetingFormatting.clock(ev.end)
                let pct = Int((ev.confidence * 100).rounded())
                lines.append("- **[\(s0)–\(s1)] \(ev.label)** (\(pct)%)")
            }
            lines.append("")
        }
        if !pauseEvents.isEmpty {
            lines.append("## Pause Log")
            lines.append("")
            for ev in pauseEvents {
                let s0 = MeetingFormatting.clock(ev.pausedAtSessionSeconds)
                let pausedWall = MeetingFormatting.shortTime(ev.pausedAt)
                let pausedWallSuffix = pausedWall.isEmpty ? "" : " (\(pausedWall))"
                if let endSec = ev.resumedAtSessionSeconds, let resumedBy = ev.resumedBy {
                    let s1 = MeetingFormatting.clock(endSec)
                    let resumedWall = ev.resumedAt.map(MeetingFormatting.shortTime) ?? ""
                    let resumedWallSuffix = resumedWall.isEmpty ? "" : " (\(resumedWall))"
                    lines.append("- **[\(s0)–\(s1)]** Paused by **\(ev.pausedBy)**\(pausedWallSuffix) · Resumed by **\(resumedBy)**\(resumedWallSuffix)")
                } else {
                    lines.append("- **[\(s0)]** Paused by **\(ev.pausedBy)**\(pausedWallSuffix) · Recording ended while paused")
                }
            }
            lines.append("")
        }
        lines.append("## Transcript")
        lines.append("")
        for seg in segments {
            let stamp = MeetingFormatting.clock(seg.start)
            if seg.isPeerMuted {
                let name = seg.speakerLabel.isEmpty ? "Nearby peer" : seg.speakerLabel
                lines.append("**[\(stamp)]** *\(name) spoke · muted themselves*")
                lines.append("")
                continue
            }
            let label = resolvedLabel(for: seg.speakerId)
            let overlapTag = seg.isOverlap && !hasAtMostOneSpeaker ? " *(overlap)*" : ""
            lines.append("**[\(stamp)] \(label)**\(overlapTag): \(seg.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Standard NIST RTTM export for diarization evaluation (`SPEAKER <uri> 1 <start> <dur> <NA> <NA> <spk> <NA> <NA>`).
    func renderRTTM(fileID: String? = nil) -> String {
        let uri = fileID ?? id
        var lines: [String] = []
        for seg in segments where !seg.isPeerMuted {
            let dur = max(0.01, seg.end - seg.start)
            let spk = seg.speakerId.replacingOccurrences(of: " ", with: "_")
            lines.append(String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> %@ <NA> <NA>", uri, seg.start, dur, spk))
        }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// Standard CTM word-level export (`<uri> 1 <start> <dur> <word> <conf> <spk>`).
    func renderCTM(fileID: String? = nil) -> String {
        let uri = fileID ?? id
        var lines: [String] = []
        for seg in segments where !seg.isPeerMuted {
            for word in seg.words {
                let cleaned = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                let dur = max(0.01, word.end - word.start)
                let spk = word.speakerId.replacingOccurrences(of: " ", with: "_")
                lines.append(String(format: "%@ 1 %.3f %.3f %@ %.3f %@", uri, word.start, dur, cleaned, word.confidence, spk))
            }
        }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// Plain text transcript (for quick clipboard copy).
    func renderPlainText() -> String {
        segments.map { seg in
            if seg.isPeerMuted {
                let name = seg.speakerLabel.isEmpty ? "Nearby peer" : seg.speakerLabel
                return "[\(MeetingFormatting.clock(seg.start))] \(name) spoke · muted themselves"
            }
            return "[\(MeetingFormatting.clock(seg.start))] \(resolvedLabel(for: seg.speakerId)): \(seg.text)"
        }.joined(separator: "\n\n")
    }
}

// MARK: - Clock-Drift Time Anchors & Timeline Mapping

/// Time anchor recorded once per second per capture stream so independent clock domains (mic vs
/// CoreAudio Process Tap) stay aligned within milliseconds across 90+ minute meetings without
/// mutating the captured audio.
struct MeetingTimeAnchor: Codable, Equatable, Sendable {
    /// Cumulative 16 kHz sample index written to this channel's stream.
    let sampleIndex: Int64
    /// `mach_absolute_time()` ticks when this sample index was captured.
    let hostTime: UInt64
    /// Seconds elapsed since session start on the master monotonic clock.
    let sessionSeconds: Double
    /// Collaborative rooms: the capturing Mac's monotonic clock in **nanoseconds** (never raw mach
    /// ticks, whose timebase differs between Intel and Apple Silicon). Set on `peerChunk` anchors so
    /// `CollabEpochTimeline` can chain peer sample → peer ns → host session seconds. Nil for solo
    /// meetings (omitted from JSON, so older files stay byte-identical).
    var monotonicNanos: UInt64? = nil
}

/// Per-epoch linear-regression mapper from a channel's cumulative sample index to the master
/// session clock. Automatically splits into independent OLS epochs across device switches,
/// sleep/wake discontinuities, or padded capture gaps (`|Δt - Δsample/sr| > 0.25 s`) so
/// 20–100 ppm crystal drift is removed smoothly without corrupting mapping across discontinuities.
struct MeetingTimelineMapper: Sendable {
    struct EpochFit: Sendable {
        let startSampleIndex: Int64
        let endSampleIndex: Int64
        let startSessionSeconds: Double
        let endSessionSeconds: Double
        let slopeSecPerSample: Double
        let interceptSec: Double
        let meanSampleIndex: Double

        func sessionTime(forSampleIndex index: Int64) -> Double {
            max(0, interceptSec + (Double(index) - meanSampleIndex) * slopeSecPerSample)
        }

        func sampleIndex(forSessionSeconds seconds: Double) -> Int64 {
            let idx = meanSampleIndex + (seconds - interceptSec) / max(1e-9, slopeSecPerSample)
            return Int64(max(0, idx).rounded())
        }
    }

    let anchors: [MeetingTimeAnchor]
    let nominalSampleRate: Double
    let epochs: [EpochFit]

    var epochCount: Int { epochs.count }

    init(anchors: [MeetingTimeAnchor], nominalSampleRate: Double = 16_000.0) {
        let sr = max(1.0, nominalSampleRate)
        self.nominalSampleRate = sr
        let nominalSlope = 1.0 / sr

        // Preserve chronological order if sample indices are monotonic, otherwise sort by sampleIndex.
        let sorted = anchors.sorted {
            if $0.sampleIndex != $1.sampleIndex { return $0.sampleIndex < $1.sampleIndex }
            return $0.sessionSeconds < $1.sessionSeconds
        }
        self.anchors = sorted

        if sorted.isEmpty {
            self.epochs = [EpochFit(
                startSampleIndex: 0, endSampleIndex: Int64.max,
                startSessionSeconds: 0, endSessionSeconds: .greatestFiniteMagnitude,
                slopeSecPerSample: nominalSlope, interceptSec: 0, meanSampleIndex: 0
            )]
            return
        }

        // Partition anchors into continuous capture epochs across gaps / sleep / device switches.
        var groups: [[MeetingTimeAnchor]] = [[sorted[0]]]
        for i in 1..<sorted.count {
            let prev = sorted[i - 1]
            let cur = sorted[i]
            let dSamples = cur.sampleIndex - prev.sampleIndex
            let dSec = cur.sessionSeconds - prev.sessionSeconds
            let expectedSec = Double(dSamples) / sr
            let discontinuity = dSamples < 0 || dSec < -0.1 || abs(dSec - expectedSec) > 0.25
            if discontinuity {
                groups.append([cur])
            } else {
                groups[groups.count - 1].append(cur)
            }
        }

        var fits: [EpochFit] = []
        fits.reserveCapacity(groups.count)
        for group in groups {
            let fit = Self.fitEpoch(group, nominalSampleRate: sr)
            fits.append(fit)
        }
        self.epochs = fits
    }

    private static func fitEpoch(_ group: [MeetingTimeAnchor], nominalSampleRate sr: Double) -> EpochFit {
        let nominalSlope = 1.0 / sr
        let first = group[0]
        let last = group[group.count - 1]
        if group.count == 1 {
            return EpochFit(
                startSampleIndex: first.sampleIndex,
                endSampleIndex: last.sampleIndex,
                startSessionSeconds: first.sessionSeconds,
                endSessionSeconds: last.sessionSeconds,
                slopeSecPerSample: nominalSlope,
                interceptSec: first.sessionSeconds,
                meanSampleIndex: Double(first.sampleIndex)
            )
        }
        let n = Double(group.count)
        let meanX = group.reduce(0.0) { $0 + Double($1.sampleIndex) } / n
        let meanY = group.reduce(0.0) { $0 + $1.sessionSeconds } / n
        var num = 0.0
        var den = 0.0
        for a in group {
            let dx = Double(a.sampleIndex) - meanX
            let dy = a.sessionSeconds - meanY
            num += dx * dy
            den += dx * dx
        }
        let rawSlope = den > 0 ? (num / den) : nominalSlope
        let ratio = rawSlope * sr
        let slope = (rawSlope.isFinite && ratio >= 0.99 && ratio <= 1.01) ? rawSlope : nominalSlope
        return EpochFit(
            startSampleIndex: first.sampleIndex,
            endSampleIndex: last.sampleIndex,
            startSessionSeconds: first.sessionSeconds,
            endSessionSeconds: last.sessionSeconds,
            slopeSecPerSample: slope,
            interceptSec: meanY,
            meanSampleIndex: meanX
        )
    }

    /// Converts a channel-local sample index to master session seconds using the matching epoch fit.
    func sessionTime(forSampleIndex index: Int64) -> Double {
        guard epochs.count > 1 else {
            return epochs[0].sessionTime(forSampleIndex: index)
        }
        // Pick the latest epoch whose startSampleIndex <= index (or first epoch if before all).
        var chosen = epochs[0]
        for ep in epochs {
            if index >= ep.startSampleIndex {
                chosen = ep
            } else {
                break
            }
        }
        return chosen.sessionTime(forSampleIndex: index)
    }

    /// Converts a channel-local time (seconds at nominal 16 kHz) to master session time.
    func sessionTime(forNominalSeconds seconds: Double) -> Double {
        sessionTime(forSampleIndex: Int64((seconds * nominalSampleRate).rounded()))
    }

    /// Inverse mapping: converts a master session timestamp to the corresponding channel sample index.
    func sampleIndex(forSessionSeconds seconds: Double) -> Int64 {
        guard epochs.count > 1 else {
            return epochs[0].sampleIndex(forSessionSeconds: seconds)
        }
        var chosen = epochs[0]
        for ep in epochs {
            if seconds >= ep.startSessionSeconds {
                chosen = ep
            } else {
                break
            }
        }
        return chosen.sampleIndex(forSessionSeconds: seconds)
    }
}

// MARK: - Append-Only Crash-Resilient Manifest Events

struct MeetingDictationSpan: Codable, Equatable, Sendable {
    let startSessionSeconds: Double
    let endSessionSeconds: Double
}

struct MeetingChunkRecord: Codable, Equatable, Sendable {
    let channel: MeetingChannel
    let index: Int
    let filename: String
    let startSampleIndex: Int64
    let frameCount: Int64
    let sampleRate: Double
    let anchors: [MeetingTimeAnchor]
    /// Collaborative rooms: the device id of the peer Mac that captured this chunk (nil = this Mac).
    /// Arrives off the wire, so read it through `validatedPeerId` before touching the filesystem.
    var peerId: String? = nil
    /// Collaborative rooms: capture epoch for this peer track. A new epoch starts whenever the peer
    /// reconnects, hits a capture gap, or switches input device, and each epoch gets its own clock
    /// fit (nil = infer epochs from sample-index/clock discontinuities).
    var trackEpoch: Int? = nil

    /// `peerId` lowercased, but only when it is a real UUID; anything else is ignored.
    var validatedPeerId: String? {
        guard let peerId, UUID(uuidString: peerId) != nil else { return nil }
        return peerId.lowercased()
    }
}

// MARK: - Collaborative Room Metadata (additive; older Yap ignores it)

struct CollabParticipantInfo: Codable, Equatable, Identifiable, Sendable {
    var deviceId: String
    var displayName: String
    var role: CollabRole
    /// Session seconds (host clock) when this Mac joined.
    var joinedAtSessionSeconds: Double?

    var id: String { deviceId }
}

struct MeetingCollabInfo: Codable, Equatable, Sendable {
    var roomId: String
    var hostDeviceId: String
    var hostEpoch: UInt64
    var participants: [CollabParticipantInfo]
    /// The Mac this copy of the meeting was recorded on.
    var localDeviceId: String
    var role: CollabRole
    /// Smart Merge: host session seconds at this Mac's local session second 0 (session folders are
    /// never renamed; the shared timeline is recorded here instead).
    var roomOffsetSeconds: Double? = nil
}

/// A clock-offset measurement between the host Mac and a peer (see `CollabClockSync`).
///
/// Sign convention (unit-tested): **`t_host = t_peer + offset`**, i.e. `offsetSeconds` is host
/// clock minus peer clock.
struct MeetingClockSyncAnchor: Codable, Equatable, Sendable {
    var peerId: String
    /// Host clock minus peer clock, in seconds (`t_host = t_peer + offsetSeconds`).
    var offsetSeconds: Double
    var roundTripSeconds: Double
    /// Host session seconds at the moment of the measurement (midpoint of the exchange).
    var sessionSeconds: Double
    /// Peer monotonic nanoseconds at the measurement midpoint (pairs with `sessionSeconds`).
    var peerMonotonicNanos: UInt64? = nil
    /// Exact signed offset in nanoseconds (`t_host_ns = t_peer_ns + offsetNanos`).
    var offsetNanos: Int64? = nil
}

enum MeetingManifestEvent: Codable, Equatable, Sendable {
    case sessionStart(
        id: String,
        title: String,
        createdAt: String,
        captureMode: MeetingCaptureMode,
        languageMode: MeetingLanguageMode,
        startHostTime: UInt64
    )
    case chunkClosed(MeetingChunkRecord)
    case gap(channel: MeetingChannel, sessionSeconds: Double, gapSeconds: Double, paddedFrames: Int64)
    case dictationSpan(MeetingDictationSpan)
    case speakerRenamed(speakerId: String, displayName: String)
    /// The user said "this is nobody I know": clears the name and stops voiceprint guessing.
    case speakerMarkedUnknown(speakerId: String)
    case sessionEnd(endedAt: String, durationSeconds: Double)
    // Collaborative rooms (additive: older Yap skips lines it cannot decode and keeps the rest).
    case collabStarted(MeetingCollabInfo)
    case peerJoined(participant: CollabParticipantInfo, sessionSeconds: Double)
    case peerLeft(deviceId: String, sessionSeconds: Double, reason: String?)
    case hostHandoff(fromDeviceId: String, toDeviceId: String, hostEpoch: UInt64, sessionSeconds: Double)
    case peerMuteSpan(deviceId: String, startSessionSeconds: Double, endSessionSeconds: Double)
    case dictationMutedSpan(deviceId: String, span: MeetingDictationSpan)
    case clockSyncAnchor(MeetingClockSyncAnchor)
    case peerChunk(MeetingChunkRecord)
    case pauseEvent(MeetingPauseEvent)
    case systemSleep(wallTime: String, sessionSeconds: Double)
    case systemWake(wallTime: String, sessionSeconds: Double, sleepDurationSeconds: Double)
    case micSwitched(MicSwitchMark)
}

// MARK: - Formatting & Memory Helpers

enum MeetingFormatting {
    static func clock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func defaultTitle(date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return "Meeting — \(f.string(from: date))"
    }

    static func shortTime(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return "" }
        return date.formatted(date: .omitted, time: .shortened)
    }

    private static let dateParser = ISO8601DateFormatter()
    private static let dateAndTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        return formatter
    }()

    static func shortDateTime(_ iso: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = dateParser.date(from: iso) else { return "" }
        return shortDateTime(date, now: now, calendar: calendar)
    }

    static func shortDateTime(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let timeStr = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today, \(timeStr)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "Yesterday, \(timeStr)"
        }
        return dateAndTime.string(from: date)
    }
}

enum ProcessMemory {
    /// Current physical memory footprint (`ri_phys_footprint`) in MB — the exact metric Activity
    /// Monitor and macOS jetsam track.
    static func physicalFootprintMB() -> Double {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, rebound)
            }
        }
        guard result == 0 else { return 0 }
        return Double(usage.ri_phys_footprint) / (1024.0 * 1024.0)
    }

    /// Peak physical memory footprint (`ri_lifetime_max_phys_footprint`) in MB over the process lifetime.
    static func peakPhysicalFootprintMB() -> Double {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, rebound)
            }
        }
        guard result == 0 else { return 0 }
        let peak = max(usage.ri_lifetime_max_phys_footprint, usage.ri_phys_footprint)
        return Double(peak) / (1024.0 * 1024.0)
    }
}

// MARK: - Crash-Resilient Disk Store

/// Manages meeting session folders under `~/Library/Application Support/yap/Meetings/<id>/`.
/// Uses append-only `manifest.jsonl` + 60-second Int16 WAV chunks + atomic final transcript writes.
enum MeetingStore {
    static let rootDirectory: URL = Paths.support.appendingPathComponent("Meetings", isDirectory: true)

    static func sessionDirectory(id: String, root: URL = rootDirectory) -> URL {
        root.appendingPathComponent(id, isDirectory: true)
    }

    static func createSession(
        id: String = UUID().uuidString.lowercased(),
        title: String? = nil,
        captureMode: MeetingCaptureMode,
        languageMode: MeetingLanguageMode,
        root: URL = rootDirectory
    ) throws -> (id: String, directory: URL, title: String, createdAt: String) {
        let dir = sessionDirectory(id: id, root: root)
        let folder = try SessionFolder.create(at: dir)
        for name in ["mic", "sys", "final"] { try folder.makeSubfolder(name) }

        let now = Date()
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? MeetingFormatting.defaultTitle(date: now)
        let createdAt = ISO8601DateFormatter().string(from: now)
        let event = MeetingManifestEvent.sessionStart(
            id: id,
            title: resolvedTitle,
            createdAt: createdAt,
            captureMode: captureMode,
            languageMode: languageMode,
            startHostTime: mach_absolute_time()
        )
        try appendManifestEvent(event, in: dir)
        return (id, dir, resolvedTitle, createdAt)
    }

    /// `peers/<uuid>/` inside a session, or nil when `peerId` is not a UUID (never trust wire strings
    /// as path components).
    static func peerDirectory(sessionDirectory: URL, peerId: String) -> URL? {
        guard UUID(uuidString: peerId) != nil else { return nil }
        return sessionDirectory
            .appendingPathComponent("peers", isDirectory: true)
            .appendingPathComponent(peerId.lowercased(), isDirectory: true)
    }

    static func appendManifestEvent(_ event: MeetingManifestEvent, in sessionDir: URL) throws {
        guard !AmbientVault.refusesPlaintext("manifest", in: sessionDir) else {
            throw AmbientVaultError.plaintextRefused
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(event)
        data.append(0x0A)
        try appendAtomicLine(data, to: "manifest.jsonl", in: sessionDir, sync: true)
    }

    static func appendLiveSegment(_ segment: MeetingSegment, in sessionDir: URL) throws {
        guard !AmbientVault.refusesPlaintext("live transcript", in: sessionDir) else {
            throw AmbientVaultError.plaintextRefused
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(segment)
        data.append(0x0A)
        try appendAtomicLine(data, to: "live.jsonl", in: sessionDir, sync: false)
    }

    static func readManifest(in sessionDir: URL) -> [MeetingManifestEvent] {
        let url = sessionDir.appendingPathComponent("manifest.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            try? decoder.decode(MeetingManifestEvent.self, from: Data(line.utf8))
        }
    }

    static func readLiveSegments(in sessionDir: URL) -> [MeetingSegment] {
        let url = sessionDir.appendingPathComponent("live.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        var orderedIds: [String] = []
        var byId: [String: MeetingSegment] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let seg = try? decoder.decode(MeetingSegment.self, from: Data(line.utf8)) else { continue }
            if byId[seg.id] == nil { orderedIds.append(seg.id) }
            byId[seg.id] = seg
        }
        return orderedIds.compactMap { byId[$0] }.sorted { $0.start < $1.start }
    }

    // MARK: - Live Session Advisory Locking (Cross-Process Safety)

    /// Acquires an exclusive non-blocking `flock` on `recording.lock` inside `sessionDir`.
    /// Held for the duration of active recording so CLI commands, crash recovery, and UI actions
    /// never mutate, repair, or delete a live recording session. Returns nil when it is held, or
    /// when what has the name is not a lock file of Yap's (a link, say).
    static func acquireSessionLock(in sessionDir: URL) -> SessionFolder.Lock? {
        do {
            return try SessionFolder(sessionDir).lock(lockFileName)
        } catch {
            Log.info("meeting: could not take the recording lock (code=\(AmbientVault.failureCode(error)))")
            return nil
        }
    }

    private static let lockFileName = "recording.lock"

    /// Clears a `recording.lock` left by a crash. True only when none is left: one that is held,
    /// cannot be opened or is not a lock file of Yap's stays, and the session must be left alone.
    @discardableResult
    static func clearStaleSessionLock(in sessionDir: URL) -> Bool {
        do {
            return try SessionFolder(sessionDir).clearLock(lockFileName)
        } catch {
            Log.info("meeting: could not clear the recording lock (code=\(AmbientVault.failureCode(error)))")
            return false
        }
    }

    /// Whether this or another process holds `recording.lock` in `sessionDir`, or that cannot be ruled
    /// out: a lock file or folder that cannot be opened and checked counts as locked. False only when
    /// there is no folder, no lock file, or one that nobody holds.
    static func isSessionLocked(_ sessionDir: URL) -> Bool {
        do {
            return try SessionFolder(sessionDir).isLocked(lockFileName)
        } catch {
            return error as? SessionFolder.Failure != .io(ENOENT)
        }
    }

    /// Reads the daemon's `state.json` to find the currently active meeting session ID, if any.
    static func activeDaemonMeetingID() -> String? {
        guard let data = try? Data(contentsOf: Paths.state),
              let state = try? JSONDecoder().decode(DaemonState.self, from: data),
              state.meetingRecording == true
        else { return nil }
        return state.meetingId
    }

    /// Saves `transcript.json`, `summary.json`, `transcript.md`, and `transcript.rttm` atomically.
    /// Uses compact JSON (`sortedKeys` without pretty-printing) to keep Tier 3 storage small.
    /// All four are readable, so a session the Ambient Vault has sealed is refused.
    static func saveTranscript(_ doc: MeetingTranscriptDocument, in sessionDir: URL) throws {
        guard !AmbientVault.refusesPlaintext("transcript", in: sessionDir) else {
            throw AmbientVaultError.plaintextRefused
        }
        let folder = try SessionFolder(sessionDir)
        var doc = doc
        doc.clearOverlapIfSingleSpeaker()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(doc)
        try folder.write(jsonData, to: "transcript.json")
        let summary = summaryRecord(for: doc, directoryPath: sessionDir.path)
        try saveSummary(summary, in: sessionDir)
        MeetingSearchIndex.holding(sessionDir.deletingLastPathComponent())?.upsert(summary, doc: doc, in: sessionDir)
        try folder.write(Data(doc.renderMarkdown().utf8), to: "transcript.md")
        try folder.write(Data(doc.renderRTTM().utf8), to: "transcript.rttm")
    }

    static func summaryRecord(for doc: MeetingTranscriptDocument, directoryPath: String) -> MeetingSessionRecord {
        var seenSpeakers: Set<String> = []
        var speakerNames: [String] = []
        for spk in doc.speakers where spk.id != AmbientDiarizationGuard.unknownSpeakerId {
            let resolved = doc.resolvedLabel(for: spk.id).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolved.isEmpty && seenSpeakers.insert(resolved.lowercased()).inserted {
                speakerNames.append(resolved)
            }
        }
        var seenSounds: Set<String> = []
        var soundLabels: [String] = []
        for ev in doc.soundEvents {
            let label = ev.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty && seenSounds.insert(label.lowercased()).inserted {
                soundLabels.append(label)
            }
        }

        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let notesText = loadNotes(in: dirURL).trimmingCharacters(in: .whitespacesAndNewlines)
        let moments = loadMoments(in: dirURL)
        var corpusParts: [String] = []
        if !notesText.isEmpty { corpusParts.append(notesText) }
        for moment in moments {
            // Saved notes and quotes are searchable even when notes.md was never written.
            for text in [moment.userNote, moment.finalSummary, moment.sourceQuote] {
                let t = oneLine(text ?? "")
                if !t.isEmpty && !notesText.contains(t) { corpusParts.append(t) }
            }
        }
        for seg in doc.segments where !seg.isPeerMuted {
            let t = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { corpusParts.append(t) }
        }
        let fullCorpus = corpusParts.joined(separator: " ")
        let boundedCorpus = fullCorpus.count > 65_536 ? String(fullCorpus.prefix(65_536)) : fullCorpus
        let previewText = doc.segments.first(where: {
            !$0.isPeerMuted && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.text ?? ""

        return MeetingSessionRecord(
            id: doc.id,
            title: doc.title,
            createdAt: doc.createdAt,
            endedAt: doc.endedAt,
            status: doc.status,
            captureMode: doc.captureMode,
            languageMode: doc.languageMode,
            durationSeconds: doc.metrics.durationSeconds,
            speakerCount: doc.visibleSpeakerCount,
            wordCount: doc.metrics.wordCount,
            asrEngine: doc.metrics.asrEngine,
            diarizerEngine: doc.metrics.diarizerEngine,
            previewText: previewText,
            directoryPath: directoryPath,
            speakerNames: speakerNames,
            soundLabels: soundLabels,
            searchIndexText: boundedCorpus,
            searchSchemaVersion: MeetingSessionRecord.currentSearchSchemaVersion,
            isPinned: doc.isPinned,
            isAmbient: doc.isAmbient,
            isCollaborative: doc.collab != nil,
            collabParticipantCount: doc.collab?.participants.count ?? 0,
            momentCount: moments.count
        )
    }

    /// Rewrites `summary.json` (and the FTS5 row for sessions under the live root) from the saved
    /// transcript, e.g. after `moments.json` or `notes.md` changed. No-op without a transcript.
    static func refreshSummary(in sessionDir: URL) {
        guard let doc = loadTranscript(in: sessionDir) else { return }
        let summary = summaryRecord(for: doc, directoryPath: sessionDir.path)
        try? saveSummary(summary, in: sessionDir)
        MeetingSearchIndex.holding(sessionDir.deletingLastPathComponent())?.upsert(summary, doc: doc, in: sessionDir)
    }

    struct SearchMatch: Equatable, Sendable {
        /// Short human-friendly context for why this meeting matched (e.g., `"Speaker: Syed"` or a transcript excerpt).
        let badge: String?
        let snippet: String?
        /// Found by what it means: the words searched for are not in it.
        var isRelated = false
    }

    /// Full-text, multi-term search across a meeting's title, speaker names, full transcript,
    /// notes, detected sound events, and date. All space-separated terms must match.
    static func searchMatch(query: String, in record: MeetingSessionRecord) -> SearchMatch? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SearchMatch(badge: nil, snippet: nil) }
        let terms = trimmed.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
        guard !terms.isEmpty else { return SearchMatch(badge: nil, snippet: nil) }

        let titleLow = record.title.lowercased()
        let dateLow = MeetingFormatting.shortDateTime(record.createdAt).lowercased()
        let speakersLow = record.speakerNames.map { $0.lowercased() }
        let soundsLow = record.soundLabels.map { $0.lowercased() }
        let bodyText = record.searchIndexText.isEmpty ? record.previewText : record.searchIndexText
        let bodyLow = bodyText.lowercased()

        // Every term must appear in at least one field.
        for term in terms {
            let matched = titleLow.contains(term)
                || dateLow.contains(term)
                || speakersLow.contains(where: { $0.contains(term) })
                || soundsLow.contains(where: { $0.contains(term) })
                || bodyLow.contains(term)
            if !matched { return nil }
        }

        // Prioritize informative match badge / snippet so the user sees why the meeting matched.
        if let matchedSpeaker = record.speakerNames.first(where: { name in
            let low = name.lowercased()
            return terms.contains(where: { low.contains($0) })
        }), !titleLow.contains(matchedSpeaker.lowercased()) {
            return SearchMatch(badge: "Speaker: \(matchedSpeaker)", snippet: nil)
        }
        if let matchedSound = record.soundLabels.first(where: { sound in
            let low = sound.lowercased()
            return terms.contains(where: { low.contains($0) })
        }) {
            return SearchMatch(badge: "Sound: \(matchedSound)", snippet: nil)
        }
        if !terms.allSatisfy({ titleLow.contains($0) }),
           let firstBodyTerm = terms.first(where: { bodyLow.contains($0) }),
           let range = bodyText.range(of: firstBodyTerm, options: .caseInsensitive)
        {
            let startIdx = bodyText.index(range.lowerBound, offsetBy: -28, limitedBy: bodyText.startIndex) ?? bodyText.startIndex
            let endIdx = bodyText.index(range.upperBound, offsetBy: 68, limitedBy: bodyText.endIndex) ?? bodyText.endIndex
            let prefix = startIdx > bodyText.startIndex ? "…" : ""
            let suffix = endIdx < bodyText.endIndex ? "…" : ""
            let excerpt = String(bodyText[startIdx..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            return SearchMatch(badge: nil, snippet: "\(prefix)\(excerpt)\(suffix)")
        }
        return SearchMatch(badge: nil, snippet: nil)
    }

    /// A sealed session takes only a record marked `isEncrypted`, and what is written of one is
    /// always the redacted stub: the mark says nothing about what else the record still holds.
    static func saveSummary(_ record: MeetingSessionRecord, in sessionDir: URL) throws {
        guard record.isEncrypted || !AmbientVault.refusesPlaintext("summary", in: sessionDir) else {
            throw AmbientVaultError.plaintextRefused
        }
        let record = record.isEncrypted
            ? AmbientVault.redactedSummaryRecord(from: record, directoryPath: sessionDir.path) : record
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try SessionFolder(sessionDir).write(data, to: "summary.json")
    }

    static func loadSummary(in sessionDir: URL) -> MeetingSessionRecord? {
        let url = sessionDir.appendingPathComponent("summary.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard var rec = try? JSONDecoder().decode(MeetingSessionRecord.self, from: data) else { return nil }
        rec.directoryPath = sessionDir.path
        return rec
    }

    static func loadTranscript(in sessionDir: URL) -> MeetingTranscriptDocument? {
        let url = sessionDir.appendingPathComponent("transcript.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MeetingTranscriptDocument.self, from: data)
    }

    /// Lists all meetings newest-first using lightweight `summary.json` files (avoiding multi-MB
    /// `transcript.json` decoding). Active sessions are labeled `.recording`, actively finalizing
    /// sessions `.finalizing`, and any unfinished session without a running finalizer `.interrupted`.
    static func listSessions(
        root: URL = rootDirectory,
        activeSessionId: String? = nil,
        activeFinalizingIds: Set<String> = []
    ) -> [MeetingSessionRecord] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }

        let daemonActive = activeSessionId ?? activeDaemonMeetingID()
        var records: [MeetingSessionRecord] = []

        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let dirId = dir.lastPathComponent
            let isLive = (daemonActive != nil && dirId == daemonActive) || isSessionLocked(dir)

            // Encrypted Ambient moments keep only a redacted `summary.json` readable without Touch ID.
            if AmbientVault.isSessionEncrypted(in: dir) {
                if var cached = loadSummary(in: dir) {
                    cached.isEncrypted = true
                    cached.isAmbient = true
                    cached.directoryPath = dir.path
                    records.append(cached)
                }
                continue
            }

            // An open Always-On Ambient episode holds `recording.lock` while its audio spools,
            // but its committed transcript is already complete: list it from `summary.json`.
            if isLive, dirId != daemonActive, let cached = loadSummary(in: dir), cached.isAmbient,
               cached.searchSchemaVersion >= MeetingSessionRecord.currentSearchSchemaVersion
            {
                records.append(cached)
                continue
            }

            if !isLive, var cached = loadSummary(in: dir),
               cached.searchSchemaVersion >= MeetingSessionRecord.currentSearchSchemaVersion
            {
                if activeFinalizingIds.contains(cached.id) {
                    cached.status = .finalizing
                }
                records.append(cached)
            } else if !isLive, let doc = loadTranscript(in: dir) {
                var rec = summaryRecord(for: doc, directoryPath: dir.path)
                try? saveSummary(rec, in: dir)
                if activeFinalizingIds.contains(rec.id) {
                    rec.status = .finalizing
                }
                records.append(rec)
            } else {
                let events = readManifest(in: dir)
                guard case .sessionStart(let id, let startTitle, let createdAt, let mode, let lang, _) = events.first else {
                    continue
                }
                let title = loadTitleOverride(in: dir) ?? startTitle
                let liveRecording = isLive || (daemonActive != nil && id == daemonActive)
                var endedAt: String?
                var duration = 0.0
                var micFrames: Int64 = 0
                var sysFrames: Int64 = 0
                for event in events {
                    switch event {
                    case .chunkClosed(let rec):
                        if rec.channel == .mic { micFrames += rec.frameCount }
                        else if rec.channel == .system { sysFrames += rec.frameCount }
                    case .sessionEnd(let end, let dur):
                        endedAt = end
                        duration = dur
                    default:
                        break
                    }
                }
                if duration <= 0 {
                    duration = Double(max(micFrames, sysFrames)) / 16_000.0
                }
                let status: MeetingSessionStatus
                if liveRecording {
                    status = .recording
                } else if activeFinalizingIds.contains(id) {
                    status = .finalizing
                } else {
                    // Sessions without transcript.json and without an active finalizer are always
                    // recoverable `.interrupted` (even if `.sessionEnd` was written before shutdown).
                    status = .interrupted
                }
                let live = readLiveSegments(in: dir)
                let liveBody = live.map(\.text).joined(separator: " ")
                let notesBody = loadNotes(in: dir)
                let combinedIndex = [notesBody, liveBody]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                let uniqueLiveSpeakers = Array(Set(live.map(\.speakerLabel))).sorted()
                records.append(MeetingSessionRecord(
                    id: id,
                    title: title,
                    createdAt: createdAt,
                    endedAt: endedAt,
                    status: status,
                    captureMode: mode,
                    languageMode: lang,
                    durationSeconds: duration,
                    speakerCount: Set(live.map(\.speakerId)).count,
                    wordCount: live.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count },
                    asrEngine: "",
                    diarizerEngine: "",
                    previewText: live.first?.text ?? "",
                    directoryPath: dir.path,
                    speakerNames: uniqueLiveSpeakers,
                    soundLabels: [],
                    searchIndexText: String(combinedIndex.prefix(65_536))
                ))
            }
        }
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    static func deleteSession(
        id: String,
        root: URL = rootDirectory,
        activeSessionId: String? = nil
    ) throws {
        let dir = sessionDirectory(id: id, root: root)
        let daemonActive = activeSessionId ?? activeDaemonMeetingID()
        if id == daemonActive || isSessionLocked(dir) {
            throw NSError(
                domain: "Yap",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Cannot delete a meeting while it is actively recording."]
            )
        }
        BilingualSubtitles.engine.forget(sessionID: id)
        if FileManager.default.fileExists(atPath: dir.path) {
            do {
                try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
            } catch {
                do { try FileManager.default.removeItem(at: dir) } catch {
                    BilingualSubtitles.engine.restore(sessionID: id)
                    throw error
                }
            }
        }
        SpeakerAdaptationStore(root: root).forget(sessionIds: [id])
        MeetingSearchIndex.holding(root)?.remove(id: id)
    }

    /// Returns `true` when a finalized transcript captured no speech AND has no user-written notes
    /// (neither on disk nor in `inMemoryNotes`), so empty accidental recordings can be discarded.
    static func isEmptySession(
        _ doc: MeetingTranscriptDocument,
        in sessionDir: URL,
        inMemoryNotes: String = ""
    ) -> Bool {
        let hasSpeech = doc.metrics.wordCount > 0 || doc.segments.contains {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if hasSpeech { return false }
        let memNotes = inMemoryNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !memNotes.isEmpty { return false }
        let diskNotes = loadNotes(in: sessionDir).trimmingCharacters(in: .whitespacesAndNewlines)
        return diskNotes.isEmpty
    }

    /// Permanently removes a discarded empty session directory without cluttering the user's Trash.
    static func discardSessionDirectory(_ sessionDir: URL) {
        guard FileManager.default.fileExists(atPath: sessionDir.path) else { return }
        try? FileManager.default.removeItem(at: sessionDir)
    }

    /// Returns an existing mixed playback audio file (`audio.m4a` or `audio.wav`) in `sessionDir`,
    /// or builds and caches `audio.m4a` (AAC 16 kHz mono, falling back to `audio.wav`) from the
    /// stored `mic/` and `sys/` WAV chunks so every meeting can be played back directly in the UI.
    /// Pass `forceRegenerate: true` after finalization/resume so extended recordings rebuild fresh audio.
    @discardableResult
    static func ensurePlaybackAudio(
        in sessionDir: URL,
        micSamples: [Float]? = nil,
        sysSamples: [Float]? = nil,
        forceRegenerate: Bool = false
    ) -> URL? {
        ensurePlaybackAudio(
            in: sessionDir, mic: micSamples.map(MeetingAudioTrack.init(samples:)),
            sys: sysSamples.map(MeetingAudioTrack.init(samples:)), forceRegenerate: forceRegenerate)
    }

    /// The same for tracks that may be on disk, mixed and encoded a chunk at a time.
    @discardableResult
    static func ensurePlaybackAudio(
        in sessionDir: URL,
        mic: MeetingAudioTrack?,
        sys: MeetingAudioTrack?,
        forceRegenerate: Bool = false
    ) -> URL? {
        let fm = FileManager.default
        let m4aURL = sessionDir.appendingPathComponent("audio.m4a")
        let wavURL = sessionDir.appendingPathComponent("audio.wav")
        let existingPlaybackURL: URL? = {
            if let attrs = try? fm.attributesOfItem(atPath: m4aURL.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 256
            {
                return m4aURL
            }
            if let attrs = try? fm.attributesOfItem(atPath: wavURL.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 44
            {
                return wavURL
            }
            return nil
        }()
        if !forceRegenerate, let existingPlaybackURL {
            return existingPlaybackURL
        }

        // Collaborative rooms: rebuild the crossfaded multi-mic mix (all room mics + call audio),
        // never a host-only mix over the room recording. If raw peer WAVs were already archived
        // to Tier 2, preserve the existing room mix rather than returning nil.
        if MeetingCollabSessionLayout.isMultiMicSession(sessionDir) {
            return MeetingMultiMicFusion.writePlaybackAudio(in: sessionDir) ?? existingPlaybackURL
        }

        guard let rawMic = try? mic ?? MeetingStorageTier.openChannel(.mic, in: sessionDir),
              let sys = try? sys ?? MeetingStorageTier.openChannel(.system, in: sessionDir),
              let micGain = try? MeetingBleedGate.quietMicGain(rawMic)
        else {
            // The recording cannot be read. When a fresh file was asked for, the old one must not pass
            // for it: the archiver would go on to delete the recording.
            return forceRegenerate ? nil : existingPlaybackURL
        }
        guard !rawMic.isEmpty || !sys.isEmpty else { return existingPlaybackURL }
        let mic = rawMic.scaled(by: micGain)

        // Prefer compact AAC .m4a (universal macOS playback, ~6x smaller than PCM WAV).
        let tmpM4A = sessionDir.appendingPathComponent("audio.m4a.tmp")
        try? fm.removeItem(at: tmpM4A)
        if writeAACPlaybackFile(mic: mic, sys: sys, to: tmpM4A) {
            try? fm.removeItem(at: m4aURL)
            try? fm.removeItem(at: wavURL)
            if (try? fm.moveItem(at: tmpM4A, to: m4aURL)) != nil {
                return m4aURL
            }
        }
        try? fm.removeItem(at: tmpM4A)

        // Fallback to PCM16 WAV if AAC encoding fails for any reason.
        let tmpWAV = sessionDir.appendingPathComponent("audio.wav.tmp")
        try? fm.removeItem(at: tmpWAV)
        if let wav = try? PCM16WAVFile(creating: tmpWAV, sampleRate: 16_000),
           (try? forEachPlaybackChunk(mic: mic, sys: sys) { try wav.append(floats: $0) }) != nil
        {
            wav.close(sync: true)
            try? fm.removeItem(at: wavURL)
            try? fm.removeItem(at: m4aURL)
            if (try? fm.moveItem(at: tmpWAV, to: wavURL)) != nil {
                return wavURL
            }
        }
        try? fm.removeItem(at: tmpWAV)
        return nil
    }

    struct ResumeInspection: Sendable {
        let id: String
        let title: String
        let captureMode: MeetingCaptureMode
        let languageMode: MeetingLanguageMode
        let micNextChunkIndex: Int
        let sysNextChunkIndex: Int
        let micExistingFrames: Int64
        let sysExistingFrames: Int64
        let baseFrames: Int64
        let baseSeconds: Double
        let existingNotes: String
        let existingSegments: [MeetingSegment]
    }

    /// Inspects an existing meeting directory on disk (completed or interrupted), repairs any
    /// unclosed WAV chunk headers, and computes safe continuation chunk indices and sample counts
    /// so new audio appends cleanly without overwriting prior chunks or losing channel alignment.
    static func inspectSessionForResume(in sessionDir: URL) throws -> ResumeInspection {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionDir.path) else {
            throw NSError(
                domain: "Yap", code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Meeting folder not found on disk."])
        }
        let micDir = sessionDir.appendingPathComponent("mic", isDirectory: true)
        let sysDir = sessionDir.appendingPathComponent("sys", isDirectory: true)
        let folder = try SessionFolder.create(at: sessionDir)
        for name in ["mic", "sys"] { try folder.makeSubfolder(name) }

        let events = readManifest(in: sessionDir)
        var id = sessionDir.lastPathComponent
        var title = MeetingFormatting.defaultTitle()
        var captureMode: MeetingCaptureMode = .dualChannel
        var languageMode: MeetingLanguageMode = .auto
        for ev in events {
            if case .sessionStart(let sid, let t, _, let mode, let lang, _) = ev {
                id = sid
                title = t
                captureMode = mode
                languageMode = lang
                break
            }
        }
        let existingDoc = loadTranscript(in: sessionDir)
        if let doc = existingDoc {
            title = doc.title
            captureMode = doc.captureMode
            languageMode = doc.languageMode
        }
        if let overrideTitle = loadTitleOverride(in: sessionDir) {
            title = overrideTitle
        }

        func scanChannel(_ dir: URL) -> (nextChunkIndex: Int, existingFrames: Int64) {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
            else { return (0, 0) }
            let wavs = entries
                .filter { $0.pathExtension.lowercased() == "wav" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            var maxIdx = -1
            var totalFrames: Int64 = 0
            for url in wavs {
                PCM16WAVFile.repairHeaderIfNeeded(at: url)
                let stem = url.deletingPathExtension().lastPathComponent
                if let parsed = Int(stem), parsed > maxIdx {
                    maxIdx = parsed
                }
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? NSNumber
                {
                    let bytes = max(0, size.int64Value - Int64(PCM16WAVFile.headerSize))
                    totalFrames += bytes / Int64(PCM16WAVFile.bytesPerSample)
                }
            }
            let nextIdx = max(maxIdx + 1, wavs.count)
            return (nextIdx, totalFrames)
        }

        let micScan = scanChannel(micDir)
        let sysScan = scanChannel(sysDir)
        let rawFrames = max(micScan.existingFrames, sysScan.existingFrames)
        let archivedSec = existingDoc?.metrics.durationSeconds ?? 0
        let baseSeconds = rawFrames > 0 ? (Double(rawFrames) / 16_000.0) : max(0, archivedSec)
        let baseFrames = rawFrames > 0 ? rawFrames : Int64((baseSeconds * 16_000.0).rounded())

        let existingSegments: [MeetingSegment]
        if let doc = existingDoc, !doc.segments.isEmpty {
            existingSegments = doc.segments.map { seg in
                var copy = seg
                copy.speakerLabel = doc.resolvedLabel(for: seg.speakerId)
                return copy
            }
        } else {
            existingSegments = readLiveSegments(in: sessionDir)
        }

        return ResumeInspection(
            id: id,
            title: title,
            captureMode: captureMode,
            languageMode: languageMode,
            micNextChunkIndex: micScan.nextChunkIndex,
            sysNextChunkIndex: sysScan.nextChunkIndex,
            micExistingFrames: micScan.existingFrames,
            sysExistingFrames: sysScan.existingFrames,
            baseFrames: baseFrames,
            baseSeconds: baseSeconds,
            existingNotes: loadNotes(in: sessionDir),
            existingSegments: existingSegments
        )
    }

    /// Mixes mic and system 16 kHz mono buffers into a single balanced track with soft clipping
    /// so overlapping speech stays clear without digital distortion.
    static func mixForPlayback(mic: [Float], sys: [Float]) -> [Float] {
        if mic.isEmpty { return sys }
        if sys.isEmpty { return mic }
        let count = max(mic.count, sys.count)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let m = i < mic.count ? mic[i] : 0
            let s = i < sys.count ? sys[i] : 0
            let sum = (m + s) * 0.85
            out[i] = abs(sum) > 0.9 ? tanhf(sum) : sum
        }
        return out
    }

    /// `mixForPlayback` over two whole tracks, a chunk at a time.
    private static func forEachPlaybackChunk(
        mic: MeetingAudioTrack, sys: MeetingAudioTrack, _ body: ([Float]) throws -> Void
    ) throws {
        let total = max(mic.count, sys.count)
        for start in stride(from: 0, to: total, by: MeetingAudioTrack.chunkFrames) {
            let range = start..<min(total, start + MeetingAudioTrack.chunkFrames)
            // A channel that has ended is silent from there on, which is not the same as having none.
            func part(_ track: MeetingAudioTrack) throws -> [Float] {
                guard !track.isEmpty else { return [] }
                let samples = try track.read(range)
                return samples + [Float](repeating: 0, count: range.count - samples.count)
            }
            try body(mixForPlayback(mic: part(mic), sys: part(sys)))
        }
    }

    private static func writeAACPlaybackFile(mic: MeetingAudioTrack, sys: MeetingAudioTrack, to url: URL) -> Bool {
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else { return false }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: MeetingStorageTier.compactBitRate,
        ]
        do {
            let outFile = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(MeetingAudioTrack.chunkFrames)),
                  let dst = buffer.floatChannelData?[0]
            else { return false }
            try forEachPlaybackChunk(mic: mic, sys: sys) { mixed in
                buffer.frameLength = AVAudioFrameCount(mixed.count)
                mixed.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: $0.count) }
                try outFile.write(from: buffer)
            }
            return true
        } catch {
            return false
        }
    }

    /// Renames a speaker in both the append-only manifest and saved transcript files,
    /// merges duplicate speakers if another speaker in the same meeting already has that name,
    /// and enrolls their saved WeSpeaker voiceprint so future meetings recognize them automatically.
    /// - Parameter enrollVoiceprint: false keeps the rename local to this session (e.g. far-field
    ///   Ambient audio the user doesn't trust as a Voice ID sample); true (default) enrolls it.
    static func renameSpeaker(
        id: String, speakerId: String, displayName: String, markAsSelf: Bool = false,
        enrollVoiceprint: Bool = true, root: URL = rootDirectory
    ) throws -> MeetingTranscriptDocument? {
        try renameSpeakerFindingSurvivor(
            id: id, speakerId: speakerId, displayName: displayName, markAsSelf: markAsSelf,
            enrollVoiceprint: enrollVoiceprint, root: root)?.doc
    }

    /// `renameSpeaker`, which also says who carries the name now: `speakerId` itself, or the
    /// speaker it was joined to. Somebody else may be shown under the same name, so this cannot be
    /// found out from the transcript afterwards.
    static func renameSpeakerFindingSurvivor(
        id: String, speakerId: String, displayName: String, markAsSelf: Bool = false,
        enrollVoiceprint: Bool = true, root: URL = rootDirectory
    ) throws -> (doc: MeetingTranscriptDocument, survivorId: String)? {
        let dir = sessionDirectory(id: id, root: root)
        let clean = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return loadTranscript(in: dir).map { ($0, speakerId) } }
        var survivorId = speakerId
        try appendManifestEvent(.speakerRenamed(speakerId: speakerId, displayName: clean), in: dir)
        guard var doc = loadTranscript(in: dir) else { return nil }
        let mine = SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root))
        // Yap's own guess, which this name confirms or corrects. Not an agent's.
        let guessed = doc.agentSpeakerEdits?[speakerId] == nil ? doc.activeSuggestion(for: speakerId)?.assumedName : nil

        // Capture embedding BEFORE any speaker merge removes `speakerId` from `doc.speakers`.
        let emb =
            doc.speakers.first(where: { $0.id == speakerId })?.embedding
            ?? loadSpeakerEmbeddings(in: dir)[speakerId]

        // If another speaker in this meeting already has the same resolved name, merge into them
        // so the meeting never ends up with duplicate speaker chips for the same person.
        // A name an agent gave and nobody confirmed is not one: joining it would confirm it unseen.
        if let targetIdx = doc.speakers.firstIndex(where: {
            $0.id != speakerId && doc.resolvedLabel(for: $0.id).caseInsensitiveCompare(clean) == .orderedSame
                && doc.agentSpeakerEdits?[$0.id]?.kind != .assign
        }), let sourceIdx = doc.speakers.firstIndex(where: { $0.id == speakerId }) {
            let targetId = doc.speakers[targetIdx].id
            let source = doc.speakers[sourceIdx]
            survivorId = targetId
            doc.speakers[targetIdx].displayName = clean
            doc.speakers[targetIdx].totalSpeakingSeconds += source.totalSpeakingSeconds
            doc.speakers[targetIdx].turnCount += source.turnCount
            doc.speakers[targetIdx].wordCount += source.wordCount
            // "Me" corrected to Visitor means that voice was never you: the mark only comes along
            // under your own name. A call's microphone channel is you under any name.
            let callMic = !doc.isAmbient && (speakerId == "YOU" || targetId == "YOU")
            let staysYou = source.isYou
                && (callMic || !SpeakerVoiceprintStore.isSomebodyElse(clean, than: mine))
            doc.speakers[targetIdx].isYou = doc.speakers[targetIdx].isYou || markAsSelf || staysYou
            doc.speakers.remove(at: sourceIdx)
            doc.speakerRenames[targetId] = clean
            doc.speakerRenames.removeValue(forKey: speakerId)
            doc.clearMatchState(for: targetId)
            // The surviving speaker carries the user's decision.
            try appendManifestEvent(.speakerRenamed(speakerId: targetId, displayName: clean), in: dir)

            for i in doc.segments.indices where doc.segments[i].speakerId == speakerId {
                doc.segments[i].speakerId = targetId
                doc.segments[i].speakerLabel = clean
                for w in doc.segments[i].words.indices {
                    doc.segments[i].words[w].speakerId = targetId
                }
            }
            for i in doc.segments.indices where doc.segments[i].speakerId == targetId {
                doc.segments[i].speakerLabel = clean
            }
            for i in doc.segments.indices {
                doc.segments[i].relabelOverlap { $0 == speakerId ? targetId : $0 }
            }
        } else {
            doc.speakerRenames[speakerId] = clean
            for i in doc.speakers.indices where doc.speakers[i].id == speakerId {
                doc.speakers[i].displayName = clean
                if markAsSelf {
                    doc.speakers[i].isYou = true
                } else if doc.isAmbient || (mine != nil && speakerId != "YOU"),
                          SpeakerVoiceprintStore.isSomebodyElse(clean, than: mine) {
                    // Somebody else was taken for you. (A call's microphone channel stays you:
                    // naming it is how you name yourself there.)
                    doc.speakers[i].isYou = false
                }
            }
            for i in doc.segments.indices where doc.segments[i].speakerId == speakerId {
                doc.segments[i].speakerLabel = clean
            }
        }
        // A name the user gave (or confirmed) is final: no `?`, no "unknown" left behind.
        doc.clearMatchState(for: speakerId)
        try saveTranscript(doc, in: dir)
        if let guessed { PeopleVoicesStore(root: root).note(guessed, answeredWith: clean, voice: "\(id):\(speakerId)") }
        if enrollVoiceprint && !doc.mixedVoiceIDs.contains(speakerId) {
            enrollRenamedSpeakerVoiceprint(
                name: clean, embedding: emb, markAsSelf: markAsSelf,
                sourceLabel: doc.title, meetingId: doc.id, speakerId: speakerId, root: root)
        }
        return (doc, survivorId)
    }

    /// "This is nobody I know": drops the speaker's name and any `?` guess, restores the
    /// `Speaker N` placeholder, and records the decision (manifest + transcript) so later slice
    /// commits and re-transcriptions never guess this speaker again. Voice IDs are untouched.
    @discardableResult
    static func markSpeakerUnknown(speakerId: String, in dir: URL) -> MeetingTranscriptDocument? {
        guard var doc = loadTranscript(in: dir), doc.speakers.contains(where: { $0.id == speakerId }) else {
            return loadTranscript(in: dir)
        }
        if doc.agentSpeakerEdits?[speakerId] == nil, let guessed = doc.activeSuggestion(for: speakerId)?.assumedName {
            PeopleVoicesStore(root: dir.deletingLastPathComponent())
                .note(guessed, answeredWith: nil, voice: "\(doc.id):\(speakerId)")
        }
        try? appendManifestEvent(.speakerMarkedUnknown(speakerId: speakerId), in: dir)
        doc.applyUnknownDecision(for: speakerId)
        try? saveTranscript(doc, in: dir)
        return doc
    }

    /// Enrolls a renamed speaker's voiceprint across meetings when the user gave a real person
    /// name (not a generic "Speaker 1" or "You").
    static func enrollRenamedSpeakerVoiceprint(
        name clean: String,
        embedding emb: [Float]?,
        markAsSelf: Bool,
        sourceLabel: String,
        meetingId: String,
        speakerId: String,
        root: URL = rootDirectory
    ) {
        let lower = clean.lowercased()
        let isGeneric = lower == "you" || MeetingSpeaker.isUnnamedLabel(clean)
        // Not a name either, of whoever is in a sealed conversation.
        guard !isGeneric, !AmbientVoiceTraces.isSealed(meetingId, root: root) else { return }
        if markAsSelf {
            if let emb, !emb.isEmpty {
                SpeakerVoiceprintStore.upsertSelfSample(
                    name: clean, embedding: emb, label: sourceLabel, meetingId: meetingId, speakerId: speakerId, root: root)
            } else {
                SpeakerVoiceprintStore.markSelfProfile(name: clean, root: root)
            }
        } else if let emb, !emb.isEmpty {
            SpeakerVoiceprintStore.enroll(
                name: clean,
                embedding: emb,
                sourceLabel: sourceLabel,
                meetingId: meetingId,
                speakerId: speakerId,
                root: root)
        } else {
            SpeakerVoiceprintStore.ensureProfile(
                name: clean, ambientSessionId: AmbientVoiceTraces.mark(meetingId, root: root) == true ? meetingId : nil, root: root)
        }
    }

    struct MeetingSpeakerEmbeddingCandidate: Identifiable, Equatable, Sendable {
        var id: String { "\(meetingId)::\(speakerId)" }
        let meetingId: String
        let meetingTitle: String
        let createdAt: String
        let speakerId: String
        let speakerLabel: String
        let speakingSeconds: Double
        let embedding: [Float]
    }

    /// Lists speakers across saved meetings that have WeSpeaker embeddings available to attach
    /// as additional voice signature samples to a speaker profile.
    static func availableSpeakerEmbeddingCandidates(
        root: URL = rootDirectory
    ) -> [MeetingSpeakerEmbeddingCandidate] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [MeetingSpeakerEmbeddingCandidate] = []
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let doc = loadTranscript(in: dir)
            else { continue }
            let savedEmbs = loadSpeakerEmbeddings(in: dir)
            let mixed = doc.mixedVoiceIDs
            for spk in doc.speakers where !mixed.contains(spk.id) {
                let raw = spk.embedding ?? savedEmbs[spk.id]
                guard let raw, !raw.isEmpty else { continue }
                out.append(MeetingSpeakerEmbeddingCandidate(
                    meetingId: doc.id,
                    meetingTitle: doc.title,
                    createdAt: doc.createdAt,
                    speakerId: spk.id,
                    speakerLabel: doc.resolvedLabel(for: spk.id),
                    speakingSeconds: spk.totalSpeakingSeconds,
                    embedding: raw
                ))
            }
        }
        return out.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.speakingSeconds > $1.speakingSeconds
        }
    }

    // MARK: - Retroactive Voiceprint Repair, Backfill & Matching

    struct RetroactiveMatchSummary: Equatable, Sendable {
        var repairedEmbeddingsSessions: Int = 0
        var backfilledSamples: Int = 0
        var updatedSessions: Int = 0
        var newlyLabeledSpeakers: Int = 0
        var newlySuggestedSpeakers: Int = 0
    }

    /// Repairs any legacy 512-d Metal-padded WeSpeaker embeddings across saved meetings back to
    /// normalized 256-d vectors in both `transcript.json` and `speaker_embeddings.json`.
    @discardableResult
    static func repairPaddedEmbeddings(root: URL = rootDirectory) -> Int {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var repaired = 0
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            var dirTouched = false
            if var doc = loadTranscript(in: dir) {
                var docChanged = false
                for i in doc.speakers.indices {
                    if let emb = doc.speakers[i].embedding, emb.count == SpeakerVoiceprintStore.weSpeakerDimension * 2 {
                        let fixed = SpeakerVoiceprintStore.normalize(emb)
                        if !fixed.isEmpty {
                            doc.speakers[i].embedding = fixed
                            docChanged = true
                        }
                    }
                }
                if docChanged {
                    try? saveTranscript(doc, in: dir)
                    dirTouched = true
                }
            }
            let saved = loadSpeakerEmbeddings(in: dir)
            if saved.values.contains(where: { $0.count == SpeakerVoiceprintStore.weSpeakerDimension * 2 }) {
                var fixedMap: [String: [Float]] = [:]
                for (k, v) in saved {
                    let norm = SpeakerVoiceprintStore.normalize(v)
                    if !norm.isEmpty { fixedMap[k] = norm }
                }
                saveSpeakerEmbeddings(fixedMap, in: dir)
                dirTouched = true
            }
            if dirTouched { repaired += 1 }
        }
        return repaired
    }

    /// The names the user gave, by speaker. Each speaker's own latest decision counts: a rename
    /// sets the name, "unknown" (or a placeholder) takes it away.
    static func manualSpeakerNames(in dir: URL) -> [String: String] {
        var names: [String: String] = [:]
        for event in readManifest(in: dir) {
            switch event {
            case .speakerRenamed(let id, let name):
                names[id] = MeetingSpeaker.isUnnamedLabel(name) ? nil : name
            case .speakerMarkedUnknown(let id):
                names[id] = nil
            default:
                break
            }
        }
        return names
    }

    /// Backfills `voiceprints.json` from speakers already manually labeled in saved meetings
    /// (recovering samples previously skipped due to the 512-d bug).
    @discardableResult
    static func backfillVoiceprintsFromLabeledSessions(root: URL = rootDirectory) -> Int {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var added = 0
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let doc = loadTranscript(in: dir)
            else { continue }
            let savedEmbs = loadSpeakerEmbeddings(in: dir)
            let mixed = doc.mixedVoiceIDs
            // Ambient names speakers by itself, and a wrong match must not become a Voice ID
            // sample: only what the user said about this very speaker counts.
            let manual = doc.isAmbient ? manualSpeakerNames(in: dir) : [:]
            for spk in doc.speakers where !mixed.contains(spk.id) {
                if doc.activeSuggestion(for: spk.id) != nil { continue }
                let label = doc.resolvedLabel(for: spk.id).trimmingCharacters(in: .whitespacesAndNewlines)
                if doc.isAmbient, manual[spk.id]?.caseInsensitiveCompare(label) != .orderedSame { continue }
                guard !label.isEmpty, label.lowercased() != "you", !MeetingSpeaker.isUnnamedLabel(label) else { continue }
                guard let raw = spk.embedding ?? savedEmbs[spk.id], !raw.isEmpty else { continue }
                let unit = SpeakerVoiceprintStore.normalize(raw)
                guard !unit.isEmpty else { continue }
                added += SpeakerVoiceprintStore.enrollTurnSamples(
                    name: label,
                    embeddings: [unit],
                    sourceLabel: doc.title,
                    meetingId: doc.id,
                    speakerId: spk.id,
                    markAsSelf: spk.isYou,
                    root: root
                )
            }
        }
        return added
    }

    /// Retroactively matches unnamed (or still-unsure `?`) speakers across all saved meetings and
    /// Ambient episodes against the latest `voiceprints.json`, strictly preserving manual renames
    /// and explicit "Mark as Unknown" decisions.
    @discardableResult
    static func retroactivelyMatchSavedSessions(
        sensitivity: SpeakerMatchSensitivity = .balanced,
        excludingSessionId: String? = nil,
        root: URL = rootDirectory
    ) -> RetroactiveMatchSummary {
        var summary = RetroactiveMatchSummary()
        let enrolled = SpeakerVoiceprintStore.load(root: root).filter(\.hasVoiceprint)
        guard !enrolled.isEmpty else { return summary }

        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return summary }

        let selfNames = Set(enrolled.filter(\.isSelfProfile).map { $0.name.lowercased() })

        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  var doc = loadTranscript(in: dir)
            else { continue }
            if let excluded = excludingSessionId, doc.id == excluded { continue }

            let savedEmbs = loadSpeakerEmbeddings(in: dir)
            var manifestUnknown: Set<String> = []
            var manifestRenamed: Set<String> = []
            for event in readManifest(in: dir) {
                switch event {
                case .speakerRenamed(let sid, let name):
                    manifestUnknown.remove(sid)
                    if !MeetingSpeaker.isUnnamedLabel(name) {
                        manifestRenamed.insert(sid)
                    } else {
                        manifestRenamed.remove(sid)
                    }
                case .speakerMarkedUnknown(let sid):
                    manifestUnknown.insert(sid)
                    manifestRenamed.remove(sid)
                default:
                    break
                }
            }
            let docUnknown = Set((doc.speakerMatchDecisions ?? [:]).compactMap { $0.value == .unknown ? $0.key : nil })
            let unknownIds = docUnknown.union(manifestUnknown).union(doc.mixedVoiceIDs)
            let suggestionKeys = Set((doc.speakerSuggestions ?? [:]).keys)
            let manualRenamed = manifestRenamed.subtracting(suggestionKeys)

            var guessable: [String: [Float]] = [:]
            for spk in doc.speakers {
                guard !spk.isYou, spk.id != "YOU", !unknownIds.contains(spk.id) else { continue }
                if manualRenamed.contains(spk.id) { continue }
                let label = doc.resolvedLabel(for: spk.id)
                let isUnnamed = MeetingSpeaker.isUnnamedLabel(label)
                let isUnsure = doc.activeSuggestion(for: spk.id) != nil
                guard isUnnamed || isUnsure else { continue }
                if let raw = spk.embedding ?? savedEmbs[spk.id], !raw.isEmpty {
                    let norm = SpeakerVoiceprintStore.normalize(raw)
                    if !norm.isEmpty { guessable[spk.id] = norm }
                }
            }
            guard !guessable.isEmpty else { continue }

            let isAmbientLike = doc.isAmbient || doc.captureMode == .singleMic
            let matches = SpeakerVoiceprintStore.matchDetailed(
                embeddings: guessable,
                against: enrolled,
                sensitivity: sensitivity,
                allowDuplicateUnsureSuggestions: isAmbientLike,
                ambientSelfEvidence: doc.isAmbient
                    ? AmbientSelfEvidence.bySpeaker(in: doc.segments, log: doc.ambientPresence) : nil
            )

            let beforeRenames = doc.speakerRenames
            let beforeSuggestions = doc.speakerSuggestions ?? [:]
            var renames = doc.speakerRenames
            var suggestions = beforeSuggestions
            var before = doc
            let originals = Dictionary(uniqueKeysWithValues: guessable.keys.map { ($0, doc.placeholderLabel(for: $0)) })

            let confidentIds = MeetingTranscriptDocument.applyMatches(
                matches,
                guessed: Set(guessable.keys),
                originalLabels: originals,
                renames: &renames,
                suggestions: &suggestions
            )

            guard renames != beforeRenames || suggestions != beforeSuggestions else { continue }

            doc.speakerRenames = renames
            doc.speakerSuggestions = suggestions.isEmpty ? nil : suggestions
            // A guess that was taken back leaves no trace of the name: `Speaker N` returns.
            var placeholders: [String: String] = [:]
            for sid in guessable.keys.sorted() where beforeRenames[sid] != nil && renames[sid] == nil {
                let placeholder = before.placeholderLabel(for: sid)
                placeholders[sid] = placeholder
                before.speakerRenames[sid] = nil
                for i in before.speakers.indices where before.speakers[i].id == sid {
                    before.speakers[i].displayName = placeholder
                }
            }
            for i in doc.speakers.indices {
                let sid = doc.speakers[i].id
                if let newName = renames[sid] {
                    doc.speakers[i].displayName = newName
                    if confidentIds.contains(sid), selfNames.contains(newName.lowercased()) {
                        doc.speakers[i].isYou = true
                    }
                } else if let placeholder = placeholders[sid] {
                    doc.speakers[i].displayName = placeholder
                }
            }
            for i in doc.segments.indices {
                let sid = doc.segments[i].speakerId
                if let newName = renames[sid] {
                    doc.segments[i].speakerLabel = newName
                } else if let placeholder = placeholders[sid], !doc.segments[i].isPeerMuted {
                    doc.segments[i].speakerLabel = placeholder
                }
            }

            if (try? saveTranscript(doc, in: dir)) != nil {
                summary.updatedSessions += 1
                summary.newlyLabeledSpeakers += confidentIds.count
                summary.newlySuggestedSpeakers += matches.unsure.count
            }
        }
        return summary
    }

    /// Returns true if the session directory still has any playable audio on disk that SenseVoice
    /// can scan for mood tags.
    static func hasReadableAudio(in dir: URL) -> Bool {
        let fm = FileManager.default
        let names = ["audio.m4a", "audio.wav", "mic.m4a", "mic.wav", "sys.m4a", "sys.wav", "voices.m4a"]
        return names.contains { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// Marks completed sessions whose audio has already been removed from disk as mood-scanned at
    /// `currentMoodScanVersion` so they never stay stuck in Vibes' "N meetings haven't been read"
    /// banner across repeated clicks of "Scan now".
    @discardableResult
    static func retireAudiolessSessionsFromMoodScan(root: URL = rootDirectory) -> Int {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var retired = 0
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !isSessionLocked(dir),
                  !AmbientVault.isSessionEncrypted(in: dir),
                  var doc = loadTranscript(in: dir),
                  doc.status != .recording,
                  doc.status != .finalizing,
                  (doc.moodScanVersion ?? 0) < MeetingTranscriptDocument.currentMoodScanVersion,
                  !hasReadableAudio(in: dir)
            else { continue }
            doc.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion
            if (try? saveTranscript(doc, in: dir)) != nil {
                retired += 1
            }
        }
        return retired
    }

    /// Propagates a speaker profile rename across all saved meeting transcripts on disk.
    @discardableResult
    static func propagateSpeakerProfileRename(
        from oldName: String,
        to newName: String,
        root: URL = rootDirectory
    ) -> Int {
        let oldClean = oldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let newClean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldClean.isEmpty, !newClean.isEmpty,
              oldClean.caseInsensitiveCompare(newClean) != .orderedSame
        else { return 0 }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var updatedCount = 0
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  var doc = loadTranscript(in: dir)
            else { continue }
            var changed = false
            var matchedSpeakerIds: Set<String> = []
            for i in doc.speakers.indices {
                let resolved = doc.resolvedLabel(for: doc.speakers[i].id)
                if resolved.caseInsensitiveCompare(oldClean) == .orderedSame {
                    matchedSpeakerIds.insert(doc.speakers[i].id)
                    doc.speakers[i].displayName = newClean
                    doc.speakerRenames[doc.speakers[i].id] = newClean
                    changed = true
                }
            }
            for i in doc.segments.indices {
                if matchedSpeakerIds.contains(doc.segments[i].speakerId)
                    || doc.segments[i].speakerLabel.caseInsensitiveCompare(oldClean) == .orderedSame
                {
                    doc.segments[i].speakerLabel = newClean
                    changed = true
                }
            }
            if changed {
                // Renaming a profile doesn't confirm the speakers Ambient matched to it.
                let manual = doc.isAmbient ? manualSpeakerNames(in: dir) : nil
                for spkId in matchedSpeakerIds where manual == nil || manual?[spkId] != nil {
                    try? appendManifestEvent(.speakerRenamed(speakerId: spkId, displayName: newClean), in: dir)
                }
                try? saveTranscript(doc, in: dir)
                updatedCount += 1
            }
        }
        return updatedCount
    }

    /// Returns all saved meetings in which a speaker with `speakerName` appears (newest first).
    static func meetingsFeaturingSpeaker(
        named speakerName: String,
        root: URL = rootDirectory
    ) -> [MeetingSessionRecord] {
        let target = speakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return [] }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var matches: [MeetingSessionRecord] = []
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let doc = loadTranscript(in: dir)
            else { continue }
            let appears = doc.speakers.contains {
                doc.resolvedLabel(for: $0.id).caseInsensitiveCompare(target) == .orderedSame
            }
            if appears {
                matches.append(summaryRecord(for: doc, directoryPath: dir.path))
            }
        }
        return matches.sorted { $0.createdAt > $1.createdAt }
    }

    static func saveSpeakerEmbeddings(_ embeddings: [String: [Float]], in sessionDir: URL) {
        guard !embeddings.isEmpty, !AmbientVault.refusesPlaintext("voiceprint file", in: sessionDir) else { return }
        if let data = try? JSONEncoder().encode(embeddings) {
            try? SessionFolder(sessionDir).write(data, to: "embeddings.json")
        }
    }

    static func loadSpeakerEmbeddings(in sessionDir: URL) -> [String: [Float]] {
        let url = sessionDir.appendingPathComponent("embeddings.json")
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: [Float]].self, from: data)
        else { return [:] }
        return map
    }

    /// Renames a saved meeting's title in `transcript.json`, `transcript.md`, and `title.txt`.
    static func renameTitle(
        id: String, title: String, root: URL = rootDirectory
    ) throws -> MeetingTranscriptDocument? {
        let dir = sessionDirectory(id: id, root: root)
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return loadTranscript(in: dir) }
        saveTitleOverride(clean, in: dir)
        guard var doc = loadTranscript(in: dir) else { return nil }
        doc.title = clean
        doc.titleSource = .user
        try saveTranscript(doc, in: dir)
        return doc
    }

    /// Loads user-jotted scratchpad notes (`notes.md`) for a meeting session, if any.
    static func loadNotes(in sessionDir: URL) -> String {
        let url = sessionDir.appendingPathComponent("notes.md")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// Atomically saves user-jotted scratchpad notes (`notes.md`) for a meeting session.
    static func saveNotes(_ notes: String, in sessionDir: URL) {
        guard !AmbientVault.refusesPlaintext("note", in: sessionDir),
              let folder = try? openedFolder(sessionDir)
        else { return }
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try? folder.remove("notes.md")
        } else {
            try? folder.write(Data(notes.utf8), to: "notes.md")
        }
        // Keep `summary.json` search index in sync with updated notes.
        if let doc = loadTranscript(in: sessionDir) {
            try? saveSummary(summaryRecord(for: doc, directoryPath: sessionDir.path), in: sessionDir)
        }
    }

    static func saveTitleOverride(_ title: String, in sessionDir: URL) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !AmbientVault.refusesPlaintext("title", in: sessionDir) else { return }
        try? SessionFolder(sessionDir).write(Data(clean.utf8), to: "title.txt")
    }

    /// Saves an LLM-generated title to the `title.generated` sidecar (never `title.txt`, which is
    /// reserved for user renames so precedence stays `user > generated > default`).
    static func saveGeneratedTitle(_ generated: MeetingGeneratedTitle, in sessionDir: URL) {
        guard !AmbientVault.refusesPlaintext("title", in: sessionDir),
              let data = try? JSONEncoder().encode(generated)
        else { return }
        try? SessionFolder(sessionDir).write(data, to: MeetingGeneratedTitle.fileName)
    }

    static func loadGeneratedTitle(in sessionDir: URL) -> MeetingGeneratedTitle? {
        let url = sessionDir.appendingPathComponent(MeetingGeneratedTitle.fileName)
        guard let data = try? Data(contentsOf: url),
              let g = try? JSONDecoder().decode(MeetingGeneratedTitle.self, from: data),
              !g.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return g
    }

    /// Records a generated title for a session that no live writer owns (closed episode or
    /// meeting) and applies it to the transcript unless the user has set their own title.
    @discardableResult
    static func applyGeneratedTitle(
        _ generated: MeetingGeneratedTitle, id: String, root: URL = rootDirectory
    ) -> MeetingTranscriptDocument? {
        let dir = sessionDirectory(id: id, root: root)
        guard FileManager.default.fileExists(atPath: dir.path) else { return nil }
        saveGeneratedTitle(generated, in: dir)
        guard var doc = loadTranscript(in: dir) else { return nil }
        let resolved = AmbientTitlePolicy.resolve(
            user: loadTitleOverride(in: dir), generated: generated, current: doc.title)
        guard resolved.title != doc.title || resolved.source != doc.titleSource else { return doc }
        doc.title = resolved.title
        doc.titleSource = resolved.source
        try? saveTranscript(doc, in: dir)
        return doc
    }

    static func loadTitleOverride(in sessionDir: URL) -> String? {
        let url = sessionDir.appendingPathComponent("title.txt")
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    /// Scans for sessions left unfinished after a crash (`SIGKILL` / power loss) or daemon shutdown,
    /// repairs any truncated 16 kHz Int16 PCM WAV chunk headers to exact whole frames, and returns
    /// the session directories ready for recovery finalization. Never touches actively recording
    /// sessions (protected by both `excludingIds` / `state.json` and `recording.lock`).
    static func recoverInterruptedSessions(
        root: URL = rootDirectory,
        excludingIds: Set<String> = []
    ) -> [URL] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }

        var excluded = excludingIds
        if let liveId = activeDaemonMeetingID() {
            excluded.insert(liveId)
        }

        var recoverable: [URL] = []
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if excluded.contains(dir.lastPathComponent) || isSessionLocked(dir) { continue }
            guard loadTranscript(in: dir) == nil else { continue }
            // A room session upgraded to (or being upgraded to) the host's final package must never
            // be re-finalized from this Mac's partial audio.
            if CollabSessionState.blocksLocalFinalize(dir) { continue }
            let events = readManifest(in: dir)
            guard case .sessionStart(let id, _, _, _, _, _) = events.first else { continue }
            if excluded.contains(id) { continue }
            // Repair any unclosed/truncated WAV headers in mic/, sys/ and streamed peers/<uuid>/(sys/).
            var subDirs = ["mic", "sys"]
            for (peerId, _) in MeetingCollabSessionLayout.peerDirectories(in: dir) {
                subDirs.append("peers/\(peerId)")
                subDirs.append("peers/\(peerId)/sys")
            }
            for sub in subDirs {
                let subDir = dir.appendingPathComponent(sub, isDirectory: true)
                guard let files = try? fm.contentsOfDirectory(at: subDir, includingPropertiesForKeys: nil) else { continue }
                for file in files where file.pathExtension.lowercased() == "wav" {
                    PCM16WAVFile.repairHeaderIfNeeded(at: file)
                }
            }
            recoverable.append(dir)
        }
        return recoverable
    }

    /// One `write(2)` on an `O_APPEND` descriptor: the kernel positions every line atomically, so the
    /// recorder's writer queue and the collab session queue can append to the same manifest
    /// concurrently without a shared lock (and without either ever waiting on the other).
    private static func appendAtomicLine(_ data: Data, to name: String, in sessionDir: URL, sync: Bool) throws {
        try openedFolder(sessionDir).append(data, to: name, sync: sync)
    }

    /// The session's folder, made first when it is not there.
    static func openedFolder(_ sessionDir: URL) throws -> SessionFolder {
        FileManager.default.fileExists(atPath: sessionDir.path)
            ? try SessionFolder(sessionDir) : try SessionFolder.create(at: sessionDir)
    }
}

// MARK: - Crash-Resilient 16 kHz Mono Int16 WAV Chunk Writer/Reader

/// Streams 16 kHz mono Int16 PCM samples directly to disk with bounded memory, updating the
/// RIFF/WAVE header on close and supporting header repair after an unclean `SIGKILL`.
final class PCM16WAVFile {
    static let headerSize = 44
    static let bytesPerSample = 2

    let url: URL
    let sampleRate: Int
    private var handle: FileHandle?
    private(set) var framesWritten: Int64 = 0

    init(creating url: URL, sampleRate: Int = 16_000) throws {
        self.url = url
        self.sampleRate = sampleRate
        // A file already there is emptied only once it is known to be this folder's own.
        let handle = try MeetingStore.openedFolder(url.deletingLastPathComponent())
            .openForUpdating(url.lastPathComponent, create: true)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Self.makeHeader(dataBytes: 0, sampleRate: sampleRate))
        self.handle = handle
    }

    func append(floats: [Float]) throws {
        guard !floats.isEmpty, let handle else { return }
        var pcm = [Int16](repeating: 0, count: floats.count)
        for i in 0..<floats.count {
            let clamped = max(-1.0, min(1.0, floats[i]))
            pcm[i] = Int16((clamped * 32767.0).rounded())
        }
        let data = pcm.withUnsafeBytes { Data($0) }
        try handle.write(contentsOf: data)
        framesWritten += Int64(floats.count)
    }

    /// Appends already-quantized samples verbatim (lossless room PCM from another Mac).
    func append(int16 samples: [Int16]) throws {
        guard !samples.isEmpty, let handle else { return }
        let data = samples.withUnsafeBufferPointer { buf -> Data in
            var out = Data(capacity: buf.count * 2)
            for s in buf { withUnsafeBytes(of: s.littleEndian) { out.append(contentsOf: $0) } }
            return out
        }
        try handle.write(contentsOf: data)
        framesWritten += Int64(samples.count)
    }

    func appendSilence(frames: Int) throws {
        guard frames > 0, let handle else { return }
        let chunk = Data(count: min(frames, 16_000) * Self.bytesPerSample)
        var remaining = frames
        while remaining > 0 {
            let n = min(remaining, 16_000)
            if n == 16_000 {
                try handle.write(contentsOf: chunk)
            } else {
                try handle.write(contentsOf: Data(count: n * Self.bytesPerSample))
            }
            remaining -= n
            framesWritten += Int64(n)
        }
    }

    func close(sync: Bool = true) {
        guard let handle else { return }
        self.handle = nil
        let dataBytes = UInt32(min(Int64(UInt32.max - 36), framesWritten * Int64(Self.bytesPerSample)))
        _ = try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: Self.makeHeader(dataBytes: dataBytes, sampleRate: sampleRate))
        if sync {
            try? handle.synchronize()
        }
        try? handle.close()
    }

    deinit {
        close(sync: false)
    }

    static func makeHeader(dataBytes: UInt32, sampleRate: Int) -> Data {
        var header = Data(capacity: headerSize)
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        let sr = UInt32(sampleRate)
        let byteRate = sr * 2
        header.append(contentsOf: "RIFF".utf8)
        appendU32(36 &+ dataBytes)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // mono
        appendU32(sr)
        appendU32(byteRate)
        appendU16(2) // block align
        appendU16(16) // bits per sample
        header.append(contentsOf: "data".utf8)
        appendU32(dataBytes)
        return header
    }

    /// A recording on disk, as it was found.
    struct Recording: Sendable {
        let frames: Int
        let device: dev_t
        let inode: ino_t
        let wasRepaired: Bool
    }

    /// Opens `name` in an open folder. Throws unless it is a plain file of this user's with no second
    /// name: a link or a shared file may be something else entirely, which must not be read as
    /// sound, and above all not repaired. The caller closes it.
    static func openPlain(_ name: String, in folder: Int32, flags: Int32 = O_RDONLY) throws -> (file: Int32, info: stat) {
        var file: Int32
        // Non-blocking: a pipe in its place would be waited for.
        repeat { file = openat(folder, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } while file < 0 && errno == EINTR
        guard file >= 0 else { throw MeetingAudioTrack.Failure.unreadable(name) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid()
        else {
            Darwin.close(file)
            throw MeetingAudioTrack.Failure.unreadable(name)
        }
        return (file, info)
    }

    /// Looks at one recording, and repairs the header of one that was never closed (Yap was killed):
    /// it gives fewer bytes than there are, and half a sample may follow the last whole one.
    ///
    /// Throws for what cannot be read, was not written by this class, or has lost its end. An empty
    /// file is one Yap was killed over before it wrote anything.
    static func examine(_ name: String, in folder: Int32) throws -> Recording {
        let (file, info) = try openPlain(name, in: folder)
        defer { Darwin.close(file) }
        func recording(_ frames: Int, wasRepaired: Bool = false) -> Recording {
            Recording(frames: frames, device: info.st_dev, inode: info.st_ino, wasRepaired: wasRepaired)
        }
        guard info.st_size > 0 else { return recording(0) }
        let there = Int(info.st_size) - headerSize
        guard let given = dataBytesInHeader(of: file), given <= there else {
            throw MeetingAudioTrack.Failure.unreadable(name)
        }
        let frames = there / bytesPerSample
        let whole = frames * bytesPerSample
        let size = UInt32(min(Int(UInt32.max - 36), whole))
        guard given != Int(size) || whole != there else { return recording(frames) }
        // The sound can be read either way, so a header that cannot be written is no failure.
        guard let (out, now) = try? openPlain(name, in: folder, flags: O_RDWR) else { return recording(frames) }
        defer { Darwin.close(out) }
        guard now.st_dev == info.st_dev, now.st_ino == info.st_ino else {
            throw MeetingAudioTrack.Failure.unreadable(name)
        }
        // It is still being written, and will get its header when it is closed.
        guard now.st_size == info.st_size else { return recording(frames) }
        if whole != there { ftruncate(out, off_t(headerSize + whole)) }
        guard given != Int(size) else { return recording(frames) }
        // Only the two sizes: the rest of the header was right.
        let isWritten = [(UInt32(36) + size, 4), (size, 40)].allSatisfy { value, offset in
            var value = value.littleEndian
            return pwrite(out, &value, 4, off_t(offset)) == 4
        }
        fsync(out)
        return recording(frames, wasRepaired: isWritten)
    }

    /// How many bytes of samples the header says there are. Nil when it is not one `makeHeader` makes.
    private static func dataBytesInHeader(of file: Int32) -> Int? {
        var header = [UInt8](repeating: 0, count: headerSize)
        guard pread(file, &header, headerSize, 0) == headerSize else { return nil }
        var expected = [UInt8](makeHeader(dataBytes: 0, sampleRate: 0))
        // The two sizes, and the rates, are what they are.
        for i in [4..<8, 24..<32, 40..<44].joined() { expected[i] = header[i] }
        guard header == expected else { return nil }
        return header[40..<44].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    /// Repairs the header of a recording that was never closed (see `examine`). Whether it had to.
    /// Leaves alone anything that is not a recording of Yap's.
    @discardableResult
    static func repairHeaderIfNeeded(at url: URL) -> Bool {
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { Darwin.close(folder) }
        return (try? examine(url.lastPathComponent, in: folder))?.wasRepaired ?? false
    }

    /// Reads Float32 samples in `[-1, 1]` from a 16-bit mono WAV file.
    static func readFloats(from url: URL, offsetFrames: Int = 0, maxFrames: Int? = nil) throws -> [Float] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize > UInt64(headerSize) else { return [] }
        let totalFrames = Int((fileSize - UInt64(headerSize)) / UInt64(bytesPerSample))
        guard offsetFrames < totalFrames else { return [] }
        let count = min(maxFrames ?? (totalFrames - offsetFrames), totalFrames - offsetFrames)
        guard count > 0 else { return [] }
        try handle.seek(toOffset: UInt64(headerSize + offsetFrames * bytesPerSample))
        guard let data = try handle.read(upToCount: count * bytesPerSample), !data.isEmpty else { return [] }
        let actualCount = data.count / bytesPerSample
        var out = [Float](repeating: 0, count: actualCount)
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<actualCount {
                out[i] = Float(Int16(littleEndian: samples[i])) * scale
            }
        }
        return out
    }

    /// Reads all sorted 16 kHz mono PCM16 WAV chunks in `directory` into one `[Float]`. Empty when there
    /// are none; throws when there is one that cannot be read. A long recording is better opened as
    /// a `MeetingAudioTrack`.
    static func loadChunksDirectly(in directory: URL) throws -> [Float] {
        try MeetingAudioTrack(wavFilesIn: directory)?.readAll() ?? []
    }
}

// MARK: - Meeting Model Setup Readiness

enum MeetingModelsSetup {
    private static var modelsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FluidAudio/Models", isDirectory: true)
    }

    static var isNemotronDiarizerCached: Bool {
        hasCompiledModel(in: modelsRoot.appendingPathComponent("nemotron-3-diarization", isDirectory: true))
    }

    static var isWeSpeakerCached: Bool {
        hasCompiledModel(in: modelsRoot.appendingPathComponent("speaker-diarization", isDirectory: true))
    }

    static var isFluidProCached: Bool {
        ModelID.fluidPro.isCached
    }

    static var isReady: Bool {
        isNemotronDiarizerCached && isWeSpeakerCached && isFluidProCached
    }

    static var missingComponents: [String] {
        var missing: [String] = []
        if !isNemotronDiarizerCached { missing.append("Nemotron 3 diarizer") }
        if !isWeSpeakerCached { missing.append("WeSpeaker voiceprints") }
        if !isFluidProCached { missing.append("Fluid Speech Pro") }
        return missing
    }

    static func hasCompiledModel(in dir: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path),
              let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
        else { return false }
        for case let url as URL in enumerator {
            if url.pathExtension == "mlmodelc" {
                let dataFile = url.appendingPathComponent("coremldata.bin").path
                if let attrs = try? fm.attributesOfItem(atPath: dataFile),
                   let size = attrs[.size] as? NSNumber,
                   size.int64Value > 0
                {
                    return true
                }
                enumerator.skipDescendants()
            }
        }
        return false
    }
}

// MARK: - Tiered Speaker Auto-Identification

/// How readily an enrolled voice is auto-labeled (`config.speakerMatchSensitivity`).
enum SpeakerMatchSensitivity: String, Codable, CaseIterable, Sendable {
    case strict
    case balanced
    case relaxed

    init(configValue: String) {
        self = SpeakerMatchSensitivity(
            rawValue: configValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .balanced
    }

    /// Cosine at or above which a clear match is labeled with no `?`.
    var confidentCosine: Float {
        switch self {
        case .strict: return 0.72
        case .balanced: return 0.62
        case .relaxed: return 0.56
        }
    }

    /// Bottom of the assumed band: below this the speaker stays `Speaker N`.
    var unsureFloorCosine: Float {
        switch self {
        case .strict: return 0.52
        case .balanced: return 0.40
        case .relaxed: return 0.35
        }
    }

    var label: String {
        switch self {
        case .strict: return "Strict"
        case .balanced: return "Balanced"
        case .relaxed: return "Relaxed"
        }
    }
}

/// An unsure voiceprint guess for one speaker: who Yap assumed, how sure, and the next-best name.
struct SpeakerMatchSuggestion: Codable, Equatable, Sendable {
    var assumedName: String
    /// Human-calibrated 0–99 confidence (see `percent(forCosine:)`).
    var confidencePercent: Int
    var runnerUpName: String?
    var runnerUpPercent: Int?
    /// The placeholder (`Speaker 3`) this speaker had before the guess, to revert to.
    var originalLabel: String?

    init(
        assumedName: String,
        confidencePercent: Int,
        runnerUpName: String? = nil,
        runnerUpPercent: Int? = nil,
        originalLabel: String? = nil
    ) {
        self.assumedName = assumedName
        self.confidencePercent = min(99, max(0, confidencePercent))
        self.runnerUpName = runnerUpName
        self.runnerUpPercent = runnerUpName == nil ? nil : runnerUpPercent.map { min(99, max(0, $0)) }
        self.originalLabel = originalLabel
    }

    /// Maps a voiceprint cosine onto the percent people expect to read: far-field matches score
    /// low in raw cosine but are usually right, so `0.50 → 72%`, `0.62 → 84%`, `0.68 → 90%`,
    /// `0.78 → 98%` (and 99% only for near-identical voices).
    static func percent(forCosine cosine: Float) -> Int {
        let x = Double(cosine)
        guard x.isFinite else { return 0 }
        if x >= 0.90 { return 99 }
        let raw = x >= 0.68
            ? 90 + (x - 0.68) * 80
            : 72 + (x - 0.50) * 100
        return Int(min(98, max(0, raw.rounded())))
    }

    /// Same guess with the placeholder it replaced filled in (kept if already recorded).
    func recordingOriginalLabel(_ label: String?) -> SpeakerMatchSuggestion {
        var copy = self
        if copy.originalLabel == nil, let label, MeetingSpeaker.isUnnamedLabel(label) { copy.originalLabel = label }
        return copy
    }
}

/// An explicit user decision about auto-identifying one speaker.
enum SpeakerMatchDecision: String, Codable, Sendable {
    /// "Mark as Unknown": keep `Speaker N` and never guess this speaker again.
    case unknown
}

extension MeetingTranscriptDocument {
    /// Retires any `?` guess and "unknown" decision for a speaker (they were named or confirmed).
    mutating func clearMatchState(for speakerId: String) {
        speakerSuggestions?[speakerId] = nil
        speakerMatchDecisions?[speakerId] = nil
        agentSpeakerEdits?[speakerId] = nil
        voiceOptOutSpeakers?.removeAll { $0 == speakerId }
    }

    /// Reverts a speaker to their `Speaker N` placeholder and records "don't guess again".
    mutating func applyUnknownDecision(for speakerId: String) {
        let placeholder = placeholderLabel(for: speakerId)
        speakerRenames.removeValue(forKey: speakerId)
        speakerSuggestions?[speakerId] = nil
        agentSpeakerEdits?[speakerId] = nil
        voiceOptOutSpeakers?.removeAll { $0 == speakerId }
        var decisions = speakerMatchDecisions ?? [:]
        decisions[speakerId] = .unknown
        speakerMatchDecisions = decisions
        for i in speakers.indices where speakers[i].id == speakerId {
            speakers[i].displayName = placeholder
            speakers[i].isYou = false
        }
        for i in segments.indices where segments[i].speakerId == speakerId {
            segments[i].speakerLabel = placeholder
        }
    }

    /// Applies tiered voiceprint matches to `renames` / suggestions for the speakers that were
    /// offered for matching (`guessed`): confident names land clean, unsure ones land with a
    /// suggestion, and a speaker whose earlier guess no longer holds goes back to a placeholder.
    /// Returns the ids that matched confidently.
    @discardableResult
    static func applyMatches(
        _ match: SpeakerVoiceprintStore.DetailedMatch,
        guessed: Set<String>,
        originalLabels: [String: String],
        renames: inout [String: String],
        suggestions: inout [String: SpeakerMatchSuggestion]
    ) -> Set<String> {
        var confidentIds: Set<String> = []
        for id in guessed.sorted() {
            if let name = match.confident[id] {
                renames[id] = name
                suggestions[id] = nil
                confidentIds.insert(id)
            } else if let suggestion = match.unsure[id] {
                let original = suggestions[id]?.originalLabel ?? originalLabels[id]
                renames[id] = suggestion.assumedName
                suggestions[id] = suggestion.recordingOriginalLabel(original)
            } else if suggestions[id] != nil {
                // An earlier guess that no longer clears the bar.
                renames[id] = nil
                suggestions[id] = nil
            }
        }
        return confidentIds
    }
}

// MARK: - Cross-Meeting Speaker Voiceprint Memory

/// Persists speaker profiles and L2-normalized WeSpeaker voice centroids (`voiceprints.json`)
/// whenever a user names a speaker in any meeting, powering instant autocomplete when assigning
/// speaker names, profile management/editing, and automatic cross-meeting recognition.
enum SpeakerVoiceprintStore {
    /// The embedding model every current voice sample comes from.
    static let currentModelVersion = "wespeaker-v1"

    struct VoiceSample: Codable, Equatable, Identifiable, Sendable {
        var segmentID: String? = nil
        var id: String
        var label: String
        var meetingId: String?
        var speakerId: String?
        var embedding: [Float]
        var createdAt: String
        /// Embedding model that produced `embedding`; nil in files written before it was recorded
        /// (those are all WeSpeaker v1 — see `resolvedModelVersion`).
        var modelVersion: String?
        /// Display name of the nearby Mac this sample was synced from (nil = recorded here).
        var syncedFrom: String?
        /// How a shared sample arrived (`"collab-room"` for room speaker auto-sync); nil = recorded here.
        var source: String?
        /// The shared room a `"collab-room"` sample came from.
        var roomId: String?
        /// True when `meetingId` is an Ambient conversation. It goes when that is sealed
        /// (`AmbientVoiceTraces`). Nil otherwise, and in samples from before this was noted.
        var fromAmbient: Bool?

        init(
            id: String = UUID().uuidString,
            label: String,
            meetingId: String? = nil,
            speakerId: String? = nil,
            embedding: [Float],
            createdAt: String = ISO8601DateFormatter().string(from: Date()),
            modelVersion: String? = SpeakerVoiceprintStore.currentModelVersion,
            syncedFrom: String? = nil,
            source: String? = nil,
            roomId: String? = nil,
            fromAmbient: Bool? = nil
        ) {
            self.id = id
            self.label = label
            self.meetingId = meetingId
            self.speakerId = speakerId
            self.embedding = embedding
            self.createdAt = createdAt
            self.modelVersion = modelVersion
            self.syncedFrom = syncedFrom
            self.source = source
            self.roomId = roomId
            self.fromAmbient = fromAmbient
        }

        /// True for samples that came from another Mac (Voice ID sync or a shared room).
        var isShared: Bool { syncedFrom != nil || source != nil }

        var resolvedModelVersion: String { modelVersion ?? SpeakerVoiceprintStore.currentModelVersion }
    }

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var role: String?
        var notes: String?
        var colorHex: String?
        var centroid: [Float]
        var samples: [VoiceSample]
        var sampleCount: Int
        var updatedAt: String
        /// True for this Mac's own user ("Your Voice ID"). Nil/false for everyone else.
        var isSelf: Bool?
        /// The Yap Mac (`CollabHello.deviceId`) this person records with in shared rooms.
        var linkedDeviceId: String?
        /// That Mac's display name when it was linked, for display only.
        var linkedDeviceName: String?
        /// The contact this person is (`YapperContact.id`), when the user said so. Known on this Mac
        /// only: no sync and no shared room sends it.
        var linkedYapperID: String?
        /// The Ambient conversation this person was named in, without their voice being kept. When it
        /// is sealed the name goes with it, unless there is more to them by then.
        var ambientSessionId: String?

        var hasVoiceprint: Bool { (!samples.isEmpty || !centroid.isEmpty) && sampleCount > 0 }
        var isSelfProfile: Bool { isSelf == true }

        init(
            id: String = UUID().uuidString,
            name: String,
            role: String? = nil,
            notes: String? = nil,
            colorHex: String? = nil,
            centroid: [Float] = [],
            samples: [VoiceSample] = [],
            sampleCount: Int? = nil,
            updatedAt: String = ISO8601DateFormatter().string(from: Date()),
            isSelf: Bool? = nil,
            linkedDeviceId: String? = nil,
            linkedDeviceName: String? = nil,
            linkedYapperID: String? = nil,
            ambientSessionId: String? = nil
        ) {
            self.id = id
            self.name = name
            self.role = role?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.notes = notes?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.colorHex = SpeakerVoiceprintStore.normalizedHex(colorHex)
            if !samples.isEmpty {
                self.samples = samples
                self.centroid = SpeakerVoiceprintStore.recomputeCentroid(from: samples)
                self.sampleCount = sampleCount ?? samples.count
            } else {
                self.samples = []
                self.centroid = centroid
                self.sampleCount = sampleCount ?? (centroid.isEmpty ? 0 : 1)
            }
            self.updatedAt = updatedAt
            self.isSelf = isSelf == true ? true : nil
            self.linkedDeviceId = linkedDeviceId?.lowercased().nilIfEmpty
            self.linkedDeviceName = linkedDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.linkedYapperID = linkedYapperID?.nilIfEmpty
            self.ambientSessionId = ambientSessionId
        }

        private enum CodingKeys: String, CodingKey {
            case id, name, role, notes, colorHex, centroid, samples, sampleCount, updatedAt, isSelf
            case linkedDeviceId, linkedDeviceName, linkedYapperID, ambientSessionId
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(role, forKey: .role)
            try c.encodeIfPresent(notes, forKey: .notes)
            try c.encodeIfPresent(colorHex, forKey: .colorHex)
            try c.encode(centroid, forKey: .centroid)
            try c.encode(samples, forKey: .samples)
            try c.encode(sampleCount, forKey: .sampleCount)
            try c.encode(updatedAt, forKey: .updatedAt)
            // Written only when true, so files stay byte-identical for everyone else.
            if isSelf == true { try c.encode(true, forKey: .isSelf) }
            try c.encodeIfPresent(linkedDeviceId, forKey: .linkedDeviceId)
            try c.encodeIfPresent(linkedDeviceName, forKey: .linkedDeviceName)
            try c.encodeIfPresent(linkedYapperID, forKey: .linkedYapperID)
            try c.encodeIfPresent(ambientSessionId, forKey: .ambientSessionId)
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let decodedName = try c.decode(String.self, forKey: .name)
            self.name = decodedName
            self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? decodedName.lowercased()
            self.role = try c.decodeIfPresent(String.self, forKey: .role)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.notes = try c.decodeIfPresent(String.self, forKey: .notes)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.colorHex = SpeakerVoiceprintStore.normalizedHex(try c.decodeIfPresent(String.self, forKey: .colorHex))
            let decodedCentroid = try c.decodeIfPresent([Float].self, forKey: .centroid) ?? []
            let decodedUpdated = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
            var decodedSamples = try c.decodeIfPresent([VoiceSample].self, forKey: .samples) ?? []
            if decodedSamples.isEmpty && !decodedCentroid.isEmpty {
                decodedSamples = [
                    VoiceSample(
                        id: "legacy-\(decodedName.lowercased())",
                        label: "Saved meeting sample",
                        embedding: decodedCentroid,
                        createdAt: decodedUpdated
                    )
                ]
            }
            self.samples = decodedSamples
            self.centroid = decodedSamples.isEmpty ? decodedCentroid : SpeakerVoiceprintStore.recomputeCentroid(from: decodedSamples)
            self.sampleCount = decodedSamples.isEmpty
                ? (try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? (decodedCentroid.isEmpty ? 0 : 1))
                : decodedSamples.count
            self.updatedAt = decodedUpdated
            self.isSelf = (try? c.decodeIfPresent(Bool.self, forKey: .isSelf)) == true ? true : nil
            self.linkedDeviceId = (try? c.decodeIfPresent(String.self, forKey: .linkedDeviceId))??.lowercased().nilIfEmpty
            self.linkedDeviceName = (try? c.decodeIfPresent(String.self, forKey: .linkedDeviceName))??.nilIfEmpty
            self.linkedYapperID = (try? c.decodeIfPresent(String.self, forKey: .linkedYapperID))??.nilIfEmpty
            self.ambientSessionId = (try? c.decodeIfPresent(String.self, forKey: .ambientSessionId)) ?? nil
        }
    }

    /// The embedding length a profile already uses (its centroid's, else its first sample's), or
    /// nil for a profile with no voiceprint yet.
    static func embeddingDimension(of entry: Entry) -> Int? {
        if !entry.centroid.isEmpty { return entry.centroid.count }
        return entry.samples.first(where: { !$0.embedding.isEmpty })?.embedding.count
    }

    /// True when `embedding` can join `entry` without mixing embedding spaces: a 192-d CAM++ vector
    /// must never be averaged into (or compared with) a 256-d WeSpeaker voiceprint.
    static func acceptsEmbedding(_ embedding: [Float], into entry: Entry) -> Bool {
        guard !embedding.isEmpty else { return false }
        guard let dim = embeddingDimension(of: entry) else { return true }
        return dim == embedding.count
    }

    static func recomputeCentroid(from samples: [VoiceSample]) -> [Float] {
        guard let dim = samples.first?.embedding.count, dim > 0 else { return [] }
        var sum = [Float](repeating: 0, count: dim)
        var count = 0
        for s in samples where s.embedding.count == dim && s.embedding.allSatisfy(\.isFinite) {
            for i in 0..<dim { sum[i] += s.embedding[i] }
            count += 1
        }
        guard count > 0 else { return [] }
        return normalize(sum)
    }

    static func fileURL(root: URL = MeetingStore.rootDirectory) -> URL {
        root.appendingPathComponent("voiceprints.json")
    }

    /// The enrolled spelling of `typed` when it names an existing voiceprint case-insensitively
    /// (`"hitesh"` → `"Hitesh"`); otherwise `typed`, trimmed. Keeps one person from being stored
    /// under several casings across sessions.
    static func canonicalName(for typed: String, enrolled names: [String]) -> String {
        let clean = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return clean }
        if let match = names.first(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(clean) == .orderedSame
        }) {
            return match.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return clean
    }

    static func load(root: URL = MeetingStore.rootDirectory) -> [Entry] {
        (try? loadThrowing(root: root)) ?? []
    }

    /// `load`, which tells a file that cannot be read from one that is not there. Whoever writes
    /// the profiles back needs to know: taken for empty, everybody in it would be lost.
    static func loadThrowing(root: URL = MeetingStore.rootDirectory) throws -> [Entry] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL(root: root))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let decoded = try JSONDecoder().decode([Entry].self, from: data)
        // Poisoned samples written before the enrollment guard existed are dropped on read (and
        // for good on the next save), so one stray clip can't skew matching in the meantime.
        let entries = pruneOutlierSamples(decoded).entries
        return entries.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// What `change` would make of `entries`, worked out in a private folder and not saved. Throws
    /// when that cannot be done in full: half an answer, saved, would lose the rest.
    static func proposing(_ entries: [Entry], _ change: (_ scratchRoot: URL) throws -> Void) throws -> [Entry] {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-voice-proposal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try saveThrowing(entries, root: scratch)
        try change(scratch)
        return try loadThrowing(root: scratch)
    }

    static func save(_ entries: [Entry], root: URL = MeetingStore.rootDirectory) {
        do {
            try saveThrowing(entries, root: root)
        } catch {
            Log.info("voiceprints: could not be saved (code \((error as NSError).code))")
        }
    }

    /// Writes all profiles in one step. When it throws, the file is as it was.
    static func saveThrowing(_ entries: [Entry], root: URL = MeetingStore.rootDirectory) throws {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(asSaved(entries)).write(to: fileURL(root: root), options: .atomic)
    }

    /// What a save makes of `entries`: no poisoned samples, and at most one profile that is "you".
    static func asSaved(_ entries: [Entry]) -> [Entry] {
        var entries = pruneOutlierSamples(entries).entries
        var seenSelf = false
        for i in entries.indices where entries[i].isSelfProfile {
            if seenSelf { entries[i].isSelf = nil }
            seenSelf = true
        }
        return entries
    }

    /// WeSpeaker embeddings are always 256-d. On `.cpuAndGPU` (off-ANE Ambient workers), CoreML's
    /// WeSpeaker output buffer can arrive 2× stride-padded to 512 floats where `0..<256` is the
    /// real embedding and `256..<512` is Metal padding garbage. Truncating to 256 before
    /// normalization keeps stitching, matching, and enrollment in the same 256-d space.
    static let weSpeakerDimension = 256

    static func sanitizeWeSpeaker(_ raw: [Float]) -> [Float] {
        raw.count == weSpeakerDimension * 2 ? Array(raw.prefix(weSpeakerDimension)) : raw
    }

    /// Empty when there is no usable direction. One NaN or infinite value spoils the whole vector:
    /// dropping it would turn `[1, NaN]` into a perfect match for `[1, 0]`.
    static func normalize(_ v: [Float]) -> [Float] {
        let clean = sanitizeWeSpeaker(v)
        guard !clean.isEmpty, clean.allSatisfy(\.isFinite) else { return [] }
        var sumSq: Float = 0
        for x in clean { sumSq += x * x }
        let norm = sqrt(sumSq)
        guard norm > 1e-6, norm.isFinite else { return [] }
        return clean.map { $0 / norm }
    }

    /// `normalize`, or nil when there is no usable voice.
    static func unit(_ v: [Float]?) -> [Float]? {
        guard let v else { return nil }
        let unit = normalize(v)
        return unit.isEmpty ? nil : unit
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i] }
        return dot.isFinite ? dot : -1
    }

    // MARK: Sample hygiene

    /// A new sample for a profile that already has `>= 2` samples must reach this cosine to the
    /// profile's centroid, or it is treated as someone else's voice (or a bad clip).
    static let outlierEnrollCosine: Float = 0.55
    /// Stored samples (profiles with `>= 3`) scoring below this against the centroid of the other
    /// samples are pruned as poison.
    static let outlierPruneCosine: Float = 0.45

    /// Why `unit` should not join `profile`, or nil when it is fine. Only profiles that already
    /// have `>= 2` samples are guarded (a 1-sample centroid is too thin to judge against). The
    /// reason is logged, so it names nobody.
    static func outlierRejectionReason(_ unit: [Float], profile: Entry, among entries: [Entry]) -> String? {
        guard profile.samples.count >= 2, profile.centroid.count == unit.count else { return nil }
        let own = cosine(unit, profile.centroid)
        if own < outlierEnrollCosine {
            return String(format: "cosine %.2f to its own voiceprint", own)
        }
        for other in entries where other.id != profile.id
            && other.name.caseInsensitiveCompare(profile.name) != .orderedSame
            && other.hasVoiceprint && other.centroid.count == unit.count
        {
            let s = cosine(unit, other.centroid)
            if s > own {
                return String(format: "closer to another profile (%.2f > %.2f)", s, own)
            }
        }
        return nil
    }

    /// Drops clearly poisoned samples: in a profile with `>= 3` samples, the sample furthest from
    /// the centroid of all the others is removed while it scores `< outlierPruneCosine`, never
    /// taking a profile below 2 samples. Centroids are recomputed. Returns how many were removed.
    static func pruneOutlierSamples(_ entries: [Entry]) -> (entries: [Entry], pruned: Int) {
        var out = entries
        var pruned = 0
        for i in out.indices where out[i].samples.count >= 3 {
            var samples = out[i].samples
            var removedAny = false
            while samples.count >= 3 {
                guard let dim = samples.first?.embedding.count, dim > 0,
                      samples.allSatisfy({ $0.embedding.count == dim })
                else { break }
                var sum = [Float](repeating: 0, count: dim)
                for s in samples { for k in 0..<dim { sum[k] += s.embedding[k] } }
                var worst: (index: Int, score: Float)?
                for (j, s) in samples.enumerated() {
                    var rest = sum
                    for k in 0..<dim { rest[k] -= s.embedding[k] }
                    let loo = normalize(rest)
                    guard !loo.isEmpty else { continue }
                    let score = cosine(normalize(s.embedding), loo)
                    if score < (worst?.score ?? .greatestFiniteMagnitude) { worst = (j, score) }
                }
                guard let worst, worst.score < outlierPruneCosine else { break }
                samples.remove(at: worst.index)
                removedAny = true
                pruned += 1
            }
            if removedAny {
                out[i].samples = samples
                out[i].centroid = recomputeCentroid(from: samples)
                out[i].sampleCount = samples.count
            }
        }
        return (out, pruned)
    }

    // MARK: Name casing

    /// Promotes an all-lowercase single-word name to a capitalized one (`hitesh` → `Hitesh`).
    /// Anything with an uppercase letter, more than one word, or non-letters is left exactly as
    /// typed, so `McKenzie`, `DJ`, `iPhone Guy` or `de Vries` are never mangled.
    static func normalizedNameCasing(_ name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.contains(where: \.isWhitespace),
              clean.allSatisfy({ $0.isLetter }), clean == clean.lowercased(), clean != clean.uppercased()
        else { return clean }
        return clean.prefix(1).uppercased() + clean.dropFirst()
    }

    /// The display name a profile keeps when a case-variant of its name comes in: a capitalized
    /// spelling always beats an all-lowercase one; otherwise the newest spelling wins.
    static func preferredDisplayName(existing: String, incoming: String) -> String {
        let inc = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard existing.caseInsensitiveCompare(inc) == .orderedSame else { return normalizedNameCasing(inc) }
        let existingHasUpper = existing.contains(where: \.isUppercase)
        let incomingHasUpper = inc.contains(where: \.isUppercase)
        if existingHasUpper && !incomingHasUpper { return existing }
        return normalizedNameCasing(inc)
    }

    /// Curated indicator colors for configured speaker profiles (`#RRGGBB`).
    static let presetColorHexes: [String] = [
        "#E85A34", // Ember
        "#4794F5", // Cobalt
        "#38BD80", // Emerald
        "#AD75F0", // Violet
        "#EB992E", // Amber
        "#E05C94", // Rose
        "#33B2C2", // Teal
        "#667EEA", // Indigo
        "#84CC16", // Lime
        "#EC4899", // Magenta
    ]

    /// Normalizes a 6-digit hex color string to uppercase `#RRGGBB`, or returns `nil` if invalid/empty.
    static func normalizedHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, s.allSatisfy({ ("0"..."9").contains($0) || ("A"..."F").contains($0) }) else {
            return nil
        }
        return "#\(s)"
    }

    /// Ensures a speaker profile exists (even when a meeting had no WeSpeaker embedding) without
    /// clobbering any existing voiceprint, role, notes, or color.
    @discardableResult
    static func ensureProfile(
        name: String,
        role: String? = nil,
        notes: String? = nil,
        colorHex: String? = nil,
        ambientSessionId: String? = nil,
        root: URL = MeetingStore.rootDirectory
    ) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return load(root: root) }
        let now = ISO8601DateFormatter().string(from: Date())
        let cleanColor = normalizedHex(colorHex)
        var entries = load(root: root)
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            entries[idx].name = preferredDisplayName(existing: entries[idx].name, incoming: clean)
            if let role { entries[idx].role = role.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            if let notes { entries[idx].notes = notes.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            if let cleanColor { entries[idx].colorHex = cleanColor }
            entries[idx].updatedAt = now
        } else {
            entries.append(Entry(
                name: normalizedNameCasing(clean), role: role, notes: notes, colorHex: cleanColor,
                centroid: [], sampleCount: 0, updatedAt: now, ambientSessionId: ambientSessionId))
        }
        save(entries, root: root)
        return load(root: root)
    }

    /// Enrolls a voice signature sample onto a speaker profile (deduplicating per meeting/speaker
    /// pair and recomputing the normalized centroid), preserving any existing role/notes.
    @discardableResult
    static func enroll(
        name: String,
        embedding: [Float],
        sourceLabel: String? = nil,
        meetingId: String? = nil,
        speakerId: String? = nil,
        root: URL = MeetingStore.rootDirectory
    ) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        // Asked while nobody else can change the profiles: sealing forgets what is in them after it
        // has sealed, so a sample is either refused here or forgotten there.
        guard !AmbientVoiceTraces.isSealed(meetingId, root: root), let entries = enrolling(
            name: name, embedding: embedding, sourceLabel: sourceLabel, meetingId: meetingId, speakerId: speakerId,
            fromAmbient: AmbientVoiceTraces.mark(meetingId, root: root), in: load(root: root))
        else { return load(root: root) }
        save(entries, root: root)
        return load(root: root)
    }

    /// `known` with the sample in it, not saved. Nil when it does not belong there.
    static func enrolling(
        name: String, embedding: [Float], sourceLabel: String?, meetingId: String?, speakerId: String?,
        fromAmbient: Bool?, in known: [Entry]
    ) -> [Entry]? {
        let unit = normalize(embedding)
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unit.isEmpty, !clean.isEmpty else { return nil }
        let now = ISO8601DateFormatter().string(from: Date())
        let label = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Meeting sample"
        let sample = VoiceSample(
            label: label,
            meetingId: meetingId,
            speakerId: speakerId,
            embedding: unit,
            createdAt: now,
            fromAmbient: fromAmbient
        )

        var entries = known
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            guard acceptsEmbedding(unit, into: entries[idx]) else {
                Log.info("voiceprints: skipped a \(unit.count)-d sample (profile uses \(embeddingDimension(of: entries[idx]) ?? 0)-d)")
                return nil
            }
            var samples = entries[idx].samples
            let dupIdx = meetingId.flatMap { mid in
                speakerId.flatMap { sid in samples.firstIndex(where: { $0.meetingId == mid && $0.speakerId == sid }) }
            }
            var reference = entries[idx]
            if let dupIdx {
                reference.samples.remove(at: dupIdx)
                reference.centroid = recomputeCentroid(from: reference.samples)
            }
            if let reason = outlierRejectionReason(unit, profile: reference, among: entries) {
                Log.info("voiceprints: rejected an outlier sample (\(reason))")
                return nil
            }
            if let dupIdx {
                samples[dupIdx].embedding = unit
                samples[dupIdx].label = label
                samples[dupIdx].fromAmbient = fromAmbient
                samples[dupIdx].createdAt = now
            } else {
                // Keep up to 24 distinct voice samples per speaker so matching stays instant.
                if samples.count >= maxSamplesPerProfile { samples.removeFirst() }
                samples.append(sample)
            }
            entries[idx].name = preferredDisplayName(existing: entries[idx].name, incoming: clean)
            entries[idx].samples = samples
            entries[idx].centroid = recomputeCentroid(from: samples)
            entries[idx].sampleCount = samples.count
            entries[idx].updatedAt = now
        } else {
            entries.append(Entry(name: normalizedNameCasing(clean), samples: [sample], updatedAt: now))
        }
        return entries
    }

    /// Enrolls multiple turn-level voice embeddings for `name` from one meeting, deduplicating
    /// near-identical samples (cosine ≥ 0.94) so the 24-sample budget captures diverse prosody,
    /// volume, and mic distance for sharper future recognition.
    @discardableResult
    static func enrollTurnSamples(
        name: String,
        embeddings: [[Float]],
        segmentIDs: [String]? = nil,
        sourceLabel: String? = nil,
        meetingId: String,
        speakerId: String,
        markAsSelf: Bool = false,
        duplicateCosine: Float = 0.94,
        root: URL = MeetingStore.rootDirectory
    ) -> Int {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.lowercased() != "you", !MeetingSpeaker.isUnnamedLabel(clean) else { return 0 }
        let units = embeddings.map { normalize($0) }
        if let segmentIDs, segmentIDs.count != units.count { return 0 }
        guard !units.isEmpty, !AmbientVoiceTraces.isSealed(meetingId, root: root) else { return 0 }
        let fromAmbient = AmbientVoiceTraces.mark(meetingId, root: root)

        var entries = load(root: root)
        let now = ISO8601DateFormatter().string(from: Date())
        let baseLabel = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Meeting sample"
        var added = 0

        let idx: Int
        if let existing = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            idx = existing
        } else {
            entries.append(Entry(name: normalizedNameCasing(clean), samples: [], updatedAt: now, isSelf: markAsSelf ? true : nil))
            idx = entries.count - 1
        }
        if markAsSelf { entries[idx].isSelf = true }

        var samples = entries[idx].samples
        for (i, unit) in units.enumerated() where !unit.isEmpty {
            guard acceptsEmbedding(unit, into: entries[idx]) else { continue }
            let isDup = samples.contains { existing in
                existing.embedding.count == unit.count && cosine(existing.embedding, unit) >= duplicateCosine
            }
            if isDup { continue }
            var reference = entries[idx]
            reference.samples = samples
            reference.centroid = recomputeCentroid(from: samples)
            if let reason = outlierRejectionReason(unit, profile: reference, among: entries) {
                Log.info("voiceprints: rejected an outlier turn sample (\(reason))")
                continue
            }
            var sample = VoiceSample(
                label: "\(baseLabel) (clip \(i + 1))",
                meetingId: meetingId,
                speakerId: "\(speakerId)#t\(i)",
                embedding: unit,
                createdAt: now,
                fromAmbient: fromAmbient
            )
            sample.segmentID = segmentIDs?[i]
            if samples.count >= 24 {
                if let sharedIdx = samples.firstIndex(where: { $0.source == "collab-room" }) {
                    samples.remove(at: sharedIdx)
                } else {
                    samples.removeFirst()
                }
            }
            samples.append(sample)
            added += 1
        }

        if added > 0 {
            entries[idx].name = preferredDisplayName(existing: entries[idx].name, incoming: clean)
            entries[idx].samples = samples
            entries[idx].centroid = recomputeCentroid(from: samples)
            entries[idx].sampleCount = samples.count
            entries[idx].updatedAt = now
            save(entries, root: root)
        }
        return added
    }

    /// Removes one individual voice signature sample from a speaker profile and recomputes centroid.
    @discardableResult
    static func removeVoiceSample(
        from name: String,
        sampleId: String,
        root: URL = MeetingStore.rootDirectory
    ) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var entries = load(root: root)
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            entries[idx].samples.removeAll { $0.id == sampleId }
            entries[idx].centroid = recomputeCentroid(from: entries[idx].samples)
            entries[idx].sampleCount = entries[idx].samples.count
            entries[idx].updatedAt = ISO8601DateFormatter().string(from: Date())
            save(entries, root: root)
        }
        return load(root: root)
    }

    /// Says which contact a person is, or with nil that they are none. One contact is one person. Neither
    /// the voice nor its date changes, so nothing is synced because of it. `known` is every ID the contact
    /// has or had (`YapperContact.allIDs`): whoever is linked to any of them no longer is.
    static func linkYapperID(
        _ yapperID: String?, toProfile id: String, known: [String] = [], root: URL = MeetingStore.rootDirectory
    ) throws {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        var entries = try loadThrowing(root: root)
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let before = entries.map(\.linkedYapperID), theirs = Set(known + [yapperID].compactMap { $0 })
        for other in entries.indices where entries[other].linkedYapperID.map(theirs.contains) == true {
            entries[other].linkedYapperID = nil
        }
        entries[index].linkedYapperID = yapperID
        guard entries.map(\.linkedYapperID) != before else { return }
        try saveThrowing(entries, root: root)
    }

    /// Several at once, as the contact book has them: people who are a contact, and people who are none any
    /// more. Whether anything was changed. Neither a voice nor its date changes, so nothing is synced because of it.
    @discardableResult
    static func setYapperLinks(link: [String: String], unlink: Set<String>, root: URL = MeetingStore.rootDirectory) throws -> Bool {
        guard !link.isEmpty || !unlink.isEmpty else { return false }
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        var entries = try loadThrowing(root: root)
        let before = entries.map(\.linkedYapperID), theirs = Set(link.values)
        for index in entries.indices {
            // A contact is one person: whoever else was them no longer is.
            if unlink.contains(entries[index].id) || entries[index].linkedYapperID.map(theirs.contains) == true { entries[index].linkedYapperID = nil }
        }
        for index in entries.indices { if let contact = link[entries[index].id] { entries[index].linkedYapperID = contact } }
        guard entries.map(\.linkedYapperID) != before else { return false }
        try saveThrowing(entries, root: root)
        return true
    }

    /// Updates a saved speaker's profile (name, role, notes, color). If `newName` matches another existing
    /// profile, merges both profiles and all their voice signature samples cleanly.
    @discardableResult
    static func updateProfile(
        oldName: String,
        newName: String,
        role: String?,
        notes: String?,
        colorHex: String? = nil,
        updateColor: Bool = false,
        propagateToMeetings: Bool = true,
        root: URL = MeetingStore.rootDirectory
    ) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let oldClean = oldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let newClean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldClean.isEmpty, !newClean.isEmpty else { return load(root: root) }
        let cleanRole = role?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanColor = normalizedHex(colorHex)
        let now = ISO8601DateFormatter().string(from: Date())

        var entries = load(root: root)
        guard let srcIdx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(oldClean) == .orderedSame }) else {
            return ensureProfile(name: newClean, role: cleanRole, notes: cleanNotes, colorHex: cleanColor, root: root)
        }
        var updated = entries[srcIdx]
        updated.name = normalizedNameCasing(newClean)
        updated.role = cleanRole
        updated.notes = cleanNotes
        if updateColor {
            updated.colorHex = cleanColor
        } else if let cleanColor {
            updated.colorHex = cleanColor
        }
        updated.updatedAt = now

        // Merge cleanly if renaming into an already-existing different speaker profile.
        if let dstIdx = entries.firstIndex(where: {
            $0.name.caseInsensitiveCompare(newClean) == .orderedSame
                && $0.name.caseInsensitiveCompare(oldClean) != .orderedSame
        }) {
            let other = entries[dstIdx]
            var combined = updated.samples
            for s in other.samples {
                let duplicate = combined.contains {
                    $0.id == s.id || ($0.meetingId != nil && $0.meetingId == s.meetingId && $0.speakerId == s.speakerId)
                }
                if !duplicate { combined.append(s) }
            }
            if combined.count > 24 { combined = Array(combined.suffix(24)) }
            updated.samples = combined
            updated.centroid = recomputeCentroid(from: combined)
            updated.sampleCount = combined.count
            if updated.isSelf == nil { updated.isSelf = other.isSelf }
            if updated.linkedDeviceId == nil {
                updated.linkedDeviceId = other.linkedDeviceId
                updated.linkedDeviceName = other.linkedDeviceName
            }
            if updated.linkedYapperID == nil { updated.linkedYapperID = other.linkedYapperID }
            if updated.role == nil { updated.role = other.role }
            if updated.notes == nil { updated.notes = other.notes }
            if updated.colorHex == nil { updated.colorHex = other.colorHex }
            entries[dstIdx] = updated
            entries.remove(at: srcIdx)
            // Typing one person's name over another's is the user saying they are the same.
            SpeakerAdaptationStore(root: root).merge(
                keep: updated.id, name: updated.name, drop: other.id, confirmation: .user)
            PeopleVoicesStore(root: root).merge(other.id, into: updated.id)
        } else {
            entries[srcIdx] = updated
        }

        save(entries, root: root)
        if propagateToMeetings && oldClean.caseInsensitiveCompare(newClean) != .orderedSame {
            MeetingStore.propagateSpeakerProfileRename(from: oldClean, to: newClean, root: root)
        }
        return load(root: root)
    }

    // MARK: Your Voice ID & Nearby Sync

    /// Keep at most this many voice samples per profile so matching stays instant.
    static let maxSamplesPerProfile = 24

    /// This Mac's own user, if they enrolled a Voice ID.
    static func selfEntry(in entries: [Entry]) -> Entry? {
        entries.first { $0.isSelfProfile }
    }

    /// Whether a name typed without "That's me" is another person's: anything but your own
    /// Voice ID's name, or "You".
    static func isSomebodyElse(_ name: String, than mine: Entry?) -> Bool {
        if ["you", "me"].contains(name.lowercased()) { return false }
        return mine?.name.caseInsensitiveCompare(name) != .orderedSame
    }

    /// Marks an existing profile (creating it if needed) as this Mac's own user ("Your Voice ID").
    @discardableResult
    static func markSelfProfile(name: String, root: URL = MeetingStore.rootDirectory) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return load(root: root) }
        var entries = load(root: root)
        for i in entries.indices { entries[i].isSelf = nil }
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            entries[idx].isSelf = true
            entries[idx].updatedAt = ISO8601DateFormatter().string(from: Date())
        } else {
            entries.insert(Entry(name: clean, isSelf: true), at: 0)
        }
        save(entries, root: root)
        return load(root: root)
    }

    /// Adds a recorded sample to "Your Voice ID", creating the profile (or adopting an existing one
    /// with the same name) and making sure no other profile is marked as you.
    @discardableResult
    static func upsertSelfSample(
        name: String,
        embedding: [Float],
        label: String,
        meetingId: String? = nil,
        speakerId: String? = nil,
        root: URL = MeetingStore.rootDirectory
    ) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let unit = normalize(embedding)
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unit.isEmpty, !clean.isEmpty, !AmbientVoiceTraces.isSealed(meetingId, root: root) else { return load(root: root) }
        let now = ISO8601DateFormatter().string(from: Date())
        let sample = VoiceSample(
            label: label, meetingId: meetingId, speakerId: speakerId, embedding: unit, createdAt: now,
            fromAmbient: AmbientVoiceTraces.mark(meetingId, root: root))
        var entries = load(root: root)
        let index = entries.firstIndex(where: { $0.isSelfProfile })
            ?? entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame })
        if let index, !acceptsEmbedding(unit, into: entries[index]) {
            Log.info("voiceprints: skipped a \(unit.count)-d Voice ID sample (profile uses \(embeddingDimension(of: entries[index]) ?? 0)-d)")
            return entries
        }
        for i in entries.indices { entries[i].isSelf = nil }
        if let index {
            var samples = entries[index].samples
            if samples.count >= maxSamplesPerProfile { samples.removeFirst() }
            samples.append(sample)
            entries[index].samples = samples
            entries[index].centroid = recomputeCentroid(from: samples)
            entries[index].sampleCount = samples.count
            entries[index].isSelf = true
            entries[index].updatedAt = now
        } else {
            entries.append(Entry(name: clean, samples: [sample], updatedAt: now, isSelf: true))
        }
        save(entries, root: root)
        return load(root: root)
    }

    enum SyncImportResult: Equatable, Sendable {
        case created
        case sampleAdded
        case alreadyPresent
        case rejected
    }

    /// Merges one profile received from a nearby Mac. Never touches notes, never renames, and tags
    /// the sample with where it came from. A sample from the same source profile is replaced, not
    /// duplicated, so syncing twice is harmless.
    @discardableResult
    static func importSyncedProfile(
        name: String,
        role: String?,
        colorHex: String?,
        centroid: [Float],
        modelVersion: String,
        sourceProfileId: String,
        syncedFrom peerName: String,
        root: URL = MeetingStore.rootDirectory
    ) -> SyncImportResult {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let unit = normalize(centroid)
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unit.isEmpty, !clean.isEmpty else { return .rejected }
        let now = ISO8601DateFormatter().string(from: Date())
        let sampleId = "sync-" + sourceProfileId.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64)
        let sample = VoiceSample(
            id: String(sampleId),
            label: "Synced from \(peerName)",
            embedding: unit,
            createdAt: now,
            modelVersion: modelVersion,
            syncedFrom: peerName)
        var entries = load(root: root)
        let result: SyncImportResult
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            guard acceptsEmbedding(unit, into: entries[idx]) else { return .rejected }
            var samples = entries[idx].samples
            if let dup = samples.firstIndex(where: { $0.id == sample.id }) {
                if samples[dup].embedding == unit { return .alreadyPresent }
                samples[dup] = sample
            } else {
                if samples.count >= maxSamplesPerProfile { samples.removeFirst() }
                samples.append(sample)
            }
            entries[idx].samples = samples
            entries[idx].centroid = recomputeCentroid(from: samples)
            entries[idx].sampleCount = samples.count
            if entries[idx].role == nil { entries[idx].role = role?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            if entries[idx].colorHex == nil { entries[idx].colorHex = normalizedHex(colorHex) }
            entries[idx].updatedAt = now
            result = .sampleAdded
        } else {
            entries.append(Entry(name: clean, role: role, colorHex: colorHex, samples: [sample], updatedAt: now))
            result = .created
        }
        do {
            try saveThrowing(entries, root: root)
        } catch {
            Log.info("voiceprints: a synced profile could not be saved (code \((error as NSError).code))")
            return .rejected
        }
        return result
    }

    /// Clears all enrolled voiceprint samples while keeping profile name, role, and notes.
    @discardableResult
    static func clearVoiceprint(name: String, root: URL = MeetingStore.rootDirectory) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var entries = load(root: root)
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            entries[idx].samples = []
            entries[idx].centroid = []
            entries[idx].sampleCount = 0
            entries[idx].updatedAt = ISO8601DateFormatter().string(from: Date())
            save(entries, root: root)
        }
        return load(root: root)
    }

    /// Deletes a saved speaker profile from `voiceprints.json`.
    @discardableResult
    static func deleteProfile(name: String, root: URL = MeetingStore.rootDirectory) -> [Entry] {
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var entries = load(root: root)
        let gone = entries.filter { $0.name.caseInsensitiveCompare(clean) == .orderedSame }.map(\.id)
        entries.removeAll { gone.contains($0.id) }
        save(entries, root: root)
        SpeakerAdaptationStore(root: root).delete(profileIds: Set(gone))
        gone.forEach { PeopleVoicesStore(root: root).forget(profileId: $0) }
        return load(root: root)
    }

    /// Ranks saved speaker profiles for inline autocomplete:
    /// - Empty query or generic default labels (`"Speaker 1"`, `"Remote"`) return all recent profiles.
    /// - Prefix matches rank ahead of substring/role matches, breaking ties by recency and sample count.
    static func suggestions(
        matching query: String,
        in entries: [Entry],
        limit: Int = 6
    ) -> [Entry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if MeetingSpeaker.isUnnamedLabel(trimmed) {
            return Array(entries.prefix(limit))
        }
        var prefixMatches: [Entry] = []
        var containsMatches: [Entry] = []
        for entry in entries {
            let nameLower = entry.name.lowercased()
            if nameLower.hasPrefix(lower) {
                prefixMatches.append(entry)
            } else if nameLower.contains(lower)
                || (entry.role?.lowercased().contains(lower) == true)
            {
                containsMatches.append(entry)
            }
        }
        let ordered = prefixMatches + containsMatches
        return Array(ordered.prefix(limit))
    }

    /// Centroid cosine a profile needs before its individual samples may lift its score.
    static let sampleBoostCentroidFloor: Float = 0.35

    /// One profile's score against a unit-length embedding (`-1` when no vector is comparable):
    /// the better of the centroid cosine and the mean of the two best sample cosines, so several
    /// mics / rooms / clips of one person all count, but one stray clip can't carry a voice the
    /// profile as a whole doesn't resemble (the sample boost needs centroid cosine `>= 0.35`).
    static func profileScore(_ unit: [Float], _ entry: Entry) -> Float {
        let centroidScore: Float? = entry.centroid.count == unit.count ? cosine(unit, entry.centroid) : nil
        let sampleScores = entry.samples
            .filter { $0.embedding.count == unit.count }
            .map { cosine(unit, $0.embedding) }
            .sorted(by: >)
        guard let centroidScore else {
            // No comparable centroid: fall back to the samples themselves.
            guard !sampleScores.isEmpty else { return -1 }
            return sampleScores.count >= 2 ? (sampleScores[0] + sampleScores[1]) / 2 : sampleScores[0]
        }
        guard sampleScores.count >= 2, centroidScore >= sampleBoostCentroidFloor else { return centroidScore }
        return max(centroidScore, (sampleScores[0] + sampleScores[1]) / 2)
    }

    /// Every enrolled profile scored against one unit-length embedding (`profileScore`), best first.
    /// `anchorSelf` scores this Mac's own user by `AmbientSelfPolicy.anchoredScore` instead.
    static func rankedScores(
        for unit: [Float], against entries: [Entry], anchorSelf: Bool = false
    ) -> [(name: String, score: Float)] {
        var scored: [(name: String, score: Float)] = []
        for entry in entries where entry.hasVoiceprint {
            let best = anchorSelf && entry.isSelfProfile
                ? AmbientSelfPolicy.anchoredScore(unit, entry) : profileScore(unit, entry)
            if best > -1 { scored.append((entry.name, best)) }
        }
        return scored.sorted {
            $0.score != $1.score
                ? $0.score > $1.score
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Voiceprint matches in two tiers.
    struct DetailedMatch: Equatable, Sendable {
        /// Clear matches: label the speaker with no caveat.
        var confident: [String: String] = [:]
        /// Plausible matches: show the assumed name with a `?` until the user decides.
        var unsure: [String: SpeakerMatchSuggestion] = [:]
        /// Confident-grade matches whose name was already claimed by a confirmed speaker
        /// (`claimedNames`): `speakerId -> name`. The caller decides whether the two are one
        /// person split in two (merge) or a second voice that only sounds alike.
        var claimedDuplicates: [String: String] = [:]

        var isEmpty: Bool { confident.isEmpty && unsure.isEmpty }

        /// What a log line may say about these matches: how many, never who.
        var logSummary: String? {
            guard !isEmpty else { return nil }
            let likely = unsure.values.filter { $0.confidencePercent >= 72 }.count
            return "confirmed=\(confident.count) likely=\(likely) possible=\(unsure.count - likely)"
        }
    }

    /// Lead over the runner-up a match needs before it counts as confident.
    static let confidentMargin: Float = 0.06

    /// Tiered 1-to-1 matching from `speakerId -> embedding` to enrolled names.
    /// - Confident: cosine at or above the sensitivity's threshold AND at least `minMargin`
    ///   clear of the runner-up.
    /// - Unsure: inside the sensitivity's assumed band, or above it but too close to the
    ///   runner-up to call. The runner-up is reported when it is itself plausible.
    /// - Below the band: no entry (the speaker stays `Speaker N`).
    /// A name goes to one speaker only: confident matches claim names first, then unsure ones by
    /// score; an unsure speaker whose best name is taken falls back to a plausible runner-up.
    /// - `ambientSelfEvidence` (Ambient only): what is known of each speaker's audio. This Mac's
    ///   own user is then matched by `AmbientSelfPolicy`; everybody else by the rules above.
    static func matchDetailed(
        embeddings: [String: [Float]],
        against entries: [Entry],
        sensitivity: SpeakerMatchSensitivity = .balanced,
        minMargin: Float = confidentMargin,
        allowDuplicateUnsureSuggestions: Bool = false,
        claimedNames: Set<String> = [],
        ambientSelfEvidence: [String: AmbientSelfEvidence]? = nil
    ) -> DetailedMatch {
        let claimed = Set(claimedNames.map { $0.lowercased() })
        guard !embeddings.isEmpty, !entries.isEmpty else { return DetailedMatch() }
        let confidentCosine = sensitivity.confidentCosine
        let floor = sensitivity.unsureFloorCosine
        let selfName = ambientSelfEvidence == nil ? nil : selfEntry(in: entries)?.name

        struct Candidate {
            let speakerId: String
            let best: (name: String, score: Float)
            let second: (name: String, score: Float)?
        }
        /// A `?` on your own name is only for speech heard while somebody was at the Mac.
        func mayGuessSelf(_ id: String) -> Bool { ambientSelfEvidence?[id]?.presence == .attended }
        func mayGuess(_ c: Candidate) -> Bool { c.best.name != selfName || mayGuessSelf(c.speakerId) }
        var confident: [Candidate] = []
        var unsure: [Candidate] = []
        for spkId in embeddings.keys.sorted() {
            let unit = normalize(embeddings[spkId] ?? [])
            guard !unit.isEmpty else { continue }
            let scored = rankedScores(for: unit, against: entries, anchorSelf: selfName != nil)
            guard let best = scored.first, best.score >= floor else { continue }
            let second = scored.count > 1 ? scored[1] : nil
            if let selfName {
                func selfTier(_ score: Float) -> AmbientSelfPolicy.Tier {
                    guard let evidence = ambientSelfEvidence?[spkId] else { return .none }
                    return AmbientSelfPolicy.tier(
                        score: score, hasRival: second != nil, sensitivity: sensitivity, evidence: evidence)
                }
                if best.name == selfName {
                    let clear = best.score - (second?.score ?? -1) >= minMargin
                    switch selfTier(best.score) {
                    case .confident where clear:
                        confident.append(Candidate(speakerId: spkId, best: best, second: second))
                    case .confident where mayGuessSelf(spkId), .unsure:
                        unsure.append(Candidate(speakerId: spkId, best: best, second: second))
                    default:
                        break
                    }
                    continue
                }
                if let rival = second, rival.name == selfName, selfTier(rival.score) == .none || !mayGuessSelf(spkId) {
                    // Too weak to name you, even as the runner-up, but still a rival to the best match.
                    let clear = best.score >= confidentCosine && best.score - rival.score >= minMargin
                    let candidate = Candidate(speakerId: spkId, best: best, second: nil)
                    if clear { confident.append(candidate) } else { unsure.append(candidate) }
                    continue
                }
            }
            let candidate = Candidate(speakerId: spkId, best: best, second: second)
            if best.score >= confidentCosine, best.score - (second?.score ?? -1) >= minMargin {
                confident.append(candidate)
            } else {
                unsure.append(candidate)
            }
        }
        let byScore: (Candidate, Candidate) -> Bool = {
            $0.best.score != $1.best.score ? $0.best.score > $1.best.score : $0.speakerId < $1.speakerId
        }

        var result = DetailedMatch()
        var usedNames: Set<String> = []
        for c in confident.sorted(by: byScore) {
            if claimed.contains(c.best.name.lowercased()) {
                // Already confirmed on another speaker: never mint a second independent copy.
                result.claimedDuplicates[c.speakerId] = c.best.name
                if allowDuplicateUnsureSuggestions, mayGuess(c) {
                    result.unsure[c.speakerId] = SpeakerMatchSuggestion(
                        assumedName: c.best.name,
                        confidencePercent: SpeakerMatchSuggestion.percent(forCosine: c.best.score))
                }
            } else if usedNames.insert(c.best.name.lowercased()).inserted {
                result.confident[c.speakerId] = c.best.name
            } else if allowDuplicateUnsureSuggestions, mayGuess(c) {
                result.unsure[c.speakerId] = SpeakerMatchSuggestion(
                    assumedName: c.best.name,
                    confidencePercent: SpeakerMatchSuggestion.percent(forCosine: c.best.score))
            }
        }
        let confidentNames = usedNames
        for c in unsure.sorted(by: byScore) {
            let plausibleSecond = c.second.flatMap { $0.score >= floor ? $0 : nil }
            let lead = c.best.score - (c.second?.score ?? 0)
            if usedNames.insert(c.best.name.lowercased()).inserted {
                let runnerUp = plausibleSecond.flatMap { confidentNames.contains($0.name.lowercased()) ? nil : $0 }
                result.unsure[c.speakerId] = SpeakerMatchSuggestion(
                    assumedName: c.best.name,
                    confidencePercent: SpeakerMatchSuggestion.percent(forCosine: c.best.score),
                    runnerUpName: runnerUp?.name,
                    runnerUpPercent: runnerUp.map { SpeakerMatchSuggestion.percent(forCosine: $0.score) })
            } else if let second = plausibleSecond, usedNames.insert(second.name.lowercased()).inserted {
                result.unsure[c.speakerId] = SpeakerMatchSuggestion(
                    assumedName: second.name,
                    confidencePercent: SpeakerMatchSuggestion.percent(forCosine: second.score))
            } else if allowDuplicateUnsureSuggestions, c.best.score >= max(floor, 0.42), lead >= 0.14 {
                result.unsure[c.speakerId] = SpeakerMatchSuggestion(
                    assumedName: c.best.name,
                    confidencePercent: SpeakerMatchSuggestion.percent(forCosine: c.best.score))
            }
        }
        return result
    }

    /// High-confidence 1-to-1 matching from meeting `speakerId -> embedding` to enrolled speaker names.
    /// Scores against BOTH each speaker's combined centroid AND every individual associated voice
    /// signature sample (`max`), so multiple mics/environments/clips for one person all match cleanly.
    static func match(
        embeddings: [String: [Float]],
        against entries: [Entry],
        minCosine: Float = 0.62,
        minMargin: Float = 0.06
    ) -> [String: String] {
        guard !embeddings.isEmpty, !entries.isEmpty else { return [:] }
        var candidates: [(speakerId: String, name: String, score: Float)] = []
        for (spkId, rawEmb) in embeddings {
            let unit = normalize(rawEmb)
            guard !unit.isEmpty else { continue }
            var scored: [(name: String, score: Float)] = []
            for entry in entries where entry.hasVoiceprint {
                let bestForEntry = profileScore(unit, entry)
                if bestForEntry > -1 {
                    scored.append((entry.name, bestForEntry))
                }
            }
            scored.sort { $0.score > $1.score }
            guard let best = scored.first, best.score >= minCosine else { continue }
            let second = scored.count > 1 ? scored[1].score : -1
            if best.score - second >= minMargin {
                candidates.append((spkId, best.name, best.score))
            }
        }
        candidates.sort { $0.score > $1.score }
        var matched: [String: String] = [:]
        var usedNames: Set<String> = []
        for c in candidates {
            let key = c.name.lowercased()
            if matched[c.speakerId] == nil && !usedNames.contains(key) {
                matched[c.speakerId] = c.name
                usedNames.insert(key)
            }
        }
        return matched
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
