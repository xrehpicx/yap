import Foundation

extension YapEditToLearnEngine {
    /// With the keyboard's own list of ordinary English.
    public static func compare(dictated: String, committed: String, gate: YapEditLearnGate) -> YapEditToLearnOutcome {
        guard gate.isOpen else { return .none(.locked) }
        let english = YapGlideLexicon.english
        return compare(dictated: dictated, committed: committed, gate: gate) { english.contains($0) }
    }
}
