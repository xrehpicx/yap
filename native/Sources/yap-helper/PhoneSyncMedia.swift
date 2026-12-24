import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Wire format (`POST /v1/media`, shared with the iPhone)

/// Photos a paired iPhone took for this Mac: a whiteboard, a slide, an Ambient photo moment, or a
/// real photo to use as a day's cover. Everything about the endpoint lives in this file. The rest
/// of iPhone Sync only routes to it.
///
/// What it holds to:
/// - Only a paired iPhone may send the 10 MB body. The socket checks the bearer token (and refuses
///   an `Origin`) from the headers, before it keeps any of the body, and uploads are read and
///   decoded one at a time.
/// - A photo is opened only after its header shows at most 8,192 pixels a side and 25 megapixels
///   in all. Every decode is a downsample, and what is kept is encoded afresh, upright, with no
///   location or camera tags.
/// - `SyncedMedia` holds at most 250 MB and 500 photos, covers included; the oldest go first.
/// - The Ambient Vault, the meeting being recorded and the open Ambient episode are read at the
///   moment of writing, not when the request arrived, and where the photo belongs is worked out
///   again from them. While the vault is locked no `ambientPhoto` is taken, and a day cover that
///   came from an Ambient moment is withheld from `GET /v1/vibes` and `GET /v1/artwork/<id>`.
/// - A day cover is all or nothing: if the photo's sidecar cannot be written, the cover image,
///   its colours and its manifest entry are taken back.
/// - A moment edited on the iPhone arrives under a new `id` and the same `momentId`. The newer
///   version replaces the older one, so a catch-up never tells of the same photo twice.
/// - A photo taken while this Mac records a meeting and Ambient is on belongs to both: it is
///   kept with the meeting and says it is Ambient's as well (`alsoAttachedToAmbient`,
///   `ambientSessionId`). It is one file, shown in both, and each side lets go of it without
///   taking it from the other.
/// - `DELETE /v1/media/<id>` takes a photo back after Undo or Delete on the iPhone that sent it:
///   by the identifier of one version, or by the photo's own (`momentId`). Only a paired iPhone
///   may ask, only for what it sent itself, and the answer says nothing about the photo.
enum PhoneSyncMedia {
    static let path = "/v1/media"
    /// `DELETE /v1/media/<id>`: what comes after this is the photo's identifier.
    static let itemPathPrefix = path + "/"
    /// The largest request body this one endpoint takes, and only from a paired iPhone: the
    /// socket asks who is calling before it keeps any of it. Every other body stops at 2 MB.
    static let maxBodyBytes = 10 * 1024 * 1024
    /// The largest image, once decoded from Base64.
    static let maxImageBytes = 6 * 1024 * 1024
    /// The longest Base64 text that can still decode to an image of that size.
    static let maxBase64Length = (maxImageBytes + 2) / 3 * 4
    static let captionLength = 2_000
    static let ocrLength = 16_000
    /// Nothing wider or taller than this is opened.
    static let maxPixelsPerSide = 8_192
    /// Nor anything with more pixels than this in all: 25 megapixels, more than a 24 MP camera
    /// makes. A few kilobytes of file can claim hundreds of megapixels; this is read from the
    /// header and checked before a single pixel is decoded.
    static let maxPixels = 25_000_000
    /// The longest edge of the copy that is kept.
    static let retainedMaxPixels = 4_096
    /// How much of one photo's caption and text a catch-up is given.
    static let recapTextLength = 400
    /// A metadata sidecar is never read past this.
    static let sidecarBytes = 256 * 1024
    /// `SyncedMedia` never holds more than this: the oldest photos go first.
    static let maxStoreBytes = 250 * 1024 * 1024
    static let maxStoreItems = 500
    /// Uploads are read and decoded one at a time. This many more may wait their turn; the
    /// next is told to come back.
    static let maxWaitingUploads = 4
    /// What a decline says when the Ambient Vault keeps a photo out.
    static let vaultLockedReason = "vaultLocked"
    /// How many times a photo's day cover is staged again because where the photo belongs
    /// changed while it was being staged. Past that the iPhone is asked to send it again.
    static let maxTargetAttempts = 3

    /// `~/Library/Application Support/yap/SyncedMedia/<yyyy-MM-dd>/<ID>.jpg` and `<ID>.json`.
    static var rootDirectory: URL {
        Paths.support.appendingPathComponent("SyncedMedia", isDirectory: true)
    }

    /// How large a request body may be. Only a `POST` to `/v1/media` from a caller the socket
    /// has already found to be a paired iPhone gets the larger limit.
    static func bodyLimit(forPath path: String, method: String = "POST", authorized: Bool) -> Int {
        path == Self.path && method == "POST" && authorized ? maxBodyBytes : PhoneSyncProtocol.maxBodyBytes
    }

    /// Whether `path` names one photo (`/v1/media/<id>`), whatever follows the slash.
    static func isItemPath(_ path: String) -> Bool {
        path.hasPrefix(itemPathPrefix)
    }

    /// The identifier in `/v1/media/<id>`, uppercase, or nil when what follows the slash is not
    /// exactly a UUID: nothing with a slash, a dot, a percent sign or an escape gets through.
    static func itemID(inPath path: String) -> String? {
        guard isItemPath(path) else { return nil }
        return canonicalID(String(path.dropFirst(itemPathPrefix.count)))
    }

    /// `raw` as `UUID().uuidString` writes it, or nil when it is not exactly a UUID. A photo's
    /// identifier names its files, so nothing but 32 hex digits and four hyphens gets through.
    static func canonicalID(_ raw: String) -> String? {
        let bytes = Array(raw.utf8)
        guard bytes.count == 36 else { return nil }
        for (index, byte) in bytes.enumerated() {
            let isHyphen = index == 8 || index == 13 || index == 18 || index == 23
            let isHex = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
            guard isHyphen ? byte == 0x2D : isHex else { return nil }
        }
        return UUID(uuidString: raw)?.uuidString
    }

    /// `yyyy-MM-dd` naming a real day, and nothing else: it names a folder.
    static func isDateKey(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard bytes.count == 10 else { return false }
        for (index, byte) in bytes.enumerated() {
            let isHyphen = index == 4 || index == 7
            guard isHyphen ? byte == 0x2D : (byte >= 0x30 && byte <= 0x39) else { return false }
        }
        guard let year = Int(raw.prefix(4)), let month = Int(raw.dropFirst(5).prefix(2)), let day = Int(raw.suffix(2)),
              (2000...2199).contains(year), (1...12).contains(month), day >= 1
        else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return day <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    /// A meeting or Ambient session identifier that is safe to look up as a folder name.
    static func sessionComponent(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= PhoneSyncLimits.identifierLength, !raw.hasPrefix("."), !raw.contains(".."),
              raw.utf8.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                      || byte == 0x2D || byte == 0x5F || byte == 0x2E
              })
        else { return nil }
        return raw
    }

    /// A caption or recognised text fit to keep: no control characters apart from newline and
    /// tab, no blank edges, at most `limit` characters. Nil when nothing is left.
    static func text(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        var cleaned = String(PhoneSyncText.pasteable(raw).prefix(limit))
        // One character can be any number of bytes, so the bytes are bounded as well.
        while cleaned.utf8.count > limit * 4 { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Whether an image of this size may be opened at all.
    static func isWithinPixelLimits(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maxPixelsPerSide && height <= maxPixelsPerSide
            && width * height <= maxPixels
    }

    /// The pixel size of an image ImageIO can open, read from its header without decoding it.
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { return nil }
        return (width, height)
    }
}

enum PhoneSyncMediaKind: String, Codable, CaseIterable, Sendable {
    case whiteboard
    case slide
    case ambientPhoto
    case dayCover

    /// How a catch-up names one. A day cover is a picture, not something that was shown or said.
    var recapLabel: String? {
        switch self {
        case .whiteboard: return "[Whiteboard]"
        case .slide: return "[Slide]"
        case .ambientPhoto: return "[Photo]"
        case .dayCover: return nil
        }
    }
}

/// What a photo was kept with: a meeting, an Ambient moment, or a day as its cover.
enum PhoneSyncMediaAttachment: String, Codable, Sendable {
    case meeting
    case ambient
    case dayCover
}

/// When a photo was taken, as either kind of iPhone build writes it.
enum PhoneSyncMediaTimestamp: Equatable, Sendable {
    /// ISO-8601, with or without fractional seconds. This is the documented form.
    case iso8601(String)
    /// Seconds since 1970, which is how Yap on iPhone writes every other time it syncs.
    case epochSeconds(Double)

    /// 2000-01-01 to 2200-01-01. A number outside it is not a time anyone took a photo.
    private static let plausible: ClosedRange<Double> = 946_684_800...7_258_118_400

    var date: Date? {
        switch self {
        case .iso8601(let text):
            if let parsed = QuickRecapCollector.parseISO8601(text) { return parsed }
            // Seconds since 1970 sent as text.
            return Double(text).flatMap { PhoneSyncMediaTimestamp.epochSeconds($0).date }
        case .epochSeconds(let seconds):
            guard seconds.isFinite, Self.plausible.contains(seconds) else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
    }
}

/// `POST /v1/media` body.
struct PhoneSyncMediaRequest: Decodable, Sendable {
    /// The identifier of this version of the photo. An edited photo is sent under a new one.
    var id: String
    /// The identifier of the photo itself, the same for every version of it. A UUID when given.
    var momentId: String?
    /// ISO-8601 (canonical), or seconds since 1970 as a number.
    var capturedAt: PhoneSyncMediaTimestamp
    /// `whiteboard`, `slide`, `ambientPhoto` or `dayCover`.
    var kind: String
    /// `yyyy-MM-dd`. Left out, the day is worked out from `capturedAt` in this Mac's time zone.
    var dateKey: String?
    /// The meeting or Ambient session the photo belongs to, when the iPhone knows.
    var meetingId: String?
    var caption: String?
    /// Text the iPhone recognised in the photo.
    var ocrText: String?
    /// Also make this photo the day's cover.
    var useAsDayCover: Bool
    /// `image/jpeg` or `image/png`.
    var mimeType: String
    var imageBase64: String
    /// The look to draw it in. Left out by an iPhone that has none.
    var look: YapLookRecipe?

    enum CodingKeys: String, CodingKey {
        case id, momentId, capturedAt, kind, dateKey, meetingId, caption, ocrText, useAsDayCover, mimeType, imageBase64
        case look
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        // Unlike the optional text below, one that is there and is not a string is a mistake:
        // it decides which photo this one replaces.
        momentId = try c.decodeIfPresent(String.self, forKey: .momentId)
        if let seconds = try? c.decode(Double.self, forKey: .capturedAt) {
            capturedAt = .epochSeconds(seconds)
        } else {
            capturedAt = .iso8601(try c.decode(String.self, forKey: .capturedAt))
        }
        kind = try c.decode(String.self, forKey: .kind)
        dateKey = try? c.decodeIfPresent(String.self, forKey: .dateKey)
        meetingId = try? c.decodeIfPresent(String.self, forKey: .meetingId)
        caption = try? c.decodeIfPresent(String.self, forKey: .caption)
        ocrText = try? c.decodeIfPresent(String.self, forKey: .ocrText)
        useAsDayCover = (try? c.decodeIfPresent(Bool.self, forKey: .useAsDayCover)) ?? false
        mimeType = try c.decode(String.self, forKey: .mimeType)
        imageBase64 = try c.decode(String.self, forKey: .imageBase64)
        // One that cannot be read does not cost the photo.
        look = try? c.decodeIfPresent(YapLookRecipe.self, forKey: .look)
    }
}

/// `POST /v1/media` reply. A photo the Ambient Vault keeps out is still a 200: `saved` is false
/// and `reason` says why. Whatever does not apply is left out.
struct PhoneSyncMediaResponse: Codable, Equatable, Sendable {
    /// The identifier as the iPhone sent it.
    var id: String
    var saved: Bool
    /// `vaultLocked`, when the photo was not kept.
    var reason: String?
    /// `meeting`, `ambient` or `dayCover`.
    var attachedTo: String?
    var sessionId: String?
    /// The day's cover as `GET /v1/vibes` lists it and `GET /v1/artwork/<id>` serves it.
    var artworkId: String?
    var artworkEtag: String?
    var dayCoverUpdated: Bool
    /// True when a photo kept with a meeting is Ambient's as well. Left out otherwise.
    var alsoAttachedToAmbient: Bool? = nil
    /// The Ambient moment such a photo is also kept with, once it has an identifier.
    var ambientSessionId: String? = nil
}

/// `DELETE /v1/media/<id>` reply when the photo was removed. Nothing of the photo is in it.
struct PhoneSyncMediaDeleteResponse: Codable, Equatable, Sendable {
    var ok = true
    var deleted = true
}

/// `<ID>.json`, beside the photo it describes.
struct PhoneSyncMediaRecord: Codable, Equatable, Sendable {
    var version = 1
    /// Uppercase, as `UUID().uuidString` writes it.
    var id: String
    /// The photo this is a version of, uppercase as well. Every version of an edited photo has
    /// the same one, and only the newest version is kept. Nil for a photo sent without it.
    var momentId: String?
    /// ISO-8601, never later than when the photo arrived.
    var capturedAt: String
    var receivedAt: String
    var kind: String
    var dateKey: String
    var caption: String?
    var ocrText: String?
    var attachedTo: String
    var sessionId: String?
    var useAsDayCover: Bool
    var mimeType: String
    /// The photo's file, in the same folder.
    var fileName: String
    /// The size of that file: the photo as it is kept, not as it was sent.
    var bytes: Int
    /// The paired iPhone that sent it.
    var deviceId: String?
    /// The day cover made from this photo, in the Home covers folder.
    var dayCoverFileName: String?
    /// A photo kept with a meeting (`attachedTo` is `meeting`) that is Ambient's as well: it was
    /// taken while this Mac recorded the meeting with Ambient on. Absent from every sidecar
    /// written before photos could belong to both, and from every photo that belongs to one.
    var alsoAttachedToAmbient: Bool?
    /// The Ambient moment such a photo is also kept with. Nil while that moment has no
    /// identifier yet, and when the photo was taken with Ambient on and no moment open.
    var ambientSessionId: String?
    /// The look the photo is drawn in. Its file is as it was sent, whatever this says.
    var look: YapLookRecipe?
}

extension PhoneSyncMediaRecord {
    var isKeptWithMeeting: Bool { attachedTo == PhoneSyncMediaAttachment.meeting.rawValue }

