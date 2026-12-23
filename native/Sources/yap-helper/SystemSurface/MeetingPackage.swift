import Foundation

/// A meeting as it stands in the Yap Meetings folder: a folder with its transcript and its sound.
///
/// Also compiled into the Quick Look extension, with `NoFollowFile` and nothing else of Yap, so
/// that what is written and what is previewed cannot drift apart.
enum MeetingPackage {
    static let fileExtension = "yapmeeting"
    /// Declared in `native/Resources/InfoPlist.d/documents.plist`.
    static let typeIdentifier = "com.yap-dictate.meeting"
    static let transcriptName = "Transcript.md"
    static let audioNames = ["Audio.m4a", "Audio.wav"]

    private static let largestTranscript = 16 << 20

    enum Refusal: Error, Equatable {
        /// Not a folder of this kind, or one reached through a link.
        case notAMeeting
        /// The Ambient Vault has files in it.
        case sealed
        case unreadable
    }

    /// Whether a folder with these files is, or was half made, one of the Ambient Vault's.
    static func isSealed(_ names: [String]) -> Bool {
        names.contains { name in
            let name = name.lowercased()
            return name == "vault.json" || name.hasSuffix(".yapenc")
        }
    }

    /// The transcript of the meeting at `url` as a page. No link is followed to it or in it.
    static func preview(of url: URL) throws -> String {
        guard url.pathExtension.lowercased() == fileExtension, let path = NoFollowFile.canonicalPath(url),
              let folder = NoFollowFile.openFolder(path) else { throw Refusal.notAMeeting }
        defer { close(folder) }
        guard let names = NoFollowFile.names(in: folder) else { throw Refusal.unreadable }
        guard !isSealed(names) else { throw Refusal.sealed }
        guard case .data(let data) = NoFollowFile.read(transcriptName, in: folder, maxBytes: largestTranscript),
              let markdown = String(data: data, encoding: .utf8) else { throw Refusal.unreadable }
        return page(markdown)
    }

    // MARK: The page

    /// The Markdown Yap writes, as HTML. Everything in it is text first: what somebody said cannot
    /// become markup, and the page may load nothing.
    static func page(_ markdown: String) -> String {
        var body = ""
        var isInList = false
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(line)
            let isItem = line.hasPrefix("- ")
            if isItem != isInList {
                body += isItem ? "<ul>\n" : "</ul>\n"
                isInList = isItem
            }
            if isItem {
                body += "<li>\(inline(String(line.dropFirst(2))))</li>\n"
            } else if line.hasPrefix("## ") {
                body += "<h2>\(inline(String(line.dropFirst(3))))</h2>\n"
            } else if line.hasPrefix("# ") {
                body += "<h1>\(inline(String(line.dropFirst(2))))</h1>\n"
            } else {
                body += "<p>\(inline(line))</p>\n"
            }
        }
        if isInList { body += "</ul>\n" }
        return head + body + "</body></html>\n"
    }

    private static let head = """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <style>
        :root { color-scheme: light dark; }
        body { font: 14px/1.55 -apple-system, sans-serif; max-width: 44em; margin: 2em auto; padding: 0 1.5em; }
        h1 { font-size: 1.6em; } h2 { font-size: 1.15em; margin-top: 1.8em; }
        ul { padding-left: 1.2em; opacity: .75; } code { font-size: .92em; } strong { color: #FF5A1F; }
        </style></head><body>

        """

    /// Bold and code, in pairs. A mark without its partner stays as it is.
    private static func inline(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return paired(paired(escaped, mark: "**", tag: "strong"), mark: "`", tag: "code")
    }

    private static func paired(_ text: String, mark: String, tag: String) -> String {
        let parts = text.components(separatedBy: mark)
        guard parts.count > 2 else { return text }
        var result = parts[0]
        var index = 1
        while index < parts.count {
            if index + 1 < parts.count {
                result += "<\(tag)>\(parts[index])</\(tag)>\(parts[index + 1])"
                index += 2
            } else {
                result += mark + parts[index]
                index += 1
            }
        }
        return result
    }
}
