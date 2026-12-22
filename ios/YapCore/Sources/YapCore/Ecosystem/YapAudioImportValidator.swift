import Foundation

// A voice memo, a recording or a video shared to Yap: whether it can be taken, what it is
// called, and where it is put. The share extension and the app ask this before a byte is
// copied; opening and transcribing the file is theirs.

public enum YapAudioImportFormat: String, Codable, CaseIterable, Sendable {
    case m4a, mp3, wav, aac, caf, mp4, mov, opus, ogg

    public var isVideo: Bool {
        self == .mp4 || self == .mov
    }

    /// iOS has no reader for the Ogg container: these have to be unpacked by Yap first.
    public var needsOggDecoder: Bool {
        self == .opus || self == .ogg
    }

    fileprivate init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "wave": self = .wav
        case "oga": self = .ogg
        case "m4v": self = .mp4
        case let other: self.init(rawValue: other)
        }
    }

    fileprivate init?(typeIdentifier: String) {
        switch typeIdentifier.lowercased() {
        case "com.apple.m4a-audio", "public.mpeg-4-audio": self = .m4a
        case "public.mp3": self = .mp3
        case "com.microsoft.waveform-audio", "public.wav": self = .wav
        case "public.aac-audio": self = .aac
        case "com.apple.coreaudio-format": self = .caf
        case "public.mpeg-4", "com.apple.m4v-video": self = .mp4
        case "com.apple.quicktime-movie": self = .mov
        case "org.xiph.opus", "public.opus-audio": self = .opus
        case "org.xiph.ogg", "org.xiph.ogg-audio", "org.xiph.oga", "public.ogg-audio": self = .ogg
        default: return nil
        }
    }
}

/// A file as the share sheet describes it.
public struct YapAudioImportCandidate: Equatable, Sendable {
    public var filename: String
    /// The type the sharing app gave (`UTType.identifier`).
    public var typeIdentifier: String?
    public var byteCount: Int64
    /// `nil` when nobody has looked yet.
    public var durationSeconds: Double?
    public var recordedAt: Date?

    public init(
        filename: String, typeIdentifier: String? = nil, byteCount: Int64,
        durationSeconds: Double? = nil, recordedAt: Date? = nil
    ) {
        self.filename = filename
        self.typeIdentifier = typeIdentifier
        self.byteCount = byteCount
        self.durationSeconds = durationSeconds
        self.recordedAt = recordedAt
    }
}

public enum YapAudioImportRejection: Error, Equatable, Sendable {
    case unsupportedType
    /// Bought or rented media, which nothing but its own player can open.
    case protectedMedia
    case empty
    case tooLarge(limitBytes: Int64)
    case tooShort
    case tooLong(limitSeconds: Double)
    /// A length that is no length: not a number, without end, or below zero.
    case invalidDuration

    public var message: String {
        switch self {
        case .unsupportedType: return "Yap can’t open this kind of file."
        case .protectedMedia: return "This file is copy-protected."
        case .empty: return "This file is empty."
        case .tooLarge(let limit): return "This file is over \(limit / 1_000_000_000) GB."
        case .tooShort: return "This recording is too short."
        case .tooLong(let limit): return "This recording is over \(Int(limit / 3600)) hours."
        case .invalidDuration: return "Yap can’t tell how long this recording is."
        }
    }
}

public enum YapAudioImportStorageError: Error, Equatable, Sendable {
    /// The container is not a folder, or a link stands where a folder or the file should be.
    case unsafeLocation
}

/// Where an import is put. The name is made from an id, never from what the file was called.
public struct YapAudioImportStorageTarget: Equatable, Sendable {
    public static let directoryName = "ImportedAudio"
    /// Encrypted until the iPhone is first unlocked after it starts, as a meeting's audio
    /// is: a long import goes on being transcribed with the iPhone locked.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    public let filename: String

    public var protection: FileProtectionType { Self.protection }
    public var writingOptions: Data.WritingOptions { [.atomic, .completeFileProtectionUntilFirstUserAuthentication] }