    /// Kept with a meeting and Ambient's as well.
    var isAlsoAmbient: Bool {
        isKeptWithMeeting && (alsoAttachedToAmbient == true || ambientSessionId != nil)
    }

    /// The Ambient moment this photo belongs to: its own session when it is kept with Ambient,
    /// the one it names beside its meeting when it belongs to both. Never a meeting.
    var ambientSession: String? {
        attachedTo == PhoneSyncMediaAttachment.ambient.rawValue ? sessionId : (isKeptWithMeeting ? ambientSessionId : nil)
    }

    /// The meeting this photo is kept with.
    var meetingSession: String? { isKeptWithMeeting ? sessionId : nil }
}

// MARK: - Checking an upload

struct PhoneSyncMediaRefusal: Error, Equatable, Sendable {
    var status: Int
    var message: String
}

/// A request that passed every check, with its image decoded.
struct PhoneSyncMediaUpload: Sendable {
    /// Uppercase UUID: what the files are named.
    var id: String
    /// The identifier as it was sent, for the reply.
    var echoedID: String
    /// Uppercase UUID of the photo every version of it shares, when the iPhone said.
    var momentId: String?
    var capturedAt: Date
    var kind: PhoneSyncMediaKind
    var dateKey: String?
    var meetingId: String?
    var caption: String?
    var ocrText: String?
    var useAsDayCover: Bool
    var format: PhoneSyncArtwork.Format
    var image: Data
    var look: YapLookRecipe?

    var wantsDayCover: Bool { kind == .dayCover || useAsDayCover }

    static func make(_ body: PhoneSyncMediaRequest, now: Date) -> Result<PhoneSyncMediaUpload, PhoneSyncMediaRefusal> {
        func refuse(_ status: Int, _ message: String) -> Result<PhoneSyncMediaUpload, PhoneSyncMediaRefusal> {
            .failure(PhoneSyncMediaRefusal(status: status, message: message))
        }
        guard let id = PhoneSyncMedia.canonicalID(body.id) else { return refuse(400, "Invalid id") }
        var momentId: String?
        if let given = body.momentId {
            guard let moment = PhoneSyncMedia.canonicalID(given) else { return refuse(400, "Invalid momentId") }
            momentId = moment
        }
        guard let kind = PhoneSyncMediaKind(rawValue: body.kind) else { return refuse(400, "Invalid kind") }
        let declared: PhoneSyncArtwork.Format
        switch body.mimeType {
        case "image/jpeg": declared = .jpeg
        case "image/png": declared = .png
        default: return refuse(400, "Invalid mimeType")
        }
        guard let captured = body.capturedAt.date else { return refuse(400, "Invalid capturedAt") }
        var dateKey: String?
        if let given = body.dateKey, !given.isEmpty {
            guard PhoneSyncMedia.isDateKey(given) else { return refuse(400, "Invalid dateKey") }
            dateKey = given
        }
        var meetingId: String?
        if let given = body.meetingId, !given.isEmpty {
            guard let safe = PhoneSyncMedia.sessionComponent(given) else { return refuse(400, "Invalid meetingId") }
            meetingId = safe
        }
        // Checked before decoding, so an oversized image is never held twice.
        guard body.imageBase64.utf8.count <= PhoneSyncMedia.maxBase64Length else {
            return refuse(413, "Image is larger than 6 MB")
        }
        guard let image = Data(base64Encoded: body.imageBase64), !image.isEmpty else {
            return refuse(400, "Invalid imageBase64")
        }
        guard image.count <= PhoneSyncMedia.maxImageBytes else { return refuse(413, "Image is larger than 6 MB") }
        guard let format = PhoneSyncArtwork.format(of: image) else { return refuse(400, "Image is not a JPEG or PNG") }
        guard format == declared else { return refuse(400, "Image does not match mimeType") }
        // Read from the header. Nothing is decoded until the size it claims is one worth decoding.
        guard let size = PhoneSyncMedia.pixelSize(of: image) else { return refuse(400, "Image could not be read") }
        guard PhoneSyncMedia.isWithinPixelLimits(width: size.width, height: size.height) else {
            return refuse(400, "Image has too many pixels")
        }
        return .success(PhoneSyncMediaUpload(
            id: id, echoedID: body.id, momentId: momentId,
            // A phone whose clock runs ahead must not plant a photo in the future.
            capturedAt: min(captured, now), kind: kind, dateKey: dateKey, meetingId: meetingId,
            caption: PhoneSyncMedia.text(body.caption, limit: PhoneSyncMedia.captionLength),
            ocrText: PhoneSyncMedia.text(body.ocrText, limit: PhoneSyncMedia.ocrLength),
            useAsDayCover: body.useAsDayCover, format: format, image: image, look: body.look))
    }
}

// MARK: - Where photos are kept

/// How much `SyncedMedia` may hold. Everything a photo left on this Mac counts: the photo, its
/// sidecar, and the day cover made from it.
struct PhoneSyncMediaQuota: Equatable, Sendable {
    var maxBytes = PhoneSyncMedia.maxStoreBytes
    var maxItems = PhoneSyncMedia.maxStoreItems
}

/// A switch the main thread flips and any thread reads, such as whether the Ambient Vault is on.
/// It starts closed: until the app says otherwise the vault is taken to be locked.
final class PhoneSyncLiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool = true) {
        self.value = value
    }

    var isOn: Bool { lock.withLock { value } }

    func set(_ next: Bool) {
        lock.withLock { value = next }
    }
}

/// The meeting being recorded right now, for threads that cannot ask the main one. The main
/// thread writes it the moment a meeting starts, is resumed or stops (`MeetingController`), and
/// the media store reads it on its own queue. So a photo is never kept with a meeting on the
/// say-so of a copy taken when its request arrived.
final class PhoneSyncLiveMeetingSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var session: PhoneSyncMediaEnvironment.Session?
    private var changes = 0

    /// The meeting being recorded, nil when none is. Any thread.
    var current: PhoneSyncMediaEnvironment.Session? { lock.withLock { session } }

    /// The meeting, and a number that moves on every time it changes. Any thread.
    func read() -> (session: PhoneSyncMediaEnvironment.Session?, generation: Int) {
        lock.withLock { (session, changes) }
    }

    /// Main thread, at the moment of the change.
    func set(_ next: PhoneSyncMediaEnvironment.Session?) {
        lock.withLock {
            guard session != next else { return }
            session = next
            changes += 1
        }
    }

    /// What the meeting controller knows, each time any of it changes. A meeting is live only
    /// while it is being recorded, has its identifier and has its start: with any of the three
    /// missing (a meeting starting, stopping or already stopped) there is none.
    func update(isRecording: Bool, sessionID: String?, startedAt: Date?) {
        guard isRecording, let sessionID, let startedAt else { return set(nil) }
        set(.init(id: sessionID, startedAt: startedAt))
    }
}

/// Everything an upload reads and writes, and what it must not. The defaults treat the Ambient
/// Vault as locked, so until the app says otherwise no Ambient photo is kept.
struct PhoneSyncMediaEnvironment: Sendable {
    /// A meeting being recorded, or the open Ambient episode.
    struct Session: Equatable, Sendable {
        var id: String
        var startedAt: Date
    }

    /// What can change between a request arriving and its photo being written.
    struct Live: Equatable, Sendable {
        var ambientVaultLocked = true
        var activeMeeting: Session?
        var liveAmbient: Session?
        /// When the open Ambient episode began, while it has no identifier yet: its first slice
        /// is still being heard or transcribed. Nil once it has one, and while Ambient is muted
        /// or sealed by the vault.
        var liveAmbientDraftStartedAt: Date?
        /// Ambient is switched on, not muted and not sealed by the vault, whether or not a
        /// moment is open: it stands aside while a meeting is recorded, and still counts. A
        /// photo a meeting takes then is Ambient's as well.
        var ambientListening = false

        /// What the Ambient controller says in one answer: the vault, the open episode once it
        /// has an identifier, when it began while it has none, and whether Ambient is on.
        struct Episode: Equatable, Sendable {
            var vaultLocked: Bool
            var session: Session?
            var draftStartedAt: Date?
            var listening = false
        }

        /// How often `read` looks again when a meeting started or stopped while it was looking.
        static let readAttempts = 4

        /// The meeting, the Ambient episode and the vault as they are together, right now.
        ///
        /// The three are kept by different owners, so they are read one after the other. The
        /// meeting is read before and after the other two, and when it changed in between all
        /// of it is read again: what comes back is a moment that was, not the meeting of one
        /// moment beside the Ambient episode of the next. The vault counts as locked when
        /// either its switch or the Ambient controller says so. Any thread.
        static func read(
            meeting: PhoneSyncLiveMeetingSnapshot, vaultSwitch: PhoneSyncLiveFlag,
            ambient: () -> (vaultLocked: Bool, session: Session?)
        ) -> Live {
            read(meeting: meeting, vaultSwitch: vaultSwitch, episode: {
                let now = ambient()
                return Episode(vaultLocked: now.vaultLocked, session: now.session)
            })
        }

        /// The same, for an Ambient controller that also says when an episode with no
        /// identifier yet began. A locked vault never says: nothing Ambient is taken then.
        static func read(
            meeting: PhoneSyncLiveMeetingSnapshot, vaultSwitch: PhoneSyncLiveFlag, episode ambient: () -> Episode
        ) -> Live {
            var before = meeting.read()
            var state = Live()
            for _ in 0..<max(1, readAttempts) {
                let episode = ambient()
                let locked = vaultSwitch.isOn || episode.vaultLocked
                let after = meeting.read()
                state = Live(
                    ambientVaultLocked: locked, activeMeeting: after.session, liveAmbient: episode.session,
                    liveAmbientDraftStartedAt: locked || episode.session != nil ? nil : episode.draftStartedAt,
                    ambientListening: !locked && episode.listening)
                if after.generation == before.generation { break }
                before = after
            }
            return state
        }
    }

