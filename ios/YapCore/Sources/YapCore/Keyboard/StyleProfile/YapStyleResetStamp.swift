import Foundation

/// How many times the texting style has been reset, in a small file beside the profile. The
/// file stays when the profile goes, so a process that learned something before a reset can
/// tell, even when there was no profile on disk to miss. It holds one number and nothing of
/// the user's.
struct YapStyleResetStamp {
    let url: URL

    init(profileURL: URL) {
        url = profileURL.appendingPathExtension("reset")
    }

    /// 0 when there has never been a reset. `nil` when there is a stamp that cannot be read
    /// or is not a number: nobody can say then what was reset, so it is never taken for 0.
    func generation() -> UInt64? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        } catch {
            return nil
        }
        // Only what `advance` writes: no sign, space or leading zero.
        guard let text = String(data: data, encoding: .utf8), let value = UInt64(text),
              value > 0, String(value) == text
        else { return nil }
        return value
    }

    /// Moves on from `generation`, which was just read. Returns the new one, or `nil` when it
    /// could not be written, and then nothing has been reset.
    func advance(from generation: UInt64) -> UInt64? {
        let (next, overflow) = generation.addingReportingOverflow(1)
        guard !overflow else { return nil }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(String(next).utf8).write(
                to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            return nil
        }
        // Left out of backups like the profile it belongs to.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
        return next
    }
}
