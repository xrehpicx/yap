import Foundation
import UniformTypeIdentifiers

// MARK: - Local attachments (files dropped on this Mac, camera snaps, screen grabs)

/// A file dropped onto Ambient or a meeting on this Mac, a photo or clip taken with its camera,
/// a region of its screen, or a slide caught during a meeting. Kept on this Mac only, beside the Ambient data, and shown at the
/// time it was attached, next to the photos a paired iPhone sends.
struct AmbientLocalAttachment: Identifiable, Equatable, Sendable {
    /// How it came to be attached.
    enum Source: String, Codable, Sendable, CaseIterable {
        case droppedFile
        case cameraPhoto
        case cameraVideo
        case screenGrab
        /// A slide of a window the user chose, kept by itself (`SlideCatcher`).
        case slide
    }

    /// What kind of thing it is, as far as drawing it goes.
    enum Media: String, Codable, Sendable, CaseIterable {
        case image
        case pdf
        case movie
        case audio
        case other
    }

    /// What it is attached to.
    enum Target: Equatable, Sendable {
        /// Ambient, at the time it was attached. `sessionId` names the moment when one is known;
        /// with none it belongs to whichever moment holds its time (`AmbientTimelineStore.owner`).
        case ambient(sessionId: String?)
        /// A meeting, at `timestampSeconds` on that meeting's clock.
        case meeting(id: String, timestampSeconds: Double)

        var sessionId: String? {
            if case .ambient(let id) = self { return id }
            return nil
        }

        var meetingId: String? {
            if case .meeting(let id, _) = self { return id }
            return nil
        }
    }

    /// Uppercase UUID: what its files are named. Never anything the user typed.
    let id: String
    let source: Source
    let media: Media
    /// The name the user knows it by: a dropped file's own name, or `Camera snap`. Shown in the
    /// app, never written to a log and never part of a path.
    let displayName: String
    let fileExtension: String
    let bytes: Int
    let capturedAt: Date
    /// The Ambient moment it is kept with, when one was named.
    let sessionId: String?
    /// The meeting it is kept with, when it is a meeting's.
    let meetingId: String?
    /// Seconds on the meeting's clock, for a meeting's attachment.
    let timestampSeconds: Double?
    let fileURL: URL
    /// What was read on a slide. Never written to a log.
    var slideText: String? = nil

    var isMeetings: Bool { meetingId != nil }

    var symbol: String {
        switch source {
        case .cameraPhoto: return "camera"
        case .cameraVideo: return "video"
        case .screenGrab: return "rectangle.dashed"
        case .slide: return "rectangle.on.rectangle"
        case .droppedFile:
            switch media {
            case .image: return "photo"
            case .pdf: return "doc.richtext"
            case .movie: return "film"
            case .audio: return "waveform"
            case .other: return "doc"
            }
        }
    }

    /// `Camera snap`, `Screen grab`, `PDF`, `Image`…: what kind it is, in a word or two.
    var kindLabel: String { Self.kindLabel(source: source, media: media) }

    static func kindLabel(source: Source, media: Media) -> String {
        switch source {
        case .cameraPhoto: return "Camera snap"
        case .cameraVideo: return "Camera clip"
        case .screenGrab: return "Screen grab"
        case .slide: return "Slide"
        case .droppedFile:
            switch media {
            case .image: return "Image"
            case .pdf: return "PDF"
            case .movie: return "Video"
            case .audio: return "Audio"
            case .other: return "File"
            }
        }
    }

    /// `PDF · 2.4 MB`.
    var detail: String {
        let kind = source == .droppedFile ? kindLabel : media == .movie ? "Video" : "Image"
        return "\(kind) · \(AmbientLocalAttachmentStore.byteLabel(bytes))"
    }

    /// Whether the name or the kind holds `lowercasedQuery`.
    func matches(_ lowercasedQuery: String) -> Bool {
        guard !lowercasedQuery.isEmpty else { return false }
        if displayName.lowercased().contains(lowercasedQuery) || kindLabel.lowercased().contains(lowercasedQuery) { return true }
        return slideText?.lowercased().contains(lowercasedQuery) ?? false
    }

    /// `[File 2:00 PM] Q4-Roadmap.pdf`, for a copied transcript.
    func copyLine(timeFormatter: DateFormatter = AmbientSyncedPhoto.copyTimeFormatter) -> String {
        "[\(kindLabel) \(timeFormatter.string(from: capturedAt))] \(displayName)"
    }
}

/// What is written beside an attachment's file, as `<UUID>.meta.json`.
struct AmbientLocalAttachmentRecord: Codable, Equatable, Sendable {
    var version = 1
    var id: String
    var source: String
    var media: String
    var name: String
    var fileExtension: String
    var bytes: Int
    /// ISO 8601.
    var capturedAt: String
    var sessionId: String?
    var meetingId: String?
    var timestampSeconds: Double?
    /// What was read on a slide. It is kept here, and the search index has it for as long as the slide
    /// is here and may be shown (`remove`, `AmbientVault.sealSession`).
    var slideText: String?
}

