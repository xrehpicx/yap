import Foundation

// Something shared into Yap from another app: a reel, a link, a screenshot, a place. It is
// saved to the Ambient timeline whether or not Yap was listening at the time.
//
// Nothing in this folder writes to the diagnostic log. A shared link, its title, a note and
// the text in a picture say as much about somebody as what they said out loud.

// MARK: - What It Is and Where It Came From

public enum YapSharedMediaKind: String, Codable, CaseIterable, Sendable {
    case reel
    case short
    case video
    case audio
    case image
    case screenshot
    case link
    case place
    case document
    case text

    public var displayLabel: String {
        switch self {
        case .reel: return "Reel"
        case .short: return "Short"
        case .video: return "Video"
        case .audio: return "Audio"
        case .image: return "Image"
        case .screenshot: return "Screenshot"
        case .link: return "Link"
        case .place: return "Place"
        case .document: return "Document"
        case .text: return "Text"
        }
    }
}

public enum YapShareSourcePlatform: String, Codable, CaseIterable, Sendable {
    case instagram
    case youtube
    case tiktok
    case x
    case reddit
    case spotify
    case applePodcasts
    case appleMaps
    case googleMaps
    case safari
    case voiceMemos
    case whatsapp
    case messages
    case other
}

/// How far Yap has got with reading a shared item (its title, the text in it, what is said).
public enum YapShareEnrichmentState: String, Codable, CaseIterable, Sendable {
    case pending
    case enriching
    case ready
    case failed
}

// MARK: - Where It Is Kept

/// Where a shared file is kept and how it is protected there. There is one answer for every
/// file, so it cannot be set: it is written with each item for whoever makes the file.
public struct YapShareFileStorage: Codable, Equatable, Sendable {
    public enum Container: String, Codable, Sendable {
        /// Yap's own App Group container. Not Photos, not Files.
        case appGroupPrivate
    }

    public enum Protection: String, Codable, Sendable {
        /// Encrypted until the iPhone is unlocked for the first time after it starts.
        case completeUntilFirstUserAuthentication

        public var fileProtectionType: FileProtectionType {
            switch self {
            case .completeUntilFirstUserAuthentication: return .completeUntilFirstUserAuthentication
            }
        }
    }

    public let container: Container
    public let protection: Protection

    public static let standard = YapShareFileStorage(
        container: .appGroupPrivate, protection: .completeUntilFirstUserAuthentication
    )
}

public enum YapShareStoragePolicy {
    /// What is shared into Yap stays in Yap. A constant, so that no setting can turn it on.
    public static let saveToPhotosLibraryByDefault = false
}

/// The path of a file in the shared media folder, checked so that it cannot lead out of it.
/// The folder is flat, so this is the name of a file and nothing more.
public enum YapShareRelativePath {
    static let maxLength = 255

    /// `path` as it was given when it is safe, otherwise `nil`. Safe is printable ASCII with no
    /// slash of either kind, colon or ".." in it, that does not start with "~".
    ///
    /// Nor may there be a "%": "%2e%2e" is harmless as a file name, but not once somebody makes
    /// a URL of it. It is refused and not decoded, because what cannot be decoded ("%00%z")
    /// cannot be checked either. Yap names these files itself and needs none of this.
    public static func validated(_ path: String) -> String? {
        // As bytes, as the disk reads it. As characters, a slash with a combining mark after it
        // is not a slash.
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maxLength, bytes[0] != UInt8(ascii: "~"),
              bytes.allSatisfy({ (0x20...0x7E).contains($0) && !refused.contains($0) }),
              path != ".", !path.contains("..") else { return nil }
        return path
    }

    private static let refused = Set(#"%/\:"#.utf8)
}

public enum YapShareInboxError: Error, Equatable, Sendable {
    /// A media or thumbnail path that is not strictly inside the shared media folder.
    case unsafeRelativePath
    /// A link that is not a plain web link.
    case unsafeURL(YapShareURLRejection)
}

// MARK: - The Item

/// One stretch of a voice note, by one person.
public struct YapSharedVoiceNoteTurn: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var speakerLabel: String
    /// Seconds into the voice note.
    public let startSeconds: Double
    public let endSeconds: Double
    public var text: String

    public init(id: UUID = UUID(), speakerLabel: String, startSeconds: Double, endSeconds: Double, text: String) {
        self.id = id
        self.speakerLabel = speakerLabel
        let start = startSeconds.isFinite ? max(0, startSeconds) : 0
        self.startSeconds = start
        self.endSeconds = endSeconds.isFinite ? max(start, endSeconds) : start
        self.text = text
    }
}

