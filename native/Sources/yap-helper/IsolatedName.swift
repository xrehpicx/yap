import Foundation

/// A short multilingual decode has almost no language context. Only use
/// explicitly configured spellings, and only for manual dictation.
struct IsolatedName: Sendable {
    private let names: [String]
    private let protected: Set<String>

    init(vocabulary: [String], commands: [EventHook]) {
        let launchers = commands.compactMap { hook -> String? in
            guard let trigger = hook.makima, trigger.isSingleWordLauncher,
                  trigger.phrase.caseInsensitiveCompare(trigger.value) == .orderedSame else { return nil }
            return trigger.value
        }
        let terms = vocabulary + launchers
        protected = Set(terms.map { $0.lowercased() })
        names = Array(Set(terms.filter { (5...24).contains($0.utf8.count) &&
            $0.allSatisfy { $0.isASCII && $0.isLetter } }))
    }

    private func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?"))).lowercased()
    }

    // Whole-take Fluid Speech Pro confusions. Even these are eligible only
    // with an explicit Helium spelling and corroboration from the audio retry.
    private static let heliumVariants: Set<String> = ["ilium", "iliam", "илим", "илем", "ильям", "или он", "healy um"]

    func candidate(for text: String) -> String? {
        guard !names.isEmpty, text.utf8.count <= 64 else { return nil }
        let word = key(text)
        guard !protected.contains(word), word.count >= 4 else { return nil }
        let cyrillic = word.unicodeScalars.allSatisfy { (0x0400...0x04FF).contains($0.value) }
        guard cyrillic || Self.heliumVariants.contains(word) else { return nil }
        let latin = cyrillic ? word.applyingTransform(.toLatin, reverse: false)?.lowercased() : nil
        let matches = names.filter { name in
            let lower = name.lowercased()
            if lower == "helium" && Self.heliumVariants.contains(word) { return true }
            guard let latin else { return false }
            return Vocabulary.similarity(Array(lower.utf8), Array(latin.utf8)) >= 0.75
        }
        return matches.count == 1 ? matches.first : nil
    }

    func confirmed(_ name: String, original: String, retry: String) -> String? {
        let heard = key(retry)
        let lower = name.lowercased()
        if heard != lower {
            // Do not collapse a genuine two-word phrase ("или он") without
            // an exact independent decode, or replace a competing known term.
            guard lower == "helium", !protected.contains(heard),
                  Self.heliumVariants.contains(key(original)), key(original) != "или он",
                  ["ilium", "iliam", "илим", "healy um"].contains(heard) else { return nil }
        }
        let suffix = original.last.flatMap { ".,!?".contains($0) ? String($0) : nil } ?? ""
        return name + suffix
    }

    static func retryAudio(_ samples: [Float]) -> [Float]? {
        // Preserve the onset and every subsequent sample. A short silence
        // tail changes frame alignment without cutting away a trailing word.
        guard let onset = samples.firstIndex(where: { abs($0) > 0.025 }) else { return nil }
        return Array(samples.dropFirst(max(0, onset - 1000))) + [Float](repeating: 0, count: 3000)
    }
}