enum AmbientLocalAttachmentError: Error, Equatable, LocalizedError {
    /// Not a regular file: a folder, a link, a device, or something that is gone.
    case notARegularFile
    case empty
    case tooLarge(limit: Int)
    /// The folder attachments are kept in is not a folder of this Mac's own.
    case storeUnavailable
    case writeFailed
    /// A test that named no folder of its own asked to write into a real install.
    case refused
    /// Something is locked, or the recording is sealed: nothing readable is kept.
    case withheld
    /// A slide could not be encrypted, or the readable one would not go.
    case slideNotSealed

    var errorDescription: String? {
        switch self {
        case .notARegularFile: return "Yap can only attach a file: not a folder, an alias or a link."
        case .empty: return "That file is empty."
        case .tooLarge(let limit):
            return "That file is larger than \(AmbientLocalAttachmentStore.byteLabel(limit)), the most Yap attaches."
        case .storeUnavailable, .refused: return "Yap couldn’t reach its attachments folder."
        case .writeFailed: return "Yap couldn’t save that attachment."
        case .withheld: return "Yap keeps nothing readable while this is locked."
        case .slideNotSealed: return "A slide of this recording couldn’t be encrypted, so the recording wasn’t either."
        }
    }
}

/// Which attachments may be shown while the Ambient Vault is on. A meeting's attachment is the
/// meeting's and is always shown; Ambient's follow the vault, as the photos from an iPhone do.
struct AmbientLocalAttachmentPrivacy: Equatable, Sendable {
    var ambientVaultLocked: Bool
    /// The one sealed Ambient moment unlocked with Touch ID right now.
    var unlockedSessionId: String?
    /// When that unlocked moment was heard, widened by the slack a photo is allowed: something
    /// attached then, with no moment named, is that moment's.
    var unlockedSpan: ClosedRange<Date>? = nil
    /// When the sealed Ambient moments that are not unlocked were heard, each widened the same
    /// way: something attached then, with no moment named, is locked with them.
    var sealedSpans: [ClosedRange<Date>] = []

    static let open = AmbientLocalAttachmentPrivacy(ambientVaultLocked: false, unlockedSessionId: nil)

    /// Whether `attachment`'s name, file and thumbnail may be shown. `isSealed` says whether an
    /// Ambient moment has been sealed on disk.
    func allows(_ attachment: AmbientLocalAttachment, isSealed: (String) -> Bool = { _ in false }) -> Bool {
        if attachment.isMeetings { return true }
        if let session = attachment.sessionId {
            if session == unlockedSessionId { return true }
            return !ambientVaultLocked && !isSealed(session)
        }
        // No moment named: it belongs to whichever was being heard when it was attached.
        if sealedSpans.contains(where: { $0.contains(attachment.capturedAt) }) { return false }
        if ambientVaultLocked { return unlockedSpan?.contains(attachment.capturedAt) ?? false }
        return true
    }

    /// The rule for right now: the vault's switch, the unlocked moment, and when each sealed
    /// moment among `sessions` was heard.
    static func current(
        ambientVaultLocked: Bool, unlockedSessionId: String?, sessions: [MeetingSessionRecord]
    ) -> AmbientLocalAttachmentPrivacy {
        var privacy = AmbientLocalAttachmentPrivacy(
            ambientVaultLocked: ambientVaultLocked, unlockedSessionId: unlockedSessionId)
        for record in sessions where record.isAmbient && record.isEncrypted {
            let span = AmbientTimelineStore.photoSpan(around: AmbientTimelineStore.span(of: record))
            if record.id == unlockedSessionId { privacy.unlockedSpan = span } else { privacy.sealedSpans.append(span) }
        }
        // A moment that overlaps the unlocked one's slack stays locked: sealed wins.
        return privacy
    }
}

/// Attachments kept on this Mac: `<root>/<UUID>.<ext>` beside `<root>/<UUID>.meta.json`.
/// An attachment's extension never holds a dot, so none can be named like a sidecar, a dropped
/// `.json` file included.
///
/// Nothing a user typed or a file was called is ever part of a path: files are named for a UUID
/// this store makes, with an extension from a short alphabet. A source is read without following
/// a link and only when it is a regular file no larger than `maxBytes`. A file is written whole
/// to a hidden temporary name and renamed into place. Logs carry counts and sizes, never a name.
enum AmbientLocalAttachmentStore {
    /// The most one attachment may weigh.
    static let maxBytes = 100 * 1024 * 1024
    private static let maxSidecarBytes = 64 * 1024
    private static let copyChunk = 1024 * 1024
    private static let lock = NSLock()
    /// The attachments whose bytes are being written right now. With `lock` held.
    nonisolated(unsafe) private static var writing: Set<String> = []