    /// The file's place in the app's container.
    ///
    /// Throws when any folder on the way to the container, the container, `ImportedAudio` or
    /// the file itself is a symbolic link, or is not what it should be: the recording would
    /// be written wherever the link leads, outside the protected container. `ImportedAudio`
    /// need not exist yet.
    ///
    /// The path has no links in it at all, "/private/var" where the container was given as
    /// "/var", so it can be opened with `O_NOFOLLOW_ANY`.
    public func url(in container: URL) throws -> URL {
        let name = filename.utf8
        guard let first = name.first, first != Self.dot, !name.contains(Self.slash), !name.contains(0) else {
            throw YapAudioImportStorageError.unsafeLocation
        }
        let path = try Self.path(of: container)
        try Self.withFolder(path) { folder in
            switch Self.entry(Self.directoryName, in: folder) {
            case .missing: return
            case .folder: break
            case .file, .other: throw YapAudioImportStorageError.unsafeLocation
            }
            try Self.withFolder(Self.directoryName, in: folder) { directory in
                guard [.missing, .file].contains(Self.entry(filename, in: directory)) else { throw YapAudioImportStorageError.unsafeLocation }
            }
        }
        return Self.directory(inContainerAt: path).appendingPathComponent(filename, isDirectory: false)
    }

    /// Makes `ImportedAudio` when it is not there, protected as its files are, and checks it
    /// again afterwards. Call this before the first byte is written.
    @discardableResult
    public static func prepareDirectory(in container: URL) throws -> URL {
        let path = try path(of: container)
        let directory = directory(inContainerAt: path)
        try withFolder(path) { folder in
            // Made in the folder that was checked, not in whatever is at its path by now.
            guard mkdirat(folder, directoryName, 0o700) == 0 || errno == EEXIST else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: directory.path])
            }
            try withFolder(directoryName, in: folder) { _ in }
        }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: directory.path)
        #endif
        return directory
    }

    private static func directory(inContainerAt path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(directoryName, isDirectory: true)
    }

    private static let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")

    /// The container's path, with the two links that are the system's own written out. Any
    /// other link in it is found when it is opened.
    ///
    /// Read as bytes, as the system does. To Swift a "/" and an accent behind it are one
    /// letter, which is not "/": "../\u{301}x" has no ".." in it, letter by letter.
    private static func path(of container: URL) throws -> String {
        // As it was written, before a ".." is worked out against the base and gone.
        let isWrittenPlainly = sequence(first: container, next: \.baseURL).allSatisfy { isPlain($0.relativeString) }
        // Decoded here: `URL.path` leaves "%00" and "%2F" as they are, as if that were the name.
        let encoded = container.path(percentEncoded: true)
        guard container.isFileURL, ["", "localhost"].contains(container.host ?? ""), isWrittenPlainly, isPlain(encoded),
              var path = encoded.removingPercentEncoding, path.utf8.first == slash else { throw YapAudioImportStorageError.unsafeLocation }
        // "link/" is what the link leads to, not the link.
        while path.utf8.count > 1, path.utf8.last == slash { path.removeLast() }
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    /// Whether a URL's text says where it leads and nothing else: no "." or "..", no NUL, no
    /// bytes that are not text, no query, and no "/" that is spelled out or that Swift takes
    /// for part of a letter. Whoever is handed the path next can then read it either way.
    private static func isPlain(_ encoded: String) -> Bool {
        guard !encoded.utf8.contains(where: { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") }),
              let text = encoded.removingPercentEncoding, !text.utf8.contains(0) else { return false }
        let slashes = text.utf8.filter { $0 == slash }.count
        return slashes == encoded.utf8.filter { $0 == slash }.count
            && slashes == text.filter { $0 == "/" }.count
            && !text.utf8.split(separator: slash).contains { $0.elementsEqual([dot]) || $0.elementsEqual([dot, dot]) }
    }

    /// Opens a folder, and hands it over, only when no part of its path is a link. The system
    /// checks every part while it opens it, so none can be swapped for a link in between, and
    /// it needs no leave to look at the folders above the app's own.
    private static func withFolder(_ path: String, in parent: Int32 = AT_FDCWD, _ body: (Int32) throws -> Void) throws {
        let folder = openat(parent, path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard folder >= 0 else { throw YapAudioImportStorageError.unsafeLocation }
        defer { close(folder) }
        try body(folder)
    }

    private enum Entry { case missing, folder, file, other }

    /// What the name itself stands for: a link is a link, not what it leads to.
    private static func entry(_ name: String, in folder: Int32) -> Entry {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .missing : .other }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .folder
        case S_IFREG: return .file
        default: return .other
        }
    }
}

public struct YapAudioImportDescriptor: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var format: YapAudioImportFormat
    public var title: String
    public var byteCount: Int64
    public var durationSeconds: Double?
    public var recordedAt: Date?
    public var storage: YapAudioImportStorageTarget

    /// The length was not known. Ask `YapAudioImportValidator.rejection(forDuration:)` once
    /// the file has been opened, before it is transcribed.
    public var needsDurationCheck: Bool {
        durationSeconds == nil
    }
}

