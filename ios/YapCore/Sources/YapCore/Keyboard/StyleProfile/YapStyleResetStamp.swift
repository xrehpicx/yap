import Foundation

/// Which reset of the texting style was the last, in a small file beside the profile. The
/// file stays when the profile goes, so a process that learned something before a reset can
/// tell, even when there was no profile on disk to miss. It holds a random identifier, new
/// with every reset, and nothing of the user's. Two resets can never have the same one, so
/// what was saved under an earlier one never fits again.
///
/// Read and written with `YapStyleFileLock` held.
struct YapStyleResetStamp {
    enum Mark: Equatable {
        /// There has never been a reset.
        case never
        case reset(UUID)

        var id: UUID? {
            if case .reset(let id) = self { return id }
            return nil
        }
    }

    let url: URL

    init(profileURL: URL) {
        url = profileURL.appendingPathExtension("reset")
    }

    /// `nil` when there is something here that is not a stamp or cannot be read, a link of any
    /// kind among them: nobody can say then what was reset, so it is never taken for `.never`.
    func mark() -> Mark? {
        // Not followed, so ENOENT means that the name itself is free. A link to a file that
        // is gone is ELOOP. Not waited for either, should it be a pipe.
        let file = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return errno == ENOENT ? .never : nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 36,
              let data = try? handle.read(upToCount: 37), let text = String(data: data, encoding: .utf8),
              // Only as `renew` writes it.
              let id = UUID(uuidString: text), id.uuidString == text
        else { return nil }
        return .reset(id)
    }

    /// Stamps a reset, over whatever was here. Returns `nil` when that could not be done, and
    /// then nothing has been reset.
    func renew() -> UUID? {
        let id = UUID()
        // Written beside it and moved into place: that puts a file where a link was, and
        // leaves what the link led to alone. An atomic write may follow the link.
        var new = url.appendingPathExtension("new")
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            // Left by a process that ended in the middle of this.
            try? FileManager.default.removeItem(at: new)
            try Data(id.uuidString.utf8).write(
                to: new, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            return nil
        }
        // Left out of backups like the profile it belongs to.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? new.setResourceValues(values)
        guard rename(new.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: new)
            return nil
        }
        return id
    }
}