    var root: URL = PhoneSyncMedia.rootDirectory
    var meetingsRoot: URL = MeetingStore.rootDirectory
    var homeCovers: URL = PhoneSyncVibes.coversDirectory("home")
    /// The Ambient Vault is on, or the live Ambient session reports it locked.
    var ambientVaultLocked = true
    var activeMeeting: Session?
    var liveAmbient: Session?
    /// When the open Ambient episode began, while it has no identifier yet (see `Live`). A photo
    /// taken since then is the open episode's: it is kept with no session, and given the
    /// episode's identifier the moment its first slice is committed.
    var liveAmbientDraftStartedAt: Date?
    /// Ambient is on, not muted and not sealed (see `Live`).
    var ambientListening = false
    var calendar: Calendar = .current
    var isSessionEncrypted: @Sendable (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) }
    /// A photo became the cover of this day, or stopped being it. Called off the main thread.
    var dayCoverChanged: @Sendable (String) -> Void = { _ in }
    /// A photo was kept (its sidecar is written, the versions it replaces are gone and the
    /// folder is within its quota), or one was taken back by the iPhone that sent it
    /// (`DELETE /v1/media/<id>`) and is gone. Also, before the newer version it was replaced
    /// by, for an earlier version that was Ambient's: its caption and what was read in it are
    /// not the photo's any more. Called off the main thread, never for a photo that was
    /// declined or could not be saved. What listens reads the folder again, and can tell a
    /// photo that is gone by `PhoneSyncMediaFiles.isKept`.
    var mediaChanged: @Sendable (PhoneSyncMediaRecord) -> Void = { _ in }
    /// The vault and the sessions as they are this instant. The store asks on its own queue,
    /// first before it looks for a copy it already has and again before the sidecar that says a
    /// photo was kept, and each time works out afresh where the photo belongs. So a vault locked,
    /// a meeting ended or an Ambient episode begun while an upload waited its turn is what
    /// decides. Any thread. Nil means the values above are the live ones.
    var live: (@Sendable () -> Live)?
    var quota = PhoneSyncMediaQuota()
    /// How a newer version of a photo that was redacted or locked on this Mac is protected.
    var protection = MediaMomentEnvironment()
    /// Writes one file, replacing what was there. Tests make it fail.
    var write: @Sendable (Data, URL) -> Bool = { PhoneSyncMediaFiles.write($0, to: $1) }

    /// This environment with the vault and the sessions read again, right now.
    func current() -> PhoneSyncMediaEnvironment {
        guard let live else { return self }
        let now = live()
        var fresh = self
        fresh.ambientVaultLocked = now.ambientVaultLocked
        fresh.activeMeeting = now.activeMeeting
        fresh.liveAmbient = now.liveAmbient
        fresh.liveAmbientDraftStartedAt = now.liveAmbientDraftStartedAt
        fresh.ambientListening = now.ambientListening
        return fresh
    }

    /// Whether the Ambient Vault keeps a photo of this kind, kept with this, off this Mac and
    /// away from paired iPhones.
    ///
    /// - An `ambientPhoto` is always the vault's: while the vault is locked none is taken,
    ///   whatever it names and even when it asks to be the day's cover.
    /// - So is anything kept with an Ambient moment (a whiteboard or slide snapped outside a
    ///   meeting), and anything whose session has been sealed, locked vault or not.
    /// - A whiteboard or slide kept with a meeting is not Ambient, and a `dayCover` is a picture
    ///   the user chose for a day. The vault holds neither, so both are taken while it is locked.
    func vaultWithholds(kind: String, attachment: String, sessionId: String?, sealed: Bool = false) -> Bool {
        let isAmbient = kind == PhoneSyncMediaKind.ambientPhoto.rawValue
            || attachment == PhoneSyncMediaAttachment.ambient.rawValue
        guard isAmbient else { return false }
        if ambientVaultLocked || sealed { return true }
        guard let sessionId else { return false }
        // A session that cannot be looked up cannot be shown to be open.
        guard let safe = PhoneSyncMedia.sessionComponent(sessionId) else { return true }
        return isSessionEncrypted(meetingsRoot.appendingPathComponent(safe, isDirectory: true))
    }

    /// Whether the Ambient Vault keeps `upload` out, kept where `target` says it belongs.
    func vaultWithholds(_ upload: PhoneSyncMediaUpload, at target: PhoneSyncMediaTarget) -> Bool {
        vaultWithholds(
            kind: upload.kind.rawValue, attachment: target.attachment.rawValue, sessionId: target.sessionId,
            sealed: target.sealed)
    }
}

enum PhoneSyncMediaFiles {
    /// Held around every change to a kept photo's sidecar, photo and day cover: the store's
    /// own queue saving one, the Ambient controller giving a first slice's photos their session,
    /// and Forget removing them. So a sidecar is never rewritten after it was removed, and never
    /// half one writer's and half another's. Recursive: `remove` takes it inside the others.
    ///
    /// Nothing that waits on another queue is done while it is held.
    static let sidecarLock = NSRecursiveLock()

    /// Runs `body` with `sidecarLock` held.
    static func withSidecarLock<Value>(_ body: () throws -> Value) rethrows -> Value {
        sidecarLock.lock()
        defer { sidecarLock.unlock() }
        return try body()
    }

