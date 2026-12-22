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
    /// filename: it never becomes part of a path. `nil` as well when a symbolic link is
    /// anywhere on the way there, whether it leads somewhere or nowhere, or is at that name
    /// already, and when any of it cannot be looked at: a write there could land somewhere
    /// else. The directory, those above it and the file may be missing still.
    ///
    /// This is how things are now, so ask right before writing, and write atomically: that
    /// replaces a link put at the name since, and does not follow it.
    public static func fileURL(filename: String, fileExtension: YapCraftExportExtension, in directory: URL) -> URL? {
        guard isValidFilename(filename, fileExtension: fileExtension) else { return nil }
        guard directory.isFileURL else { return nil }
        let path = directory.path
        guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.contains(0) else { return nil }
        // By its bytes, as the system reads a path. A dot-dot is no way to name a directory.
        let names = path.utf8.split(separator: UInt8(ascii: "/")).map { String(Substring($0)) }
        guard let first = names.first, !names.contains("."), !names.contains("..") else { return nil }
        // The system's own two links, on the way to every container and temporary folder.
        let isSystemLink = first == "var" || first == "tmp"
        let folder = (isSystemLink ? "/private/" : "/") + names.joined(separator: "/")
        guard hasNoLink(folder, holding: filename) else { return nil }
        return URL(fileURLWithPath: "/" + names.joined(separator: "/") + "/" + filename, isDirectory: false)
    }

    /// Whether `folder` is reached through no link, and holds a plain file named `filename`
    /// or nothing by that name.
    ///
    /// The system walks the path from the top and stops at the first link (`ELOOP`) or the
    /// first name that is missing (`ENOENT`), so a missing folder has no link above it. Each
    /// folder is not asked about in turn: an app may not look at all of those above its own.
    private static func hasNoLink(_ folder: String, holding filename: String) -> Bool {
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT }
        defer { close(descriptor) }
        var info = stat()
        if fstatat(descriptor, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info.st_mode & S_IFMT == S_IFREG }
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
