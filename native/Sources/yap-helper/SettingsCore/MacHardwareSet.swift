import Foundation

/// A hardware deck and the sound pack that goes with it: the Mac's half of the iPhone's
/// `YapHardwareSet`, with the same pairs.
///
/// Whether the pack follows the deck is read from the two themselves, so there is nothing more to
/// save: a pack that is the deck's own follows it to the next one, and any other was chosen and
/// stays.
struct MacHardwareSet: Equatable, Sendable {
    let deck: HardwareDeckStyle
    let soundPack: SoundPack

    static func companion(for deck: HardwareDeckStyle) -> MacHardwareSet {
        switch deck {
        case .monolith: return MacHardwareSet(deck: deck, soundPack: .classic)
        case .teComposer: return MacHardwareSet(deck: deck, soundPack: .detent)
        case .alabaster: return MacHardwareSet(deck: deck, soundPack: .feltHalo)
        }
    }

    var matched: MacHardwareSet { .companion(for: deck) }
    var isMatched: Bool { self == matched }

    /// The set after choosing `deck`.
    func choosing(_ deck: HardwareDeckStyle) -> MacHardwareSet {
        isMatched ? .companion(for: deck) : MacHardwareSet(deck: deck, soundPack: soundPack)
    }
}
