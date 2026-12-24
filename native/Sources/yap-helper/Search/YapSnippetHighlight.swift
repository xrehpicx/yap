import SwiftUI

/// A snippet as the search index gives it: what matched stands between STX and ETX, which nobody
/// says and `YapSearchItems.clean` takes out of everything that is indexed.
enum YapSnippetHighlight {
    static let start: Character = "\u{2}"
    static let end: Character = "\u{3}"

    static func isMarked(_ snippet: String) -> Bool { snippet.contains(start) }

    static func plain(_ snippet: String) -> String { snippet.filter { $0 != start && $0 != end } }

    /// The snippet's pieces in order, and whether each is a match.
    static func runs(_ snippet: String) -> [(text: Substring, isMatch: Bool)] {
        var runs: [(text: Substring, isMatch: Bool)] = []
        var rest = snippet[...]
        var isMatch = false
        while let mark = rest.firstIndex(where: { $0 == start || $0 == end }) {
            if mark > rest.startIndex { runs.append((rest[..<mark], isMatch)) }
            isMatch = rest[mark] == start
            rest = rest[rest.index(after: mark)...]
        }
        if !rest.isEmpty { runs.append((rest, isMatch)) }
        return runs
    }

    static func attributed(_ snippet: String, tint: Color = Palette.accent) -> AttributedString {
        runs(snippet).reduce(into: AttributedString()) { text, run in
            var piece = AttributedString(String(run.text))
            if run.isMatch {
                piece.inlinePresentationIntent = .stronglyEmphasized
                piece.foregroundColor = tint
            }
            text += piece
        }
    }
}
