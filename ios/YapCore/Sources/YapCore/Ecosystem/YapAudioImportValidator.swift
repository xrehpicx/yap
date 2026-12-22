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

    public var message: String {
        switch self {
        case .unsupportedType: return "Yap can’t open this kind of file."
        case .protectedMedia: return "This file is copy-protected."
        case .empty: return "This file is empty."
        case .tooLarge(let limit): return "This file is over \(limit / 1_000_000_000) GB."
        case .tooShort: return "This recording is too short."
        case .tooLong(let limit): return "This recording is over \(Int(limit / 3600)) hours."
        }
    }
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

    public func url(in container: URL) -> URL {
        container.appendingPathComponent(Self.directoryName, isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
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

        // A length AVFoundation could not work out arrives as "not a number".
        let duration = candidate.durationSeconds.flatMap { $0.isNaN || $0 < 0 ? nil : $0 }
        if let duration, let rejection = rejection(forDuration: duration) { return .failure(rejection) }

        return .success(YapAudioImportDescriptor(
            id: id,
            format: format,
            title: title(fromFilename: candidate.filename, isVideo: format.isVideo),
            byteCount: candidate.byteCount,
            durationSeconds: duration,
            recordedAt: candidate.recordedAt,
            storage: YapAudioImportStorageTarget(filename: "\(id.uuidString.lowercased()).\(format.rawValue)")
        ))
    }

    /// `nil` for a length Yap takes.
    public static func rejection(forDuration seconds: Double) -> YapAudioImportRejection? {
        if seconds > maxDurationSeconds { return .tooLong(limitSeconds: maxDurationSeconds) }
        return seconds >= minDurationSeconds ? nil : .tooShort
    }

    // MARK: - Type

    /// What the file is. The type the system gives wins over the name; a general type
    /// ("audio") leaves it to the name. A name that says something else entirely
    /// ("notes.pdf") is not taken whatever the type claims.
    public static func format(
        filename: String, typeIdentifier: String?
    ) -> Result<YapAudioImportFormat, YapAudioImportRejection> {
        let ext = fileExtension(of: filename)
        let type = typeIdentifier?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if ["m4p", "m4b", "aax", "aa"].contains(ext) || type.contains("protected") {
            return .failure(.protectedMedia)
        }
        let byName = YapAudioImportFormat(fileExtension: ext)
        if !ext.isEmpty, byName == nil { return .failure(.unsupportedType) }
        if let byType = YapAudioImportFormat(typeIdentifier: type) { return .success(byType) }

        let isGeneral = type.isEmpty || type.hasPrefix("dyn.") || [
            "public.audio", "public.movie", "public.video", "public.audiovisual-content", "public.data", "public.item",
            "public.content", "public.file-url"
        ].contains(type)
        guard isGeneral, let byName else { return .failure(.unsupportedType) }
        return .success(byName)
    }

    /// "" when there is none. The "30" of "Call at 12.30" is not one: an extension has a
    /// letter in it.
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
        return name.split { $0 == "/" || $0 == "\\" }.last.map(String.init) ?? ""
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
