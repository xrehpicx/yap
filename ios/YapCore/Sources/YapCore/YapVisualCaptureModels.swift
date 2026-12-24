import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif

// Visual Moments: a photo of a whiteboard, a slide or a moment, taken in Yap.
//
//   Record      `YapVisualMoment`, kept by `YapSharedStore` next to turns and bookmarks
//   Photo       `visual-moments/<id>.jpg` in the App Group: at most 1600 pixels on the long
//               edge, JPEG quality 0.80, never over 1 MB, with no location or camera metadata
//   Text        read off the photo on this iPhone (Apple Vision, in the `YapVision` target)
//   Catch-Up    a photo's text and voice caption join Quick Catch-Up (`YapVisualCatchUp`)
//   Vibes       a photo chosen as the day's cover becomes that day's album art
//   Mac         `POST /v1/media`, `Authorization: Bearer <token>` (`YapVisualMediaClient`);
//               `DELETE /v1/media/<id>` takes one back after Undo or Delete
//
// With Privacy Lock on, nothing that was written in a photo or said about it is shown: not
// in Catch-Up, and not as a day's cover when the photo has writing in it or is an Ambient
// moment, whether the cover is the photo on this iPhone or the copy the Mac made of it. No
// photo is sent to the Mac while the lock is on.

// MARK: - Model

public enum YapVisualMomentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case whiteboard
    case slide
    case ambientPhoto
    case dayCover

    public var id: String { rawValue }

    /// The pill on a photo in the timeline.
    public var displayLabel: String {
        switch self {
        case .whiteboard: return "Whiteboard"
        case .slide: return "Slide"
        case .ambientPhoto: return "Photo"
        case .dayCover: return "Cover"
        }
    }

    public var symbolName: String {
        switch self {
        case .whiteboard: return "pencil.and.scribble"
        case .slide: return "rectangle.on.rectangle"
        case .ambientPhoto: return "photo"
        case .dayCover: return "sparkles"
        }
    }

    /// Whether Yap reads the text in a photo of this kind. A cover is a picture, not a note.
    public var readsText: Bool {
        self != .dayCover
    }

    /// A photo of something written down for a room to read.
    public var isMeetingMaterial: Bool {
        self == .whiteboard || self == .slide
    }

    /// An unknown kind from a newer build is still a photo.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = YapVisualMomentKind(rawValue: raw) ?? .ambientPhoto
    }
}

public struct YapVisualMoment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var capturedAt: Date
    public var kind: YapVisualMomentKind
    /// `<id>.jpg` inside `visual-moments/`. Never a path.
    public var imageFilename: String
    /// `yyyy-MM-dd` on this iPhone when the photo was taken. For grouping here; it is not
    /// sent to the Mac, which counts days in its own time zone.
    public var dateKey: String
    /// The meeting that was being recorded.
    public var meetingId: UUID?
    /// What the user said about the photo.
    public var caption: String?
    /// What Yap read in it.
    public var ocrText: String?
    public var useAsDayCover: Bool
    public var dominantPalette: YapVibesPalette?
    /// The id this version of the moment goes to the Mac under. `id` never changes; this one
    /// does, every time something the Mac keeps is changed (`needsUploadAgain`). The Mac
    /// answers a second upload under an id it already has with what it kept the first time,
    /// so sending the same version again is harmless, and a changed one needs a new id to
    /// be taken at all.
    public var uploadId: UUID
    /// When the paired Mac saved this version of the moment. `nil` while it still has to go.
    public var syncedToMacAt: Date?
    /// What the Mac said it did with the photo, from the last upload it saved.
    public var macReceipt: YapMediaReceipt?
    /// The clip, when this moment is a video. `imageFilename` is then its poster frame.
    public var video: YapVisualVideo?
    /// The page found in the photo, and its other picture: the original of a flat page, or
    /// the flat page of an original.
    public var page: YapVisualPage?
    /// The blocks painted over the photo. `imageFilename` has them in its pixels already.
    public var redaction: YapRedactionRecipe?
    /// What of this moment is in the vault: all of it when it is locked, the photo from
    /// before the blocks when it is redacted.
    public var protection: YapVisualProtection?
    /// The look it was taken with. Only ever drawn: the photo's file is as the camera took it.
    public var look: YapLookRecipe?
    /// What it is of, where that says more than its kind.
    public var subject: YapVisualSubject?
    /// The bit of motion round it. A lock takes it away, until the vault can hold one.
    public var glimpse: YapGlimpse?
    /// Who was talking, and what about.
    public var context: YapSnapContext?
    /// Taken with the iPhone locked, in the locked camera. Off in a record from before it.
    public var capturedWhileLocked: Bool
    /// Who sent it, by name, when it came in a chat and they let it be kept. `nil` for one's own.
    public var sharedBy: String?

    public init(
        id: UUID = UUID(),
        capturedAt: Date = Date(),
        kind: YapVisualMomentKind,
        imageFilename: String? = nil,
        dateKey: String? = nil,
        meetingId: UUID? = nil,
        caption: String? = nil,
        ocrText: String? = nil,
        useAsDayCover: Bool = false,
        dominantPalette: YapVibesPalette? = nil,
        uploadId: UUID? = nil,
        syncedToMacAt: Date? = nil,
        macReceipt: YapMediaReceipt? = nil,
        video: YapVisualVideo? = nil,
        page: YapVisualPage? = nil,
        redaction: YapRedactionRecipe? = nil,
        protection: YapVisualProtection? = nil,
        look: YapLookRecipe? = nil,
        subject: YapVisualSubject? = nil,
        glimpse: YapGlimpse? = nil,
        context: YapSnapContext? = nil,
        capturedWhileLocked: Bool = false,
        sharedBy: String? = nil,
        calendar: Calendar = .current
    ) {
        self.id = id
        // Whole milliseconds, which is what the store and the Mac are both given: the moment
        // that comes back from either is the moment that went.
        let capturedAt = YapMediaTimestamp.rounded(capturedAt)
        self.capturedAt = capturedAt
        self.kind = kind
        self.imageFilename = imageFilename ?? Self.imageFilename(for: id)
        self.dateKey = dateKey ?? YapVibesDates.dayKey(for: capturedAt, calendar: calendar)
        self.meetingId = meetingId
        self.caption = caption
        self.ocrText = ocrText
        self.useAsDayCover = useAsDayCover
        self.dominantPalette = dominantPalette
        self.uploadId = uploadId ?? id
        self.syncedToMacAt = syncedToMacAt.map(YapMediaTimestamp.rounded)
        self.macReceipt = macReceipt
        self.video = video
        self.page = page
        self.redaction = redaction
        self.protection = protection
        self.look = look
        self.subject = subject
        self.glimpse = glimpse
        self.context = context
        self.capturedWhileLocked = capturedWhileLocked
        self.sharedBy = sharedBy
    }

    private enum CodingKeys: String, CodingKey {
        case id, capturedAt, kind, imageFilename, dateKey, meetingId, caption, ocrText, useAsDayCover
        case dominantPalette, uploadId, syncedToMacAt, macReceipt, video
        case page, redaction, protection
        case look, subject, glimpse, context, capturedWhileLocked, sharedBy
    }

    /// A record with a field missing or unreadable keeps the rest.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        // Written by `encode(to:)` with its milliseconds. A record from before that has whole
        // seconds, in whatever way its encoder wrote a date.
        if let taken = c.yapTimestamp(.capturedAt) {
            capturedAt = taken
        } else {
            capturedAt = YapMediaTimestamp.rounded(try c.decode(Date.self, forKey: .capturedAt))
        }
        kind = (try? c.decodeIfPresent(YapVisualMomentKind.self, forKey: .kind)) ?? .ambientPhoto
        let filename = c.yapString(.imageFilename) ?? ""
        imageFilename = Self.isValidImageFilename(filename) ? filename : Self.imageFilename(for: id)
        dateKey = c.yapString(.dateKey) ?? YapVibesDates.dayKey(for: capturedAt, calendar: .current)
        meetingId = try? c.decodeIfPresent(UUID.self, forKey: .meetingId)
        caption = c.yapString(.caption)
        ocrText = c.yapString(.ocrText)
        useAsDayCover = c.yapBool(.useAsDayCover) ?? false
        dominantPalette = try? c.decodeIfPresent(YapVibesPalette.self, forKey: .dominantPalette)
        uploadId = (try? c.decodeIfPresent(UUID.self, forKey: .uploadId)) ?? id
        syncedToMacAt = c.yapTimestamp(.syncedToMacAt)
            ?? (try? c.decodeIfPresent(Date.self, forKey: .syncedToMacAt)).map(YapMediaTimestamp.rounded)
        macReceipt = try? c.decodeIfPresent(YapMediaReceipt.self, forKey: .macReceipt)
        // A clip whose record names a file that is not a clip's is a photo: its poster.
        let clip = try? c.decodeIfPresent(YapVisualVideo.self, forKey: .video)
        video = clip.flatMap { YapVisualVideo.isValidFilename($0.filename) ? $0 : nil }
        let found = try? c.decodeIfPresent(YapVisualPage.self, forKey: .page)
        page = found.flatMap { Self.isValidImageFilename($0.otherFilename) ? $0 : nil }
        redaction = try? c.decodeIfPresent(YapRedactionRecipe.self, forKey: .redaction)
        if c.contains(.protection) {
            // A lock that cannot be read is a lock: nothing of the moment is shown.
            protection = (try? c.decodeIfPresent(YapVisualProtection.self, forKey: .protection))
                ?? YapVisualProtection(isLocked: true)
        }
        // Not in a record from before them. One that cannot be read is not there.
        look = try? c.decodeIfPresent(YapLookRecipe.self, forKey: .look)
        subject = try? c.decodeIfPresent(YapVisualSubject.self, forKey: .subject)
        let motion = try? c.decodeIfPresent(YapGlimpse.self, forKey: .glimpse)
        glimpse = motion.flatMap { YapGlimpse.isValidFilename($0.filename) ? $0 : nil }
        context = try? c.decodeIfPresent(YapSnapContext.self, forKey: .context)
        capturedWhileLocked = c.yapBool(.capturedWhileLocked) ?? false
        sharedBy = c.yapString(.sharedBy)
    }

    /// The two times are written as `YapMediaTimestamp` writes them, with their milliseconds,
    /// whatever the encoder does with a `Date`. The store's own way drops the fraction, and a
    /// moment read back would then not be the moment that was saved: not equal to it, and
    /// not the same bytes when it is sent to the Mac a second time.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(YapMediaTimestamp.string(from: capturedAt), forKey: .capturedAt)
        try c.encode(kind, forKey: .kind)
        try c.encode(imageFilename, forKey: .imageFilename)
        try c.encode(dateKey, forKey: .dateKey)
        try c.encodeIfPresent(meetingId, forKey: .meetingId)
        try c.encodeIfPresent(caption, forKey: .caption)
        try c.encodeIfPresent(ocrText, forKey: .ocrText)
        try c.encode(useAsDayCover, forKey: .useAsDayCover)
        try c.encodeIfPresent(dominantPalette, forKey: .dominantPalette)
        try c.encode(uploadId, forKey: .uploadId)
        try c.encodeIfPresent(syncedToMacAt.map(YapMediaTimestamp.string(from:)), forKey: .syncedToMacAt)
        try c.encodeIfPresent(macReceipt, forKey: .macReceipt)
        try c.encodeIfPresent(video, forKey: .video)
        try c.encodeIfPresent(page, forKey: .page)
        try c.encodeIfPresent(redaction, forKey: .redaction)
        try c.encodeIfPresent(protection, forKey: .protection)
        try c.encodeIfPresent(look, forKey: .look)
        try c.encodeIfPresent(subject, forKey: .subject)
        try c.encodeIfPresent(glimpse, forKey: .glimpse)
        try c.encodeIfPresent(context, forKey: .context)
        // Only of one that was: every other record stays as it is.
        if capturedWhileLocked { try c.encode(true, forKey: .capturedWhileLocked) }
        try c.encodeIfPresent(sharedBy, forKey: .sharedBy)
    }

    /// A video clip, not a photo.
    public var isVideo: Bool {
        video != nil
    }

    /// Locked with Face ID. Its photo, its clip and its words are in the vault, and the
    /// record has none of them.
    public var isLocked: Bool {
        protection?.isLocked ?? false
    }

    /// Blocks were painted over it.
    public var isRedacted: Bool {
        redaction?.isEmpty == false
    }

    /// Whether this moment goes to the paired Mac. A photo does, unless it is locked. A clip
    /// stays on this iPhone: the Mac takes a JPEG of at most 2 MB (`POST /v1/media`), and a
    /// clip is neither.
    public var goesToMac: Bool {
        !isVideo && !isLocked
    }

    /// The pill on it in the timeline: `Whiteboard`, or `Whiteboard Clip` for a video.
    public var displayLabel: String {
        guard isVideo else { return kind.displayLabel }
        return kind == .ambientPhoto ? "Clip" : "\(kind.displayLabel) Clip"
    }

    public static func imageFilename(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).jpg"
    }

    /// A UUID and `.jpg`, nothing else: no slash, no dot-dot. Anything else never becomes
    /// part of a file path.
    public static func isValidImageFilename(_ filename: String) -> Bool {
        guard filename.hasSuffix(".jpg"), filename.utf8.count == 40 else { return false }
        return UUID(uuidString: String(filename.dropLast(4))) != nil
    }

    /// Every file this moment has in `visual-moments/`: its photo or poster, its clip, the
    /// other picture of its page, and what it has in the vault. A locked one has nothing outside
    /// the vault, whatever its record still calls its clip; one whose lock could not be read
    /// keeps every file there may be.
    public var filenames: [String] {
        if let protection, protection.isLocked, protection.photo != nil { return protection.filenames }
        // One at a time: Swift 6.2 gives up on them as one sum.
        var all = [imageFilename]
        if let video { all.append(video.filename) }
        if let page { all.append(page.otherFilename) }
        if let glimpse { all.append(glimpse.filename) }
        all += protection?.filenames ?? []
        return all
    }

    /// The photos that were in `before` and are in `after` no longer: deleted, cleared, or
    /// removed to make room. Whatever was decoded from them can go.
    public static func imageFilenames(removedFrom before: [YapVisualMoment], in after: [YapVisualMoment]) -> [String] {
        let kept = Set(after.map(\.imageFilename))
        var seen = Set<String>()
        return before.map(\.imageFilename).filter { !kept.contains($0) && seen.insert($0).inserted }
    }

    public var trimmedCaption: String? {
        Self.nonEmpty(caption)
    }

    public var trimmedOCRText: String? {
        Self.nonEmpty(ocrText)
    }

    /// There is something to read: a caption, or text in the photo.
    public var hasText: Bool {
        trimmedCaption != nil || trimmedOCRText != nil
    }

    /// The photo itself shows words.
    public var showsWriting: Bool {
        kind.isMeetingMaterial || trimmedOCRText != nil
    }

    /// Privacy Lock keeps this photo off a day's cover: it shows words, or it is an Ambient
    /// moment. Only a picture taken to be a cover is left.
    public var isHiddenByPrivacyLock: Bool {
        showsWriting || isFromAmbient
    }

    /// Taken in an Ambient moment, or filed under one by the Mac, beside a meeting or not.
    var isFromAmbient: Bool {
        kind == .ambientPhoto || macReceipt?.belongsToAmbient == true
    }

    /// The Mac makes this photo its day's cover when it arrives: the Mac goes by the switch
    /// and by the kind alike (`kind == .dayCover || useAsDayCover`).
    public var becomesCoverOnMac: Bool {
        useAsDayCover || kind == .dayCover
    }

    /// Sent as it is, this photo becomes a cover on the Mac that Privacy Lock has to hide.
    public var isPrivateCoverOnMac: Bool {
        becomesCoverOnMac && isHiddenByPrivacyLock
    }

    /// A photo taken as a cover that is the cover no longer is a photo like any other. Left
    /// a `.dayCover`, the Mac would make it the cover again the next time it is sent, over
    /// the one chosen in its place. Returns `true` when the kind changed.
    @discardableResult
    public mutating func settleCoverKind() -> Bool {
        guard kind == .dayCover, !useAsDayCover else { return false }
        kind = .ambientPhoto
        return true
    }

    /// `moments` with every photo an earlier build left a `.dayCover` after its cover switch
    /// went off made a photo like any other, and due to go to the Mac again as one.
    ///
    /// That build did not settle the kind when the switch changed. Sent as it was, such a
    /// record would become the day's cover on the Mac again, over the one chosen since. The
    /// new `uploadId` follows from the old one, so the same record settles the same way
    /// every time it is read, in Yap and in Yap Keyboard alike.
    public static func settlingLegacyCovers(_ moments: [YapVisualMoment]) -> [YapVisualMoment] {
        guard moments.contains(where: { $0.kind == .dayCover && !$0.useAsDayCover }) else { return moments }
        return moments.map { moment in
            var settled = moment
            guard settled.settleCoverKind() else { return moment }
            // The Mac has to hear that this photo is not the cover.
            settled.uploadId = YapSyncID.uuid(from: "yap.settled-cover.\(moment.uploadId.uuidString)")
            settled.syncedToMacAt = nil
            return settled
        }
    }

    /// The order photos go to the Mac in: as they come, with the ones the Mac makes a cover
    /// after all the others. The Mac's cover of a day is the last one it was sent, so the
    /// photo that is the cover now goes after the one that stopped being it.
    public static func inUploadOrder(_ moments: [YapVisualMoment]) -> [YapVisualMoment] {
        moments.filter { !$0.becomesCoverOnMac } + moments.filter(\.becomesCoverOnMac)
    }

    public var isSyncedToMac: Bool {
        syncedToMacAt != nil
    }

    /// The Mac has to be sent this moment again, as a version it has not seen: under a new
    /// `uploadId`, because the Mac keeps what first arrived under an id.
    public mutating func needsUploadAgain() {
        uploadId = UUID()
        syncedToMacAt = nil
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// The clip of a video moment: `visual-moments/<id>.mov`, beside its poster frame.
public struct YapVisualVideo: Codable, Equatable, Sendable {
    /// `<id>.mov` inside `visual-moments/`. Never a path.
    public var filename: String
    public var durationSeconds: Double
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Recorded with sound. A clip taken while Ambient Listening or a meeting had the
    /// microphone has none: the camera leaves the microphone to them.
    public var hasAudio: Bool
    public var byteCount: Int

    public init(
        filename: String,
        durationSeconds: Double,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        hasAudio: Bool = false,
        byteCount: Int = 0
    ) {
        self.filename = filename
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
        self.hasAudio = hasAudio
        self.byteCount = max(0, byteCount)
    }

    private enum CodingKeys: String, CodingKey {
        case filename, durationSeconds, pixelWidth, pixelHeight, hasAudio, byteCount
    }

    /// A record with a field missing or unreadable keeps the rest.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            filename: try c.decode(String.self, forKey: .filename),
            durationSeconds: (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0,
            pixelWidth: (try? c.decodeIfPresent(Int.self, forKey: .pixelWidth)) ?? 0,
            pixelHeight: (try? c.decodeIfPresent(Int.self, forKey: .pixelHeight)) ?? 0,
            hasAudio: (try? c.decodeIfPresent(Bool.self, forKey: .hasAudio)) ?? false,
            byteCount: (try? c.decodeIfPresent(Int.self, forKey: .byteCount)) ?? 0
        )
    }

    public static func filename(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).mov"
    }

    /// A UUID and `.mov`, nothing else: no slash, no dot-dot.
    public static func isValidFilename(_ filename: String) -> Bool {
        guard filename.hasSuffix(".mov"), filename.utf8.count == 40 else { return false }
        return UUID(uuidString: String(filename.dropLast(4))) != nil
    }

    /// `0:14`.
    public var durationLabel: String {
        YapCameraReadout.clock(durationSeconds)
    }
}