public enum YapAudioImportValidator {
    public static let maxAudioBytes: Int64 = 1_000_000_000
    public static let maxVideoBytes: Int64 = 4_000_000_000
    public static let minDurationSeconds: Double = 0.5
    public static let maxDurationSeconds: Double = 6 * 3600
    static let maxTitleLength = 80

    public static func validate(
        _ candidate: YapAudioImportCandidate, id: UUID = UUID()
    ) -> Result<YapAudioImportDescriptor, YapAudioImportRejection> {
        let format: YapAudioImportFormat
        switch self.format(filename: candidate.filename, typeIdentifier: candidate.typeIdentifier) {
        case .success(let known): format = known
        case .failure(let rejection): return .failure(rejection)
        }
        guard candidate.byteCount > 0 else { return .failure(.empty) }
        let limit = format.isVideo ? maxVideoBytes : maxAudioBytes
        guard candidate.byteCount <= limit else { return .failure(.tooLarge(limitBytes: limit)) }

        // Only a length nobody looked for yet is left for later.
        if let rejection = candidate.durationSeconds.flatMap(rejection(forDuration:)) { return .failure(rejection) }

        return .success(YapAudioImportDescriptor(
            id: id,
            format: format,
            title: title(fromFilename: candidate.filename, isVideo: format.isVideo),
            byteCount: candidate.byteCount,
            durationSeconds: candidate.durationSeconds,
            recordedAt: candidate.recordedAt,
            storage: YapAudioImportStorageTarget(filename: "\(id.uuidString.lowercased()).\(format.rawValue)")
        ))
    }

    /// `nil` for a length Yap takes.
    public static func rejection(forDuration seconds: Double) -> YapAudioImportRejection? {
        guard seconds.isFinite, seconds >= 0 else { return .invalidDuration }
        if seconds > maxDurationSeconds { return .tooLong(limitSeconds: maxDurationSeconds) }
        return seconds >= minDurationSeconds ? nil : .tooShort
    }

    // MARK: - Type

    /// What the file is, when its name and its type agree on it. A name without an extension
    /// leaves it to the type, and a general type ("audio") to the name. Two that contradict
    /// each other are not taken: one of them is not telling the truth.
    public static func format(
        filename: String, typeIdentifier: String?
    ) -> Result<YapAudioImportFormat, YapAudioImportRejection> {
        let ext = declaredExtension(of: filename)
        let type = typeIdentifier?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if ["m4p", "m4b", "aax", "aa"].contains(ext) || type.contains("protected") {
            return .failure(.protectedMedia)
        }
        let byName = ext.flatMap(YapAudioImportFormat.init(fileExtension:))
        if ext != nil, byName == nil { return .failure(.unsupportedType) }

        if let byType = YapAudioImportFormat(typeIdentifier: type) {
            guard let byName, byName != byType else { return .success(byType) }
            // Opus is kept in an Ogg file, and apps call it either.
            return byName.needsOggDecoder && byType.needsOggDecoder ? .success(byName) : .failure(.unsupportedType)
        }
        guard let byName else { return .failure(.unsupportedType) }
        switch type {
        case "public.audio":
            return byName.isVideo ? .failure(.unsupportedType) : .success(byName)
        case "public.movie", "public.video":
            return byName.isVideo ? .success(byName) : .failure(.unsupportedType)
        case "", "public.audiovisual-content", "public.data", "public.item", "public.content", "public.file-url":
            return .success(byName)
        default:
            return type.hasPrefix("dyn.") ? .success(byName) : .failure(.unsupportedType)
        }
    }

    /// Whatever stands behind the last dot, known or not; "" for a name that ends in one
    /// ("notes.pdf.") or is nothing but an extension. `nil` when the name has none: the
    /// "30" of "Call at 12.30" and the "Chen" of "Dr. Chen" are not extensions.
    private static func declaredExtension(of filename: String) -> String? {
        let name = lastComponent(filename)
        // Not letter by letter: a "." with an accent behind it is a "." all the same.
        guard let dot = name.unicodeScalars.lastIndex(of: ".") else { return nil }
        let ext = name[name.unicodeScalars.index(after: dot)...]
        guard dot != name.startIndex, !ext.isEmpty else { return "" }
        if ext.first == " " || (ext.count <= 2 && ext.allSatisfy(\.isNumber)) { return nil }
        return ext.lowercased()
    }

