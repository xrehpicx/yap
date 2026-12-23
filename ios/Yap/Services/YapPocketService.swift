import Combine
import Foundation
import YapCore

/// Lane B: the Pocket's drafts, on Yap's side. There is nowhere to keep one yet, so there are none.
@MainActor
final class YapPocketService: ObservableObject {
    static let shared = YapPocketService()

    @Published private(set) var count = 0

    func empty() { count = 0 }
}