/// What the Mac did with a photo it saved (`POST /v1/media`).
public struct YapMediaReceipt: Codable, Equatable, Sendable {
    /// `attachedTo` of a photo the Mac filed with an Ambient moment.
    public static let ambientAttachment = "ambient"

    /// `meeting`, `ambient` or `dayCover`.
    public var attachedTo: String?
    /// The meeting or Ambient session on the Mac the photo was filed with.
    public var sessionId: String?
    /// True when a photo filed with a meeting is Ambient's as well. `nil` from a Mac that does
    /// not say, and in a receipt kept by an earlier build.
    public var alsoAttachedToAmbient: Bool?
    /// The Ambient session on the Mac such a photo is also filed with, once it has a name.
    public var ambientSessionId: String?
    /// The day's cover on the Mac, as `GET /v1/vibes` names it, once this photo became it.
    public var artworkId: String?
    public var artworkEtag: String?
    /// The Mac made this photo a day's cover.
    public var dayCoverUpdated: Bool

    public init(
        attachedTo: String? = nil,
        sessionId: String? = nil,
        artworkId: String? = nil,
        artworkEtag: String? = nil,
        dayCoverUpdated: Bool = false,
        alsoAttachedToAmbient: Bool? = nil,
        ambientSessionId: String? = nil
    ) {
        self.attachedTo = attachedTo
        self.sessionId = sessionId
        self.alsoAttachedToAmbient = alsoAttachedToAmbient
        self.ambientSessionId = ambientSessionId
        self.artworkId = artworkId
        self.artworkEtag = artworkEtag
        self.dayCoverUpdated = dayCoverUpdated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        attachedTo = c.yapString(.attachedTo)
        sessionId = c.yapString(.sessionId)
        artworkId = c.yapArtworkID(.artworkId)
        artworkEtag = c.yapString(.artworkEtag)
        dayCoverUpdated = c.yapBool(.dayCoverUpdated) ?? false
        alsoAttachedToAmbient = c.yapBool(.alsoAttachedToAmbient)
        ambientSessionId = c.yapString(.ambientSessionId)
    }

    /// The Mac filed the photo with Ambient, alone or beside a meeting. An Ambient session is
    /// enough to say so, with or without the flag.
    public var belongsToAmbient: Bool {
        attachedTo == Self.ambientAttachment || alsoAttachedToAmbient == true || ambientSessionId != nil
    }

    /// The artwork of the day this photo is, or was, the Mac's cover of.
    public var coverArtworkId: String? {
        dayCoverUpdated ? artworkId : nil
    }

    /// This receipt, keeping what an earlier one knew about a cover. A later version of a
    /// moment that is no longer a cover does not take the cover the Mac already made away.
    public func keepingCover(of earlier: YapMediaReceipt?) -> YapMediaReceipt {
        guard coverArtworkId == nil, let earlier, earlier.coverArtworkId != nil else { return self }
        var merged = self
        merged.artworkId = earlier.artworkId
        merged.artworkEtag = earlier.artworkEtag
        merged.dayCoverUpdated = true
        return merged
    }
}

/// One version of a day's cover on the Mac that is a photo from this iPhone.
///
/// The Mac names a day's cover by the day and nothing else (`artworkId`), whatever is on
/// it: the cover it painted, a photo sent from here, the cover it painted afterwards. What
/// tells them apart is the validator (`artworkEtag`), which changes with the file. So the
/// Mac's copy of a photo is known by the two together, as the Mac gave them when it made
/// the photo the day's cover (`YapMediaReceipt`), and a cover of the same day with another
/// validator is not that photo.
public struct YapPhotoCoverVersion: Codable, Hashable, Sendable {
    public var artworkId: String
    public var artworkEtag: String

    public init(artworkId: String, artworkEtag: String) {
        self.artworkId = artworkId
        self.artworkEtag = artworkEtag
    }

    /// The version the Mac said this photo became, or `nil` when the Mac did not make it a
    /// cover, or did not say which version of the day's cover it is.
    public init?(receipt: YapMediaReceipt?) {
        guard let receipt, let artwork = receipt.coverArtworkId, let etag = receipt.artworkEtag else { return nil }
        self.init(artworkId: artwork, artworkEtag: etag)
        guard isValid else { return nil }
    }

    var isValid: Bool {
        YapArtwork.isValidID(artworkId) && YapArtwork.isValidEtag(artworkEtag)
    }
}

/// A day on which a photo Privacy Lock hides went to the Mac to be its cover.
///
/// Written before the photo is sent, and kept whatever happens to the photo afterwards. The
/// Mac's answer may never arrive, and the photo may be deleted here while it is on its way;
/// the Mac has its copy all the same and shows it as that day's cover.
public struct YapPrivateCoverDay: Codable, Equatable, Sendable {
    /// The day on this iPhone (`YapVisualMoment.dateKey`).
    public var dateKey: String
    /// When the first and the last such photo of the day were taken. The Mac files a photo
    /// under the day it was taken on in its own time zone, which these two give.
    public var earliest: Date
    public var latest: Date

    public init(dateKey: String, earliest: Date, latest: Date) {
        self.dateKey = dateKey
        self.earliest = YapMediaTimestamp.rounded(min(earliest, latest))
        self.latest = YapMediaTimestamp.rounded(max(earliest, latest))
    }