    /// Beside the rest of Ambient's own data (`ambient/cues.json`).
    static var rootDirectory: URL {
        Paths.support
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
    }

    // MARK: Names

    /// An extension safe to put in a file name: lowercase letters and digits, at most eight.
    /// Anything else, or nothing, is `bin`.
    static func sanitizedExtension(_ raw: String) -> String {
        let lower = raw.lowercased()
        let ok = !lower.isEmpty && lower.utf8.count <= 8
            && lower.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) }
        return ok ? lower : "bin"
    }

    /// A name fit to show: no path, no control characters, one line, at most 160 characters.
    static func displayName(_ raw: String, fallback: String) -> String {
        let last = (raw as NSString).lastPathComponent
        let flat = last.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let named = flat.isEmpty || flat == "." || flat == ".." ? fallback : flat
        return named.count > 160 ? String(named.prefix(159)) + "…" : named
    }

    static func media(forExtension ext: String) -> AmbientLocalAttachment.Media {
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .movie }
        if type.conforms(to: .audio) { return .audio }
        return .other
    }

    /// Where the file of attachment `id` is, or nil unless `id` is a canonical UUID and `ext` is
    /// one this store would have written. There is no input that reaches outside `root`.
    static func fileURL(id: String, fileExtension ext: String, root: URL) -> URL? {
        guard PhoneSyncMedia.canonicalID(id) == id, sanitizedExtension(ext) == ext else { return nil }
        return root.appendingPathComponent("\(id).\(ext)", isDirectory: false)
    }

    /// What every sidecar's name ends in, after its attachment's UUID.
    static let sidecarSuffix = ".meta.json"

    static func sidecarURL(id: String, root: URL) -> URL? {
        guard PhoneSyncMedia.canonicalID(id) == id else { return nil }
        return root.appendingPathComponent(id + sidecarSuffix, isDirectory: false)
    }

    /// The attachment a file named `name` is the sidecar of, or nil when it is not a sidecar.
    static func sidecarID(_ name: String) -> String? {
        guard name.hasSuffix(sidecarSuffix) else { return nil }
        let id = String(name.dropLast(sidecarSuffix.count))
        return PhoneSyncMedia.canonicalID(id) == id ? id : nil
    }

    static func byteLabel(_ bytes: Int) -> String {
        let value = Double(max(0, bytes))
        if value < 1024 { return "\(Int(value)) B" }
        if value < 1024 * 1024 { return "\(Int((value / 1024).rounded())) KB" }
        let megabytes = value / (1024 * 1024)
        return megabytes < 10 ? String(format: "%.1f MB", megabytes) : "\(Int(megabytes.rounded())) MB"
    }

    // MARK: The folder

    /// Makes `root` (mode 0700) and returns it only when it is a real folder of this user's own:
    /// a link in its place is refused, whatever it points at. One already there that others
    /// could read is tightened to 0700.
    static func prepareRoot(_ root: URL) throws -> URL {
        guard !TestDataGuard.refusesToTouch(root) else { throw AmbientLocalAttachmentError.refused }
        guard PrivateDirectory.secure(root, create: true) else { throw AmbientLocalAttachmentError.storeUnavailable }
        return root
    }

    /// Whether `url` is a regular file directly inside `root`, with every link resolved.
    static func isInside(_ url: URL, root: URL) -> Bool {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        return canonical.deletingLastPathComponent().path == canonicalRoot && PhoneSyncFileStamp.of(url) != nil
    }

    // MARK: Ingest

    /// Copies the file at `source` into the store and returns the attachment.
    ///
    /// `source` must be a regular file: a link is refused, as is a folder. It is read through
    /// one descriptor from first byte to last, so it cannot be swapped for something else
    /// half-way, and no more than `limit` bytes of it are ever copied.
    @discardableResult
    static func ingest(
        fileAt source: URL,
        as kind: AmbientLocalAttachment.Source,
        target: AmbientLocalAttachment.Target,
        capturedAt: Date = Date(),
        displayName: String? = nil,
        root: URL = rootDirectory,
        limit: Int = maxBytes
    ) throws -> AmbientLocalAttachment {
        let descriptor = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw AmbientLocalAttachmentError.notARegularFile }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw AmbientLocalAttachmentError.notARegularFile
        }
        guard info.st_size > 0 else { throw AmbientLocalAttachmentError.empty }
        guard info.st_size <= Int64(limit) else { throw AmbientLocalAttachmentError.tooLarge(limit: limit) }

        let ext = sanitizedExtension(source.pathExtension)
        let fallback = AmbientLocalAttachment.kindLabel(source: kind, media: media(forExtension: ext))
        let name = Self.displayName(displayName ?? source.lastPathComponent, fallback: fallback)
        return try write(
            ext: ext, kind: kind, target: target, capturedAt: capturedAt, name: name, root: root, limit: limit
        ) { output in
            var buffer = [UInt8](repeating: 0, count: copyChunk)
            var total = 0
            while true {
                let got = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, copyChunk) }
                if got < 0 { throw AmbientLocalAttachmentError.writeFailed }
                if got == 0 { break }
                total += got
                // A file that grew while it was read is still held to the limit.
                guard total <= limit else { throw AmbientLocalAttachmentError.tooLarge(limit: limit) }
                try writeAll(buffer, count: got, to: output)
            }
            guard total > 0 else { throw AmbientLocalAttachmentError.empty }
            return total
        }
    }

    /// Keeps `data` (a photo just taken) as an attachment.
    @discardableResult
    static func ingest(
        data: Data,
        fileExtension: String,
        as kind: AmbientLocalAttachment.Source,
        target: AmbientLocalAttachment.Target,
        capturedAt: Date = Date(),
        displayName: String? = nil,
        slideText: String? = nil,
        root: URL = rootDirectory,
        limit: Int = maxBytes
    ) throws -> AmbientLocalAttachment {
        guard !data.isEmpty else { throw AmbientLocalAttachmentError.empty }
        guard data.count <= limit else { throw AmbientLocalAttachmentError.tooLarge(limit: limit) }
        let ext = sanitizedExtension(fileExtension)
        let fallback = AmbientLocalAttachment.kindLabel(source: kind, media: media(forExtension: ext))
        let name = Self.displayName(displayName ?? "", fallback: fallback)
        return try write(
            ext: ext, kind: kind, target: target, capturedAt: capturedAt, name: name, slideText: slideText, root: root,
            limit: limit
        ) { output in
            try data.withUnsafeBytes { raw in
                try writeAll(Array(raw.bindMemory(to: UInt8.self)), count: data.count, to: output)
            }
            return data.count
        }
    }

    private static func writeAll(_ bytes: [UInt8], count: Int, to descriptor: Int32) throws {
        var offset = 0
        while offset < count {
            let wrote = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + offset, count - offset) }
            guard wrote > 0 else { throw AmbientLocalAttachmentError.writeFailed }
            offset += wrote
        }
    }

    /// Writes one attachment: its bytes to a hidden temporary file that is then renamed into
    /// place, and its sidecar the same way. Nothing half-written is ever visible under its name.
    /// The sidecar goes first: a file is never there without one that says whose it is.
    private static func write(
        ext: String,
        kind: AmbientLocalAttachment.Source,
        target: AmbientLocalAttachment.Target,
        capturedAt: Date,
        name: String,
        slideText: String? = nil,
        root: URL,
        limit: Int,
        fill: (Int32) throws -> Int
    ) throws -> AmbientLocalAttachment {
        let root = try prepareRoot(root)
        let id = UUID().uuidString
        guard let final = fileURL(id: id, fileExtension: ext, root: root), let sidecar = sidecarURL(id: id, root: root)
        else { throw AmbientLocalAttachmentError.writeFailed }
        let partial = root.appendingPathComponent(".\(id).partial", isDirectory: false)
        lock.withLock { _ = writing.insert(id) }
        defer { lock.withLock { _ = writing.remove(id) } }

        let output = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw AmbientLocalAttachmentError.writeFailed }
        var bytes = 0
        do {
            bytes = try fill(output)
            guard fsync(output) == 0 else { throw AmbientLocalAttachmentError.writeFailed }
            close(output)
        } catch {
            close(output)
            unlink(partial.path)
            throw error
        }
        let record = AmbientLocalAttachmentRecord(
            id: id, source: kind.rawValue, media: media(forExtension: ext).rawValue, name: name, fileExtension: ext,
            bytes: bytes, capturedAt: ISO8601DateFormatter().string(from: capturedAt),
            sessionId: target.sessionId.flatMap(PhoneSyncMedia.sessionComponent),
            meetingId: target.meetingId.flatMap(PhoneSyncMedia.sessionComponent),
            timestampSeconds: {
                if case .meeting(_, let seconds) = target, seconds.isFinite { return max(0, seconds) }
                return nil
            }(),
            slideText: slideText)
        let isPlaced = lock.withLock { () -> Bool in
            guard (try? writeSidecar(record, root: root)) != nil else { return false }
            guard rename(partial.path, final.path) == 0 else {
                unlink(sidecar.path)
                return false
            }
            return true
        }
        guard isPlaced else {
            unlink(partial.path)
            throw AmbientLocalAttachmentError.writeFailed
        }
        guard isInside(final, root: root), let attachment = attachment(record, root: root) else {
            unlink(final.path)
            unlink(sidecar.path)
            throw AmbientLocalAttachmentError.writeFailed
        }
        // A size and a kind: never a name.
        Log.info("attachments: kept one \(kind.rawValue) (\(byteLabel(bytes)))")
        return attachment
    }

    /// Writes a record whole to a hidden temporary file, then renames it over the one it replaces.
    private static func writeSidecar(_ record: AmbientLocalAttachmentRecord, root: URL) throws {
        guard let sidecar = sidecarURL(id: record.id, root: root) else { throw AmbientLocalAttachmentError.writeFailed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(record)
        let partial = root.appendingPathComponent(".\(record.id)\(sidecarSuffix).partial", isDirectory: false)
        let descriptor = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AmbientLocalAttachmentError.writeFailed }
        do {
            try writeAll(Array(encoded), count: encoded.count, to: descriptor)
            guard fsync(descriptor) == 0 else { throw AmbientLocalAttachmentError.writeFailed }
            close(descriptor)
        } catch {
            close(descriptor)
            unlink(partial.path)
            throw error
        }
        guard rename(partial.path, sidecar.path) == 0 else {
            unlink(partial.path)
            throw AmbientLocalAttachmentError.writeFailed
        }
    }

    // MARK: Load

    /// A sidecar as an attachment to show, or nil when it is not one this store wrote: a kind
    /// it does not know, a time it cannot read, or a file that is not a regular file here.
    static func attachment(_ record: AmbientLocalAttachmentRecord, root: URL) -> AmbientLocalAttachment? {
        guard let source = AmbientLocalAttachment.Source(rawValue: record.source),
              let media = AmbientLocalAttachment.Media(rawValue: record.media),
              let taken = QuickRecapCollector.parseISO8601(record.capturedAt),
              let url = fileURL(id: record.id, fileExtension: record.fileExtension, root: root),
              let stamp = PhoneSyncFileStamp.of(url)
        else { return nil }
        return AmbientLocalAttachment(
            id: record.id, source: source, media: media,
            displayName: displayName(record.name, fallback: "Attachment"), fileExtension: record.fileExtension,
            bytes: Int(stamp.size), capturedAt: taken,
            sessionId: record.sessionId.flatMap(PhoneSyncMedia.sessionComponent),
            meetingId: record.meetingId.flatMap(PhoneSyncMedia.sessionComponent),
            timestampSeconds: record.timestampSeconds, fileURL: url, slideText: record.slideText)
    }

    /// Every sidecar in `root` named for a canonical UUID and describing that same attachment.
    static func records(in root: URL) -> [AmbientLocalAttachmentRecord] {
        guard PhoneSyncFileStamp.isDirectory(root) else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { name in sidecarID(name).flatMap { record(id: $0, root: root) } }
    }

    private static func record(id: String, root: URL) -> AmbientLocalAttachmentRecord? {
        guard let sidecar = sidecarURL(id: id, root: root),
              let data = PhoneSyncFileStamp.read(sidecar, limit: maxSidecarBytes),
              let record = try? JSONDecoder().decode(AmbientLocalAttachmentRecord.self, from: data),
              record.id == id, sanitizedExtension(record.fileExtension) == record.fileExtension
        else { return nil }
        return record
    }

    /// All that is in the folder, for whoever must not miss anything readable in it.
    struct Census {
        var records: [AmbientLocalAttachmentRecord] = []
        /// What may hold a picture or words and has no sidecar that can be read to say whose it is:
        /// the UUID it is named for, or its whole name when it is not named for one.
        var unplaced: Set<String> = []
        /// The recordings that the sidecar of an unplaced one names all the same, by its name in
        /// `unplaced`: it does not fit its picture, but it may well be a slide of theirs.
        var claims: [String: Set<String>] = [:]

        fileprivate mutating func leave(_ name: String, claimedBy sessions: Set<String>) {
            unplaced.insert(name)
            if !sessions.isEmpty { claims[name] = sessions }
        }
    }

    /// Reads the folder as `records` does, but passes over nothing in silence: it throws when the
    /// folder cannot be listed, and names every picture and sidecar it cannot place. What a save
    /// that was cut short left half-written is deleted: it never was an attachment.
    static func census(in root: URL) throws -> Census {
        lock.lock()
        defer { lock.unlock() }
        var census = Census()
        var info = stat()
        guard lstat(root.path, &info) == 0 else {
            if errno == ENOENT { return census }
            throw AmbientLocalAttachmentError.storeUnavailable
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw AmbientLocalAttachmentError.storeUnavailable }
        var files: [String: [String]] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
            let visible = String(name.drop { $0 == "." })
            let id = String(visible.prefix(36))
            guard PhoneSyncMedia.canonicalID(id) == id, visible.dropFirst(36).hasPrefix(".") else {
                if holdsPicture(name) || visible.hasSuffix(sidecarSuffix) {
                    census.leave(name, claimedBy: claims(in: [name], root: root))
                }
                continue
            }
            if name == ".\(id).partial" || name == ".\(id)\(sidecarSuffix).partial" {
                // Being written: its owner looks again at what is sealed when it is there (`keepSlide`).
                if writing.contains(id) { continue }
                if unlink(root.appendingPathComponent(name, isDirectory: false).path) == 0 { continue }
            }
            files[id, default: []].append(name)
        }
        for (id, names) in files {
            guard names.contains(id + sidecarSuffix) else {
                if names.contains(where: holdsPicture) { census.leave(id, claimedBy: claims(in: names, root: root)) }
                continue
            }
            guard let record = record(id: id, root: root) else {
                census.leave(id, claimedBy: claims(in: names, root: root))
                continue
            }
            // A picture under its name that is not the one it tells of.
            let own = "\(id).\(record.fileExtension)"
            let hasAnother = names.contains { name in !name.hasPrefix(".") && name != own && holdsPicture(name) }
            if hasAnother {
                census.leave(id, claimedBy: claims(in: names, root: root))
            } else {
                census.records.append(record)
            }
        }
        return census
    }

    /// The recordings named by the sidecars among `names`, read for that alone and however little
    /// else in them is right. One that says it is something else than a slide names none.
    private static func claims(in names: [String], root: URL) -> Set<String> {
        var sessions: Set<String> = []
        for name in names where name.contains(sidecarSuffix) {
            let url = root.appendingPathComponent(name, isDirectory: false)
            guard let data = PhoneSyncFileStamp.read(url, limit: maxSidecarBytes),
                  let told = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            let source = (told["source"] as? String).flatMap(AmbientLocalAttachment.Source.init(rawValue:))
            if let source, source != .slide { continue }
            for key in ["meetingId", "sessionId"] {
                if let session = told[key] as? String { sessions.insert(session) }
            }
        }
        return sessions
    }

    /// Whether a file named `name` is a picture, or the hidden original or half-written copy of one.
    private static func holdsPicture(_ name: String) -> Bool {
        if name.hasPrefix("."), name.contains(".original") || name.hasSuffix(".partial") { return true }
        return media(forExtension: (name as NSString).pathExtension) == .image
    }

    struct Loaded: Equatable, Sendable {
        /// What may be shown, oldest first.
        var visible: [AmbientLocalAttachment] = []
        /// How many of Ambient's are withheld by the vault: a count, and nothing else of them.
        var withheld = 0
    }

    /// The attachments that may be shown right now, oldest first.
    ///
    /// The Ambient Vault decides for Ambient's, exactly as it does for an iPhone's photos: while
    /// it is locked none is returned but those kept with the one moment unlocked with Touch ID,
    /// and one kept with a moment that has been sealed is returned only when that moment is the
    /// unlocked one. A meeting's attachment is the meeting's, and is returned whatever the vault
    /// says.
    static func load(
        root: URL = rootDirectory,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        privacy: AmbientLocalAttachmentPrivacy,
        isSessionEncrypted: (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) }
    ) -> Loaded {
        guard !TestDataGuard.refusesToTouch(root) else { return Loaded() }
        var sealed: [String: Bool] = [:]
        var loaded = Loaded()
        for record in records(in: root) {
            guard let attachment = attachment(record, root: root) else { continue }
            let allowed = privacy.allows(attachment) { session in
                if let known = sealed[session] { return known }
                let isSealed = isSessionEncrypted(meetingsRoot.appendingPathComponent(session, isDirectory: true))
                sealed[session] = isSealed
                return isSealed
            }
            if allowed { loaded.visible.append(attachment) } else { loaded.withheld += 1 }
        }
        loaded.visible.sort { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
        return loaded
    }

    // MARK: Remove

    /// Deletes one attachment: its file, its sidecar, and anything half-written under its name.
    /// Everything readable goes first, then what is sealed, and the sidecar only once the rest is
    /// seen to be gone: while anything is left, it says whose that is. Returns whether it is all gone.
    @discardableResult
    static func remove(id: String, root: URL = rootDirectory) -> Bool {
        guard !TestDataGuard.refusesToTouch(root), PhoneSyncMedia.canonicalID(id) == id,
              PhoneSyncFileStamp.isDirectory(root)
        else { return false }
        lock.lock()
        defer { lock.unlock() }
        let all = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        // `<id>.<ext>`, `<id>.meta.json`, what the media viewer hides beside them, and what any
        // of them left half-written: nothing else.
        let names = all.filter { name in
            let visible = String(name.drop { $0 == "." })
            return visible.hasPrefix(id + ".") && !visible.contains("/")
        }
        let sealed: Set<String> = [".\(id).yapenc", ".\(id).vault.json"]
        let sidecar = id + sidecarSuffix
        let readable = names.filter { $0 != sidecar && !sealed.contains($0) }
        let steps: [[String]] = [readable, names.filter(sealed.contains), names.filter { $0 == sidecar }]
        var removed = false
        for step in steps {
            var isLeft = false
            for name in step {
                let path = root.appendingPathComponent(name, isDirectory: false).path
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { continue }
                if unlink(path) == 0 { removed = true }
                if lstat(path, &info) == 0 { isLeft = true }
            }
            if isLeft { return false }
        }
        // Its name, and the words read on a slide, were searchable.
        if removed, root.standardizedFileURL == rootDirectory.standardizedFileURL {
            YapGlobalSearchIndex.shared.removeVisualsSync(ids: [id])
        }
        return removed
    }

    /// Forget, for attachments, as `PhoneSyncMediaFiles.prune` does for an iPhone's photos:
    ///
    /// - Anything Ambient's kept with a session in `sessionIds` goes.
    /// - Anything Ambient's attached at or after `cutoff` goes.
    /// - Anything Ambient's that names no moment, attached inside `span`, goes.
    ///
    /// A meeting's attachment stays with its meeting, but for its slides: nobody attached those by
    /// hand, so the ones caught at or after `cutoff` go too. `slidesSince` names another time for
    /// them, or none. Returns how many were removed.
    @discardableResult
    static func prune(
        sessionIds: Set<String> = [], since cutoff: Date? = nil, slidesSince: SlideCutoff = .sameAsTheRest,
        within span: ClosedRange<Date>? = nil, root: URL = rootDirectory
    ) -> Int {
        guard !sessionIds.isEmpty || cutoff != nil || span != nil else { return 0 }
        guard !TestDataGuard.refusesToTouch(root) else { return 0 }
        let slideCutoff: Date? = switch slidesSince {
        case .sameAsTheRest: cutoff
        case .at(let date): date
        }
        var removed = 0
        for record in records(in: root) {
            if let meeting = record.meetingId {
                guard record.source == AmbientLocalAttachment.Source.slide.rawValue else { continue }
                let caught = QuickRecapCollector.parseISO8601(record.capturedAt)
                let isRecent = slideCutoff.map { since in caught.map { $0 >= since } ?? true } ?? false
                if isRecent || sessionIds.contains(meeting), remove(id: record.id, root: root) { removed += 1 }
                continue
            }
            var gone = record.sessionId.map(sessionIds.contains) ?? false
            if !gone, let taken = QuickRecapCollector.parseISO8601(record.capturedAt) {
                if let cutoff, taken >= cutoff { gone = true }
                if let span, record.sessionId == nil, span.contains(taken) { gone = true }
            }
            if gone, remove(id: record.id, root: root) { removed += 1 }
        }
        // A count only: never a name.
        if removed > 0 { Log.info("attachments: forgot \(removed)") }
        return removed
    }

    /// From when on a meeting's slides are forgotten.
    enum SlideCutoff: Equatable, Sendable {
        case sameAsTheRest
        /// Nil forgets none by their time.
        case at(Date?)
    }

    /// Whether anything was attached to a meeting. One with a file attached is not an empty
    /// recording to be thrown away, even if nobody spoke.
    static func hasAttachments(meetingId id: String, root: URL = rootDirectory) -> Bool {
        guard !id.isEmpty, !TestDataGuard.refusesToTouch(root) else { return false }
        return records(in: root).contains { $0.meetingId.map { PhoneSyncText.sameID($0, id) } ?? false }
    }

    /// A meeting left this Mac: what was attached to it goes with it.
    @discardableResult
    static func pruneMeeting(id: String, root: URL = rootDirectory) -> Int {
        guard !id.isEmpty, !TestDataGuard.refusesToTouch(root) else { return 0 }
        var removed = 0
        for record in records(in: root) {
            guard let meeting = record.meetingId, PhoneSyncText.sameID(meeting, id) else { continue }
            if remove(id: record.id, root: root) { removed += 1 }
        }
        if removed > 0 { Log.info("attachments: removed \(removed) with their meeting") }
        return removed
    }

    /// Meetings were combined into one and the originals thrown away: what was attached to each
    /// is the combined meeting's now, at the same moment on its longer clock. `offsets` says
    /// where each original begins on it. Returns how many moved.
    @discardableResult
    static func moveMeetings(offsets: [String: Double], to id: String, root: URL = rootDirectory) -> Int {
        guard let destination = PhoneSyncMedia.sessionComponent(id), !offsets.isEmpty,
              !TestDataGuard.refusesToTouch(root)
        else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        var moved = 0
        for var record in records(in: root) {
            guard let meeting = record.meetingId,
                  let offset = offsets.first(where: { PhoneSyncText.sameID($0.key, meeting) })?.value
            else { continue }
            record.meetingId = destination
            record.timestampSeconds = max(0, (record.timestampSeconds ?? 0) + (offset.isFinite ? offset : 0))
            if (try? writeSidecar(record, root: root)) != nil { moved += 1 }
        }
        return moved
    }

    /// Everything Ambient's goes: the whole of Ambient's history was cleared.
    @discardableResult
    static func removeAllAmbient(root: URL = rootDirectory) -> Int {
        prune(since: .distantPast, slidesSince: .at(nil), root: root)
    }

    /// Clears what an interrupted save left behind: a hidden half-written file, a file with no
    /// sidecar, a sidecar with no file. Never touches anything not named for a UUID. A folder others could
    /// read is tightened first, so one from before is put right at launch.
    @discardableResult
    static func sweep(root: URL = rootDirectory, olderThan age: TimeInterval = 3600, now: Date = Date()) -> Int {
        guard !TestDataGuard.refusesToTouch(root), PrivateDirectory.secure(root, create: false) else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let present = Set(names)
        let known = Set(records(in: root).map { "\($0.id).\($0.fileExtension)" })
        var cleared = 0
        for name in names {
            let url = root.appendingPathComponent(name, isDirectory: false)
            guard let stamp = PhoneSyncFileStamp.of(url), now.timeIntervalSince1970 - stamp.modified >= age else { continue }
            if name.hasPrefix(".") {
                if name.hasSuffix(".partial"), unlink(url.path) == 0 { cleared += 1 }
                continue
            }
            if let id = sidecarID(name) {
                // A sidecar whose file is gone, or that is not one of this store's.
                if present.isDisjoint(with: known.filter { $0.hasPrefix(id + ".") }), unlink(url.path) == 0 {
                    cleared += 1
                }
                continue
            }
            let stem = (name as NSString).deletingPathExtension
            guard PhoneSyncMedia.canonicalID(stem) == stem else { continue }
            if !present.contains(stem + sidecarSuffix), unlink(url.path) == 0 { cleared += 1 }
        }
        return cleared
    }
}