public struct YapShareInboxItem: Identifiable, Codable, Equatable, Sendable {
    static let titleLimit = 300
    static let noteLimit = 500
    static let textLimit = 50_000
    static let heardTermLimit = 24

    public let id: UUID
    public internal(set) var createdAt: Date
    public var mediaKind: YapSharedMediaKind
    public var platform: YapShareSourcePlatform
    /// The link exactly as it was shared.
    public let canonicalURL: URL?
    public var title: String? { didSet { title = Self.line(title, limit: Self.titleLimit) } }
    /// Why it was saved, in the user's own words. One line.
    public var optionalNote: String? { didSet { optionalNote = Self.line(optionalNote, limit: Self.noteLimit) } }
    /// Under the shared media folder (`YapShareInboxStore.mediaURL(forRelativePath:)`).
    public private(set) var localRelativeMediaPath: String?
    public private(set) var localRelativeThumbnailPath: String?
    public var ocrText: String? { didSet { ocrText = Self.text(ocrText) } }
    /// The words of a shared text, or the caption that came with a post.
    public var transcriptText: String? { didSet { transcriptText = Self.text(transcriptText) } }
    /// What is said in a reel, a video or a voice note.
    public var audioTranscriptText: String? { didSet { audioTranscriptText = Self.text(audioTranscriptText) } }
    /// The sentence of it the card shows (`YapShareQuoteExtractor`).
    public var highlightQuote: String? { didSet { highlightQuote = Self.line(highlightQuote, limit: Self.titleLimit) } }
    /// Who said what in a voice note from WhatsApp, Messages or Voice Memos.
    public var voiceNoteTurns: [YapSharedVoiceNoteTurn]
    /// There is a sound track here nobody has listened to yet.
    public internal(set) var needsOnDeviceAudioTranscription: Bool
    /// There is a picture here nobody has read yet.
    public internal(set) var needsOnDeviceOCR: Bool
    /// "Why I saved this", said into the share sheet. Part of this item, not one of its own.
    public private(set) var voiceCaptionRelativeAudioPath: String?
    public private(set) var voiceCaptionTranscript: String?
    public private(set) var voiceCaptionDurationSeconds: Double?
    /// The Ambient or meeting session that was running when it was shared.
    public internal(set) var ambientSessionID: UUID?
    /// Yap was listening when it was shared. When it was not, the item is on the timeline
    /// all the same, on its own.
    public internal(set) var ambientWasRunning: Bool
    /// Always `false`: nothing can set it, and it is not believed when read from disk.
    public let savedToPhotos: Bool
    public var enrichmentState: YapShareEnrichmentState
    /// Names worth knowing when Yap listens (`YapShareTimelineProjector.heardTerms`).
    public var heardTerms: [String] { didSet { heardTerms = Self.terms(heardTerms) } }
    /// Tells two shared files apart, or one shared twice (`YapShareInboxStore.fingerprint`).
    public var contentFingerprint: String?
    /// `YapSharedStore.confirmedUnlockedGeneration` as it was saved. Once that is another one,
    /// Privacy Lock has been on since. `nil` when it was on, or that was not written down: nothing
    /// that was said is quoted for it then.
    public internal(set) var privacyLockGeneration: UInt64?

    /// Where its files go, and how they are protected.
    public var storage: YapShareFileStorage { .standard }