    public init(moment: YapVisualMoment) {
        self.init(dateKey: moment.dateKey, earliest: moment.capturedAt, latest: moment.capturedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case dateKey, earliest, latest
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let key = try c.decode(String.self, forKey: .dateKey)
        // One of the two times is enough to place the day.
        let first = c.yapTimestamp(.earliest)
        let last = c.yapTimestamp(.latest)
        guard let anchor = first ?? last else {
            throw DecodingError.dataCorruptedError(forKey: .earliest, in: c, debugDescription: "No time")
        }
        self.init(dateKey: key, earliest: first ?? anchor, latest: last ?? anchor)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dateKey, forKey: .dateKey)
        try c.encode(YapMediaTimestamp.string(from: earliest), forKey: .earliest)
        try c.encode(YapMediaTimestamp.string(from: latest), forKey: .latest)
    }

    /// The days this names in Vibes counted in `calendar`: the iPhone's own day, and every
    /// day from the first photo to the last as `calendar` counts them.
    public func dayKeys(calendar: Calendar) -> Set<String> {
        var keys: Set<String> = [dateKey, YapVibesDates.dayKey(for: latest, calendar: calendar)]
        var day = earliest
        // One day of this iPhone's is two of the Mac's at most; a few more for a time zone
        // changed in between.
        for _ in 0..<8 where day <= latest {
            keys.insert(YapVibesDates.dayKey(for: day, calendar: calendar))
            guard let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day)) else { break }
            day = next
        }
        return keys
    }

    /// This day, widened to take in `other`, which names the same day.
    func merged(with other: YapPrivateCoverDay) -> YapPrivateCoverDay {
        YapPrivateCoverDay(dateKey: dateKey, earliest: min(earliest, other.earliest), latest: max(latest, other.latest))
    }
}

// MARK: - Text Read Off a Photo

/// One line of text found in a photo, where it was found. Coordinates run from 0 to 1 with
/// the origin at the bottom left, as Vision reports them.
public struct YapRecognizedTextLine: Equatable, Sendable {
    public var text: String
    public var confidence: Double
    public var minX: Double
    public var midY: Double
    public var height: Double

    public init(text: String, confidence: Double = 1, minX: Double = 0, midY: Double = 0, height: Double = 0) {
        self.text = text
        self.confidence = confidence
        self.minX = minX
        self.midY = midY
        self.height = height
    }
}

public enum YapVisualOCRText {
    /// The most text kept for one photo.
    public static let maxCharacters = 6_000
    /// A line the recognizer was less sure of than this is left out.
    public static let minimumConfidence = 0.3

    /// The lines in reading order: top to bottom, and left to right where two share a row.
    /// `nil` when nothing readable was found.
    public static func assemble(_ lines: [YapRecognizedTextLine]) -> String? {
        let kept = lines
            .filter { $0.confidence >= minimumConfidence }
            .sorted { $0.midY != $1.midY ? $0.midY > $1.midY : $0.minX < $1.minX }

        var rows: [[YapRecognizedTextLine]] = []
        for line in kept {
            if let last = rows.last, let anchor = last.first,
               abs(anchor.midY - line.midY) < 0.5 * max(0.004, min(anchor.height, line.height)) {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        let text = rows
            .map { row in row.sorted { $0.minX < $1.minX }.map(\.text).joined(separator: " ") }
            .joined(separator: "\n")
        return clean(text)
    }

    /// One trimmed line per line, blank lines gone, at most `maxCharacters`.
    public static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        let joined = String(lines.joined(separator: "\n").prefix(maxCharacters))
        return joined.isEmpty ? nil : joined
    }

    /// The first `limit` lines that say something, each once, with their bullet marks and
    /// numbering removed: "• Ship Friday" and "2) Ship Friday" both read "Ship Friday".
    public static func keyLines(_ text: String, limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = strippingListMarker(raw.trimmingCharacters(in: .whitespaces))
            guard line.unicodeScalars.filter({ CharacterSet.alphanumerics.contains($0) }).count >= 2 else { continue }
            guard seen.insert(line.lowercased()).inserted else { continue }
            result.append(line)
            if result.count >= limit { break }
        }
        return result
    }

    /// One line for a card in the timeline.
    public static func preview(_ text: String, lines: Int = 3, limit: Int = 160) -> String {
        shortened(keyLines(text, limit: lines).joined(separator: " · "), limit: limit)
    }

    static func shortened(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(max(1, limit - 3))
        if let lastSpace = cut.lastIndex(of: " ") {
            return String(cut[..<lastSpace]) + "…"
        }
        return String(cut) + "…"
    }

    private static let listMarkers = CharacterSet(charactersIn: "•·-–—*▪◦○●■□>→✓✔☐☑")