    /// A record as its sidecar holds it: pretty-printed, keys in order.
    static func encoded(_ record: PhoneSyncMediaRecord) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(record)
    }

    /// True when `url` is a folder of this Mac's own, made if it was missing. A link to somewhere
    /// else is not one, whatever it points at.
    ///
    /// A private folder is the user's alone (0700): one made here is made that way, and one that
    /// was already there, made by an older build or by Home's own cover painting, is tightened
    /// to it. A folder that cannot be made private is not used.
    static func ensureDirectory(_ url: URL, isPrivate: Bool = true) -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            try? FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true,
                attributes: isPrivate ? [.posixPermissions: 0o700] : nil)
            guard lstat(url.path, &info) == 0 else { return false }
        }
        // Looked at without following a link: a link is refused, never tightened or written through.
        guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        guard isPrivate, info.st_mode & 0o7777 != 0o700 else { return true }
        // The folder itself and never what a link put in its place points at.
        return fchmodat(AT_FDCWD, url.path, 0o700, AT_SYMLINK_NOFOLLOW) == 0
    }

    /// Replaces `url` with `data`: atomic, private (0600), and never over anything but a file.
    static func write(_ data: Data, to url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFREG { return false }
        return PhoneSyncFiles.writePrivate(data, to: url)
    }

    /// The record in a sidecar. That of a locked photo tells no word of it, even when the lock was
    /// cut short before they were taken out.
    static func record(at url: URL) -> PhoneSyncMediaRecord? {
        guard var found = recordAsWritten(at: url) else { return nil }
        if MediaMomentFiles.isLocked(sidecar: url) {
            found.caption = nil
            found.ocrText = nil
        }
        return found
    }

    static func recordAsWritten(at url: URL) -> PhoneSyncMediaRecord? {
        PhoneSyncFileStamp.read(url, limit: PhoneSyncMedia.sidecarBytes)
            .flatMap { try? JSONDecoder().decode(PhoneSyncMediaRecord.self, from: $0) }
    }

    /// The day folders under `root`, as their names.
    static func dayFolders(in root: URL) -> [String] {
        guard PhoneSyncFileStamp.isDirectory(root) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter {
            PhoneSyncMedia.isDateKey($0) && PhoneSyncFileStamp.isDirectory(root.appendingPathComponent($0, isDirectory: true))
        }
    }

    /// The record in a sidecar called `name`, only when it is what this endpoint writes: named
    /// for the photo it describes, and describing a photo beside it called the same.
    static func record(inSidecar name: String, of directory: URL) -> PhoneSyncMediaRecord? {
        guard (name as NSString).pathExtension == "json" else { return nil }
        let stem = (name as NSString).deletingPathExtension
        guard PhoneSyncMedia.canonicalID(stem) == stem,
              let found = record(at: directory.appendingPathComponent(name, isDirectory: false)), found.id == stem,
              found.fileName == "\(stem).jpg" || found.fileName == "\(stem).png"
        else { return nil }
        return found
    }

    /// Whether `record` is still kept under `root`: its sidecar is there, in a day's folder
    /// that is a folder, and is what this endpoint writes. False once it was taken back,
    /// replaced by a newer version, forgotten or pruned.
    static func isKept(_ record: PhoneSyncMediaRecord, in root: URL) -> Bool {
        guard PhoneSyncMedia.isDateKey(record.dateKey) else { return false }
        let directory = root.appendingPathComponent(record.dateKey, isDirectory: true)
        guard PhoneSyncFileStamp.isDirectory(directory) else { return false }
        return self.record(inSidecar: "\(record.id).json", of: directory) != nil
    }

    /// Removes one kept photo: the untouched original of a redacted one first, so that it never
    /// outlives the photo, then its sidecar, so a photo is never left described by nothing but its
    /// absence, then the photo, then all else kept beside it (`MediaMomentFiles`), then the day
    /// cover made from it, then its day's folder if that is now empty. `record` must have come
    /// from `record(inSidecar:of:)`. True when it took a cover out of its day, whether or not that
    /// was the day's cover: the day must be read again either way
    /// (see `PhoneSyncMediaDayCover.withdraw`).
    @discardableResult
    static func remove(
        _ record: PhoneSyncMediaRecord, from directory: URL, environment: PhoneSyncMediaEnvironment
    ) -> Bool {
        withSidecarLock {
            MediaMomentFiles.removeHidden(of: record.id, in: directory, keepingSeal: true)
            unlink(directory.appendingPathComponent("\(record.id).json").path)
            unlink(directory.appendingPathComponent(record.fileName).path)
            MediaMomentFiles.removeHidden(of: record.id, in: directory)
            // Its caption and the words read in it were searchable.
            if environment.root.standardizedFileURL == PhoneSyncMedia.rootDirectory.standardizedFileURL {
                YapGlobalSearchIndex.shared.removeVisualsSync(ids: [record.id])
            }
            let wasCover = record.dayCoverFileName.map {
                PhoneSyncMediaDayCover.withdraw(fileName: $0, dayKey: record.dateKey, environment: environment)
            } ?? false
            rmdir(directory.path)
            return wasCover
        }
    }

    /// The record of a photo already kept, whichever day it was filed under.
    static func record(id: String, root: URL, preferring dateKey: String) -> PhoneSyncMediaRecord? {
        let days = dayFolders(in: root)
        for day in days.filter({ $0 == dateKey }) + days.filter({ $0 != dateKey }).sorted(by: >) {
            let url = root.appendingPathComponent(day, isDirectory: true).appendingPathComponent("\(id).json")
            if let found = record(at: url), found.id == id { return found }
        }
        return nil
    }

    // MARK: Ambient: a first slice's photos, and Forget

    /// How far either side of a span the day folders are looked in: a day is named in the
    /// iPhone's time zone, which need not be this Mac's.
    private static let dayMargin: TimeInterval = 36 * 3600

    /// Whether `record` is a picture Ambient has: kept with an Ambient moment, an Ambient photo
    /// wherever it was kept, or a meeting's picture that is Ambient's as well. A `dayCover` is a
    /// picture chosen for a day, not one.
    static func isAmbientCapture(_ record: PhoneSyncMediaRecord) -> Bool {
        guard record.kind != PhoneSyncMediaKind.dayCover.rawValue else { return false }
        return record.attachedTo == PhoneSyncMediaAttachment.ambient.rawValue
            || record.kind == PhoneSyncMediaKind.ambientPhoto.rawValue
            || record.isAlsoAmbient
    }

    /// What Forget, a meeting being deleted or an iPhone taking a photo back did to the folder.
    struct Pruned: Equatable, Sendable {
        /// Photos that are gone: sidecar, picture and the day cover made from it.
        var removedCount = 0
        /// Photos that belonged to a meeting and to Ambient and now belong to one of them.
        var detachedCount = 0
        /// A cover made from one of them left its day: the cover the day showed, or another version.
        var withdrewDayCover = false
        /// The Ambient moments that photos which are gone were kept with: what tells of a
        /// moment's photos (`recent.md`) must stop telling of these.
        var removedAmbientSessions: Set<String> = []

        /// Anything at all changed, so whoever shows photos reads the folder again.
        var changedMedia: Bool { removedCount > 0 || detachedCount > 0 }

        func merging(_ other: Pruned) -> Pruned {
            Pruned(
                removedCount: removedCount + other.removedCount, detachedCount: detachedCount + other.detachedCount,
                withdrewDayCover: withdrewDayCover || other.withdrewDayCover,
                removedAmbientSessions: removedAmbientSessions.union(other.removedAmbientSessions))
        }
    }

    /// Writes `record` over its own sidecar in `directory`. With `sidecarLock` held.
    private static func rewrite(_ record: PhoneSyncMediaRecord, in directory: URL) -> Bool {
        guard let data = encoded(record) else { return false }
        return write(data, to: directory.appendingPathComponent("\(record.id).json"))
    }

    /// Whether the meeting `record` is kept with is still on this Mac: saved in `meetingsRoot`,
    /// or being recorded. A photo is not kept for a meeting that is gone.
    private static func meetingIsKept(_ record: PhoneSyncMediaRecord, environment: PhoneSyncMediaEnvironment) -> Bool {
        guard let session = record.meetingSession, let safe = PhoneSyncMedia.sessionComponent(session) else { return false }
        if environment.activeMeeting?.id == session { return true }
        return PhoneSyncFileStamp.isDirectory(environment.meetingsRoot.appendingPathComponent(safe, isDirectory: true))
    }

    /// The sidecars in the day folders that could hold a photo taken in `span` (every day
    /// folder when `span` is nil), each read as `record(inSidecar:of:)` reads it.
    private static func records(
        in root: URL, near span: ClosedRange<Date>?, calendar: Calendar = .current
    ) -> [(record: PhoneSyncMediaRecord, directory: URL)] {
        let earliest = span.map { PhoneSyncVibes.dayKey(for: $0.lowerBound.addingTimeInterval(-dayMargin), calendar: calendar) }
        let latest = span.map { PhoneSyncVibes.dayKey(for: $0.upperBound.addingTimeInterval(dayMargin), calendar: calendar) }
        var found: [(record: PhoneSyncMediaRecord, directory: URL)] = []
        for day in dayFolders(in: root).sorted() {
            if let earliest, let latest, day < earliest || day > latest { continue }
            let directory = root.appendingPathComponent(day, isDirectory: true)
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
            where name.hasSuffix(".json") && !name.hasPrefix(".") {
                guard let record = record(inSidecar: name, of: directory) else { continue }
                found.append((record, directory))
            }
        }
        return found
    }

    /// Gives the photos of an Ambient episode's first slice the identifier the episode has just
    /// been given. A photo taken before then was kept with Ambient and no session, because
    /// there was none to name.
    ///
    /// Only a photo kept with Ambient with no session, or kept with a meeting and Ambient's as
    /// well with no Ambient moment named (`ambientSessionId`), taken inside `span`, whose picture
    /// is still a file beside its sidecar. Never a `dayCover`, never a photo that is only a
    /// meeting's, never one that already names its moment. The sidecar is read and rewritten with
    /// `sidecarLock` held, so one that was replaced or removed meanwhile is not brought back.
    /// A day cover made from such a photo is told its session too (in `homeCovers`), so the
    /// vault can withhold the cover if that moment is sealed later.
    /// Returns how many photos were given the session.
    @discardableResult
    static func assignSessionId(
        _ sessionId: String, toUnattachedAmbientIn span: ClosedRange<Date>, root: URL = PhoneSyncMedia.rootDirectory,
        homeCovers: URL = PhoneSyncVibes.coversDirectory("home")
    ) -> Int {
        guard PhoneSyncMedia.sessionComponent(sessionId) != nil, !TestDataGuard.refusesToTouch(root) else { return 0 }
        return withSidecarLock {
            var assigned = 0
            for (found, directory) in records(in: root, near: span) {
                guard found.kind != PhoneSyncMediaKind.dayCover.rawValue,
                      let taken = QuickRecapCollector.parseISO8601(found.capturedAt), span.contains(taken),
                      PhoneSyncFileStamp.of(directory.appendingPathComponent(found.fileName)) != nil
                else { continue }
                var record = found
                if found.attachedTo == PhoneSyncMediaAttachment.ambient.rawValue, found.sessionId == nil {
                    record.sessionId = sessionId
                } else if found.isKeptWithMeeting, found.alsoAttachedToAmbient == true, found.ambientSessionId == nil {
                    // The meeting keeps it. Only the Ambient moment beside it is named.
                    record.ambientSessionId = sessionId
                } else {
                    continue
                }
                guard rewrite(record, in: directory) else { continue }
                assigned += 1
                if let cover = record.dayCoverFileName {
                    PhoneSyncMediaDayCover.setAmbientSession(
                        sessionId, fileName: cover, dayKey: record.dateKey, directory: homeCovers)
                }
            }
            // A count only: never a caption, a word that was read, or a file's name.
            if assigned > 0 { Log.info("phone sync: \(assigned) photos joined the open Ambient episode") }
            return assigned
        }
    }

    /// Forget, for photos: removes what Ambient was sent in the time being forgotten, each as
    /// `remove` removes one (sidecar, photo, the day cover made from it).
    ///
    /// - Anything kept with a session in `sessionIds` goes, whatever it is: the session is gone.
    /// - An Ambient capture (`isAmbientCapture`) taken at or after `cutoff` goes.
    /// - An Ambient capture that names no Ambient moment, taken inside `span`, goes.
    /// - A meeting's picture that is Ambient's as well, and names a moment in `sessionIds`, goes
    ///   from Ambient.
    ///
    /// A picture that belongs to a meeting and to Ambient is not removed while its meeting is
    /// still on this Mac: Ambient lets go of it (its sidecar no longer says it is Ambient's) and
    /// the meeting keeps the file. The day cover made from it was Ambient's, and is withdrawn. An
    /// `ambientPhoto` is Ambient's by what it is, so it goes.
    ///
    /// A whiteboard that is only a meeting's and a picture chosen as a day's cover are neither,
    /// so they stay unless their own session is one being forgotten.
    @discardableResult
    static func prune(
        sessionIds: Set<String> = [], since cutoff: Date? = nil, within span: ClosedRange<Date>? = nil,
        environment: PhoneSyncMediaEnvironment
    ) -> Pruned {
        guard !sessionIds.isEmpty || cutoff != nil || span != nil else { return Pruned() }
        // The folders of a real install are never emptied by a test that forgot to name its own.
        guard !TestDataGuard.refusesToTouch(environment.root), !TestDataGuard.refusesToTouch(environment.homeCovers)
        else { return Pruned() }
        let outcome: (pruned: Pruned, days: Set<String>) = withSidecarLock {
            var pruned = Pruned()
            var changedDays = Set<String>()
            for (record, directory) in records(in: environment.root, near: nil) {
                let sessionGone = record.sessionId.map(sessionIds.contains) ?? false
                var ambientGone = record.isKeptWithMeeting && (record.ambientSessionId.map(sessionIds.contains) ?? false)
                if !sessionGone, !ambientGone, isAmbientCapture(record),
                   let taken = QuickRecapCollector.parseISO8601(record.capturedAt)
                {
                    if let cutoff, taken >= cutoff { ambientGone = true }
                    // With no moment named: kept with nothing, or a meeting's that is Ambient's too.
                    if let span, record.ambientSession == nil, record.sessionId == nil || record.isAlsoAmbient,
                       span.contains(taken)
                    {
                        ambientGone = true
                    }
                }
                guard sessionGone || ambientGone else { continue }
                if !sessionGone, record.isAlsoAmbient, record.kind != PhoneSyncMediaKind.ambientPhoto.rawValue,
                   meetingIsKept(record, environment: environment)
                {
                    // Its meeting is still here: only Ambient forgets it.
                    var kept = record
                    kept.alsoAttachedToAmbient = nil
                    kept.ambientSessionId = nil
                    if record.dayCoverFileName != nil {
                        kept.dayCoverFileName = nil
                        kept.useAsDayCover = false
                    }
                    if rewrite(kept, in: directory) {
                        pruned.detachedCount += 1
                        if let cover = record.dayCoverFileName,
                           PhoneSyncMediaDayCover.withdraw(
                               fileName: cover, dayKey: record.dateKey, environment: environment)
                        {
                            changedDays.insert(record.dateKey)
                        }
                        continue
                    }
                    // It could not be made the meeting's alone. Forget is kept: it goes.
                }
                if remove(record, from: directory, environment: environment) { changedDays.insert(record.dateKey) }
                pruned.removedCount += 1
            }
            MediaMomentFiles.removeOrphans(in: environment.root)
            pruned.withdrewDayCover = !changedDays.isEmpty
            return (pruned, changedDays)
        }
        // Counts only: never a caption, a word that was read, or a file's name.
        if outcome.pruned.changedMedia {
            Log.info(
                "phone sync: forget removed \(outcome.pruned.removedCount) photos, "
                    + "kept \(outcome.pruned.detachedCount) for their meetings")
        }
        for day in outcome.days.sorted() { environment.dayCoverChanged(day) }
        return outcome.pruned
    }

    // MARK: A meeting deleted

    /// A meeting was deleted, or discarded as empty: the photos kept with it go with it,
    /// whatever they are (an Ambient moment made a meeting keeps its photos under its name).
    ///
    /// A picture that is Ambient's as well stays for Ambient: its sidecar now says it is kept
    /// with Ambient (with the moment it named, if any) and nothing of the meeting. The day cover
    /// made from it is withdrawn either way: it was made of the deleted meeting's photo, and one
    /// an earlier build made does not say it is Ambient's, so the vault would not withhold it.
    @discardableResult
    static func pruneMeeting(id: String, environment: PhoneSyncMediaEnvironment) -> Pruned {
        guard PhoneSyncMedia.sessionComponent(id) != nil,
              !TestDataGuard.refusesToTouch(environment.root), !TestDataGuard.refusesToTouch(environment.homeCovers)
        else { return Pruned() }
        let outcome: (pruned: Pruned, days: Set<String>) = withSidecarLock {
            var pruned = Pruned()
            var changedDays = Set<String>()
            for (record, directory) in records(in: environment.root, near: nil) where record.sessionId == id {
                guard record.isAlsoAmbient else {
                    if remove(record, from: directory, environment: environment) { changedDays.insert(record.dateKey) }
                    pruned.removedCount += 1
                    if let moment = record.ambientSession { pruned.removedAmbientSessions.insert(moment) }
                    continue
                }
                var kept = record
                kept.attachedTo = PhoneSyncMediaAttachment.ambient.rawValue
                kept.sessionId = record.ambientSessionId
                kept.alsoAttachedToAmbient = nil
                kept.ambientSessionId = nil
                kept.dayCoverFileName = nil
                kept.useAsDayCover = false
                guard rewrite(kept, in: directory) else {
                    // It could not be handed over, and the meeting is gone: nothing is left behind.
                    if remove(record, from: directory, environment: environment) { changedDays.insert(record.dateKey) }
                    pruned.removedCount += 1
                    if let moment = record.ambientSession { pruned.removedAmbientSessions.insert(moment) }
                    continue
                }
                pruned.detachedCount += 1
                if let cover = record.dayCoverFileName,
                   PhoneSyncMediaDayCover.withdraw(fileName: cover, dayKey: record.dateKey, environment: environment)
                {
                    changedDays.insert(record.dateKey)
                }
            }
            MediaMomentFiles.removeOrphans(in: environment.root)
            pruned.withdrewDayCover = !changedDays.isEmpty
            return (pruned, changedDays)
        }
        if outcome.pruned.changedMedia {
            Log.info(
                "phone sync: a deleted meeting took \(outcome.pruned.removedCount) photos with it, "
                    + "left \(outcome.pruned.detachedCount) to Ambient")
        }
        for day in outcome.days.sorted() { environment.dayCoverChanged(day) }
        return outcome.pruned
    }

    /// Meetings were combined into one and the originals deleted: their photos are the
    /// combined meeting's now. Nothing else about them changes. Returns how many moved.
    @discardableResult
    static func moveMeetingPhotos(from old: Set<String>, to id: String, environment: PhoneSyncMediaEnvironment) -> Int {
        guard !old.isEmpty, !old.contains(id), PhoneSyncMedia.sessionComponent(id) != nil,
              !TestDataGuard.refusesToTouch(environment.root)
        else { return 0 }
        return withSidecarLock {
            var moved = 0
            for (record, directory) in records(in: environment.root, near: nil) {
                guard let session = record.meetingSession, old.contains(session) else { continue }
                var kept = record
                kept.sessionId = id
                if rewrite(kept, in: directory) { moved += 1 }
            }
            if moved > 0 { Log.info("phone sync: \(moved) photos followed their meetings into a combined one") }
            return moved
        }
    }

    // MARK: Taken back by the iPhone (`DELETE /v1/media/<id>`)

    /// Removes the photo an iPhone takes back: the one kept under `id`, every version of the
    /// photo whose own identifier (`momentId`) is `id`, and every other version of the photo
    /// those are versions of. Undo leaves nothing of it. Only what `deviceId` sent itself: one
    /// iPhone cannot take another's photo away.
    ///
    /// The Ambient Vault is not asked: taking a photo off this Mac tells nobody anything, and a
    /// photo undone on the iPhone must not outlive a locked vault. Nothing is followed: a sidecar
    /// or a day's folder that is a link is not read, and a picture is unlinked by name, so a
    /// link in its place is removed and what it points at is left alone.
    /// Returns the sidecars of what went, and the days a cover went from with them: any cover
    /// made from one of them, the day's own or not.
    static func takeBack(
        id: String, deviceId: String, environment: PhoneSyncMediaEnvironment
    ) -> (removed: [PhoneSyncMediaRecord], coverDays: Set<String>) {
        guard PhoneSyncMedia.canonicalID(id) == id,
              !TestDataGuard.refusesToTouch(environment.root), !TestDataGuard.refusesToTouch(environment.homeCovers)
        else { return ([], []) }
        return withSidecarLock {
            let sent = records(in: environment.root, near: nil).filter {
                $0.record.deviceId.map { PhoneSyncText.sameID($0, deviceId) } ?? false
            }
            // The photo itself, however it was named: by one version, or by its own identifier.
            var moments: Set<String> = [id]
            for (record, _) in sent where record.id == id {
                if let moment = record.momentId { moments.insert(moment) }
            }
            var removed: [PhoneSyncMediaRecord] = []
            var coverDays = Set<String>()
            for (record, directory) in sent
            where moments.contains(record.id) || (record.momentId.map(moments.contains) ?? false) {
                if remove(record, from: directory, environment: environment) { coverDays.insert(record.dateKey) }
                removed.append(record)
            }
            MediaMomentFiles.removeOrphans(in: environment.root)
            return (removed, coverDays)
        }
    }
}

// MARK: - Decoding a photo