    /// - Parameters:
    ///   - needsOnDeviceAudioTranscription: left out, it is whether there is a file with
    ///     sound and no words for it yet. `needsOnDeviceOCR` is the same for pictures.
    ///   - ambientWasRunning: left out, it is whether there is a session. Ambient turns have
    ///     no session id, so it can be `true` without one. `false` means no session either.
    /// - Throws: `YapShareInboxError` for a path outside the media folder or an unsafe link.
    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        mediaKind: YapSharedMediaKind,
        platform: YapShareSourcePlatform = .other,
        canonicalURL: URL? = nil,
        title: String? = nil,
        optionalNote: String? = nil,
        localRelativeMediaPath: String? = nil,
        localRelativeThumbnailPath: String? = nil,
        ocrText: String? = nil,
        transcriptText: String? = nil,
        audioTranscriptText: String? = nil,
        highlightQuote: String? = nil,
        voiceNoteTurns: [YapSharedVoiceNoteTurn] = [],
        needsOnDeviceAudioTranscription: Bool? = nil,
        needsOnDeviceOCR: Bool? = nil,
        voiceCaptionRelativeAudioPath: String? = nil,
        voiceCaptionTranscript: String? = nil,
        voiceCaptionDurationSeconds: Double? = nil,
        ambientSessionID: UUID? = nil,
        ambientWasRunning: Bool? = nil,
        enrichmentState: YapShareEnrichmentState = .pending,
        heardTerms: [String] = [],
        contentFingerprint: String? = nil,
        privacyLockGeneration: UInt64? = nil
    ) throws {
        self.id = id
        self.createdAt = createdAt
        self.mediaKind = mediaKind
        self.platform = platform
        self.canonicalURL = try canonicalURL.map { url in
            switch YapShareURLNormalizer.normalize(url) {
            case .success(let normalized): return normalized.url
            case .failure(let rejection): throw YapShareInboxError.unsafeURL(rejection)
            }
        }
        self.title = Self.line(title, limit: Self.titleLimit)
        self.optionalNote = Self.line(optionalNote, limit: Self.noteLimit)
        self.localRelativeMediaPath = try Self.checked(localRelativeMediaPath)
        self.localRelativeThumbnailPath = try Self.checked(localRelativeThumbnailPath)
        self.ocrText = Self.text(ocrText)
        self.transcriptText = Self.text(transcriptText)
        self.audioTranscriptText = Self.text(audioTranscriptText)
        self.highlightQuote = Self.line(highlightQuote, limit: Self.titleLimit)
        self.voiceNoteTurns = voiceNoteTurns
        self.needsOnDeviceAudioTranscription = needsOnDeviceAudioTranscription ?? Self.hasUnheardAudio(
            mediaKind, path: localRelativeMediaPath, hasWords: audioTranscriptText != nil || !voiceNoteTurns.isEmpty
        )
        self.needsOnDeviceOCR = needsOnDeviceOCR ?? Self.hasUnreadPicture(
            mediaKind, path: localRelativeMediaPath, hasWords: ocrText != nil
        )
        self.voiceCaptionRelativeAudioPath = try Self.checked(voiceCaptionRelativeAudioPath)
        self.voiceCaptionTranscript = Self.line(voiceCaptionTranscript, limit: Self.noteLimit)
        self.voiceCaptionDurationSeconds = Self.duration(voiceCaptionDurationSeconds)
        let running = ambientWasRunning ?? (ambientSessionID != nil)
        self.ambientWasRunning = running
        self.ambientSessionID = running ? ambientSessionID : nil
        self.savedToPhotos = YapShareStoragePolicy.saveToPhotosLibraryByDefault
        self.enrichmentState = enrichmentState
        self.heardTerms = Self.terms(heardTerms)
        self.contentFingerprint = contentFingerprint
        self.privacyLockGeneration = privacyLockGeneration
    }

    /// Says where the item's files are, once they are written.
    public mutating func setLocalFiles(media: String?, thumbnail: String?) throws {
        let media = try Self.checked(media)
        let thumbnail = try Self.checked(thumbnail)
        if media != localRelativeMediaPath {
            needsOnDeviceAudioTranscription = Self.hasUnheardAudio(
                mediaKind, path: media, hasWords: audioTranscriptText != nil || !voiceNoteTurns.isEmpty
            )
            needsOnDeviceOCR = Self.hasUnreadPicture(mediaKind, path: media, hasWords: ocrText != nil)
        }
        localRelativeMediaPath = media
        localRelativeThumbnailPath = thumbnail
    }

    /// Attaches what was said into the share sheet.
    public mutating func setVoiceCaption(audioPath: String?, transcript: String?, durationSeconds: Double?) throws {
        voiceCaptionRelativeAudioPath = try Self.checked(audioPath)
        voiceCaptionTranscript = Self.line(transcript, limit: Self.noteLimit)
        voiceCaptionDurationSeconds = Self.duration(durationSeconds)
    }

    /// The sound track has been listened to. With nothing said in it `text` is `nil`, and it
    /// is not listened to again.
    public mutating func finishAudioTranscription(_ text: String?, turns: [YapSharedVoiceNoteTurn] = []) {
        voiceNoteTurns = turns
        audioTranscriptText = text ?? (turns.isEmpty ? nil : turns.map(\.text).joined(separator: " "))
        highlightQuote = audioTranscriptText.flatMap { YapShareQuoteExtractor.quote(from: $0) }
        needsOnDeviceAudioTranscription = false
        if !needsOnDeviceOCR { enrichmentState = .ready }
    }

    /// The picture has been read.
    public mutating func finishOCR(_ text: String?) {
        ocrText = text
        needsOnDeviceOCR = false
        if !needsOnDeviceAudioTranscription { enrichmentState = .ready }
    }

    /// The files that go when the item does.
    public var localRelativePaths: [String] {
        [localRelativeMediaPath, localRelativeThumbnailPath, voiceCaptionRelativeAudioPath].compactMap { $0 }
    }

    /// Takes in the same thing shared again a moment later: what is new wins, what it does
    /// not have stays.
    mutating func absorb(_ newer: YapShareInboxItem) {
        createdAt = max(createdAt, newer.createdAt)
        title = newer.title ?? title
        optionalNote = newer.optionalNote ?? optionalNote
        ocrText = newer.ocrText ?? ocrText
        transcriptText = newer.transcriptText ?? transcriptText
        audioTranscriptText = newer.audioTranscriptText ?? audioTranscriptText
        highlightQuote = newer.highlightQuote ?? highlightQuote
        if !newer.voiceNoteTurns.isEmpty { voiceNoteTurns = newer.voiceNoteTurns }
        if newer.voiceCaptionRelativeAudioPath != nil || newer.voiceCaptionTranscript != nil {
            voiceCaptionRelativeAudioPath = newer.voiceCaptionRelativeAudioPath
            voiceCaptionTranscript = newer.voiceCaptionTranscript
            voiceCaptionDurationSeconds = newer.voiceCaptionDurationSeconds
        }
        // The file already here is the same one, and may have been read already.
        if localRelativeMediaPath == nil, newer.localRelativeMediaPath != nil {
            localRelativeMediaPath = newer.localRelativeMediaPath
            needsOnDeviceAudioTranscription = newer.needsOnDeviceAudioTranscription
            needsOnDeviceOCR = newer.needsOnDeviceOCR
            enrichmentState = newer.enrichmentState
        }
        localRelativeThumbnailPath = localRelativeThumbnailPath ?? newer.localRelativeThumbnailPath
        if newer.ambientWasRunning {
            ambientWasRunning = true
            ambientSessionID = newer.ambientSessionID ?? ambientSessionID
        }
        heardTerms += newer.heardTerms
        contentFingerprint = contentFingerprint ?? newer.contentFingerprint
        // The lock was on between the two.
        if newer.privacyLockGeneration != privacyLockGeneration { privacyLockGeneration = nil }
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, mediaKind, platform, canonicalURL, title, optionalNote
        case localRelativeMediaPath, localRelativeThumbnailPath, ocrText, transcriptText
        case ambientSessionID, ambientWasRunning, savedToPhotos, enrichmentState, heardTerms
        case contentFingerprint, privacyLockGeneration, storage
        case audioTranscriptText, highlightQuote, voiceNoteTurns, needsOnDeviceAudioTranscription, needsOnDeviceOCR
        case voiceCaptionRelativeAudioPath, voiceCaptionTranscript, voiceCaptionDurationSeconds
    }

    /// Checks what comes from disk like what comes from another app: an unsafe path or link
    /// is dropped and the rest kept. A kind or platform from a newer Yap does not cost the
    /// user the item either.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String? {
            (try? c.decodeIfPresent(String.self, forKey: key)) ?? nil
        }
        let url = string(.canonicalURL).flatMap { try? YapShareURLNormalizer.normalize($0).get().url }
        try self.init(
            id: c.decode(UUID.self, forKey: .id),
            createdAt: c.decode(Date.self, forKey: .createdAt),
            mediaKind: string(.mediaKind).flatMap(YapSharedMediaKind.init) ?? .link,
            platform: string(.platform).flatMap(YapShareSourcePlatform.init) ?? .other,
            canonicalURL: url,
            title: string(.title),
            optionalNote: string(.optionalNote),
            localRelativeMediaPath: string(.localRelativeMediaPath).flatMap(YapShareRelativePath.validated),
            localRelativeThumbnailPath: string(.localRelativeThumbnailPath).flatMap(YapShareRelativePath.validated),
            ocrText: string(.ocrText),
            transcriptText: string(.transcriptText),
            audioTranscriptText: string(.audioTranscriptText),
            highlightQuote: string(.highlightQuote),
            voiceNoteTurns: (try? c.decodeIfPresent([YapSharedVoiceNoteTurn].self, forKey: .voiceNoteTurns)) ?? [],
            needsOnDeviceAudioTranscription: try? c.decodeIfPresent(Bool.self, forKey: .needsOnDeviceAudioTranscription),
            needsOnDeviceOCR: try? c.decodeIfPresent(Bool.self, forKey: .needsOnDeviceOCR),
            voiceCaptionRelativeAudioPath: string(.voiceCaptionRelativeAudioPath).flatMap(YapShareRelativePath.validated),
            voiceCaptionTranscript: string(.voiceCaptionTranscript),
            voiceCaptionDurationSeconds: try? c.decodeIfPresent(Double.self, forKey: .voiceCaptionDurationSeconds),
            ambientSessionID: string(.ambientSessionID).flatMap(UUID.init),
            ambientWasRunning: try? c.decodeIfPresent(Bool.self, forKey: .ambientWasRunning),
            enrichmentState: string(.enrichmentState).flatMap(YapShareEnrichmentState.init) ?? .pending,
            heardTerms: (try? c.decodeIfPresent([String].self, forKey: .heardTerms)) ?? [],
            contentFingerprint: string(.contentFingerprint),
            privacyLockGeneration: (try? c.decodeIfPresent(UInt64.self, forKey: .privacyLockGeneration)) ?? nil
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(mediaKind, forKey: .mediaKind)
        try c.encode(platform, forKey: .platform)
        try c.encodeIfPresent(canonicalURL?.absoluteString, forKey: .canonicalURL)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(optionalNote, forKey: .optionalNote)
        try c.encodeIfPresent(localRelativeMediaPath, forKey: .localRelativeMediaPath)
        try c.encodeIfPresent(localRelativeThumbnailPath, forKey: .localRelativeThumbnailPath)
        try c.encodeIfPresent(ocrText, forKey: .ocrText)
        try c.encodeIfPresent(transcriptText, forKey: .transcriptText)
        try c.encodeIfPresent(audioTranscriptText, forKey: .audioTranscriptText)
        try c.encodeIfPresent(highlightQuote, forKey: .highlightQuote)
        try c.encode(voiceNoteTurns, forKey: .voiceNoteTurns)
        try c.encode(needsOnDeviceAudioTranscription, forKey: .needsOnDeviceAudioTranscription)
        try c.encode(needsOnDeviceOCR, forKey: .needsOnDeviceOCR)
        try c.encodeIfPresent(voiceCaptionRelativeAudioPath, forKey: .voiceCaptionRelativeAudioPath)
        try c.encodeIfPresent(voiceCaptionTranscript, forKey: .voiceCaptionTranscript)
        try c.encodeIfPresent(voiceCaptionDurationSeconds, forKey: .voiceCaptionDurationSeconds)
        try c.encodeIfPresent(ambientSessionID, forKey: .ambientSessionID)
        try c.encode(ambientWasRunning, forKey: .ambientWasRunning)
        try c.encode(savedToPhotos, forKey: .savedToPhotos)
        try c.encode(enrichmentState, forKey: .enrichmentState)
        try c.encode(heardTerms, forKey: .heardTerms)
        try c.encodeIfPresent(contentFingerprint, forKey: .contentFingerprint)
        try c.encodeIfPresent(privacyLockGeneration, forKey: .privacyLockGeneration)
        try c.encode(storage, forKey: .storage)
    }

    // MARK: Cleaning

    private static func hasUnheardAudio(_ kind: YapSharedMediaKind, path: String?, hasWords: Bool) -> Bool {
        path != nil && !hasWords && [.reel, .short, .video, .audio].contains(kind)
    }

    private static func hasUnreadPicture(_ kind: YapSharedMediaKind, path: String?, hasWords: Bool) -> Bool {
        path != nil && !hasWords && [.image, .screenshot].contains(kind)
    }

    private static func duration(_ seconds: Double?) -> Double? {
        seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    private static func checked(_ path: String?) throws -> String? {
        guard let path else { return nil }
        guard let safe = YapShareRelativePath.validated(path) else { throw YapShareInboxError.unsafeRelativePath }
        return safe
    }

    private static func line(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.isEmpty ? nil : String(flat.prefix(limit))
    }

    private static func text(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(textLimit))
    }

    private static func terms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        let kept = terms.compactMap { line($0, limit: 60) }.filter { seen.insert($0.lowercased()).inserted }
        return Array(kept.prefix(heardTermLimit))
    }
}

/// A type that holds somebody's words. Printed, logged or dumped by accident, it says its name
/// and nothing that is in it.
public protocol YapPrivateDescription: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

public extension YapPrivateDescription {
    var description: String { "\(Self.self)(private)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

extension YapShareInboxItem: YapPrivateDescription {}
extension YapSharedVoiceNoteTurn: YapPrivateDescription {}
extension YapNormalizedShareURL: YapPrivateDescription {}
