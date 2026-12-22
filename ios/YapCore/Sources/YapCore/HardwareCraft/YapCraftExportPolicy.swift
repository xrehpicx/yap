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

    /// A UUID and the extension, nothing else: no slash, no dot-dot, no second extension.
    public static func isValidFilename(_ filename: String, fileExtension: YapCraftExportExtension) -> Bool {
        let suffix = ".\(fileExtension.rawValue)"
        guard filename.hasSuffix(suffix), filename.utf8.count == 36 + suffix.utf8.count else { return false }
        return UUID(uuidString: String(filename.dropLast(suffix.count))) != nil
    }

    /// Where `filename` is inside `directory`. `nil` for anything that is not a valid
    /// filename: it never becomes part of a path.
    public static func fileURL(filename: String, fileExtension: YapCraftExportExtension, in directory: URL) -> URL? {
        guard isValidFilename(filename, fileExtension: fileExtension) else { return nil }
        return directory.appendingPathComponent(filename, isDirectory: false)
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