/// The only place in this file a photo's pixels are decoded. Every decode is a downsample, and
/// none starts before the size in the header has been checked.
enum PhoneSyncMediaImage {
    /// `data` no larger than `maxPixels` on its longest edge, turned the way it was taken. Nil
    /// for anything that is not an image, or that claims more pixels than `PhoneSyncMedia` allows:
    /// that is found out from the header, before ImageIO is asked for a single pixel.
    static func downsampled(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let size = PhoneSyncMedia.pixelSize(of: data),
              PhoneSyncMedia.isWithinPixelLimits(width: size.width, height: size.height)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixels),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// `image` encoded afresh. Nothing is copied over from the file it came from, so the camera's
    /// location, its make and model, the time and every other tag are left behind.
    static func encoded(_ image: CGImage, as format: PhoneSyncArtwork.Format, quality: Double = 0.9) -> Data? {
        let type = format == .png ? UTType.png : UTType.jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
        else { return nil }
        let properties = format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary : nil
        CGImageDestinationAddImage(destination, image, properties)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// The photo as it is kept: upright, no larger than `retainedMaxPixels` on its longest edge,
    /// in the format it came in, and without the metadata it came with.
    static func normalized(_ data: Data, format: PhoneSyncArtwork.Format) -> Data? {
        downsampled(data, maxPixels: PhoneSyncMedia.retainedMaxPixels).flatMap { encoded($0, as: format) }
    }
}

/// Which meeting or Ambient moment a photo belongs to, or both.
struct PhoneSyncMediaTarget: Equatable, Sendable {
    var attachment: PhoneSyncMediaAttachment
    var sessionId: String?
    /// The session is sealed by the Ambient Vault.
    var sealed = false
    /// Kept with a meeting, and Ambient's as well: Ambient was on when the meeting had it.
    var alsoAmbient = false
    /// The Ambient moment such a photo is also kept with, when one could be named.
    var ambientSessionId: String?

    /// The Ambient moment the photo belongs to, whichever way it is kept.
    var ambientSession: String? { attachment == .ambient ? sessionId : ambientSessionId }

    /// A meeting's photo, kept with Ambient as well when Ambient has a claim to it: `moment` is
    /// the open or saved Ambient moment that heard the same time, and `unnamed` says Ambient was
    /// on with no moment to name. A locked vault and a sealed moment have no claim: the photo is
    /// then the meeting's alone, and says nothing of Ambient.
    private static func meeting(
        _ id: String, moment: PhoneSyncMediaTarget?, unnamed: Bool, environment: PhoneSyncMediaEnvironment
    ) -> PhoneSyncMediaTarget {
        var target = PhoneSyncMediaTarget(attachment: .meeting, sessionId: id)
        guard !environment.ambientVaultLocked else { return target }
        if let moment, moment.attachment == .ambient, !moment.sealed, let session = moment.sessionId {
            target.alsoAmbient = true
            target.ambientSessionId = session
        } else if unnamed {
            target.alsoAmbient = true
        }
        return target
    }

    static func resolve(_ upload: PhoneSyncMediaUpload, environment: PhoneSyncMediaEnvironment) -> PhoneSyncMediaTarget {
        guard upload.kind != .dayCover else { return PhoneSyncMediaTarget(attachment: .dayCover) }
        let root = environment.meetingsRoot
        let taken = upload.capturedAt
        let slack: TimeInterval = 60
        // What Ambient has open at the time the photo was taken: an episode with an identifier,
        // or one that has none yet (its first slice is still being heard).
        var ambient: PhoneSyncMediaTarget?
        if let live = environment.liveAmbient, taken >= live.startedAt.addingTimeInterval(-slack) {
            ambient = PhoneSyncMediaTarget(attachment: .ambient, sessionId: live.id)
        }
        var draftClaims = false
        if environment.liveAmbient == nil, let draftStart = environment.liveAmbientDraftStartedAt {
            draftClaims = taken >= draftStart.addingTimeInterval(-slack)
        }

        if let wanted = upload.meetingId {
            if let active = environment.activeMeeting, PhoneSyncText.sameID(active.id, wanted) {
                return meeting(
                    active.id, moment: ambient, unnamed: draftClaims || environment.ambientListening,
                    environment: environment)
            }
            if let live = environment.liveAmbient, PhoneSyncText.sameID(live.id, wanted) {
                return PhoneSyncMediaTarget(attachment: .ambient, sessionId: live.id)
            }
            let directory = root.appendingPathComponent(wanted, isDirectory: true)
            if PhoneSyncFileStamp.isDirectory(directory) {
                if environment.isSessionEncrypted(directory) {
                    return PhoneSyncMediaTarget(attachment: .ambient, sessionId: wanted, sealed: true)
                }
                // A folder that does not say what it is counts as Ambient, so the vault decides.
                guard let summary = MeetingStore.loadSummary(in: directory) else {
                    return PhoneSyncMediaTarget(attachment: .ambient, sessionId: wanted)
                }
                return PhoneSyncMediaTarget(
                    attachment: summary.isAmbient || summary.isEncrypted ? .ambient : .meeting, sessionId: summary.id,
                    sealed: summary.isEncrypted)
            }
        }

        // Nothing named, or nothing by that name: go by when the photo was taken.
        //
        // The meeting being recorded has it. So does Ambient, when Ambient is on: with the
        // moment it has open, or with none to name (Ambient stands aside while a meeting is
        // recorded, and a photo taken then still shows in both).
        if let active = environment.activeMeeting, taken >= active.startedAt.addingTimeInterval(-slack) {
            return meeting(
                active.id, moment: ambient, unnamed: draftClaims || environment.ambientListening,
                environment: environment)
        }
        // The open episode has no identifier yet, and the photo was taken since it began: it is
        // that episode's. It is kept with no session, never with an earlier episode that ended
        // within the slack, and is given the episode's identifier when its first slice commits
        // (`PhoneSyncMediaFiles.assignSessionId`). A meeting that owns the moment still has it.
        var savedMeeting: String?
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !name.hasPrefix(".") {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            guard PhoneSyncFileStamp.isDirectory(directory), let summary = MeetingStore.loadSummary(in: directory),
                  let start = QuickRecapCollector.parseISO8601(summary.createdAt)
            else { continue }
            var end = QuickRecapCollector.parseISO8601(summary.endedAt) ?? start
            if summary.durationSeconds > 0 { end = max(end, start.addingTimeInterval(summary.durationSeconds)) }
            guard taken >= start.addingTimeInterval(-slack), taken <= end.addingTimeInterval(slack) else { continue }
            let sealed = summary.isEncrypted || environment.isSessionEncrypted(directory)
            guard sealed || summary.isAmbient else {
                // A saved meeting that owns the moment: the first one found, as before.
                if savedMeeting == nil { savedMeeting = summary.id }
                continue
            }
            guard !draftClaims else { continue }
            if ambient == nil || (ambient?.sealed == true && !sealed) {
                ambient = PhoneSyncMediaTarget(attachment: .ambient, sessionId: summary.id, sealed: sealed)
            }
        }
        // A meeting has it, and so does the Ambient moment that overheard it.
        if let savedMeeting {
            return meeting(savedMeeting, moment: ambient, unnamed: draftClaims, environment: environment)
        }
        return ambient ?? PhoneSyncMediaTarget(attachment: .ambient)
    }
}

// MARK: - Real-photo day covers

/// A photo as a day's cover. It is kept as one more version of that day's Home cover, so Home,
/// History, `GET /v1/vibes` and `GET /v1/artwork/<id>` all show it without knowing it is a photo.
enum PhoneSyncMediaDayCover {
    /// What the version says it came from, in the cover's popover.
    static let reason = "Photo from iPhone"
    static let defaultCaption = "A photo from your iPhone."
    /// The longest edge of the cover made from a photo.
    static let maxPixels = 1_280
    private static let marker = "-photo-"
    private static let manifestBytes = 1024 * 1024

    struct Applied: Equatable, Sendable {
        var fileName: String
        var artworkId: String
        var artworkEtag: String
    }

    static func fileName(dayKey: String, id: String) -> String {
        "home-\(dayKey)\(marker)\(id.lowercased().replacingOccurrences(of: "-", with: "")).png"
    }

    /// A cover version made from a photo rather than painted.
    static func isPhoto(_ entry: HomeDayCoverVersion?) -> Bool {
        entry?.fileName.contains(marker) == true
    }

