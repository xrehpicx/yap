import Foundation

/// Why a link was not taken. Never carries the link.
public enum YapShareURLRejection: Error, Equatable, Sendable {
    case notAURL
    /// Anything but `http` and `https`: `javascript:`, `data:`, `file:`.
    case unsafeScheme
    case missingHost
}

public struct YapNormalizedShareURL: Equatable, Sendable {
    /// The link as it was shared.
    public let url: URL
    public let platform: YapShareSourcePlatform
    public let mediaKind: YapSharedMediaKind
}

/// Checks that a shared link is a web link, and reads off its host and path what it leads to.
///
/// The link itself is kept exactly as it was shared: no parameter is taken out, no short link
/// is followed, and nothing is looked up online.
public enum YapShareURLNormalizer {
    static let maxLength = 8_192

    /// - Parameter fallbackPlatform: for a site Yap does not know. A link does not say which
    ///   app it was shared from; a caller that knows can say `.safari`.
    public static func normalize(
        _ url: URL, fallbackPlatform: YapShareSourcePlatform = .other
    ) -> Result<YapNormalizedShareURL, YapShareURLRejection> {
        normalize(url.absoluteString, fallbackPlatform: fallbackPlatform)
    }

    public static func normalize(
        _ string: String, fallbackPlatform: YapShareSourcePlatform = .other
    ) -> Result<YapNormalizedShareURL, YapShareURLRejection> {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":"), trimmed.utf8.count <= maxLength else { return .failure(.notAURL) }
        // Read before the rest is: "data:" and what follows is often no URL at all.
        guard ["http", "https"].contains(trimmed[..<colon].lowercased()) else { return .failure(.unsafeScheme) }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let url = URL(string: trimmed) else { return .failure(.notAURL) }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return .failure(.missingHost) }
        let path = url.path.lowercased().split(separator: "/").map(String.init)
        let seen = detect(host: host, path: path)
        return .success(YapNormalizedShareURL(
            url: url,
            platform: seen?.platform ?? fallbackPlatform,
            mediaKind: seen?.kind ?? kind(ofFile: path.last ?? "")
        ))
    }

    // MARK: - Sites

    private static func detect(
        host: String, path: [String]
    ) -> (platform: YapShareSourcePlatform, kind: YapSharedMediaKind)? {
        // The site or a subdomain of it, and not "notinstagram.com" or "instagram.com.example".
        func on(_ domains: String...) -> Bool {
            domains.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        if on("instagram.com", "instagr.am") {
            if path.contains("reel") || path.contains("reels") { return (.instagram, .reel) }
            if path.contains("p") { return (.instagram, .image) }
            return (.instagram, path.contains("tv") ? .video : .link)
        }
        if host == "music.youtube.com" { return (.youtube, .audio) }
        if on("youtu.be") { return (.youtube, path.isEmpty ? .link : .video) }
        if on("youtube.com", "youtube-nocookie.com") {
            if path.first == "shorts" { return (.youtube, .short) }
            return (.youtube, ["watch", "live", "embed", "v"].contains(path.first) ? .video : .link)
        }
        if on("tiktok.com") {
            // "/@name" alone is a person, not a post.
            let isProfile = path.count == 1 && path[0].hasPrefix("@")
            return (.tiktok, isProfile ? .link : path.contains("photo") ? .image : .short)
        }
        if on("x.com", "twitter.com") || host == "t.co" {
            guard path.contains("status") else { return (.x, .link) }
            return (.x, path.contains("video") ? .video : path.contains("photo") ? .image : .link)
        }
        if host == "v.redd.it" { return (.reddit, .video) }
        if host == "i.redd.it" { return (.reddit, .image) }
        if on("reddit.com", "redd.it") { return (.reddit, .link) }
        if on("spotify.com", "spotify.link") { return (.spotify, .audio) }
        if host == "podcasts.apple.com" { return (.applePodcasts, .audio) }
        if host == "maps.apple.com" || host == "maps.apple" { return (.appleMaps, .place) }
        if isGoogleMaps(host: host, path: path) { return (.googleMaps, .place) }
        if on("whatsapp.com") || host == "wa.me" { return (.whatsapp, .link) }
        return nil
    }

    /// `maps.google.<country>`, `google.<country>/maps` and the two short links.
    private static func isGoogleMaps(host: String, path: [String]) -> Bool {
        if host == "maps.app.goo.gl" || (host == "goo.gl" && path.first == "maps") { return true }
        var labels = host.split(separator: ".").map(String.init)
        if labels.first == "www" { labels.removeFirst() }
        let isMapsHost = labels.first == "maps"
        if isMapsHost { labels.removeFirst() }
        guard labels.first == "google", isMapsHost || path.first == "maps" else { return false }
        // "google.com", "google.de", "google.co.in", and not "google.example.com".
        let country = Array(labels.dropFirst())
        return (country.count == 1 && (country[0] == "com" || country[0].count == 2))
            || (country.count == 2 && ["co", "com"].contains(country[0]) && country[1].count == 2)
    }

    /// For any other site, from the file name at the end of the link.
    private static func kind(ofFile name: String) -> YapSharedMediaKind {
        switch (name as NSString).pathExtension {
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "avif": return .image
        case "mp4", "mov", "m4v", "webm": return .video
        case "mp3", "m4a", "wav", "aac", "ogg", "opus": return .audio
        case "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx", "pages", "key", "numbers": return .document
        default: return .link
        }
    }
}
