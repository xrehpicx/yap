import Foundation

/// What is at a path in Yap's container, a link not followed. The stores ask before they read,
/// write or delete anything: a folder that was swapped for a link would lead them to somebody
/// else's files.
enum YapPrivatePath {
    enum Kind: Equatable, Sendable {
        case missing, file, folder, link
        /// Something else, or there is no telling.
        case other
    }

    static func kind(of url: URL) -> Kind {
        // Without a "/" or "/." at the end, which would lead through a link.
        var info = stat()
        guard lstat(url.standardizedFileURL.path, &info) == 0 else { return errno == ENOENT ? .missing : .other }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .folder
        case S_IFLNK: return .link
        default: return .other
        }
    }
}
