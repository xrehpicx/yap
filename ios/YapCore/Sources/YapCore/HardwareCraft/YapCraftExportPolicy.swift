import Foundation

// What a whiteboard snap and an audio postcard share: neither is in the Photos library until
// the user presses Share on that very one, and neither has a filename that could be a path.

/// The user pressed Share on one thing. Made by the button's action and nowhere else: a
/// snap or a postcard is marked as saved to Photos only with one of these for it.
public struct YapCraftShareAction: Equatable, Sendable {
    public let itemID: UUID
    public let performedAt: Date

    public init(itemID: UUID, performedAt: Date = Date()) {
        self.itemID = itemID
        self.performedAt = performedAt
    }
}

/// Every kind of file a snap or a postcard is exported as. An extension is one of these and
/// never a string from elsewhere: "mp4/../../evil" is not an extension, it is a path.
public enum YapCraftExportExtension: String, Equatable, Sendable, CaseIterable {
    case mp4, jpg, png
}

public enum YapCraftExportPolicy {
    /// Why something is not copied to Photos.
    public enum Refusal: String, Equatable, Sendable, CaseIterable {
        /// While Privacy Lock is on, nothing leaves Yap.
        case privacyLock = "privacy_lock"
        /// The user did not press Share, or pressed it on something else.
        case notShared = "not_shared"
    }

    /// `nil` when `itemID` may be copied to Photos. The lock is named first, as it is in
    /// `YapPhotosSavePolicy`.
    public static func refusal(
        itemID: UUID,
        action: YapCraftShareAction?,
        privacyLockEnabled: Bool
    ) -> Refusal? {
        if privacyLockEnabled { return .privacyLock }
        guard let action, action.itemID == itemID else { return .notShared }
        return nil
    }

    public static func filename(for id: UUID, fileExtension: YapCraftExportExtension) -> String {
        "\(id.uuidString.lowercased()).\(fileExtension.rawValue)"
    }

    /// Exactly what `filename(for:fileExtension:)` makes: a UUID in small letters and the
    /// extension. No slash, no dot-dot, no second extension, and no second spelling of one
    /// file in capitals.
    public static func isValidFilename(_ filename: String, fileExtension: YapCraftExportExtension) -> Bool {
        let suffix = ".\(fileExtension.rawValue)"
        guard filename.hasSuffix(suffix), filename.utf8.count == 36 + suffix.utf8.count else { return false }
        guard let id = UUID(uuidString: String(filename.dropLast(suffix.count))) else { return false }
        return filename.utf8.elementsEqual(self.filename(for: id, fileExtension: fileExtension).utf8)
    }

    /// Where `filename` is inside `directory`. `nil` for anything that is not a valid
    /// filename: it never becomes part of a path. `nil` as well when `directory`, or what is
    /// at that name already, is a symbolic link, or cannot be looked at: a write there could
    /// land somewhere else. Either may be missing still.
    ///
    /// This is how things are now, so ask right before writing, and write atomically: that
    /// replaces a link put there since, and does not follow it.
    public static func fileURL(filename: String, fileExtension: YapCraftExportExtension, in directory: URL) -> URL? {
        guard isValidFilename(filename, fileExtension: fileExtension) else { return nil }
        guard directory.isFileURL else { return nil }
        // With a slash or a dot after it, a link is followed before it is looked at.
        var path = directory.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, !path.utf8.contains(0), !path.hasSuffix("/."), !path.hasSuffix("/..") else { return nil }
        guard isMissing(path, orOfType: S_IFDIR), isMissing("\(path)/\(filename)", orOfType: S_IFREG) else { return nil }
        return directory.appendingPathComponent(filename, isDirectory: false)
    }

    /// Whether nothing is at `path`, or something of just this type. A link is a type of its
    /// own, whatever it leads to.
    private static func isMissing(_ path: String, orOfType type: mode_t) -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return info.st_mode & S_IFMT == type }
        return errno == ENOENT
    }

    /// The id of a moment, an episode or a meeting (`episode-<uuid>`, `iphone-<uuid>`):
    /// letters, digits, `-` and `_`. Anything a path could be made of is refused.
    public static func isValidSourceID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 128 else { return false }
        return id.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"):
                return true
            default:
                return false
            }
        }
    }
}
