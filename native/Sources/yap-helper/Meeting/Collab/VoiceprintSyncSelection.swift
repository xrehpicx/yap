import Foundation

/// The user's choice of voices to share with a nearby Mac, while it is waited for. Main thread.
///
/// Names and voices are only shown, taken or sent while People & Voices is open to the user. Until
/// somebody says that it is, it is not.
final class VoiceprintSyncSelection {
    typealias Choice = (pull: [VoiceprintSyncCard], push: [VoiceprintSyncCard])

    /// People & Voices is locked: the screen is, somebody else is in front, or the vault is on and
    /// has not been opened.
    var isShut: () -> Bool = { true }

    private var waiting: (review: VoiceprintSyncReview, answer: (Choice?) -> Void)?

    /// `answer` is called once, with nil when nothing may be shared.
    func ask(_ review: VoiceprintSyncReview, _ answer: @escaping (Choice?) -> Void) {
        cancel()
        guard !isShut() else { return answer(nil) }
        waiting = (review, answer)
    }

    var isWaiting: Bool { waiting != nil }

    /// "Sync". False when it was shut meanwhile, and nothing is taken or sent.
    @discardableResult
    func choose(pullIds: Set<String>, pushIds: Set<String>) -> Bool {
        guard let (review, answer) = waiting else { return false }
        waiting = nil
        guard !isShut() else {
            answer(nil)
            return false
        }
        answer((
            review.incoming.filter { $0.isSelectable && pullIds.contains($0.id) }.map(\.card),
            review.outgoing.filter { pushIds.contains($0.id) }))
        return true
    }

    func cancel() {
        let answer = waiting?.answer
        waiting = nil
        answer?(nil)
    }
}