// MARK: - Placing attachments on the Ambient timeline

/// Which moment each of Ambient's attachments is shown in, and which stand on the rail alone.
struct AmbientAttachmentIndex: Equatable, Sendable {
    /// Oldest first, by the moment that holds them.
    var byMoment: [String: [AmbientLocalAttachment]] = [:]
    /// Attached in silence, or before an episode's first slice was committed. Newest first.
    var standalone: [AmbientLocalAttachment] = []

    var isEmpty: Bool { byMoment.isEmpty && standalone.isEmpty }
}

extension AmbientTimelineStore {
    /// The moment something attached at `capturedAt` is shown in: the one it names, else the
    /// one that best holds its time within the slack, by the rule a photo follows
    /// (`owner(of:in:)`). Nil when it stands on the rail by itself.
    static func owner(
        capturedAt taken: Date, sessionId: String?, in moments: [AmbientTimelineMoment]
    ) -> AmbientTimelineMoment? {
        if let session = sessionId { return moments.first { $0.id == session } }
        var best: (moment: AmbientTimelineMoment, distance: TimeInterval)?
        for moment in moments {
            let distance = taken < moment.start
                ? moment.start.timeIntervalSince(taken)
                : (taken > moment.end ? taken.timeIntervalSince(moment.end) : 0)
            guard distance <= photoSlackSeconds else { continue }
            guard let current = best else {
                best = (moment, distance)
                continue
            }
            let better: Bool
            if distance != current.distance {
                better = distance < current.distance
            } else if moment.start != current.moment.start {
                better = moment.start > current.moment.start
            } else {
                better = moment.id < current.moment.id
            }
            if better { best = (moment, distance) }
        }
        return best?.moment
    }

