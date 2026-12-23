import UIKit
import YapCore

/// Lane A, Shorthand: stubs, dropped vowels, first letters and Gist. It answers to nothing yet, so
/// Space and Return are as they always were. `.expand` and `.gist` go into `actions` with it.
@MainActor
final class YapShorthandLane: YapSilentLane {
    private unowned let host: YapSilentTypingCoordinator

    let actions: Set<YapGestureAction> = []

    init(host: YapSilentTypingCoordinator) {
        self.host = host
    }
}
