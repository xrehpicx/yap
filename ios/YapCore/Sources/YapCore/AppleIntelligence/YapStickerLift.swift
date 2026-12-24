import Foundation

// "Lift Sticker": the subject of a photo, cut out on this iPhone and kept in
// `YapStickerCutoutVault`. Vision finds the subject in the app (`YapStickerCutoutService`).

public enum YapStickerLiftError: Error, Equatable, Sendable {
    /// Privacy Lock is on, or came on while the photo was being cut.
    case privacyLocked
    /// There is nothing in the photo that stands out from what is behind it.
    case nothingToLift
    case notSaved

    public var message: String {
        switch self {
        case .privacyLocked: return "Privacy Lock is on"
        case .nothingToLift: return "Nothing to lift in this photo"
        case .notSaved: return "The sticker couldn't be saved"
        }
    }
}

public enum YapStickerLift {
    /// Whether a photo has "Lift Sticker" at all. Not under Privacy Lock, not for a clip, and not
    /// for a moment with a lock of its own, open or not: a sticker of it would be outside that lock.
    public static func isOffered(for moment: YapVisualMoment, isPrivacyLocked: Bool) -> Bool {
        !isPrivacyLocked && !moment.isVideo && !moment.isLocked
    }

    /// Keeps a cutout. The lock is asked before it is written and once more after: one that came on
    /// in between takes the sticker with it.
    @discardableResult
    public static func keep(
        _ png: Data, caption: String? = nil, in vault: YapStickerCutoutVault, isPrivacyLocked: () -> Bool
    ) throws -> YapStickerCutout {
        guard !isPrivacyLocked() else { throw YapStickerLiftError.privacyLocked }
        let sticker: YapStickerCutout
        do {
            sticker = try vault.add(pngData: png, caption: caption, tag: "lifted")
        } catch {
            throw YapStickerLiftError.notSaved
        }
        guard !isPrivacyLocked() else {
            vault.delete(sticker.id)
            throw YapStickerLiftError.privacyLocked
        }
        return sticker
    }

    /// A sticker that was kept.
    public struct Kept: Equatable, Sendable {
        /// In the vault.
        public let id: UUID
        /// Yap Keyboard has it in its stickers. Its drawer may be full.
        public let isOnKeyboard: Bool
    }

    /// Keeps a cutout in the vault, and a copy among Yap Keyboard's stickers: its drawer has a list of
    /// its own. The lock is asked around each of the two. One that came on by the end leaves neither.
    ///
    /// - Parameters:
    ///   - keyboard: is to ask the same `isPrivacyLocked`, and not only the saved lock: this may have
    ///     been cancelled.
    ///   - smaller: the same sticker for the keyboard, which takes smaller files than the vault does.
    ///     Only drawn when `png` is too large for it.
    public static func keep(
        _ png: Data, caption: String? = nil, in vault: YapStickerCutoutVault, keyboard: YapCustomStickerStore,
        isPrivacyLocked: () -> Bool, smaller: () -> Data?
    ) throws -> Kept {
        let sticker = try keep(png, caption: caption, in: vault, isPrivacyLocked: isPrivacyLocked)
        let copy = png.count <= YapCustomStickerStore.maximumImageBytes ? png : smaller()
        guard !isPrivacyLocked() else {
            vault.delete(sticker.id)
            throw YapStickerLiftError.privacyLocked
        }
        let added = copy.flatMap { try? keyboard.addImage($0, label: caption ?? "") }
        guard !isPrivacyLocked() else {
            if let added { try? keyboard.withdraw(added) }
            vault.delete(sticker.id)
            throw YapStickerLiftError.privacyLocked
        }
        return Kept(id: sticker.id, isOnKeyboard: added != nil)
    }
}