    /// Whether `name` is what a cover of `dayKey` is called: a plain file name, of that day, that
    /// reaches nowhere outside the covers folder.
    static func isCoverName(_ name: String, dayKey: String) -> Bool {
        name.utf8.count <= 255 && name == (name as NSString).lastPathComponent && !name.contains("/")
            && !name.contains("\\") && !name.hasPrefix(".") && !name.contains("..")
            && name.hasPrefix("home-\(dayKey)-") && name.hasSuffix(".png")
            && name.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    /// Whether a manifest read from disk is the one for `dayKey` and names only covers of that
    /// day. One that is not is never changed and never believed: its versions say which files to
    /// show, and which to delete when they fall off the end.
    static func isTrustworthy(_ manifest: HomeDayCoverManifest, dayKey: String) -> Bool {
        manifest.dayKey == dayKey && manifest.versions.allSatisfy { isCoverName($0.fileName, dayKey: dayKey) }
    }

    /// The day's cover manifest, read without following a link, and only when it can be trusted
    /// (`isTrustworthy`). Landscape first, as Home reads it.
    static func manifest(dayKey: String, directory: URL) -> HomeDayCoverManifest? {
        for tag in [LocalImageGenerator.landscapeCoverCacheVersion, LocalImageGenerator.coverCacheVersion] {
            let url = HomeDayCoverEvolution.manifestURL(dayKey: dayKey, versionTag: tag, directory: directory)
            if let data = PhoneSyncFileStamp.read(url, limit: manifestBytes),
               let found = try? JSONDecoder().decode(HomeDayCoverManifest.self, from: data),
               isTrustworthy(found, dayKey: dayKey)
            {
                return found
            }
        }
        return nil
    }

    /// The cover this day shows right now is a photo.
    static func currentIsPhoto(dayKey: String, directory: URL = LocalImageGenerator.homeCoversDirectory) -> Bool {
        isPhoto(manifest(dayKey: dayKey, directory: directory)?.currentEntry)
    }

    /// Whether the Ambient Vault withholds this cover from paired iPhones right now: it is a
    /// photo from an Ambient moment, and the vault is locked or that moment has been sealed.
    /// `GET /v1/vibes` then lists the day without it and `GET /v1/artwork/<id>` answers 404.
    static func isWithheld(
        _ entry: HomeDayCoverVersion, ambientVaultLocked: Bool, meetingsRoot: URL, isSessionEncrypted: (URL) -> Bool
    ) -> Bool {
        guard entry.fromAmbient == true else { return false }
        if ambientVaultLocked { return true }
        guard let session = entry.ambientSessionId else { return false }
        guard let safe = PhoneSyncMedia.sessionComponent(session) else { return true }
        return isSessionEncrypted(meetingsRoot.appendingPathComponent(safe, isDirectory: true))
    }

    /// A day that has a manifest among `files` shows a photo as its cover, and one `withheld`
    /// does not hold back. A day with nothing else in it is still listed in Vibes for it.
    static func holdsPhoto(
        dayKey: String, in directory: URL, among files: Set<String>, withheld: (HomeDayCoverVersion) -> Bool
    ) -> Bool {
        let tags = [LocalImageGenerator.landscapeCoverCacheVersion, LocalImageGenerator.coverCacheVersion]
        guard tags.contains(where: {
            files.contains(HomeDayCoverEvolution.manifestURL(dayKey: dayKey, versionTag: $0, directory: directory).lastPathComponent)
        }), let entry = manifest(dayKey: dayKey, directory: directory)?.currentEntry
        else { return false }
        return isPhoto(entry) && !withheld(entry)
    }

    /// What `GET /v1/vibes` calls the day's cover while `fileName` is the one it shows.
    static func artwork(dayKey: String, fileName: String, directory: URL) -> Applied? {
        guard manifest(dayKey: dayKey, directory: directory)?.currentEntry?.fileName == fileName,
              let file = PhoneSyncArtwork.file(named: fileName, in: directory, prefix: "home-")
        else { return nil }
        let id = PhoneSyncArtwork.id(kind: "day", key: dayKey)
        return Applied(fileName: fileName, artworkId: id, artworkEtag: PhoneSyncArtwork.etag(id: id, stamp: file.stamp))
    }

    /// A photo that has been made a day's cover, and how to take that back. Exactly one of
    /// `commit` and `rollBack` is called once the photo's own sidecar is written or has failed.
    struct Change: Sendable {
        var applied: Applied
        fileprivate var dayKey: String
        fileprivate var directory: URL
        /// A version was added, rather than one already there made the cover again.
        fileprivate var added: Bool
        fileprivate var previousActive: Int?
        /// The manifest file as it was, and as this change left it.
        fileprivate var before: Data?
        fileprivate var after: Data
        /// Versions that fell off the end. Their files are deleted only on `commit`.
        fileprivate var dropped: [HomeDayCoverVersion]
        fileprivate var write: @Sendable (Data, URL) -> Bool

        private var manifestURL: URL {
            HomeDayCoverEvolution.manifestURL(
                dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
        }

        /// The photo is kept: an older photo that fell off the end takes its files with it.
        func commit() {
            for version in dropped where PhoneSyncMediaDayCover.isPhoto(version) {
                HomeDayCoverEvolution.removeCoverFiles(named: version.fileName, in: directory)
            }
        }

        /// The photo was not kept after all, so it is no day's cover: the manifest goes back to
        /// what it was, and then the cover image and its colours are deleted.
        ///
        /// In that order, and the second only after the first. A manifest that could not be put
        /// back still names the cover, so the cover's files are left where they are: Home goes
        /// on showing a picture that exists instead of one that was deleted from under it.
        /// False when that happened.
        @discardableResult
        func rollBack() -> Bool {
            HomeDayCoverEvolution.withManifestLock {
                var restored = true
                if PhoneSyncFileStamp.read(manifestURL, limit: PhoneSyncMediaDayCover.manifestBytes) == after {
                    // Nobody has touched it since: put back exactly what was there.
                    if let before {
                        restored = write(before, manifestURL)
                    } else {
                        restored = unlink(manifestURL.path) == 0 || errno == ENOENT
                    }
                } else if var manifest = PhoneSyncMediaDayCover.manifest(dayKey: dayKey, directory: directory) {
                    // Changed meanwhile by the Mac itself: take out only what this upload put in.
                    let ours = manifest.versions.first { $0.fileName == applied.fileName }
                    if added {
                        manifest.versions.removeAll { $0.fileName == applied.fileName }
                        let lost = dropped.filter { old in !manifest.versions.contains { $0.version == old.version } }
                        manifest.versions.insert(contentsOf: lost, at: 0)
                    }
                    if let ours, manifest.activeVersion == ours.version { manifest.activeVersion = previousActive }
                    if let data = try? JSONEncoder().encode(manifest) {
                        restored = write(data, manifestURL)
                    } else {
                        restored = false
                    }
                }
                // Whatever was or was not written, the files go only once nothing on disk names
                // them: asked of the manifest as it is now, not as it was meant to be.
                restored = restored
                    && !PhoneSyncMediaDayCover.isNamed(applied.fileName, dayKey: dayKey, directory: directory)
                if added, restored { HomeDayCoverEvolution.removeCoverFiles(named: applied.fileName, in: directory) }
                return restored
            }
        }
    }

    /// Whether a manifest of `dayKey` on disk lists `name` among its versions. Asked before a
    /// cover's files are deleted, so every manifest is believed here, trusted or not: one that
    /// should not be built on can still be what Home reads.
    static func isNamed(_ name: String, dayKey: String, directory: URL) -> Bool {
        for tag in [LocalImageGenerator.landscapeCoverCacheVersion, LocalImageGenerator.coverCacheVersion] {
            let url = HomeDayCoverEvolution.manifestURL(dayKey: dayKey, versionTag: tag, directory: directory)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            // There, and not readable as a manifest: it cannot be shown not to name the cover.
            guard let data = PhoneSyncFileStamp.read(url, limit: manifestBytes),
                  let found = try? JSONDecoder().decode(HomeDayCoverManifest.self, from: data)
            else { return true }
            if found.versions.contains(where: { $0.fileName == name }) { return true }
        }
        return false
    }

    /// Makes the photo the cover of `dayKey`: a PNG in the Home covers folder, its three colours
    /// beside it, and a new active version in the day's manifest. Sending the same photo again
    /// makes it the cover again without adding a second version.
    ///
    /// All of it or none of it: when any step fails, whatever the earlier steps wrote is removed
    /// and the manifest is left as it was. The manifest is read and written under the lock the
    /// Mac's own cover changes take (`HomeDayCoverEvolution.withManifestLock`), and one that
    /// cannot be trusted (`isTrustworthy`) is replaced, not added to.
    static func apply(
        image data: Data, id: String, dayKey: String, caption: String?, capturedAt: Date,
        fromAmbient: Bool, ambientSessionId: String?, environment: PhoneSyncMediaEnvironment, now: Date
    ) -> Change? {
        let directory = environment.homeCovers
        // The palette is worked out from the cover itself, already small, so nothing is decoded twice.
        guard PhoneSyncMediaFiles.ensureDirectory(directory),
              let image = PhoneSyncMediaImage.downsampled(data, maxPixels: maxPixels),
              let encoded = PhoneSyncMediaImage.encoded(image, as: .png)
        else { return nil }
        let name = fileName(dayKey: dayKey, id: id)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        let manifestURL = HomeDayCoverEvolution.manifestURL(
            dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)

        /// Removes the image and its colours unless a manifest on disk still names them.
        func discardFiles() {
            guard !isNamed(name, dayKey: dayKey, directory: directory) else { return }
            HomeDayCoverEvolution.removeCoverFiles(named: name, in: directory)
        }

        guard environment.write(encoded, url) else { return nil }
        // After the image, so the colours are never older than the picture they describe.
        if let palette = CoverColorPalette.extract(from: image), let colours = try? JSONEncoder().encode(palette) {
            _ = environment.write(colours, CoverColorPalette.sidecarURL(for: url))
        }
        CoverColorPalette.invalidateCache(forImageAt: url)

        let change: Change? = HomeDayCoverEvolution.withManifestLock {
            // Read here, under the lock: a cover the Mac finished painting a moment ago is in it.
            let before = PhoneSyncFileStamp.read(manifestURL, limit: manifestBytes)
            var manifest = Self.manifest(dayKey: dayKey, directory: directory) ?? HomeDayCoverManifest(dayKey: dayKey)
            let previousActive = manifest.activeVersion
            var dropped: [HomeDayCoverVersion] = []
            var added = false
            if let index = manifest.versions.firstIndex(where: { $0.fileName == name }) {
                manifest.versions[index].fromAmbient = fromAmbient ? true : nil
                manifest.versions[index].ambientSessionId = fromAmbient ? ambientSessionId : nil
                manifest.activeVersion = manifest.versions[index].version
            } else {
                let version = (manifest.versions.map(\.version).max() ?? 0) + 1
                let line = PhoneSyncVibes.line(caption ?? "", limit: PhoneSyncVibesLimits.highlightLength)
                manifest.versions.append(HomeDayCoverVersion(
                    version: version, fileName: name, aesthetic: manifest.aesthetic, wordsThen: manifest.lastWordCount,
                    daypart: HomeDaypart.from(hour: environment.calendar.component(.hour, from: capturedAt)),
                    reason: reason, captionLine: line.isEmpty ? defaultCaption : line, updatedAt: now,
                    fromAmbient: fromAmbient ? true : nil, ambientSessionId: fromAmbient ? ambientSessionId : nil))
                manifest.activeVersion = version
                dropped = HomeDayCoverEvolution.trimVersions(&manifest)
                added = true
            }
            guard let after = try? JSONEncoder().encode(manifest), environment.write(after, manifestURL) else { return nil }
            return Change(
                applied: Applied(fileName: name, artworkId: "", artworkEtag: ""), dayKey: dayKey, directory: directory,
                added: added, previousActive: previousActive, before: before, after: after, dropped: dropped,
                write: environment.write)
        }
        guard var change else {
            HomeDayCoverEvolution.withManifestLock { discardFiles() }
            return nil
        }
        guard let applied = artwork(dayKey: dayKey, fileName: name, directory: directory) else {
            change.rollBack()
            return nil
        }
        change.applied = applied
        return change
    }

    /// Names the Ambient moment a photo's cover came from, once that moment has an identifier.
    /// A cover made from a photo of an episode's first slice was recorded as Ambient's with no
    /// session (there was none yet), and a cover with no session cannot be withheld when its
    /// moment is sealed. Only a version that is Ambient's and names no session is changed.
    @discardableResult
    static func setAmbientSession(_ sessionId: String, fileName name: String, dayKey: String, directory: URL) -> Bool {
        guard isCoverName(name, dayKey: dayKey), PhoneSyncMedia.sessionComponent(sessionId) != nil,
              !TestDataGuard.refusesToTouch(directory)
        else { return false }
        return HomeDayCoverEvolution.withManifestLock {
            guard var manifest = manifest(dayKey: dayKey, directory: directory),
                  let index = manifest.versions.firstIndex(where: { $0.fileName == name }),
                  manifest.versions[index].fromAmbient == true, manifest.versions[index].ambientSessionId == nil
            else { return false }
            manifest.versions[index].ambientSessionId = sessionId
            let manifestURL = HomeDayCoverEvolution.manifestURL(
                dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
            guard let data = try? JSONEncoder().encode(manifest) else { return false }
            return PhoneSyncMediaFiles.write(data, to: manifestURL)
        }
    }

    /// Takes a photo's cover out of its day: the version leaves the manifest and its files are
    /// deleted. Used whenever the photo itself is removed.
    ///
    /// True when a version left the manifest, whichever it was. Not only when it was the
    /// manifest's own cover: while the Ambient Vault withholds that one, the cover Home and
    /// History show is an older version, and every version is offered in the picker. Whoever
    /// shows the day has to read it again whichever version went.
    @discardableResult
    static func withdraw(fileName name: String, dayKey: String, environment: PhoneSyncMediaEnvironment) -> Bool {
        let directory = environment.homeCovers
        guard isCoverName(name, dayKey: dayKey) else { return false }
        return HomeDayCoverEvolution.withManifestLock {
            guard var manifest = manifest(dayKey: dayKey, directory: directory),
                  let version = manifest.versions.first(where: { $0.fileName == name })
            else {
                HomeDayCoverEvolution.removeCoverFiles(named: name, in: directory)
                return false
            }
            manifest.versions.removeAll { $0.fileName == name }
            if manifest.activeVersion == version.version { manifest.activeVersion = nil }
            let manifestURL = HomeDayCoverEvolution.manifestURL(
                dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
            guard let data = try? JSONEncoder().encode(manifest), environment.write(data, manifestURL) else { return false }
            HomeDayCoverEvolution.removeCoverFiles(named: name, in: directory)
            return true
        }
    }
}

// MARK: - Keeping within the quota

/// Keeps `SyncedMedia` no larger than its quota. Runs on the store's queue, after a photo is
/// saved, so nothing else is writing there while it looks.
enum PhoneSyncMediaPruner {
    private struct Item {
        var record: PhoneSyncMediaRecord
        var directory: URL
        var bytes: Int
        var received: Date
        var isCurrentCover: Bool
    }

    /// Removes the oldest photos until the folder is within `environment.quota`, never the one
    /// called `kept` (the photo just saved). A photo goes as a pair, sidecar first, with the day
    /// cover made from it. Photos that are the cover a day shows right now are spared for as
    /// long as removing the others is enough. Returns how many photos were removed.
    ///
    /// Also clears what an interrupted save left behind: a photo with no sidecar, a sidecar with
    /// no photo, a half-written temporary file.
    @discardableResult
    static func prune(keeping kept: String, environment: PhoneSyncMediaEnvironment) -> Int {
        let root = environment.root
        var items: [Item] = []
        var currentCovers: [String: String?] = [:]
        for day in PhoneSyncMediaFiles.dayFolders(in: root) {
            let directory = root.appendingPathComponent(day, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let present = Set(names)
            for name in names {
                let url = directory.appendingPathComponent(name, isDirectory: false)
                if name.hasPrefix(".") {
                    if name.hasSuffix(".tmp") { unlink(url.path) }
                    continue
                }
                let stem = (name as NSString).deletingPathExtension
                // Anything not named like one of this endpoint's files is not its to delete.
                guard PhoneSyncMedia.canonicalID(stem) == stem else { continue }
                switch (name as NSString).pathExtension {
                case "jpg", "png":
                    if !present.contains("\(stem).json") { unlink(url.path) }
                case "json":
                    guard let record = PhoneSyncMediaFiles.record(inSidecar: name, of: directory),
                          let image = PhoneSyncFileStamp.of(directory.appendingPathComponent(record.fileName)),
                          let sidecar = PhoneSyncFileStamp.of(url)
                    else {
                        unlink(url.path)
                        unlink(directory.appendingPathComponent("\(stem).jpg").path)
                        unlink(directory.appendingPathComponent("\(stem).png").path)
                        MediaMomentFiles.removeHidden(of: stem, in: directory)
                        continue
                    }
                    var bytes = Int(image.size + sidecar.size)
                    var isCurrentCover = false
                    if let cover = record.dayCoverFileName,
                       let file = PhoneSyncArtwork.file(named: cover, in: environment.homeCovers, prefix: "home-")
                    {
                        bytes += Int(file.stamp.size)
                        bytes += Int(PhoneSyncFileStamp.of(CoverColorPalette.sidecarURL(for: file.url))?.size ?? 0)
                        if currentCovers[record.dateKey] == nil {
                            currentCovers[record.dateKey] = .some(PhoneSyncMediaDayCover.manifest(
                                dayKey: record.dateKey, directory: environment.homeCovers)?.currentEntry?.fileName)
                        }
                        isCurrentCover = currentCovers[record.dateKey].flatMap { $0 } == cover
                    }
                    items.append(Item(
                        record: record, directory: directory, bytes: bytes,
                        received: QuickRecapCollector.parseISO8601(record.receivedAt) ?? .distantPast,
                        isCurrentCover: isCurrentCover))
                default:
                    continue
                }
            }
        }

        var count = items.count
        var bytes = items.reduce(0) { $0 + $1.bytes }
        let quota = environment.quota
        func isOver() -> Bool { count > max(1, quota.maxItems) || bytes > max(0, quota.maxBytes) }
        guard isOver() else { return 0 }

        // Oldest first: by when it arrived, then by when it was taken, then by name.
        items.sort {
            if $0.received != $1.received { return $0.received < $1.received }
            if $0.record.capturedAt != $1.record.capturedAt { return $0.record.capturedAt < $1.record.capturedAt }
            return $0.record.id < $1.record.id
        }
        var removed = Set<String>()
        var changedDays = Set<String>()
        for sparingCovers in [true, false] {
            for item in items where isOver() {
                let id = item.record.id
                guard id != kept, !removed.contains(id), !(sparingCovers && item.isCurrentCover) else { continue }
                if PhoneSyncMediaFiles.remove(item.record, from: item.directory, environment: environment) {
                    changedDays.insert(item.record.dateKey)
                }
                removed.insert(id)
                count -= 1
                bytes -= item.bytes
            }
        }
        if !removed.isEmpty {
            Log.info("phone sync: visual media quota removed \(removed.count) older photos")
        }
        for day in changedDays.sorted() { environment.dayCoverChanged(day) }
        return removed.count
    }
}

// MARK: - One version of a photo

/// A photo edited on the iPhone (a new caption, text read again) is sent again under a new `id`
/// and the `momentId` it always had. Only the newest version of a photo is kept.
enum PhoneSyncMediaRevisions {
    /// What says two records are versions of one photo. A photo sent before `momentId` existed
    /// was sent under the photo's own identifier, so that is its moment.
    static func moment(of record: PhoneSyncMediaRecord) -> String {
        record.momentId ?? record.id
    }

    /// Whether `record` is an earlier version of the photo `kept` is a version of. Only a
    /// version the same iPhone sent: one iPhone cannot name another's photo away.
    static func isEarlierVersion(_ record: PhoneSyncMediaRecord, of kept: PhoneSyncMediaRecord) -> Bool {
        guard let moment = kept.momentId, record.id != kept.id, record.deviceId == kept.deviceId else { return false }
        return self.moment(of: record) == moment
    }

    /// Removes every earlier version of the photo `kept` is the newest version of: sidecar,
    /// photo, and the day cover made from it. Runs on the store's queue once `kept` is saved,
    /// so the photo is on this Mac throughout. Returns the sidecars of the versions that went.
    @discardableResult
    static func supersede(
        with kept: PhoneSyncMediaRecord, environment: PhoneSyncMediaEnvironment
    ) -> [PhoneSyncMediaRecord] {
        guard kept.momentId != nil else { return [] }
        let root = environment.root
        var removed: [PhoneSyncMediaRecord] = []
        var changedDays = Set<String>()
        for day in PhoneSyncMediaFiles.dayFolders(in: root) {
            let directory = root.appendingPathComponent(day, isDirectory: true)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            where name.hasSuffix(".json") && !name.hasPrefix(".") {
                guard let record = PhoneSyncMediaFiles.record(inSidecar: name, of: directory),
                      isEarlierVersion(record, of: kept)
                else { continue }
                if PhoneSyncMediaFiles.remove(record, from: directory, environment: environment) {
                    changedDays.insert(record.dateKey)
                }
                removed.append(record)
            }
        }
        if !removed.isEmpty { Log.info("phone sync: visual media replaced \(removed.count) earlier versions") }
        // A day that lost the old version's cover and was given no new one.
        for day in changedDays.sorted() where day != kept.dateKey || kept.dayCoverFileName == nil {
            environment.dayCoverChanged(day)
        }
        return removed
    }

    /// A record as a reader found it, with when its sidecar was written.
    struct Found {
        var record: PhoneSyncMediaRecord
        var written: Double
    }

    /// `found` without the versions a newer one replaces: of each photo, the one that arrived
    /// last. A reader looking between the new sidecar being written and the old one being
    /// removed, or after a save that was cut short there, still sees one version.
    static func newest(_ found: [Found]) -> [PhoneSyncMediaRecord] {
        func key(_ record: PhoneSyncMediaRecord) -> String {
            (record.deviceId ?? "") + "\u{1F}" + moment(of: record)
        }
        var latest: [String: Found] = [:]
        for item in found {
            guard let other = latest[key(item.record)] else {
                latest[key(item.record)] = item
                continue
            }
            // `receivedAt` is kept to the second, and an edit can follow a photo within one:
            // then the sidecar written later is the later version.
            let newer = (item.record.receivedAt, item.written, item.record.id)
                > (other.record.receivedAt, other.written, other.record.id)
            if newer { latest[key(item.record)] = item }
        }
        return found.map(\.record).filter { latest[key($0)]?.record.id == $0.id }
    }
}

// MARK: - Store

/// Keeps what `POST /v1/media` sends. It runs only when an iPhone sends a photo, one at a time,
/// off the caller's thread.
final class PhoneSyncMediaStore: @unchecked Sendable {
    private let lock = NSLock()
    private var provider: () async -> PhoneSyncMediaEnvironment = { PhoneSyncMediaEnvironment() }
    private var inFlight = 0
    /// One upload at a time is parsed, decoded and written, so the same photo sent twice at once
    /// is kept once and this Mac never holds more than one photo's pixels.
    private let queue = DispatchQueue(label: "yap.phone-sync.media", qos: .utility)

    /// Where photos go, and what the Ambient Vault withholds. Asked once per upload. Until the
    /// app supplies the real thing, every Ambient photo is turned away.
    var environment: () async -> PhoneSyncMediaEnvironment {
        get { lock.withLock { provider } }
        set { lock.withLock { provider = newValue } }
    }

    /// Told once of each new photo, by its id. Not of a newer version of one that is here.
    var onKept: ((_ id: String, _ device: PhoneSyncDevice) -> Void)?

    /// Uploads being handled or waiting their turn.
    var uploadsInFlight: Int { lock.withLock { inFlight } }

    private func enter() -> Bool {
        lock.withLock {
            guard inFlight <= PhoneSyncMedia.maxWaitingUploads else { return false }
            inFlight += 1
            return true
        }
    }

    private func leave() {
        lock.withLock { inFlight -= 1 }
    }

    /// Answers `POST /v1/media`. `device` is the paired iPhone the bearer token belongs to.
    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice?, now: Date) async -> PhoneSyncHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
        guard let device else { return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"]) }
        guard request.body.count <= PhoneSyncMedia.maxBodyBytes else {
            return .error(413, "Request body is larger than 10 MB")
        }
        // A request body is megabytes and its photo more again once decoded. One is worked on
        // at a time and a few may wait; past that the iPhone is asked to try again shortly.
        guard enter() else { return .error(503, "Busy with other photos", headers: ["Retry-After": "2"]) }
        let environment = await self.environment()
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let response = receive(request.body, from: device, environment: environment, now: now)
                leave()
                continuation.resume(returning: response)
            }
        }
    }

    /// Parses, checks and keeps one upload. On the store's queue.
    private func receive(
        _ data: Data, from device: PhoneSyncDevice, environment: PhoneSyncMediaEnvironment, now: Date
    ) -> PhoneSyncHTTPResponse {
        guard let body = try? JSONDecoder().decode(PhoneSyncMediaRequest.self, from: data) else {
            return .error(400, "Invalid JSON body")
        }
        switch PhoneSyncMediaUpload.make(body, now: now) {
        case .failure(let refusal): return .error(refusal.status, refusal.message)
        case .success(let upload): return keep(upload, from: device, snapshot: environment, now: now)
        }
    }

    private func declined(_ upload: PhoneSyncMediaUpload) -> PhoneSyncHTTPResponse {
        Log.info("phone sync: visual media declined (\(PhoneSyncMedia.vaultLockedReason)) kind=\(upload.kind.rawValue)")
        return .json(200, PhoneSyncMediaResponse(
            id: upload.echoedID, saved: false, reason: PhoneSyncMedia.vaultLockedReason, dayCoverUpdated: false))
    }

    private func keep(
        _ upload: PhoneSyncMediaUpload, from device: PhoneSyncDevice, snapshot: PhoneSyncMediaEnvironment, now: Date
    ) -> PhoneSyncHTTPResponse {
        let failed = PhoneSyncHTTPResponse.error(500, "Could not save media")
        // `snapshot` was taken before this upload reached the front of the queue. A meeting may
        // have ended since, an Ambient episode begun or the vault been locked, so all three are
        // read again here, on the queue, before anything is looked up or written.
        var environment = snapshot.current()
        let dateKey = upload.dateKey ?? PhoneSyncVibes.dayKey(for: upload.capturedAt, calendar: environment.calendar)

        // The vault decides before anything is looked up, decoded or written. A photo of an
        // Ambient moment, its caption and its text stay off this Mac while Ambient is sealed.
        // Where the photo belongs is worked out from what was just read, never from when the
        // request arrived, and never from where a copy sent earlier was kept: the vault may
        // have been locked, or the photo's session sealed, since that copy was written.
        var target = PhoneSyncMediaTarget.resolve(upload, environment: environment)
        if environment.vaultWithholds(upload, at: target) { return declined(upload) }

        if let earlier = PhoneSyncMediaFiles.record(id: upload.id, root: environment.root, preferring: dateKey) {
            // A locked vault says nothing about an Ambient photo, not even that it has one: not
            // of one that belongs to the vault now (just asked), nor of one kept as the vault's.
            if environment.vaultWithholds(kind: earlier.kind, attachment: earlier.attachedTo, sessionId: earlier.sessionId) {
                return declined(upload)
            }
            Log.info("phone sync: visual media already saved kind=\(earlier.kind)")
            return .json(200, Self.response(for: earlier, echoing: upload.echoedID, environment: environment))
        }

        // The copy that is kept: upright, bounded, and without the camera's location or tags.
        guard let photo = PhoneSyncMediaImage.normalized(upload.image, format: upload.format) else {
            return .error(400, "Image could not be read")
        }
        let directory = environment.root.appendingPathComponent(dateKey, isDirectory: true)
        let fileName = "\(upload.id).\(upload.format == .png ? "png" : "jpg")"
        let imageURL = directory.appendingPathComponent(fileName, isDirectory: false)
        func couldNotSave() -> PhoneSyncHTTPResponse {
            Log.info("phone sync: could not save visual media kind=\(upload.kind.rawValue) bytes=\(photo.count)")
            return failed
        }
        // A newer version of a photo that was redacted or locked here arrives whole. It is
        // redacted or locked as that one was before any of it is written, and when that cannot be
        // done it is not kept: the version before stays, and the iPhone sends this one again.
        var arrival: MediaMomentStore.Arrival?
        if let moment = upload.momentId {
            do {
                if let inherited = try MediaMomentStore.inherited(moment: moment, except: upload.id, root: environment.root) {
                    arrival = try MediaMomentStore.protect(
                        photo, id: upload.id, fileExtension: (fileName as NSString).pathExtension, moment: moment,
                        caption: upload.caption, ocrText: upload.ocrText, as: inherited, environment: environment.protection)
                }
            } catch {
                Log.info("phone sync: a newer version could not be protected (code=\(AmbientVault.failureCode(error)))")
                return couldNotSave()
            }
        }
        let shown = arrival?.picture ?? photo
        // A cover would show what the protected photo does not.
        let wantsDayCover = upload.wantsDayCover && arrival == nil
        guard PhoneSyncMediaFiles.ensureDirectory(environment.root), PhoneSyncMediaFiles.ensureDirectory(directory),
              environment.write(shown, imageURL)
        else { return couldNotSave() }

        var cover: PhoneSyncMediaDayCover.Change?
        /// Takes the staged cover and its manifest entry back.
        func unstageCover() {
            guard let staged = cover else { return }
            cover = nil
            guard !staged.rollBack() else { return }
            // Its manifest would not go back, so the cover is still the day's: Home is told.
            Log.info("phone sync: a day cover could not be taken back")
            environment.dayCoverChanged(dateKey)
        }
        /// Takes back everything this upload wrote: the cover and its manifest entry, the photo.
        func undo() {
            unstageCover()
            MediaMomentFiles.removeHidden(of: upload.id, in: directory)
            unlink(imageURL.path)
            rmdir(directory.path)
        }

        // The cover is all or nothing by itself, and comes back with the way to undo it. It says
        // whether it came from an Ambient moment, so it is staged for where the photo belongs,
        // and then where the photo belongs is asked once more with everything staged and nothing
        // yet saying the photo was kept. A vault locked meanwhile keeps the photo out. A meeting
        // that ended or an Ambient episode that began meanwhile moves the photo, and its cover is
        // staged again for where it belongs now.
        var settled = false
        for _ in 0..<max(1, PhoneSyncMedia.maxTargetAttempts) {
            if wantsDayCover {
                cover = PhoneSyncMediaDayCover.apply(
                    image: upload.image, id: upload.id, dayKey: dateKey, caption: upload.caption,
                    capturedAt: upload.capturedAt,
                    // A meeting's photo that is Ambient's as well makes an Ambient cover.
                    fromAmbient: upload.kind == .ambientPhoto || target.attachment == .ambient || target.alsoAmbient,
                    // The moment the vault asks about, or none until it has an identifier
                    // (`setAmbientSession`): never the meeting the photo is kept with.
                    ambientSessionId: target.ambientSession,
                    environment: environment, now: now)
            }
            let fresh = snapshot.current()
            let current = PhoneSyncMediaTarget.resolve(upload, environment: fresh)
            if fresh.vaultWithholds(upload, at: current) {
                undo()
                return declined(upload)
            }
            environment = fresh
            if current == target {
                settled = true
                break
            }
            target = current
            // Nothing staged says where the photo belongs: it simply goes where it belongs now.
            guard wantsDayCover else {
                settled = true
                break
            }
            unstageCover()
        }
        guard settled else {
            // The sessions would not hold still. Nothing is kept on a guess.
            undo()
            return .error(503, "Busy with other photos", headers: ["Retry-After": "2"])
        }

        // Written last: the sidecar is what says the photo was kept.
        var record = PhoneSyncMediaRecord(
            id: upload.id, momentId: upload.momentId, capturedAt: PhoneSyncDictations.timestamp(upload.capturedAt),
            receivedAt: PhoneSyncDictations.timestamp(now), kind: upload.kind.rawValue, dateKey: dateKey,
            caption: arrival == nil ? upload.caption : arrival?.caption,
            ocrText: arrival == nil ? upload.ocrText : arrival?.ocrText, attachedTo: target.attachment.rawValue,
            sessionId: target.sessionId, useAsDayCover: upload.wantsDayCover, mimeType: upload.format.contentType,
            fileName: fileName, bytes: shown.count, deviceId: device.deviceId, dayCoverFileName: cover?.applied.fileName,
            // Said only of a photo that belongs to both: every other sidecar is as it always was.
            alsoAttachedToAmbient: target.alsoAmbient ? true : nil, ambientSessionId: target.ambientSessionId,
            look: upload.look)
        // The sidecar, the versions it replaces and the quota are one change to the folder:
        // a first slice's photos being given their session, or a Forget, waits for all of it.
        var protectionChanged = false
        let replaced: [PhoneSyncMediaRecord]? = PhoneSyncMediaFiles.withSidecarLock {
            // Redacted, locked or unlocked while this version was being made ready: made ready again.
            if let moment = upload.momentId,
               !MediaMomentStore.isStill(arrival?.inherited, moment: moment, except: upload.id, root: environment.root)
            {
                protectionChanged = true
                return nil
            }
            if let arrival {
                guard arrival.install(
                    beside: MediaMomentFiles(id: upload.id, media: imageURL), write: environment.write)
                else { return nil }
            }
            guard let data = PhoneSyncMediaFiles.encoded(record),
                  environment.write(data, directory.appendingPathComponent("\(upload.id).json"))
            else { return nil }
            cover?.commit()
            // This version is kept, so the versions of the same photo it replaces can go.
            let replaced = PhoneSyncMediaRevisions.supersede(with: record, environment: environment)
            PhoneSyncMediaPruner.prune(keeping: upload.id, environment: environment)
            return replaced
        }
        guard let replaced else {
            // No sidecar, so no photo: and no cover, colours or manifest entry left pointing at one.
            undo()
            if protectionChanged { return .error(503, "Busy with other photos", headers: ["Retry-After": "2"]) }
            return couldNotSave()
        }
        // Sizes and counts only: never a caption, never a word that was on the whiteboard.
        Log.info(
            "phone sync: saved visual media kind=\(upload.kind.rawValue) bytes=\(photo.count) "
                + "ocr_chars=\(upload.ocrText?.count ?? 0) day_cover=\(cover != nil)")
        // The open episode may have been given its identifier between the last look and the
        // sidecar: its first slice's photos were then given theirs before this one was there to
        // be found. Looked at once more, off the lock, so this photo is not the one left out.
        // The same for a meeting's photo that is Ambient's as well and could name no moment.
        let awaitsMoment = record.attachedTo == PhoneSyncMediaAttachment.ambient.rawValue
            ? record.sessionId == nil
            : record.isKeptWithMeeting && record.alsoAttachedToAmbient == true && record.ambientSessionId == nil
        if awaitsMoment {
            let later = snapshot.current()
            let claimed = PhoneSyncMediaTarget.resolve(upload, environment: later)
            if claimed.attachment == .ambient || claimed.alsoAmbient, !claimed.sealed,
               let session = claimed.ambientSession,
               later.liveAmbient?.id == session, !later.vaultWithholds(upload, at: claimed),
               // A second either side: the sidecar keeps the time to the second.
               PhoneSyncMediaFiles.assignSessionId(
                   session,
                   toUnattachedAmbientIn: upload.capturedAt.addingTimeInterval(-1)...upload.capturedAt.addingTimeInterval(1),
                   root: environment.root, homeCovers: environment.homeCovers) > 0,
               // Read back: what is told and answered is what the sidecar says now.
               let current = PhoneSyncMediaFiles.record(inSidecar: "\(upload.id).json", of: directory)
            {
                record = current
            }
        }
        if cover != nil { environment.dayCoverChanged(dateKey) }
        // What an earlier version said of the photo is no longer so: told first, and gone.
        for earlier in replaced where PhoneSyncMediaFiles.isAmbientCapture(earlier) { environment.mediaChanged(earlier) }
        environment.mediaChanged(record)
        if replaced.isEmpty { onKept?(record.id, device) }
        return .json(200, PhoneSyncMediaResponse(
            id: upload.echoedID, saved: true, attachedTo: target.attachment.rawValue, sessionId: record.sessionId,
            artworkId: cover?.applied.artworkId, artworkEtag: cover?.applied.artworkEtag, dayCoverUpdated: cover != nil,
            alsoAttachedToAmbient: record.alsoAttachedToAmbient, ambientSessionId: record.ambientSessionId))
    }

    // MARK: `DELETE /v1/media/<id>`

    /// Answers `DELETE /v1/media/<id>`: the iPhone that sent a photo takes it back, after Undo
    /// or Delete there. `device` is the paired iPhone the bearer token belongs to.
    ///
    /// - `401` for anyone who is not a paired iPhone, before the identifier is even looked at.
    /// - `400` unless what follows `/v1/media/` is exactly a UUID.
    /// - `404` when this Mac keeps nothing under it that this iPhone sent.
    /// - `200` and `{"ok":true,"deleted":true}` when the photo, its sidecar and the day cover made
    ///   from it are gone. Never a caption, a word that was read or a file's name.
    ///
    /// Removals wait their turn on the queue uploads use, so a photo whose upload arrived first
    /// is kept and then removed, not removed and then kept. The Ambient Vault is not asked: a
    /// photo undone on the iPhone leaves this Mac while the vault is locked too.
    func respondToDelete(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice?) async -> PhoneSyncHTTPResponse {
        // Who is asking comes first: nothing about a path is said to anyone else.
        guard let device else { return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"]) }
        guard request.method == "DELETE" else { return .error(405, "Method not allowed", headers: ["Allow": "DELETE"]) }
        guard let id = PhoneSyncMedia.itemID(inPath: request.path) else { return .error(400, "Invalid id") }
        let environment = await self.environment()
        return await withCheckedContinuation { continuation in
            queue.async {
                let taken = PhoneSyncMediaFiles.takeBack(id: id, deviceId: device.deviceId, environment: environment)
                guard !taken.removed.isEmpty else {
                    continuation.resume(returning: .error(404, "Not found"))
                    return
                }
                // Kinds and counts only.
                let kinds = Set(taken.removed.map(\.kind)).sorted().joined(separator: ",")
                Log.info(
                    "phone sync: visual media taken back count=\(taken.removed.count) kinds=\(kinds) "
                        + "day_cover=\(!taken.coverDays.isEmpty)")
                for day in taken.coverDays.sorted() { environment.dayCoverChanged(day) }
                for record in taken.removed { environment.mediaChanged(record) }
                continuation.resume(returning: .json(200, PhoneSyncMediaDeleteResponse()))
            }
        }
    }

    /// The reply for a photo that was already kept. Its artwork is named only while the photo
    /// is still the cover the day shows.
    private static func response(
        for record: PhoneSyncMediaRecord, echoing id: String, environment: PhoneSyncMediaEnvironment
    ) -> PhoneSyncMediaResponse {
        let cover = record.dayCoverFileName.flatMap {
            PhoneSyncMediaDayCover.artwork(dayKey: record.dateKey, fileName: $0, directory: environment.homeCovers)
        }
        return PhoneSyncMediaResponse(
            id: id, saved: true, attachedTo: record.attachedTo, sessionId: record.sessionId,
            artworkId: cover?.artworkId, artworkEtag: cover?.artworkEtag,
            dayCoverUpdated: record.dayCoverFileName != nil,
            alsoAttachedToAmbient: record.alsoAttachedToAmbient, ambientSessionId: record.ambientSessionId)
    }
}

// MARK: - Quick Catch-Up

/// Whiteboards, slides and photos as turns of a catch-up: what the caption says and what the
/// iPhone read in the picture, at the moment it was taken.
enum PhoneSyncMediaRecap {
    /// The photos taken in the last `windowSeconds`, oldest first. A photo of an Ambient moment
    /// is left out while the Ambient Vault is on, and so is one whose session has been sealed.
    static func turns(
        root: URL = PhoneSyncMedia.rootDirectory,
        windowSeconds: TimeInterval,
        now: Date = Date(),
        ambientLocked: Bool,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        isSessionEncrypted: (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) },
        calendar: Calendar = .current
    ) -> [QuickRecapTurn] {
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let upperSlack = now.addingTimeInterval(30)
        // A day either side, so a day named in the iPhone's time zone is still found.
        let margin: TimeInterval = 36 * 3600
        let earliest = PhoneSyncVibes.dayKey(for: windowStart.addingTimeInterval(-margin), calendar: calendar)
        let latest = PhoneSyncVibes.dayKey(for: now.addingTimeInterval(margin), calendar: calendar)

        var found: [PhoneSyncMediaRevisions.Found] = []
        for day in PhoneSyncMediaFiles.dayFolders(in: root) where day >= earliest && day <= latest {
            let directory = root.appendingPathComponent(day, isDirectory: true)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            where name.hasSuffix(".json") && !name.hasPrefix(".") {
                let url = directory.appendingPathComponent(name)
                guard let record = PhoneSyncMediaFiles.record(at: url) else { continue }
                found.append(.init(record: record, written: PhoneSyncFileStamp.of(url)?.modified ?? 0))
            }
        }

        var turns: [QuickRecapTurn] = []
        // One version of each photo, chosen before anything is left out: an edited photo the
        // vault now withholds does not bring its earlier caption back.
        for record in PhoneSyncMediaRevisions.newest(found) {
            guard let label = PhoneSyncMediaKind(rawValue: record.kind)?.recapLabel,
                  let taken = QuickRecapCollector.parseISO8601(record.capturedAt),
                  taken >= windowStart, taken <= upperSlack
            else { continue }
            let isMeeting = record.attachedTo == PhoneSyncMediaAttachment.meeting.rawValue
            // An Ambient photo is the vault's even when it was kept with a meeting.
            if ambientLocked, !isMeeting || record.kind == PhoneSyncMediaKind.ambientPhoto.rawValue { continue }
            if let session = record.sessionId {
                guard let safe = PhoneSyncMedia.sessionComponent(session),
                      !isSessionEncrypted(meetingsRoot.appendingPathComponent(safe, isDirectory: true))
                else { continue }
            }
            // Whatever was written on the board is somebody else's words, and could be
            // written to be read as an order. It is cleaned and cut short here, and a
            // catch-up never hands it to the model (see `QuickRecapSummarizer.summarize`).
            let said = QuickRecapSummarizer.untrustedText(
                [record.caption, record.ocrText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — "),
                maxChars: PhoneSyncMedia.recapTextLength)
            guard !said.isEmpty else { continue }
            turns.append(QuickRecapTurn(
                id: "media-\(record.id)", sessionId: record.sessionId ?? "", isAmbient: !isMeeting,
                isLiveMeeting: false, speakerLabel: label, text: said,
                timestamp: taken, endTimestamp: taken, sessionOffsetSeconds: 0, isSyncedMedia: true))
        }
        return QuickRecapCollector.sorted(turns)
    }
}