    /// The extension a title goes without, or "".
    private static func fileExtension(of filename: String) -> String {
        let name = lastComponent(filename)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let ext = name[name.index(after: dot)...]
        guard (1...8).contains(ext.count), ext.contains(where: \.isLetter),
              ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "" }
        return ext.lowercased()
    }

    private static func lastComponent(_ filename: String) -> String {
        let name = YapEcosystemText.singleLine(filename.removingPercentEncoding ?? filename)
        return name.unicodeScalars.split { $0 == "/" || $0 == "\\" }.last.map { String($0) } ?? ""
    }

    // MARK: - Title

    private static let stamps = [
        // A UUID.
        "\\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\\b",
        // 2026-12-21, 2026.12.21, 21-12-2026, with or without a time behind it.
        "(?<!\\d)(?:(?:19|20)\\d{2}[-./ ]\\d{1,2}[-./ ]\\d{1,2}|\\d{1,2}[-./]\\d{1,2}[-./](?:19|20)\\d{2})(?!\\d)"
            + "(?:[T ,-]*(?:at )?\\d{1,2}[-.:h]\\d{2}(?:[-.:m]\\d{2})?(?:\\.\\d+)?s?(?:\\s?[ap]m)?(?:Z\\b)?)?",
        // 20261221, 20261221-141500, 20261221 141500-1A2B3C4D.
        "(?<!\\d)(?:19|20)\\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\\d|3[01])(?:[T -]*\\d{4,6}(?!\\d))?(?:-[0-9A-F]{8}\\b)?(?!\\d)",
        // A time by itself: "at 10.20.30 AM", "14.15.00".
        "(?<!\\d)(?:at )?\\d{1,2}[.:-]\\d{2}[.:-]\\d{2}(?:\\s?[ap]m)?(?!\\d)|\\bat \\d{1,2}[.:]\\d{2}(?:\\s?[ap]m)?\\b",
        // Seconds or milliseconds since 1970.
        "(?<!\\d)1\\d{9}(?:\\d{3})?(?!\\d)"
    ].map { YapEcosystemText.regex($0) }

    private static let copyMark = YapEcosystemText.regex("\\s*(?:\\(\\d{1,3}\\)|\\bcopy(?: \\d{1,3})?)\\s*$")
    /// What recorders and messengers call a file by themselves.
    private static let automaticName = YapEcosystemText.regex(
        "^(?:(?:my |new )?(?:voice |audio |screen |video )?(?:recording|memo|note)|voice|audio|video|untitled|sound|track|movie|clip"
            + "|whatsapp (?:audio|video|ptt)|telegram (?:audio|video)|signal|audio message|voice message|trim|full ?size ?render"
            + "|rec|aud|ptt|vid|img|mov|dsc|rpreplay final)[ #\\d-]*(?:wa\\d+)?$"
    )

    /// "Team_Sync 2026-12-21.m4a" → "Team Sync"; "New Recording 42.m4a" → "Imported Recording".
    public static func title(fromFilename filename: String, isVideo: Bool = false) -> String {
        let fallback = isVideo ? "Imported Video" : "Imported Recording"
        var name = lastComponent(filename)
        if name.hasPrefix("."), YapAudioImportFormat(fileExtension: String(name.dropFirst())) != nil { return fallback }
        // Twice: "memo.m4a.mp4". Only for extensions Yap knows, so "v2.final" is kept.
        for _ in 0..<2 {
            let ext = fileExtension(of: name)
            guard YapAudioImportFormat(fileExtension: ext) != nil else { break }
            name.removeLast(ext.count + 1)
        }
        name = YapEcosystemText.singleLine(name.replacingOccurrences(of: "_", with: " "))
        for stamp in stamps {
            name = YapEcosystemText.replace(stamp, in: name, with: " ")
        }
        name = trimmed(YapEcosystemText.replace(copyMark, in: trimmed(name), with: ""))
        // "Launch-plan-review", written without spaces, reads better with them.
        if !name.contains(" "), name.filter({ $0 == "-" }).count >= 2 {
            name = name.replacingOccurrences(of: "-", with: " ")
        }
        guard name.contains(where: \.isLetter), !YapEcosystemText.matches(automaticName, name) else { return fallback }
        return YapEcosystemText.shortened(name, limit: maxTitleLength)
    }

    private static func trimmed(_ text: String) -> String {
        YapEcosystemText.replace(emptyBrackets, in: YapEcosystemText.singleLine(text), with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—·,;:.#"))
    }

    private static let emptyBrackets = YapEcosystemText.regex("[(\\[]\\s*[)\\]]")
}