    /// Every one of Ambient's attachments placed once: inside the moment that holds it, or
    /// standing by itself. A meeting's attachment is not Ambient's and is left out.
    static func attachmentIndex(
        attachments: [AmbientLocalAttachment], moments: [AmbientTimelineMoment]
    ) -> AmbientAttachmentIndex {
        var index = AmbientAttachmentIndex()
        for attachment in attachments where !attachment.isMeetings {
            if let holder = owner(capturedAt: attachment.capturedAt, sessionId: attachment.sessionId, in: moments) {
                index.byMoment[holder.id, default: []].append(attachment)
            } else {
                index.standalone.append(attachment)
            }
        }
        for key in index.byMoment.keys {
            index.byMoment[key]?.sort { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
        }
        index.standalone.sort { $0.capturedAt != $1.capturedAt ? $0.capturedAt > $1.capturedAt : $0.id < $1.id }
        return index
    }

    /// `attachments` without those that belong to a sealed moment that is not the one unlocked
    /// right now: a locked moment shows nothing of itself.
    static func visibleAttachments(
        _ attachments: [AmbientLocalAttachment], moments: [AmbientTimelineMoment], unlockedSessionId: String?
    ) -> [AmbientLocalAttachment] {
        let lockedIds = Set(moments.filter { $0.record.isEncrypted && $0.id != unlockedSessionId }.map(\.id))
        guard !attachments.isEmpty, !lockedIds.isEmpty else { return attachments }
        return attachments.filter { attachment in
            if attachment.isMeetings { return true }
            return owner(capturedAt: attachment.capturedAt, sessionId: attachment.sessionId, in: moments)
                .map { !lockedIds.contains($0.id) } ?? true
        }
    }

    /// Where an attachment sits on a moment's transcript clock.
    static func attachmentTime(
        for attachment: AmbientLocalAttachment, sessionStart: Date, clock: AmbientMomentClock
    ) -> Double {
        clock.base + max(0, attachment.capturedAt.timeIntervalSince(sessionStart))
    }
}
