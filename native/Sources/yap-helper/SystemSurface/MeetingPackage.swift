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
    /// In bytes, with everything around the transcript. Hours of talk fit; what does not is cut.
    static let largestPage = 512 << 10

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
    ///
    /// Goes over the text once and stops when the page is full, so a transcript made to be
    /// expensive costs no more than a long one. `limit` is in bytes.
    static func page(_ markdown: String, limit: Int = largestPage) -> String {
        var markdown = markdown
        return markdown.withUTF8 { text in
            var page = Page(head, limit: limit - longestEnding.utf8.count)
            var isInList = false
            var isWhole = true
            var start = 0
            while isWhole, start < text.count {
                if text[start] == newline {
                    start += 1
                    continue
                }
                // A line that is longer than a page need not be looked at to its end.
                let window = min(text.count, start + limit)
                let end = text[start..<window].firstIndex(of: newline) ?? window
                let line = text[start..<end]
                start = end

                let (mark, tag) = block(line)
                if isInList, tag != "li" {
                    page.close("</ul>\n")
                    isInList = false
                } else if !isInList, tag == "li" {
                    isWhole = page.open("<ul>\n")
                    isInList = isWhole
                }
                guard isWhole, page.open("<\(tag)>") else {
                    isWhole = false
                    break
                }
                isWhole = write(UnsafeBufferPointer(rebasing: line.dropFirst(mark)), to: &page)
                page.close("</\(tag)>\n")
            }
            if isInList { page.close("</ul>\n") }
            if !isWhole { page.close(notice) }
            page.close(foot)
            return String(decoding: page.bytes, as: UTF8.self)
        }
    }

    static let notice = "<p><em>The preview stops here. Transcript.md in this meeting has all of it.</em></p>\n"
    private static let foot = "</body></html>\n"
    /// All that can still have to be written once a page is full.
    private static let longestEnding = "</code></strong></li>\n</ul>\n" + notice + foot

    private static let newline = UInt8(ascii: "\n")
    private static let tick = UInt8(ascii: "`")
    private static let star = UInt8(ascii: "*")

    /// A page being written. Nothing is opened or said past the limit, but whatever is open is closed.
    private struct Page {
        private(set) var bytes: [UInt8] = []
        private let limit: Int

        init(_ head: String, limit: Int) {
            self.limit = limit
            bytes.reserveCapacity(MeetingPackage.largestPage)
            bytes.append(contentsOf: head.utf8)
        }

        mutating func open(_ text: String) -> Bool {
            guard bytes.count + text.utf8.count <= limit else { return false }
            bytes.append(contentsOf: text.utf8)
            return true
        }

        mutating func close(_ text: String) { bytes.append(contentsOf: text.utf8) }

        /// One character's bytes, all or none.
        mutating func say(_ character: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
            guard bytes.count + character.count <= limit else { return false }
            bytes.append(contentsOf: character)
            return true
        }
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

    /// How a line begins, in bytes, and what it is.
    private static func block(_ line: Slice<UnsafeBufferPointer<UInt8>>) -> (mark: Int, tag: String) {
        if line.starts(with: "- ".utf8) { return (2, "li") }
        if line.starts(with: "## ".utf8) { return (3, "h2") }
        if line.starts(with: "# ".utf8) { return (2, "h1") }
        return (0, "p")
    }

    /// Bold and code, in pairs, and nothing but text in code. A mark without its partner stays as
    /// it is. False when the page was full before the line was over.
    private static func write(_ line: UnsafeBufferPointer<UInt8>, to page: inout Page) -> Bool {
        var (ticks, stars) = pairedMarks(line)
        var isCode = false
        var isBold = false
        defer {
            if isCode { page.close("</code>") }
            if isBold { page.close("</strong>") }
        }
        var index = 0
        while index < line.count {
            let byte = line[index]
            if byte == tick, ticks > 0 {
                if isCode { page.close("</code>") } else if !page.open("<code>") { return false }
                isCode.toggle()
                ticks -= 1
                index += 1
                continue
            }
            if !isCode, stars > 0, isBoldMark(line, index) {
                if isBold { page.close("</strong>") } else if !page.open("<strong>") { return false }
                isBold.toggle()
                stars -= 1
                index += 2
                continue
            }
            let isWritten: Bool
            var length = 1
            switch byte {
            case UInt8(ascii: "&"): isWritten = page.open("&amp;")
            case UInt8(ascii: "<"): isWritten = page.open("&lt;")
            case UInt8(ascii: ">"): isWritten = page.open("&gt;")
            case UInt8(ascii: "\""): isWritten = page.open("&quot;")
            default:
                length = byte < 0x80 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                // Cut within a character, by the window it was read through.
                guard index + length <= line.count else { return false }
                isWritten = page.say(line[index..<(index + length)])
            }
            guard isWritten else { return false }
            index += length
        }
        return true
    }

    private static func isBoldMark(_ line: UnsafeBufferPointer<UInt8>, _ index: Int) -> Bool {
        line[index] == star && index + 1 < line.count && line[index + 1] == star
    }

    /// How many marks of each kind have a partner.
    private static func pairedMarks(_ line: UnsafeBufferPointer<UInt8>) -> (ticks: Int, stars: Int) {
        var ticks = 0
        for byte in line where byte == tick { ticks += 1 }
        ticks -= ticks % 2
        var stars = 0
        var seen = 0
        var index = 0
        while index < line.count {
            if line[index] == tick, seen < ticks {
                seen += 1
            } else if seen % 2 == 0, isBoldMark(line, index) {
                stars += 1
                index += 1
            }
            index += 1
        }
        return (ticks, stars - stars % 2)
    }
}
