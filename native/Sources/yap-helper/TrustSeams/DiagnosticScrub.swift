import Foundation

// Diagnostic lines and the scrubber. What is written for finding a fault is full of error codes and
// file names, which mix letters, digits and signs the way a password does. So the guess that a
// word looks like one counts only on a line that says it has one. Codes, cards, keys and tokens
// are always taken out.
//
// `ios/YapCore/Sources/YapCore/TrustSeams/YapDiagnosticScrub.swift` is the same.

extension PrivacyScrubber {
    static func scrubDiagnostic(_ line: String) -> String {
        let folded = line.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let isLabelled = ["passw", "passcode", "passphrase", "pwd", "secret", "credential"].contains { folded.contains($0) }
        return scrub(line, kinds: isLabelled ? secrets : secrets.subtracting([.password]))
    }
}
