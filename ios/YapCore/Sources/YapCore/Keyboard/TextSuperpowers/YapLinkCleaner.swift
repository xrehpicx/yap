import Foundation

/// Takes the tracking parameters out of web addresses.
///
/// The address is cut as text and never rebuilt from its parts, so everything that stays,
/// its escapes, its order and its fragment included, stays exactly as it was.
public enum YapLinkCleaner {
    /// Parameters that only say where a click came from. `utm_` ones go by their prefix.
    public static let trackingParameters: Set<String> = [
        "fbclid", "gclid", "igsh", "si", "mc_cid", "mc_eid", "ref_src"
    ]
    static let trackingPrefix = "utm_"

    /// `url` without its tracking parameters. Anything but an `http` or `https` address
    /// comes back unchanged.
    public static func clean(url: String) -> String {
        let scheme = url.prefix(8).lowercased()
        guard scheme.hasPrefix("http://") || scheme.hasPrefix("https://") else { return url }
        // The fragment starts at the first `#`, and a `?` inside it is part of it.
        let fragmentStart = url.firstIndex(of: "#") ?? url.endIndex
        guard let queryStart = url[..<fragmentStart].firstIndex(of: "?") else { return url }
        let query = url[url.index(after: queryStart)..<fragmentStart]
        let parameters = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = parameters.filter { !isTracking($0) }
        guard kept.count < parameters.count else { return url }
        let cleaned = kept.joined(separator: "&")
        return url[..<queryStart] + (cleaned.isEmpty ? "" : "?" + cleaned) + url[fragmentStart...]
    }

    /// Cleans every web address in `text` and leaves the rest of it alone.
    public static func clean(text: String) -> String {
        guard text.range(of: "http", options: .caseInsensitive) != nil else { return text }
        var result = ""
        var rest = text[...]
        while let found = rest.range(of: "https?://", options: [.regularExpression, .caseInsensitive]) {
            result += rest[..<found.lowerBound]
            let end = rest[found.lowerBound...].firstIndex { $0.isWhitespace || "<>\"“”`".contains($0) } ?? rest.endIndex
            var address = rest[found.lowerBound..<end]
            // What ends the sentence, or closes the bracket the address is in, is not part of it.
            while let last = address.last {
                let closesNothing = (last == ")" && !balanced(address, "(", ")")) || (last == "]" && !balanced(address, "[", "]"))
                guard ".,!?;:'’*".contains(last) || closesNothing else { break }
                address.removeLast()
            }
            result += clean(url: String(address))
            rest = rest[address.endIndex...]
        }
        return result + rest
    }

    private static func isTracking(_ parameter: Substring) -> Bool {
        let raw = parameter.prefix { $0 != "=" }
        let name = (raw.removingPercentEncoding ?? String(raw)).lowercased()
        return name.hasPrefix(trackingPrefix) || trackingParameters.contains(name)
    }

    private static func balanced(_ text: Substring, _ open: Character, _ close: Character) -> Bool {
        text.reduce(0) { $0 + ($1 == open ? 1 : 0) - ($1 == close ? 1 : 0) } >= 0
    }
}
