import UIKit
import YapCore

/// Lane B, Eyes-Free: Pocket Drafts, Blind Burst and the Reply Pad. It answers to nothing yet.
/// `.pocket`, `.burst` and `.replyPad` go into `actions` with it.
@MainActor
final class YapEyesFreeLane: YapSilentLane {
    private unowned let host: YapSilentTypingCoordinator
    /// Reads Burst's lattice until Shorthand's decoder takes its place.
    var decoder: any YapSentenceDecoding = YapReferenceSentenceDecoder()

    let actions: Set<YapGestureAction> = []

    init(host: YapSilentTypingCoordinator) {
        self.host = host
    }
}
