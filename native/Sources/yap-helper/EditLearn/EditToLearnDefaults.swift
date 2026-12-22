import Foundation

extension YapEditToLearnEngine {
    /// With the Mac's own list of ordinary English.
    static func compare(dictated: String, committed: String, gate: YapEditLearnGate) -> YapEditToLearnOutcome {
        compare(dictated: dictated, committed: committed, gate: gate, isCommonWord: Vocabulary.isEveryday)
    }
}
