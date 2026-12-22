import Foundation

/// Lets one process at a time at the texting style on disk, so that a reset in the app and a
/// save in the keyboard come one after the other. It is an `flock` on an empty file beside the
/// profile. The system lets go of it when a process ends, however it ends.
///
/// The file is never deleted: a process waiting on the old one and a process that opened a new
/// one would both have the lock.
struct YapStyleFileLock {
    let url: URL

    init(profileURL: URL) {
        url = profileURL.appendingPathExtension("lock")
    }

    /// Does `work` with the lock held. Returns `nil`, with nothing done, when it could not be
    /// had within `wait` seconds or there can be no lock here.
    func withLock<Value>(wait: TimeInterval, _ work: () -> Value) -> Value? {
        guard let file = descriptor() else { return nil }
        // Closing it is what lets go of the lock.
        defer { close(file) }
        let end = ProcessInfo.processInfo.systemUptime + wait
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ProcessInfo.processInfo.systemUptime < end else { return nil }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return work()
    }

    /// Read-only is enough to lock it. A link in its place is not followed.
    private func descriptor() -> Int32? {
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var file = open(url.path, flags)
        if file < 0, errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            file = open(url.path, flags | O_CREAT, 0o600)
            if file >= 0 {
                // As the profile, so that it can be opened whenever the profile can.
                try? FileManager.default.setAttributes(
                    [.protectionKey: YapTextingStyleProfile.protection], ofItemAtPath: url.path
                )
            }
        }
        return file < 0 ? nil : file
    }
}
