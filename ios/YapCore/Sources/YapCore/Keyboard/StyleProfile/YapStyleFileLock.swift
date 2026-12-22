import Foundation

/// Lets one process at a time at the texting style on disk, so that a reset in the app and a
/// save in the keyboard come one after the other. It is an `flock` on an empty file beside the
/// profile. The system lets go of it when a process ends, however it ends.
///
/// The file is never deleted: a process waiting on the old one and a process that opened a new
/// one would both have the lock.
///
/// Everything done with the files goes through here, so this is also where their folder is
/// checked: with a link in its place there is no lock, and nothing is read or written.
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
        guard let folder = folderDescriptor() else { return nil }
        defer { close(folder) }
        // Looked for in the folder that was checked, whatever has its name by now.
        let name = url.lastPathComponent
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var file = openat(folder, name, flags)
        if file < 0, errno == ENOENT {
            file = openat(folder, name, flags | O_CREAT, 0o600)
            if file >= 0 {
                // As the profile, so that it can be opened whenever the profile can.
                try? FileManager.default.setAttributes(
                    [.protectionKey: YapTextingStyleProfile.protection], ofItemAtPath: url.path
                )
            }
        }
        return file < 0 ? nil : file
    }

    /// The folder that the lock, the stamp and the profile are in, made if there is none.
    /// `nil` when a link is in its place, even one to a folder: `O_NOFOLLOW` on a file looks
    /// only at the last part of its path, so all three would end up where the link leads.
    /// Links further up are fine, as `/var` is one.
    private func folderDescriptor() -> Int32? {
        let url = url.deletingLastPathComponent()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var folder = open(url.path, flags)
        // Only where the name is free: a link to a folder that is gone is not ENOENT.
        if folder < 0, errno == ENOENT {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            folder = open(url.path, flags)
        }
        return folder < 0 ? nil : folder
    }
}