    private static func strippingListMarker(_ line: String) -> String {
        var rest = Substring(line)
        // "1." and "2)" at the start of a line are numbering.
        let digits = rest.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 2 {
            let after = rest.dropFirst(digits.count)
            if let mark = after.first, mark == "." || mark == ")", after.dropFirst().first?.isWhitespace == true {
                rest = after.dropFirst()
            }
        }
        while let first = rest.unicodeScalars.first,
              listMarkers.contains(first) || CharacterSet.whitespaces.contains(first) {
            rest = rest.dropFirst()
        }
        return String(rest).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Quick Catch-Up

/// What a photo adds to Quick Catch-Up: one bullet for what was on the whiteboard or the
/// slide, and what was said about it.
///
/// `YapQuickRecapEngine` calls this only when Privacy Lock is off. Locked, it never asks
/// for the photos at all.
public enum YapVisualCatchUp {
    /// Out of the four bullets a summary has, at most this many are about photos.
    public static let maxBullets = 2
    public static let bulletLength = 135
    static let linesPerBullet = 4

    /// The photos taken within `[now - window, now]` that have something to read, oldest first.
    public static func recent(
        _ moments: [YapVisualMoment],
        window: YapCatchUpWindow,
        now: Date
    ) -> [YapVisualMoment] {
        let cutoff = now.addingTimeInterval(-window.seconds)
        return moments
            .filter { $0.capturedAt >= cutoff && $0.capturedAt <= now.addingTimeInterval(2) && $0.hasText }
            .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id.uuidString < $1.id.uuidString }
    }

    /// "Whiteboard: Launch plan · Ship Friday · QA sign-off", or `nil` for a photo with
    /// nothing to read.
    public static func bullet(for moment: YapVisualMoment) -> String? {
        let lines = moment.trimmedOCRText.map { YapVisualOCRText.keyLines($0, limit: linesPerBullet) } ?? []
        let written = lines.joined(separator: " · ")
        let said = moment.trimmedCaption?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        let body: String
        switch (said.isEmpty, written.isEmpty) {
        case (true, true): return nil
        case (false, true): body = said
        case (true, false): body = written
        case (false, false): body = "\(said) — \(written)"
        }
        let label = moment.kind.displayLabel
        return "\(label): \(YapVisualOCRText.shortened(body, limit: bulletLength - label.count - 2))"
    }

    /// The photos that get a bullet: the newest `maxBullets`, oldest first.
    static func featured(_ recent: [YapVisualMoment]) -> [(moment: YapVisualMoment, bullet: String)] {
        let withBullets = recent.compactMap { moment in bullet(for: moment).map { (moment, $0) } }
        return Array(withBullets.suffix(maxBullets))
    }

    /// "1 whiteboard", "2 slides", "3 visual notes".
    public static func countLabel(_ moments: [YapVisualMoment]) -> String {
        let count = moments.count
        let kinds = Set(moments.map(\.kind))
        guard kinds.count == 1, let kind = kinds.first else {
            return count == 1 ? "1 visual note" : "\(count) visual notes"
        }
        let noun: String
        switch kind {
        case .whiteboard: noun = "whiteboard"
        case .slide: noun = "slide"
        case .ambientPhoto, .dayCover: noun = "photo"
        }
        return count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    /// Adds the photos' bullets to a summary of the turns. `recent` is what `recent(_:window:now:)`
    /// returned. The summary keeps four bullets at most.
    public static func folding(
        _ recent: [YapVisualMoment],
        into summary: YapCatchUpSummary,
        bulletLimit: Int = 4
    ) -> YapCatchUpSummary {
        // A locked summary stays empty whatever it is handed.
        guard !summary.isPrivacyLocked else { return summary }
        let picked = featured(recent)
        guard !picked.isEmpty else { return summary }

        var folded = summary
        let spoken = summary.bullets.prefix(max(0, bulletLimit - picked.count))
        folded.bullets = Array(spoken) + picked.map(\.bullet)
        folded.photoBullets = picked.map(\.bullet)
        let label = countLabel(recent)
        if summary.turnCount == 0 {
            folded.headline = "Visual notes · \(label)"
            if let last = picked.last?.moment.capturedAt {
                let formatter = DateFormatter()
                formatter.timeStyle = .short
                formatter.dateStyle = .none
                folded.timeSpanDescription = "Last \(summary.window.shortLabel) · \(formatter.string(from: last))"
            }
        } else {
            folded.headline = "\(summary.headline) · \(label)"
        }
        return folded
    }

    static func hash(_ recent: [YapVisualMoment], into hasher: inout Hasher) {
        hasher.combine(recent.count)
        for moment in recent {
            hasher.combine(moment.id)
            hasher.combine(moment.kind)
            hasher.combine(moment.caption)
            hasher.combine(moment.ocrText)
        }
    }
}

// MARK: - Persistence

public extension YapSharedStore {
    static let visualMomentsDirectoryName = "visual-moments"
    /// The most photos kept. Past it the oldest go, and a day's cover goes last.
    static let visualMomentLimit = 240
    static let visualMomentByteLimit = 160 * 1024 * 1024

    /// Where the photos are: `visual-moments/` in the shared container.
    var visualMomentsDirectory: URL {
        containerURL.appendingPathComponent(Self.visualMomentsDirectoryName, isDirectory: true)
    }

    /// The file a photo is in. `nil` for a name that is not a photo's. Not for the app: what
    /// opens a file by its path follows a link in its place (`stageVisualMoment`).
    internal func visualMomentImageURL(filename: String) -> URL? {
        guard YapVisualMoment.isValidImageFilename(filename) else { return nil }
        return visualMomentsDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    internal func visualMomentImageURL(for moment: YapVisualMoment) -> URL? {
        visualMomentImageURL(filename: moment.imageFilename)
    }

    func visualMomentImageData(for moment: YapVisualMoment) -> Data? {
        visualMomentImageData(filename: moment.imageFilename)
    }

    // The photos and clips are read, saved and deleted in the opened folder (`withSubfolder`),
    // so that a link in place of it, or of Yap's folder, is never followed.

    func visualMomentImageData(filename: String) -> Data? {
        guard YapVisualMoment.isValidImageFilename(filename) else { return nil }
        return (try? withSubfolder(Self.visualMomentsDirectoryName) {
            try $0.data(of: filename, maximumBytes: .max - 1)
        }) ?? nil
    }

    internal func hasVisualMomentImage(filename: String) -> Bool {
        guard YapVisualMoment.isValidImageFilename(filename) else { return false }
        return (try? withSubfolder(Self.visualMomentsDirectoryName) { $0.hasFile(filename) }) ?? false
    }

    /// The most clips kept, and the most room they take. Past either the oldest go.
    static let visualVideoLimit = 24
    static let visualVideoByteLimit = 2 * 1024 * 1024 * 1024

    /// The file a clip is in. `nil` for a name that is not a clip's. Not for the app either.
    internal func visualMomentVideoURL(filename: String) -> URL? {
        guard YapVisualVideo.isValidFilename(filename) else { return nil }
        return visualMomentsDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    /// The clip of a video moment. `nil` for a photo.
    internal func visualMomentVideoURL(for moment: YapVisualMoment) -> URL? {
        moment.video.flatMap { visualMomentVideoURL(filename: $0.filename) }
    }

    /// A copy of the clip, or of the photo when it is not one, to play or to share. `nil` when
    /// there is no such file, and when it, its folder or Yap's folder is a link.
    func stageVisualMoment(
        _ moment: YapVisualMoment, inTemporary temporary: URL = FileManager.default.temporaryDirectory
    ) -> YapStagedMoment? {
        let name = moment.video?.filename ?? moment.imageFilename
        guard moment.isVideo ? YapVisualVideo.isValidFilename(name) : YapVisualMoment.isValidImageFilename(name) else {
            return nil
        }
        return (try? withSubfolder(Self.visualMomentsDirectoryName) {
            try YapStagedMoment(copying: name, from: $0, inTemporary: temporary)
        }) ?? nil
    }

    /// Saves a clip, its poster frame and its record. The movie at `movieURL` is moved into
    /// `visual-moments/` first and the poster written after it, so a record never points at
    /// a file that is not there; when either fails nothing of the clip is left behind,
    /// `movieURL` included. Returns `false` when it could not be saved.
    @discardableResult
    func addVisualMoment(_ moment: YapVisualMoment, posterJPEG: Data, movieAt movieURL: URL) -> Bool {
        let fileManager = FileManager.default
        guard let video = moment.video, YapVisualVideo.isValidFilename(video.filename) else {
            try? fileManager.removeItem(at: movieURL)
            return false
        }
        do {
            let moved: Void? = try withSubfolder(Self.visualMomentsDirectoryName, creating: true) {
                try $0.moveIn(fileAt: movieURL.path, as: video.filename)
            }
            guard moved != nil else { throw YapDrawerStorageError.notSaved }
        } catch {
            try? fileManager.removeItem(at: movieURL)
            return false
        }
        guard addVisualMoment(moment, jpegData: posterJPEG) else {
            removeVisualMomentFiles([video.filename])
            return false
        }
        return true
    }

    /// Oldest first, like turns.
    func loadVisualMoments() -> [YapVisualMoment] {
        loadVisualMomentRecords().sorted {
            $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    /// Photos the paired Mac does not have yet, or has an older version of, in the order
    /// they are sent: oldest first, and the day's covers last (`inUploadOrder`).
    ///
    /// A clip is never among them: it stays on this iPhone (`goesToMac`).
    func pendingVisualMoments() -> [YapVisualMoment] {
        YapVisualMoment.inUploadOrder(loadVisualMoments().filter { !$0.isSyncedToMac && $0.goesToMac })
    }

    /// Saves a photo and its record. The photo is written first, so a record never points at
    /// a file that is not there. Returns `false` when either could not be written, and then
    /// neither is kept.
    ///
    /// - Parameter otherJPEG: the other picture of its page (`YapVisualPage.otherFilename`).
    @discardableResult
    func addVisualMoment(_ moment: YapVisualMoment, jpegData: Data, otherJPEG: Data? = nil) -> Bool {
        guard !jpegData.isEmpty, YapVisualMoment.isValidImageFilename(moment.imageFilename) else { return false }
        var moment = moment
        if otherJPEG?.isEmpty ?? true { moment.page = nil }
        do {
            let saved: Void? = try withSubfolder(Self.visualMomentsDirectoryName, creating: true) {
                try $0.save(jpegData, as: moment.imageFilename, replacingLinks: true)
                if let otherJPEG, let page = moment.page, YapVisualMoment.isValidImageFilename(page.otherFilename) {
                    try $0.save(otherJPEG, as: page.otherFilename, replacingLinks: true)
                }
            }
            guard saved != nil else { return false }
        } catch {
            return false
        }
        // Records that cannot be made out are written over here. Their photos are lost and were
        // not deleted: the Mac's copies are the only ones left.
        if storedVisualMomentIDs() == nil { try? leaveMediaUploadsOnMac(nil) }
        var moments = loadVisualMomentRecords().filter { $0.id != moment.id }
        moments.append(moment)
        guard saveVisualMomentRecords(Self.keepingOneCoverADay(moments, preferring: moment)) else {
            let named = Set(loadVisualMomentRecords().flatMap(\.filenames))
            removeVisualMomentFiles(moment.filenames.filter { !named.contains($0) })
            return false
        }
        pruneVisualMoments(keeping: moment.id)
        return true
    }

    /// Replaces the record with the same id. Returns `false` when there is none, or when it could
    /// not be written.
    @discardableResult
    func updateVisualMoment(_ moment: YapVisualMoment) -> Bool {
        var moments = loadVisualMomentRecords()
        guard let index = moments.firstIndex(where: { $0.id == moment.id }) else { return false }
        moments[index] = moment
        return saveVisualMomentRecords(Self.keepingOneCoverADay(moments, preferring: moment))
    }

    /// Changes one record in place. What the Mac has is then out of date, so the moment is
    /// sent again as a new version (`needsUploadAgain`), unless `keepsSyncState` says the
    /// change is not one the Mac needs. That holds for a moment the Mac has not saved yet as
    /// well: an upload of the version before the change may be on its way right now.
    @discardableResult
    func updateVisualMoment(
        id: UUID,
        keepsSyncState: Bool = false,
        _ change: (inout YapVisualMoment) -> Void
    ) -> YapVisualMoment? {
        guard var moment = loadVisualMomentRecords().first(where: { $0.id == id }) else { return nil }
        let before = moment
        change(&moment)
        moment.settleCoverKind()
        if moment.isLocked {
            // Text that was still being read, or a caption still being said, as the lock went
            // on. The record of a locked moment has no words in it, whoever writes to it.
            moment.caption = nil
            moment.ocrText = nil
            moment.subject = nil
            moment.context = nil
            moment.useAsDayCover = false
        }
        guard moment != before else { return moment }
        if !keepsSyncState {
            moment.needsUploadAgain()
        }
        updateVisualMoment(moment)
        return moment
    }

    /// The request that sends `moment` to the Mac. Every photo goes through here.
    ///
    /// A photo Privacy Lock hides that the Mac will make a day's cover has its day written
    /// down first (`YapPrivateCoverDay`), before a byte of it leaves. Whatever happens next
    /// (the answer is lost, the upload is called back, the photo is deleted here while it is
    /// on its way), Vibes knows that the Mac's cover of that day is not to be shown while
    /// the lock is on.
    ///
    /// Throws `YapPrivateCoverError.dayNotRecorded` when that day could not be written down
    /// (the disk is full, the file cannot be replaced). The photo must then not be sent:
    /// the Mac would make a cover of it that nothing here knows to hide.
    func mediaUploadRequest(for moment: YapVisualMoment, jpegData: Data) throws -> YapMediaUploadRequest {
        if moment.isPrivateCoverOnMac {
            guard rememberPrivateCoverDays(of: [moment]), isPrivateCoverDayRecorded(for: moment) else {
                throw YapPrivateCoverError.dayNotRecorded
            }
        }
        // A look is made from the day's Vibes: it goes nowhere unless Privacy Lock is known to be off.
        var looks = YapLookRules(loadSettings())
        if !isPrivacyLockConfirmedOff() { looks.isOn = false }
        return YapMediaUploadRequest(moment: moment, jpegData: jpegData, looks: looks)
    }

    /// Whether what is on disk says `moment` was sent to be its day's cover. Read back from
    /// the file, not taken from what was just handed to it.
    internal func isPrivateCoverDayRecorded(for moment: YapVisualMoment) -> Bool {
        let wanted = YapPrivateCoverDay(moment: moment)
        return loadPrivateCoverDayRecords().contains { day in
            day.dateKey == wanted.dateKey && day.earliest <= wanted.earliest && day.latest >= wanted.latest
        }
    }

    /// The Mac answered `saved`, with `receipt` saying what it did with the photo. When the
    /// moment was changed while the upload was under way, the receipt is kept and the moment
    /// stays pending: that newer version still has to go.
    func markVisualMomentSynced(
        _ uploaded: YapVisualMoment,
        receipt: YapMediaReceipt? = nil,
        at date: Date = Date()
    ) {
        var moments = loadVisualMomentRecords()
        let found = moments.firstIndex(where: { $0.id == uploaded.id })
        if let receipt, let artwork = receipt.coverArtworkId {
            // The Mac made a cover of it. Written down apart from the photo, so it holds
            // when the photo was deleted while the answer was on its way.
            let isPrivate = uploaded.isHiddenByPrivacyLock
                || receipt.belongsToAmbient
                || found.map { moments[$0].isHiddenByPrivacyLock } == true
            if isPrivate {
                rememberPrivateCoverArtwork([artwork])
                rememberPrivateCoverDays(of: [uploaded])
            }
        }
        // Which version of the day's cover the photo is, written down apart from the
        // photo as well: it is how the Mac's copy is still known for a photo once the
        // photo is deleted here, or what the Mac said about it is dropped.
        if let version = YapPhotoCoverVersion(receipt: receipt) {
            rememberPhotoCoverVersions([version])
        }
        guard let index = found else { return }
        var current = moments[index]
        var sent = uploaded
        current.syncedToMacAt = nil
        sent.syncedToMacAt = nil
        let isSameVersion = current == sent
        guard isSameVersion || receipt != nil else { return }
        if let receipt {
            // The Mac has a copy whichever version it was: what it did with it is remembered.
            moments[index].macReceipt = receipt.keepingCover(of: moments[index].macReceipt)
        }
        if isSameVersion {
            moments[index].syncedToMacAt = YapMediaTimestamp.rounded(date)
        }
        saveVisualMomentRecords(moments)
    }

    /// The pairing is gone: the user unpaired, or the Mac stopped taking this iPhone's token.
    /// Whichever Mac is paired next may have none of the photos, so all of them are pending
    /// again, and what the last Mac said it did with each is dropped.
    ///
    /// What Privacy Lock hides is not dropped with it. The Vibes that Mac sent are still
    /// here, with the covers it made out of private photos, and they are still on screen
    /// after a token was refused. Only `forgetMacVibes` forgets those.
    func resetVisualMomentSync() {
        resetVisualMomentSync(forgettingPrivateCovers: false)
    }

    /// The user unpaired, and the Mac's Vibes are thrown away: nothing that Mac made is
    /// shown any more, so there is nothing of it left for Privacy Lock to hide. The only
    /// place what is known about its covers is forgotten.
    ///
    /// Which versions of its covers were photos from here is kept (`photoCoverVersions`).
    /// That Mac still has its copies, and shows them again as soon as it is paired again.
    func forgetMacVibes() {
        clearVibesSnapshot()
        resetVisualMomentSync(forgettingPrivateCovers: true)
    }

    internal func resetVisualMomentSync(forgettingPrivateCovers: Bool) {
        let moments = loadVisualMomentRecords()
        if forgettingPrivateCovers {
            saveFormerPrivateCoverArtworkIDs([])
            savePrivateCoverDayRecords([])
        } else {
            // The receipts go; what they said about private covers stays.
            rememberPrivateCovers(of: moments)
        }
        // And which versions of a day's cover are these photos, either way.
        rememberPhotoCoverVersions(of: moments)
        guard moments.contains(where: { $0.isSyncedToMac || $0.macReceipt != nil }) else { return }
        saveVisualMomentRecords(moments.map { moment in
            var moment = moment
            moment.syncedToMacAt = nil
            moment.macReceipt = nil
            return moment
        })
    }

    /// Removes the record and deletes its photo, here and nowhere else. A photo the user deletes
    /// goes through `deleteVisualMoment(_:takingBackFrom:)`.
    ///
    /// The photo goes once the records without it are on disk. Returns `false` when they could not
    /// be written, and the photo is then still here and whole, or when there was none.
    @discardableResult
    func deleteVisualMoment(id: UUID) -> Bool {
        var moments = loadVisualMomentRecords()
        let removed = moments.filter { $0.id == id }
        guard !removed.isEmpty else { return false }
        moments.removeAll { $0.id == id }
        rememberPrivateCovers(of: removed)
        rememberPhotoCoverVersions(of: removed)
        guard saveVisualMomentRecords(moments) else { return false }
        removed.forEach(removeVisualMomentImage)
        return true
    }

    /// Everything goes from this iPhone, and what the Mac was sent stays there. Not a version from
    /// before a lock or blocks: that is taken back, as it was to be, and so is a photo that was
    /// deleted before this, and one that was called back or is held (`leaveMediaUploadsOnMac`). An
    /// upload that merely broke off takes nothing back.
    ///
    /// The records are the only place that says what a lock or blocks were still to take back. So
    /// that is on disk elsewhere first, and then that the rest stays, before a record goes; and the
    /// photos go after the records. Returns `false` when one of these could not be written, or the
    /// records not be read: everything is then still here, to be cleared again.
    @discardableResult
    func clearVisualMoments() -> Bool {
        guard canReadVisualMomentRecords() else { return false }
        finishWhatWasBegun()
        guard queueUnfinishedRemovals() else { return false }
        // Only of the photos that are here. One that is gone already, and still on the list, was
        // deleted, and could not be queued just now: it waits there for the next time. Where the
        // records cannot be made out there is no telling, and every one stays.
        guard (try? leaveMediaUploadsOnMac(storedVisualMomentIDs())) != nil else { return false }
        let removed = loadVisualMomentRecords()
        rememberPrivateCovers(of: removed)
        rememberPhotoCoverVersions(of: removed)
        guard saveVisualMomentRecords([]) else { return false }
        removeSubfolder(Self.visualMomentsDirectoryName)
        takeBackPhotosThatAreGone()
        return true
    }

    // MARK: Covers the Mac Made From Private Photos

    /// The most artwork remembered apart from the photos it was made of.
    static let formerPrivateCoverLimit = 64
    /// The most days remembered. Vibes goes back a month; this is more than a year.
    static let privateCoverDayLimit = 400

    /// The Mac's artwork of every day whose cover it made from a photo Privacy Lock hides:
    /// the photos still on this iPhone, and the ones deleted from it since. The Mac keeps
    /// its copy either way, and `GET /v1/vibes` goes on naming it as that day's cover, so
    /// Vibes leaves that artwork out while the lock is on (`applyingDayCovers`).
    func privateCoverArtworkIDs() -> Set<String> {
        let kept = loadVisualMomentRecords().compactMap(Self.privateCoverArtworkID)
        return Set(kept).union(loadFormerPrivateCoverArtworkIDs())
    }

    /// The days a photo Privacy Lock hides was sent to the Mac to be the cover of, whether
    /// or not the Mac ever answered and whether or not the photo is still here. Vibes leaves
    /// the Mac's cover of those days out while the lock is on (`applyingDayCovers`).
    func privateCoverDays() -> [YapPrivateCoverDay] {
        loadPrivateCoverDayRecords()
    }

    private static func privateCoverArtworkID(of moment: YapVisualMoment) -> String? {
        moment.isHiddenByPrivacyLock ? moment.macReceipt?.coverArtworkId : nil
    }

    /// The photos are going, or what the Mac said about them is; what the Mac made of them
    /// stays on the Mac.
    private func rememberPrivateCovers(of removed: [YapVisualMoment]) {
        rememberPrivateCoverArtwork(removed.compactMap(Self.privateCoverArtworkID))
        // A cover the Mac has answered for was sent as one, whatever the photo is now.
        rememberPrivateCoverDays(of: removed.filter { Self.privateCoverArtworkID(of: $0) != nil })
    }

    private func rememberPrivateCoverArtwork(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var known = loadFormerPrivateCoverArtworkIDs().filter { !ids.contains($0) }
        known.append(contentsOf: ids)
        saveFormerPrivateCoverArtworkIDs(Array(known.suffix(Self.formerPrivateCoverLimit)))
    }

    /// One entry a day, widened to hold every private cover of that day. Returns whether
    /// the days are on disk.
    @discardableResult
    private func rememberPrivateCoverDays(of moments: [YapVisualMoment]) -> Bool {
        guard !moments.isEmpty else { return true }
        var days = loadPrivateCoverDayRecords()
        for moment in moments {
            let day = YapPrivateCoverDay(moment: moment)
            if let index = days.firstIndex(where: { $0.dateKey == day.dateKey }) {
                days[index] = days[index].merged(with: day)
            } else {
                days.append(day)
            }
        }
        // The days longest ago go first.
        days.sort { $0.latest != $1.latest ? $0.latest < $1.latest : $0.dateKey < $1.dateKey }
        return savePrivateCoverDayRecords(Array(days.suffix(Self.privateCoverDayLimit)))
    }

    // MARK: Covers the Mac Made From Photos

    /// The most versions remembered apart from the photos. Vibes goes back a month, and a
    /// day has one cover; a photo sent again after a change can add a version.
    static let photoCoverVersionLimit = 256

    /// Every version of a day's cover on the Mac that is a photo from this iPhone: the
    /// photos still here, and the ones deleted since, or whose receipt was dropped. The Mac
    /// keeps its copy either way and goes on naming it as that day's cover, so with
    /// "Real-Photo Day Covers" off Vibes leaves exactly these out (`applyingDayCovers`).
    /// A cover the Mac paints for the same day afterwards is another version, and is not
    /// among them.
    func photoCoverVersions() -> Set<YapPhotoCoverVersion> {
        let kept = loadVisualMomentRecords().compactMap { YapPhotoCoverVersion(receipt: $0.macReceipt) }
        return Set(kept).union(loadPhotoCoverVersionRecords())
    }

    /// The photos are going, or what the Mac said about them is; the Mac's copies stay.
    private func rememberPhotoCoverVersions(of moments: [YapVisualMoment]) {
        rememberPhotoCoverVersions(moments.compactMap { YapPhotoCoverVersion(receipt: $0.macReceipt) })
    }

    private func rememberPhotoCoverVersions(_ versions: [YapPhotoCoverVersion]) {
        guard !versions.isEmpty else { return }
        var known = loadPhotoCoverVersionRecords().filter { !versions.contains($0) }
        for version in versions where !known.contains(version) {
            known.append(version)
        }
        // The ones heard of longest ago go first.
        savePhotoCoverVersionRecords(Array(known.suffix(Self.photoCoverVersionLimit)))
    }

    /// How much room the photos take.
    func visualMomentBytes() -> Int {
        visualMomentFiles().reduce(0) { $0 + $1.bytes }
    }

    /// Keeps at most `maxCount` photos and `maxBytes` of them. The ones taken longest ago go
    /// first; a photo that is a day's cover outlasts the ones that are not, and `kept` always
    /// stays. Files in the directory that no record names are removed too. Returns the ids
    /// of the moments that were removed.
    ///
    /// They go from this iPhone only: the Mac keeps the copies it was sent, but for one that was
    /// called back or is held (`leaveMediaUploadsOnMac`). One of which a version is still to be taken
    /// back stays until that has been written down.
    @discardableResult
    func pruneVisualMoments(
        keeping kept: UUID? = nil,
        maxCount: Int = YapSharedStore.visualMomentLimit,
        maxBytes: Int = YapSharedStore.visualMomentByteLimit,
        maxVideoCount: Int = YapSharedStore.visualVideoLimit,
        maxVideoBytes: Int = YapSharedStore.visualVideoByteLimit
    ) -> [UUID] {
        let moments = loadVisualMomentRecords()
        let files = visualMomentFiles()
        let sizes = Dictionary(files.map { ($0.name, $0.bytes) }, uniquingKeysWith: { first, _ in first })

        // Most worth keeping first: the one just saved, then covers, then the newest.
        let ranked = moments.sorted { a, b in
            if (a.id == kept) != (b.id == kept) { return a.id == kept }
            if a.useAsDayCover != b.useAsDayCover { return a.useAsDayCover }
            if a.capturedAt != b.capturedAt { return a.capturedAt > b.capturedAt }
            return a.id.uuidString < b.id.uuidString
        }
        var survivors = Set<UUID>()
        var removed: [YapVisualMoment] = []
        var bytes = 0
        var clips = 0
        var clipBytes = 0
        for moment in ranked {
            // A photo, or a clip's poster, counts against the room photos have. The clip
            // itself has room of its own: one clip is larger than every photo together.
            let clipFiles = Set([moment.video?.filename, moment.protection?.clip].compactMap { $0 })
            let size = moment.filenames.filter { !clipFiles.contains($0) }.reduce(0) { $0 + (sizes[$1] ?? 0) }
            var fits = survivors.count < max(0, maxCount) && bytes + size <= max(0, maxBytes)
            let clipSize = moment.video.map { video in clipFiles.compactMap { sizes[$0] }.max() ?? video.byteCount } ?? 0
            if moment.isVideo {
                fits = fits && clips < max(0, maxVideoCount) && clipBytes + clipSize <= max(0, maxVideoBytes)
            }
            if moment.id == kept || fits || moment.protection?.unfinished != nil {
                survivors.insert(moment.id)
                bytes += size
                if moment.isVideo {
                    clips += 1
                    clipBytes += clipSize
                }
            } else {
                removed.append(moment)
            }
        }
        if !removed.isEmpty {
            // Not without that being on disk. They go the next time then.
            guard (try? leaveMediaUploadsOnMac(Set(removed.map(\.id)))) != nil else { return [] }
            rememberPrivateCovers(of: removed)
            rememberPhotoCoverVersions(of: removed)
            guard saveVisualMomentRecords(moments.filter { survivors.contains($0.id) }) else { return [] }
        }
        let named = Set(moments.filter { survivors.contains($0.id) }.flatMap(\.filenames))
        removeVisualMomentFiles(files.map(\.name).filter { !named.contains($0) })
        return removed.map(\.id)
    }

    /// Deletes everything the moment has here, in the vault as well.
    private func removeVisualMomentImage(_ moment: YapVisualMoment) {
        removeVisualMomentFiles(moment.filenames.filter {
            YapVisualMoment.isValidImageFilename($0) || YapVisualVideo.isValidFilename($0)
                || YapVisualProtection.isValidFilename($0) || YapGlimpse.isValidFilename($0)
        })
    }

    internal func removeVisualMomentFiles(_ names: [String]) {
        guard !names.isEmpty else { return }
        _ = try? withSubfolder(Self.visualMomentsDirectoryName) { folder in
            for name in names { try? folder.removeAll(name) }
        }
    }

    private func visualMomentFiles() -> [(name: String, bytes: Int)] {
        let entries = (try? withSubfolder(Self.visualMomentsDirectoryName) { try $0.entries() }) ?? []
        return entries.filter { !$0.name.hasPrefix(".") }.map { ($0.name, $0.byteCount) }
    }

    /// A day has one cover. When `preferred` is one, it replaces any other on its day;
    /// otherwise the newest of a day's covers stays. A photo that is not a cover is not a
    /// `.dayCover` either (`settleCoverKind`).
    private static func keepingOneCoverADay(
        _ moments: [YapVisualMoment],
        preferring preferred: YapVisualMoment
    ) -> [YapVisualMoment] {
        var winners: [String: YapVisualMoment] = [:]
        for moment in moments where moment.useAsDayCover {
            guard let current = winners[moment.dateKey] else {
                winners[moment.dateKey] = moment
                continue
            }
            let momentWins: Bool
            if moment.id == preferred.id {
                momentWins = true
            } else if current.id == preferred.id {
                momentWins = false
            } else {
                momentWins = moment.capturedAt > current.capturedAt
            }
            if momentWins { winners[moment.dateKey] = moment }
        }
        return moments.map { moment in
            var settled = moment
            if settled.useAsDayCover, winners[settled.dateKey]?.id != settled.id {
                settled.useAsDayCover = false
            }
            settled.settleCoverKind()
            guard settled != moment else { return moment }
            // The Mac has to hear that this photo is no longer the cover.
            settled.needsUploadAgain()
            return settled
        }
    }
}

// MARK: - Real-Photo Day Covers

public extension YapLocalVibesBuilder {
    /// Puts the photos chosen as covers on their days, so the Vibes tab shows them at once,
    /// with or without a Mac.
    ///
    /// The photo and its colors replace the day's own. A day with nothing else in it still
    /// gets its cover. Days are counted in `calendar`, which is the Mac's time zone when
    /// there is a Mac, so a cover lands on the same day the Mac files it under.
    ///
    /// With Privacy Lock on, a photo with writing in it, or of an Ambient moment, is not
    /// shown (`isHiddenByPrivacyLock`): the day keeps its colors, unless they are Ambient's,
    /// and loses the picture and the caption. That goes for the Mac's cover of the day as
    /// well. Once such a photo was sent, the Mac's cover of that day is a copy of it, and
    /// `GET /v1/vibes` names it like any other artwork; it would be drawn the moment the
    /// photo here is held back.
    ///
    /// With "Real-Photo Day Covers" off (`useRealPhotoDayCovers`), no photo is a cover: a
    /// day keeps the cover the Mac painted for it, or its colors when there is none. The
    /// Mac's cover of a day is a copy of the photo once the photo was sent to be one, so
    /// that copy and its caption are left out as well, and the day shows its colors.
    ///
    /// The Mac's copy is told from a cover the Mac painted by its version, not by its
    /// name. The Mac calls a day's cover the same whatever is on it (`artworkId`), and
    /// gives each file its own validator (`artworkEtag`). A cover is the photo's copy when
    /// both are the ones the Mac gave for the photo (`YapPhotoCoverVersion`), whether the
    /// photo is still on this iPhone or not. The day painted again on the Mac has the same
    /// name and another validator: that cover and its caption are shown.
    ///
    /// Nothing changes about what Privacy Lock hides: that is taken out first, either way,
    /// by the cover's name and by its day, whichever version the Mac shows.
    ///
    /// - Parameters:
    ///   - privateCoverArtworkIDs: the Mac's artwork of days whose cover it made from a
    ///     photo the lock hides (`YapSharedStore.privateCoverArtworkIDs`). It names the days
    ///     whose photo is no longer on this iPhone; the ones in `moments` are found here.
    ///   - privateCoverDays: the days such a photo was sent to the Mac to be the cover of
    ///     (`YapSharedStore.privateCoverDays`), answered for or not, still here or not.
    ///   - photoCoverVersions: the versions of the Mac's covers that are photos from this
    ///     iPhone (`YapSharedStore.photoCoverVersions`). They name the photos that are no
    ///     longer on this iPhone, and the ones whose receipt is gone; those in `moments`
    ///     are found here. Only read with "Real-Photo Day Covers" off.
    ///   - useRealPhotoDayCovers: `YapSettings.useRealPhotoDayCovers`.
    static func applyingDayCovers(
        to snapshot: YapVibesSnapshot,
        moments: [YapVisualMoment],
        privacyLockEnabled: Bool,
        privateCoverArtworkIDs: Set<String> = [],
        privateCoverDays: [YapPrivateCoverDay] = [],
        photoCoverVersions: Set<YapPhotoCoverVersion> = [],
        useRealPhotoDayCovers: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> YapVibesSnapshot {
        var copy = snapshot
        // First, while the colors on a day are still the Mac's: a photo that has none of its own
        // would otherwise leave those of an Ambient cover on it.
        if privacyLockEnabled { copy.days = copy.days.map(\.withoutAmbientCover) }
        var lockedArtwork = Set<String>()
        var lockedDays = Set<String>()
        // The Mac's cover of a day is still the photo as it was, until the Mac has dropped it or
        // taken the one with blocks in its place.
        for moment in moments where moment.isLocked || (moment.isRedacted && !moment.isSyncedToMac) {
            if let artwork = moment.macReceipt?.coverArtworkId { lockedArtwork.insert(artwork) }
        }
        if privacyLockEnabled {
            lockedArtwork.formUnion(privateCoverArtworkIDs)
            for day in privateCoverDays {
                lockedDays.formUnion(day.dayKeys(calendar: calendar))
            }
            for moment in moments where moment.isHiddenByPrivacyLock {
                if let artwork = moment.macReceipt?.coverArtworkId {
                    lockedArtwork.insert(artwork)
                }
                // A cover the Mac has not answered about yet is treated as sent.
                if moment.becomesCoverOnMac {
                    lockedDays.insert(YapVibesDates.dayKey(for: moment.capturedAt, calendar: calendar))
                    lockedDays.insert(moment.dateKey)
                }
            }
        }
        // The Mac's covers that are a photo from this iPhone, by version: the ones the Mac
        // gave for a photo that is here, and the ones remembered for photos that are not.
        var photoVersions = Set<YapPhotoCoverVersion>()
        // A cover whose version is not known on one side or the other cannot be told from
        // one painted since. Then only a photo that is the cover right now speaks for its
        // day: one that was a cover once names a day that may have a painted cover again.
        var currentCoverArtwork = Set<String>()
        var unversionedCoverArtwork = Set<String>()
        if !useRealPhotoDayCovers {
            photoVersions = photoCoverVersions
            for moment in moments {
                guard let artwork = moment.macReceipt?.coverArtworkId else { continue }
                if moment.becomesCoverOnMac {
                    currentCoverArtwork.insert(artwork)
                }
                if let version = YapPhotoCoverVersion(receipt: moment.macReceipt) {
                    photoVersions.insert(version)
                } else if moment.becomesCoverOnMac {
                    unversionedCoverArtwork.insert(artwork)
                }
            }
        }
        func isCopyOfAPhoto(_ day: YapVibesDay) -> Bool {
            guard !useRealPhotoDayCovers, let artwork = day.artworkId else { return false }
            guard let etag = day.artworkEtag else { return currentCoverArtwork.contains(artwork) }
            return photoVersions.contains(YapPhotoCoverVersion(artworkId: artwork, artworkEtag: etag))
                || unversionedCoverArtwork.contains(artwork)
        }
        copy.days = copy.days.map { day in
            var day = day
            // Only this function names a local cover.
            day.localCoverFilename = nil
            let isLocked = lockedDays.contains(day.date) || day.artworkId.map(lockedArtwork.contains) == true
            if isLocked || isCopyOfAPhoto(day) {
                day.artworkId = nil
                day.artworkEtag = nil
                day.artworkSource = nil
                // The Mac's line for a cover made from a photo is what was said about it.
                day.caption = nil
            }
            return day
        }
        // No photo is put on a day. What the lock hides is out already.
        guard useRealPhotoDayCovers else { return copy }

        let today = calendar.startOfDay(for: now)
        let window = Set((0..<dayLimit).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today).map {
                YapVibesDates.dayKey(for: $0, calendar: calendar)
            }
        })
        var covers: [String: YapVisualMoment] = [:]
        for moment in moments where moment.useAsDayCover {
            let key = YapVibesDates.dayKey(for: moment.capturedAt, calendar: calendar)
            guard window.contains(key) else { continue }
            if let current = covers[key], current.capturedAt >= moment.capturedAt { continue }
            covers[key] = moment
        }
        guard !covers.isEmpty else { return copy }

        for (key, moment) in covers {
            let hidden = privacyLockEnabled && moment.isHiddenByPrivacyLock
            var day: YapVibesDay
            if let index = copy.days.firstIndex(where: { $0.date == key }) {
                day = copy.days.remove(at: index)
            } else {
                let date = YapVibesDates.date(fromDayKey: key, calendar: calendar)
                day = YapVibesDay(
                    date: key,
                    title: date.map { YapVibesDates.dayTitle(for: $0, calendar: calendar) } ?? key
                )
            }
            // The colors of writing say nothing about what was written. Those of a photo taken
            // while listening are Ambient's, and stay behind the lock with it.
            if let palette = moment.dominantPalette, !(hidden && moment.isFromAmbient) {
                day.palette = palette
            }
            if !hidden {
                day.localCoverFilename = moment.imageFilename
                if day.caption == nil, !privacyLockEnabled {
                    day.caption = moment.trimmedCaption.map { line($0, limit: highlightLength) }
                }
            }
            copy.days.append(day)
        }
        copy.days.sort { $0.date > $1.date }
        copy.days = Array(copy.days.prefix(dayLimit))
        return copy
    }
}

// MARK: - Photo Processing

#if canImport(ImageIO) && canImport(CoreGraphics)
/// Turns what the camera took into the photo Yap keeps, and reads its colors.
public enum YapVisualImageProcessor {
    /// The long edge of a stored photo, in pixels.
    public static let maxLongEdge = 1_600
    public static let jpegQuality = 0.80
    /// No stored photo is larger. Its Base64 then fits the Mac's 2 MB request limit with
    /// room for the text.
    public static let maxBytes = 1_000_000

    public struct Prepared: Equatable, Sendable {
        public var jpegData: Data
        public var pixelWidth: Int
        public var pixelHeight: Int
    }

    private static let fallbackEdges = [1_600, 1_280, 1_024, 800]
    private static let fallbackQualities = [0.80, 0.70, 0.60, 0.50, 0.40]

    /// From the camera's own file (HEIC or JPEG): turned upright, scaled down to
    /// `maxLongEdge`, and encoded again as JPEG at `jpegQuality`. Encoding from pixels
    /// leaves the location and camera metadata behind. A photo that is still over
    /// `maxBytes` is compressed harder, then made smaller, until it fits.
    public static func prepare(imageData: Data) -> Prepared? {
        guard !imageData.isEmpty,
              let source = CGImageSourceCreateWithData(
                  imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return fit { edge in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }

    /// As above, for an image that is already decoded and upright.
    public static func prepare(cgImage: CGImage) -> Prepared? {
        fit { edge in scaled(cgImage, longEdge: edge) }
    }

    private static func fit(_ image: (Int) -> CGImage?) -> Prepared? {
        for edge in fallbackEdges {
            guard let scaled = image(edge) else { return nil }
            for quality in fallbackQualities {
                guard let data = jpegData(scaled, quality: quality) else { continue }
                if data.count <= maxBytes {
                    return Prepared(jpegData: data, pixelWidth: scaled.width, pixelHeight: scaled.height)
                }
            }
        }
        // Nothing fit. Not something a photo does at 800 pixels; refuse it instead of
        // storing more than the limit.
        return nil
    }

    public static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality: min(1, max(0, quality))] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Decoded at most `maxPixel` on the long edge, upright. For thumbnails and for reading.
    public static func decode(_ data: Data, maxPixel: Int = maxLongEdge) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func scaled(_ image: CGImage, longEdge: Int) -> CGImage? {
        let long = max(image.width, image.height)
        guard long > longEdge, long > 0 else { return image }
        let scale = Double(longEdge) / Double(long)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    // MARK: Colors

    /// The photo's own colors for its Vibes card: the color there is most of, the most vivid
    /// one, and the most common of the rest.
    ///
    /// Worked out from a 40 × 40 copy of the photo sorted into a histogram of 512 bins, so
    /// it takes about a millisecond and always gives the same answer for the same photo.
    public static func palette(jpegData: Data) -> YapVibesPalette? {
        decode(jpegData, maxPixel: 160).flatMap(palette(cgImage:))
    }

    public static func palette(cgImage: CGImage) -> YapVibesPalette? {
        let side = 40
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                      bytesPerRow: side * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }

        struct Bin {
            var count = 0
            var r = 0.0
            var g = 0.0
            var b = 0.0

            var color: YapVibesRGBColor {
                let n = Double(max(1, count))
                return YapVibesRGBColor(r: r / n, g: g / n, b: b / n)
            }
        }
        var bins = [Bin](repeating: Bin(), count: 512)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = pixels[index], g = pixels[index + 1], b = pixels[index + 2]
            let bin = (Int(r >> 5) << 6) | (Int(g >> 5) << 3) | Int(b >> 5)
            bins[bin].count += 1
            bins[bin].r += Double(r) / 255
            bins[bin].g += Double(g) / 255
            bins[bin].b += Double(b) / 255
        }
        // Most pixels first; the bin number settles a tie, so the answer never changes.
        let filled = bins.enumerated()
            .filter { $0.element.count > 0 }
            .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .map(\.element)
        // One color that happens to sit on the edge between two bins is still one color:
        // bins that are nearly the same are counted together.
        var merged: [Bin] = []
        for bin in filled {
            if let index = merged.firstIndex(where: { distance($0.color, bin.color) < 0.1 }) {
                merged[index].count += bin.count
                merged[index].r += bin.r
                merged[index].g += bin.g
                merged[index].b += bin.b
            } else {
                merged.append(bin)
            }
        }
        let ranked = merged.enumerated()
            .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .map(\.element)
        guard let first = ranked.first else { return nil }
        let dominant = first.color

        // The accent is the most vivid color that is clearly not the dominant one. It has to
        // cover a little of the photo to count: one stray pixel is not an accent.
        let floor = max(2, side * side / 400)
        var vivid: YapVibesRGBColor?
        var best = 0.25
        for bin in ranked.dropFirst() where bin.count >= floor {
            let color = bin.color
            guard distance(color, dominant) >= 0.18 else { continue }
            let score = vividness(color) * (1 + log2(Double(bin.count)))
            if score > best {
                best = score
                vivid = color
            }
        }
        // The secondary is the most common color that is neither of those two.
        let common = ranked.dropFirst().first { bin in
            let color = bin.color
            guard distance(color, dominant) >= 0.22 else { return false }
            return vivid.map { distance(color, $0) >= 0.12 } ?? true
        }?.color
        let secondary = common ?? shifted(dominant, towardWhite: dominant.luminance < 0.5, amount: 0.32)
        return YapVibesPalette(
            dominant: dominant,
            secondary: secondary,
            accent: vivid ?? shifted(secondary, towardWhite: secondary.luminance < 0.5, amount: 0.28)
        )
    }

    private static func distance(_ a: YapVibesRGBColor, _ b: YapVibesRGBColor) -> Double {
        let dr = a.r - b.r, dg = a.g - b.g, db = a.b - b.b
        return (dr * dr + dg * dg + db * db).squareRoot()
    }

    /// Saturation weighed by brightness: a deep red beats a murky brown.
    private static func vividness(_ color: YapVibesRGBColor) -> Double {
        let high = max(color.r, color.g, color.b)
        let low = min(color.r, color.g, color.b)
        guard high > 0 else { return 0 }
        return (high - low) / high * (0.35 + 0.65 * high)
    }

    private static func shifted(_ color: YapVibesRGBColor, towardWhite: Bool, amount: Double) -> YapVibesRGBColor {
        let target = towardWhite ? 1.0 : 0.0
        return YapVibesRGBColor(
            r: color.r + (target - color.r) * amount,
            g: color.g + (target - color.g) * amount,
            b: color.b + (target - color.b) * amount
        )
    }
}
#endif

// MARK: - Mac Sync (`POST /v1/media`)

/// A time as `POST /v1/media` carries it: ISO 8601 in UTC with milliseconds,
/// `2027-01-15T07:55:00.000Z`. The Mac reads `capturedAt` as such a string
/// (`PhoneSyncMediaRequest`), with or without the fraction, and refuses a number.
///
/// A photo's times are kept in whole milliseconds, here and in the store alike, so a time
/// that is written and read back is the same time to the last bit: `date(from: string(from:
/// date))` is `rounded(date)`, always.
public enum YapMediaTimestamp {
    // `ISO8601DateFormatter` is safe to share between threads, and costly to make.
    private static let wholeSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Milliseconds since 1970, to the nearest one.
    public static func milliseconds(from date: Date) -> Int64 {
        let exact = (date.timeIntervalSince1970 * 1000).rounded()
        guard exact.isFinite, abs(exact) < 9e15 else { return 0 }
        return Int64(exact)
    }

    public static func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    /// `date` to the nearest millisecond: what is left of it once written down.
    public static func rounded(_ date: Date) -> Date {
        self.date(milliseconds: milliseconds(from: date))
    }

    public static func string(from date: Date) -> String {
        let total = milliseconds(from: date)
        // Rounded towards the past, so the fraction is never negative before 1970.
        let seconds = total >= 0 ? total / 1000 : (total - 999) / 1000
        let fraction = total - seconds * 1000
        let stem = wholeSeconds.string(from: Date(timeIntervalSince1970: Double(seconds)))
        return String(stem.dropLast()) + String(format: ".%03dZ", Int(fraction))
    }

    public static func date(from text: String) -> Date? {
        YapVibesDates.date(fromISO: text).map(rounded)
    }
}

extension KeyedDecodingContainer {
    /// A time written as `YapMediaTimestamp` writes one, or as ISO 8601 without a fraction.
    /// `nil` for anything else, a number among it.
    func yapTimestamp(_ key: Key) -> Date? {
        guard let text = try? decodeIfPresent(String.self, forKey: key) else { return nil }
        return YapMediaTimestamp.date(from: text)
    }
}

/// Body of `POST /v1/media`: one photo and what Yap knows about it, for the paired Mac to
/// keep with the day's Vibes.
///
/// There is no day in it. The Mac files a photo under the day `capturedAt` falls on in its
/// own time zone, which is the one Vibes counts days in; a day named by this iPhone could
/// be the day before or after.
public struct YapMediaUploadRequest: Codable, Equatable, Sendable {
    /// Uppercase UUID of this version of the moment (`YapVisualMoment.uploadId`). The same
    /// version always goes under the same id, so sending it twice saves it once. A changed
    /// moment goes under a new one: the Mac keeps what first arrived under an id.
    public var id: String
    /// Uppercase UUID of the moment itself, the same for every version of it.
    public var momentId: String?
    /// ISO 8601 (`YapMediaTimestamp`).
    public var capturedAt: String
    /// `whiteboard`, `slide`, `ambientPhoto` or `dayCover`.
    public var kind: String
    /// Uppercase UUID of the meeting that was being recorded.
    public var meetingId: String?
    public var caption: String?
    public var ocrText: String?
    public var useAsDayCover: Bool
    /// The picture has blocks painted over it, and the text is what they leave. Only sent when
    /// it is so. A locked photo has nothing to say here: it is not sent.
    public var isRedacted: Bool?
    /// The look to draw it in. The picture in `imageBase64` never has it on. A Mac from before
    /// looks leaves this unread, and shows the photo as it is.
    public var look: YapLookRecipe?
    public var mimeType: String
    public var imageBase64: String

    public static let jpegMimeType = "image/jpeg"
    /// No request is larger than this. A stored photo is at most 1 MB, so its Base64 and
    /// its text fit with room to spare.
    public static let maxBodyBytes = 2 * 1024 * 1024
    public static let maxCaptionCharacters = 500

    public init(
        id: String,
        momentId: String? = nil,
        capturedAt: String,
        kind: String,
        meetingId: String? = nil,
        caption: String? = nil,
        ocrText: String? = nil,
        useAsDayCover: Bool = false,
        isRedacted: Bool? = nil,
        look: YapLookRecipe? = nil,
        mimeType: String = YapMediaUploadRequest.jpegMimeType,
        imageBase64: String
    ) {
        self.id = id
        self.momentId = momentId
        self.capturedAt = capturedAt
        self.kind = kind
        self.meetingId = meetingId
        self.caption = caption
        self.ocrText = ocrText
        self.useAsDayCover = useAsDayCover
        self.isRedacted = isRedacted
        self.look = look
        self.mimeType = mimeType
        self.imageBase64 = imageBase64
    }

    public init(moment: YapVisualMoment, jpegData: Data, looks: YapLookRules = YapLookRules()) {
        self.init(
            id: YapSyncID.string(from: moment.uploadId),
            momentId: YapSyncID.string(from: moment.id),
            capturedAt: YapMediaTimestamp.string(from: moment.capturedAt),
            kind: moment.kind.rawValue,
            meetingId: moment.meetingId.map(YapSyncID.string(from:)),
            caption: moment.trimmedCaption.map { String($0.prefix(Self.maxCaptionCharacters)) },
            ocrText: moment.trimmedOCRText.map { String($0.prefix(YapVisualOCRText.maxCharacters)) },
            useAsDayCover: moment.useAsDayCover,
            isRedacted: moment.isRedacted ? true : nil,
            look: looks.isOn ? moment.sentLook(staysOffDocuments: looks.staysOffDocuments) : nil,
            imageBase64: jpegData.base64EncodedString()
        )
    }
}

/// Body the Mac answers `POST /v1/media` with. Whatever does not apply is left out.
public struct YapMediaUploadResponse: Codable, Equatable, Sendable {
    /// The id the photo was sent under, as the Mac read it. `nil` when the answer names
    /// none, or names it with something that is not a string.
    public var id: String?
    /// `nil` when the answer does not say, or says it with something that is not `true` or
    /// `false`. An answer that does not say is not an answer about a photo.
    public var saved: Bool?
    /// The Mac's vault is locked: it cannot file a photo right now, and will take it later.
    public var vaultLocked: Bool
    /// Why nothing was saved, for example `vaultLocked`.
    public var reason: String?
    /// `meeting`, `ambient` or `dayCover`: what the photo was kept with.
    public var attachedTo: String?
    public var sessionId: String?
    /// The day's cover as `GET /v1/vibes` lists it, when this photo is it.
    public var artworkId: String?
    public var artworkEtag: String?
    public var dayCoverUpdated: Bool
    /// A photo kept with a meeting is Ambient's as well. Left out by the Mac otherwise.
    public var alsoAttachedToAmbient: Bool?
    /// The Ambient session such a photo is also kept with, once it has a name.
    public var ambientSessionId: String?

    public init(
        saved: Bool?,
        vaultLocked: Bool = false,
        reason: String? = nil,
        id: String? = nil,
        attachedTo: String? = nil,
        sessionId: String? = nil,
        artworkId: String? = nil,
        artworkEtag: String? = nil,
        dayCoverUpdated: Bool = false,
        alsoAttachedToAmbient: Bool? = nil,
        ambientSessionId: String? = nil
    ) {
        self.id = id
        self.saved = saved
        self.vaultLocked = vaultLocked
        self.reason = reason
        self.attachedTo = attachedTo
        self.sessionId = sessionId
        self.artworkId = artworkId
        self.artworkEtag = artworkEtag
        self.dayCoverUpdated = dayCoverUpdated
        self.alsoAttachedToAmbient = alsoAttachedToAmbient
        self.ambientSessionId = ambientSessionId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.yapString(.id)
        saved = c.yapBool(.saved)
        reason = c.yapString(.reason)
        vaultLocked = (c.yapBool(.vaultLocked) ?? false) || reason?.lowercased() == "vaultlocked"
        attachedTo = c.yapString(.attachedTo)
        sessionId = c.yapString(.sessionId)
        artworkId = c.yapArtworkID(.artworkId)
        artworkEtag = c.yapString(.artworkEtag).flatMap { YapArtwork.isValidEtag($0) ? $0 : nil }
        dayCoverUpdated = c.yapBool(.dayCoverUpdated) ?? false
        alsoAttachedToAmbient = c.yapBool(.alsoAttachedToAmbient)
        ambientSessionId = c.yapString(.ambientSessionId)
    }

    /// Whether this answers the upload sent under `sentID`. An answer that names another
    /// photo, or none at all, says nothing about this one.
    public func answers(_ sentID: String) -> Bool {
        guard let id, !id.isEmpty, !sentID.isEmpty else { return false }
        if let echoed = UUID(uuidString: id), let sent = UUID(uuidString: sentID) {
            return echoed == sent
        }
        return id == sentID
    }

    /// What the Mac did with the photo. `nil` when it did not save it.
    public var receipt: YapMediaReceipt? {
        guard saved == true else { return nil }
        return YapMediaReceipt(
            attachedTo: attachedTo,
            sessionId: sessionId,
            artworkId: artworkId,
            artworkEtag: artworkEtag,
            // A cover that cannot be named cannot be found again in Vibes.
            dayCoverUpdated: dayCoverUpdated && artworkId != nil,
            alsoAttachedToAmbient: alsoAttachedToAmbient,
            ambientSessionId: ambientSessionId
        )
    }
}

/// Why a private photo that would become a day's cover on the Mac was not sent.
public enum YapPrivateCoverError: Error, Equatable, Sendable {
    /// Its day could not be written down on this iPhone, so Privacy Lock would not know to
    /// hide the cover the Mac makes of it.
    case dayNotRecorded

    /// What `media.sync` logs as the reason.
    public static let diagnosticReason = "private_cover_unrecorded"
}

/// How sending one photo to the Mac ended.
public enum YapMediaUploadOutcome: Equatable, Sendable {
    /// `200 { "saved": true }`: the Mac has it.
    case saved
    /// The Mac's vault is locked. Nothing is wrong; the photo goes again later.
    case vaultLocked
    /// The Mac read the photo and will not take it, however often it is sent: 400, 413,
    /// 415 or 422. Only a status says so. A `200` never does.
    case rejected(reason: String?)
    /// It did not go through this time and may the next: 408, 425, 429, any 5xx, a
    /// connection that broke, or a `200` that is not the Mac's answer about this photo (no
    /// `saved`, no `id`, another photo's `id`, `saved: false` without a locked vault).
    /// Tried again a few times, further apart each time (`YapVisualUploadPlanner`).
    case transientFailure(reason: String?)
    /// 401 / 403: this iPhone is no longer paired. The next sync deals with that.
    case unauthorized
    /// 404 / 405: a Mac from before photos were synced.
    case unsupported
    /// The Mac or this iPhone has to be updated first: the Mac's version says so and the photo was not
    /// sent, or it was and the Mac refused it (426). It waits, and goes after the next sync.
    case updateRequired
    /// No address answered.
    case unreachable

    public var didSave: Bool {
        self == .saved
    }

    /// Worth sending the same photo again later.
    public var shouldRetry: Bool {
        switch self {
        case .vaultLocked, .transientFailure, .unsupported, .updateRequired, .unreachable: return true
        case .saved, .rejected, .unauthorized: return false
        }
    }

    /// For the diagnostic log.
    public var diagnosticName: String {
        switch self {
        case .saved: return "saved"
        case .vaultLocked: return "vault_locked"
        case .rejected: return "rejected"
        case .transientFailure: return "transient_failure"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .updateRequired: return "update_required"
        case .unreachable: return "unreachable"
        }
    }

    /// Why a photo was refused or failed, as a short code for the log: `http_503`,
    /// `tooLarge`. A reason that is not one word of letters, digits and underscores is
    /// logged as `other`: a sentence from the Mac is never copied into the log.
    public var diagnosticReason: String? {
        let reason: String?
        switch self {
        case .rejected(let why), .transientFailure(let why): reason = why
        case .saved, .vaultLocked, .unauthorized, .unsupported, .updateRequired, .unreachable: reason = nil
        }
        guard let reason, !reason.isEmpty else { return nil }
        let isCode = reason.utf8.count <= 32 && reason.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F
        }
        return isCode ? reason : "other"
    }
}

/// One upload: how it ended, what the Mac said about a photo it saved, and where it was.
public struct YapMediaUploadResult: Equatable, Sendable {
    public var outcome: YapMediaUploadOutcome
    public var receipt: YapMediaReceipt?
    /// The address that answered. `nil` when none did.
    public var reached: YapSyncEndpoint?

    public init(_ outcome: YapMediaUploadOutcome, receipt: YapMediaReceipt? = nil, reached: YapSyncEndpoint? = nil) {
        self.outcome = outcome
        self.receipt = receipt
        self.reached = reached
    }
}

public enum YapMediaUploadLog {
    /// What `media.sync` logs about an upload: the kind, sizes and the outcome. Never the
    /// caption, never the text read off the photo, never a file name.
    public static func fields(
        moment: YapVisualMoment,
        bytes: Int,
        outcome: YapMediaUploadOutcome,
        milliseconds: Int? = nil
    ) -> KeyValuePairs<String, Any?> {
        [
            "kind": moment.kind.rawValue,
            "bytes": bytes,
            "ocr_chars": moment.trimmedOCRText?.count ?? 0,
            "caption_chars": moment.trimmedCaption?.count ?? 0,
            "cover": moment.useAsDayCover,
            "saved": outcome.didSave,
            "outcome": outcome.diagnosticName,
            "reason": outcome.diagnosticReason,
            "ms": milliseconds,
        ]
    }
}

/// Taking a photo back from the Mac: after Undo in the camera, or Delete anywhere.
public enum YapVisualMediaRemoval {
    /// Whether the Mac may be asked at all. Nothing about a photo leaves this iPhone while
    /// Privacy Lock is on or "Sync Visual Captures to Paired Mac" is off, the fact that
    /// one was deleted included.
    public static func isAllowed(privacyLockEnabled: Bool, mediaSyncEnabled: Bool) -> Bool {
        !privacyLockEnabled && mediaSyncEnabled
    }

    /// Whether the Mac may have a copy of `moment`: it saved this version, it saved an
    /// earlier one (what it said about that is still on the record), or an upload was
    /// started and how it ended is not known for certain.
    ///
    /// - Parameter wasSent: an upload of this moment was started (`YapSharedStore.mediaUploads`).
    public static func macMayHave(_ moment: YapVisualMoment, wasSent: Bool) -> Bool {
        moment.isSyncedToMac || moment.macReceipt != nil || wasSent
    }

    /// The ids to take back, in the order they are asked for: the version that was sent,
    /// then the moment's own when that is another id.
    public static func ids(for moment: YapVisualMoment) -> [UUID] {
        moment.uploadId == moment.id ? [moment.id] : [moment.uploadId, moment.id]
    }
}

/// How asking the Mac to drop a photo ended (`DELETE /v1/media/<id>`).
public enum YapMediaDeleteOutcome: Equatable, Sendable {
    /// `200` or `204`: the Mac had it and removed it.
    case removed
    /// `404`: the Mac has nothing under that id. A Mac from before photos could be taken
    /// back answers the same way, for a path it does not know, so this does not prove
    /// that a copy it made earlier is gone.
    case notFound
    /// Any other status: `405`, a token it refuses, a Mac that is busy. Its copy stays.
    case refused(status: Int)
    /// No address answered, or what answered was not an answer.
    case unreachable

    /// Nothing is left to take back: removed, or not there.
    public var isGone: Bool {
        self == .removed || self == .notFound
    }

    /// For the diagnostic log.
    public var diagnosticName: String {
        switch self {
        case .removed: return "removed"
        case .notFound: return "not_found"
        case .refused(let status): return "http_\(status)"
        case .unreachable: return "unreachable"
        }
    }
}

/// Sends photos to the paired Mac.
public struct YapVisualMediaClient: Sendable {
    private let transport: YapSyncTransport
    private let timeout: TimeInterval
    /// No photo goes to a Mac that this has not let through.
    let versions: YapMacVersionCheck

    /// A photo is over a megabyte of Base64, so it gets longer than a sync does.
    ///
    /// - Parameter versions: the app's is strict (`init(timeout:)`).
    public init(
        transport: YapSyncTransport, timeout: TimeInterval = 20,
        versions: YapMacVersionCheck = YapMacVersionCheck(gate: .lenient)
    ) {
        self.transport = transport
        self.timeout = timeout
        self.versions = versions
    }

    #if canImport(Network)
    public init(timeout: TimeInterval = 20) {
        self.init(transport: YapPhoneSyncE2EETransport.standard, timeout: timeout, versions: .standard)
    }
    #endif

    public static func httpRequest(token: String, upload: YapMediaUploadRequest) throws -> YapHTTPRequest {
        // Keys in a fixed order, so the same version of a moment is the same bytes every
        // time it is sent. Base64 is full of slashes; escaping each one only adds bytes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return YapHTTPRequest(
            method: "POST",
            path: "/v1/media",
            headers: ["Authorization": "Bearer \(token)"],
            body: try encoder.encode(upload)
        )
    }

    /// The statuses that say the photo itself will never be taken. Every other failure is
    /// worth another try.
    static let permanentRefusals: Set<Int> = [400, 413, 415, 422]

    /// What the Mac's answer means, and what it says it did with the photo.
    ///
    /// The body is read whatever the status, so a locked vault is recognized whether it
    /// comes as a `200` or as a `423`.
    ///
    /// A `200` counts as saved only when it says all of it: `saved` is `true`, and `id` is
    /// the id the photo was sent under (`sentID`). Anything short of that is not the Mac's
    /// answer about this photo, and the photo goes again later. It is never marked as sent
    /// on such an answer, and never given up on either.
    public static func result(for response: YapHTTPResponse, sentID: String) -> YapMediaUploadResult {
        let decoded = try? JSONDecoder().decode(YapMediaUploadResponse.self, from: response.body)
        if decoded?.vaultLocked == true {
            return YapMediaUploadResult(.vaultLocked)
        }
        switch response.status {
        case 200..<300:
            guard let decoded, let saved = decoded.saved else {
                return YapMediaUploadResult(.transientFailure(reason: "badResponse"))
            }
            guard saved else {
                return YapMediaUploadResult(.transientFailure(reason: decoded.reason ?? "notSaved"))
            }
            guard decoded.id != nil else {
                return YapMediaUploadResult(.transientFailure(reason: "idMissing"))
            }
            guard decoded.answers(sentID) else {
                return YapMediaUploadResult(.transientFailure(reason: "idMismatch"))
            }
            return YapMediaUploadResult(.saved, receipt: decoded.receipt)
        case 401, 403:
            return YapMediaUploadResult(.unauthorized)
        case 426 where YapSyncUpdateRequired(body: response.body) != nil:
            return YapMediaUploadResult(.updateRequired)
        case 404, 405, 426:
            // Any other 426 is about how the request was sent.
            return YapMediaUploadResult(.unsupported)
        case 423:
            return YapMediaUploadResult(.vaultLocked)
        case let status where permanentRefusals.contains(status):
            return YapMediaUploadResult(.rejected(reason: decoded?.reason ?? "http_\(status)"))
        default:
            // 408, 425, 429 and every 5xx among them: the Mac was busy, or something broke.
            return YapMediaUploadResult(.transientFailure(reason: decoded?.reason ?? "http_\(response.status)"))
        }
    }

    public static func outcome(for response: YapHTTPResponse, sentID: String) -> YapMediaUploadOutcome {
        result(for: response, sentID: sentID).outcome
    }

    /// One `POST /v1/media` to one address, once the Mac there is known to run a Yap that can take
    /// it (`YapMacVersionCheck`). Throws only when that address could not be reached, so another can
    /// be tried.
    public func upload(
        _ upload: YapMediaUploadRequest,
        to endpoint: YapSyncEndpoint,
        token: String
    ) async throws -> YapMediaUploadResult {
        let request = try Self.httpRequest(token: token, upload: upload)
        guard request.body.count <= YapMediaUploadRequest.maxBodyBytes else {
            return YapMediaUploadResult(.rejected(reason: "tooLarge"))
        }
        let response: YapHTTPResponse
        do {
            // Called back while the Mac was asked: then it does not go (`Task.checkCancellation`).
            response = try await versions.send(
                request, to: endpoint, token: token, over: transport, timeout: timeout, connectTimeout: timeout,
                mayGo: {})
        } catch is YapMacVersionCheck.Mismatch {
            return YapMediaUploadResult(.updateRequired, reached: endpoint)
        }
        var result = Self.result(for: response, sentID: upload.id)
        result.reached = endpoint
        return result
    }

    /// Tries each address in turn; only an address that cannot be reached moves on to the
    /// next. Says which one answered.
    public func upload(
        _ upload: YapMediaUploadRequest,
        candidates: [YapSyncEndpoint],
        token: String
    ) async -> YapMediaUploadResult {
        for candidate in candidates {
            // Called back: blocks are being placed on it, or it was locked.
            guard !Task.isCancelled else { return YapMediaUploadResult(.transientFailure(reason: "cancelled")) }
            do {
                var result = try await self.upload(upload, to: candidate, token: token)
                result.reached = candidate
                return result
            } catch let error as YapPeerSyncError {
                switch error {
                case .unreachable, .timedOut, .invalidEndpoint:
                    continue
                default:
                    // It answered with something that was not an answer. Nothing says the
                    // photo is at fault.
                    return YapMediaUploadResult(.transientFailure(reason: error.diagnosticCode), reached: candidate)
                }
            } catch is CancellationError {
                return YapMediaUploadResult(.transientFailure(reason: "cancelled"))
            } catch {
                return YapMediaUploadResult(.transientFailure(reason: nil), reached: candidate)
            }
        }
        return YapMediaUploadResult(.unreachable)
    }

    /// Sends `moment` as `store` hands it over (`mediaUploadRequest`). This is how a pass
    /// sends every photo.
    ///
    /// A private photo that would become a day's cover on the Mac only goes once its day
    /// is written down on this iPhone. When that failed nothing is sent to any address:
    /// the upload ends as a failure for now, and is tried again later like any other.
    ///
    /// The same goes for `macID`, the Mac it goes to: that it may have a copy is on disk before
    /// it is sent anything (`rememberMediaUpload`), or it is not sent anything.
    public func upload(
        _ moment: YapVisualMoment,
        jpegData: Data,
        from store: YapSharedStore,
        to macID: UUID,
        candidates: [YapSyncEndpoint],
        token: String
    ) async -> YapMediaUploadResult {
        let request: YapMediaUploadRequest
        do {
            request = try store.mediaUploadRequest(for: moment, jpegData: jpegData)
        } catch {
            return YapMediaUploadResult(.transientFailure(reason: YapPrivateCoverError.diagnosticReason))
        }
        do {
            try store.rememberMediaUpload(of: moment, to: macID)
        } catch {
            return YapMediaUploadResult(.transientFailure(reason: YapMediaUploadOutcome.destinationNotRecorded))
        }
        return await upload(request, candidates: candidates, token: token)
    }

    // MARK: Taking a Photo Back

    /// A removal is a few bytes each way: it does not get the time a photo does.
    static let deleteTimeout: TimeInterval = 8

    /// `DELETE /v1/media/<id>`: the Mac drops the photo it keeps under `id`, which is
    /// either the id of one version of a moment (`YapVisualMoment.uploadId`) or the
    /// moment's own.
    public static func deleteRequest(token: String, id: UUID) -> YapHTTPRequest {
        YapHTTPRequest(
            method: "DELETE",
            path: "/v1/media/\(YapSyncID.string(from: id))",
            headers: ["Authorization": "Bearer \(token)"]
        )
    }

    /// What an answer to `DELETE /v1/media/<id>` means.
    public static func deleteOutcome(for response: YapHTTPResponse) -> YapMediaDeleteOutcome {
        switch response.status {
        case 200..<300: return .removed
        case 404: return .notFound
        default: return .refused(status: response.status)
        }
    }

    /// Whether an answer to `DELETE /v1/media/<id>` means the Mac does not have the
    /// photo: it removed it (`200`, `204`), or has nothing under that id (`404`). Anything
    /// else (`405`, a token it refuses, a Mac that is busy) leaves the photo where it was.
    public static func isDeleted(_ response: YapHTTPResponse) -> Bool {
        deleteOutcome(for: response).isGone
    }

    /// Takes a photo back from the Mac, after Undo or Delete on this iPhone. Each address
    /// is tried in turn, and the first one that answers decides. Nothing is thrown and
    /// nothing is tried again: a Mac out of reach keeps its copy.
    public func deleteOutcome(id: UUID, candidates: [YapSyncEndpoint], token: String) async -> YapMediaDeleteOutcome {
        guard !token.isEmpty else { return .unreachable }
        // It has nothing in it but an id, and goes whatever Yap the Mac runs.
        let request = Self.deleteRequest(token: token, id: id)
        for candidate in candidates {
            do {
                let response = try await transport.send(
                    request, to: candidate, timeout: min(timeout, Self.deleteTimeout)
                )
                return Self.deleteOutcome(for: response)
            } catch let error as YapPeerSyncError {
                switch error {
                case .unreachable, .timedOut, .invalidEndpoint:
                    continue
                default:
                    // It answered, with something that was not an answer.
                    return .unreachable
                }
            } catch {
                return .unreachable
            }
        }
        return .unreachable
    }

    /// The same, as yes or no: whether the Mac is known to have nothing under `id` any
    /// more (`200`, `204`, `404`). `false` for a Mac out of reach and for every refusal.
    public func delete(id: UUID, candidates: [YapSyncEndpoint], token: String) async -> Bool {
        await deleteOutcome(id: id, candidates: candidates, token: token).isGone
    }
}
