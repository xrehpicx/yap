import Foundation

/// The Yap Meetings folder: a readable copy of every meeting `MeetingSurfaceLibrary` shows, for
/// Finder and for other apps. Not called a vault, since nothing in it is encrypted.
///
/// Every folder Yap makes carries a mark that says which meeting it is of, so it is found again
/// under any name. Only what is marked is ever changed or removed, files somebody added to it are
/// left alone, and no link is followed anywhere. Not thread safe: one queue uses it.
final class MeetingsFolder {
    private struct Mark: Codable, Equatable {
        var id: String
        /// What the copy was made from. Empty while it is being made.
        var stamp: String
    }

    static let standard = Paths.home.appendingPathComponent("Yap Meetings", isDirectory: true)

    private static let markName = "com.yap-dictate.meeting"
    /// On the folder that holds the copies, when it was Yap that made it.
    private static let homeMarkName = "com.yap-dictate.meetings-folder"
    private static let temporaryPrefix = ".yap-"

    private let library: MeetingSurfaceLibrary
    private let url: URL
    private var hasSaidStuck = false

    init(library: MeetingSurfaceLibrary, url: URL = MeetingsFolder.standard) {
        self.library = library
        self.url = url
    }

    // MARK: Keeping it right

    /// Takes away every copy that is not of a meeting that may be shown, and brings the rest up to
    /// date. While `isAllowed` says no, nothing is written: a copy that is out of date then goes
    /// too. False when something that had to go is still there.
    @discardableResult
    func sync(isAllowed: () -> Bool) -> Bool {
        guard let home = openHome(create: isAllowed()) else { return true }
        defer { close(home) }
        var allGone = true
        var present: Set<String> = []
        forEachCopy(in: home) { name, folder, mark in
            guard !present.contains(mark.id), let meeting = library.meeting(mark.id) else {
                allGone = remove(name, folder, from: home) && allGone
                return
            }
            guard mark.stamp != meeting.stamp else {
                present.insert(mark.id)
                return
            }
            if isAllowed(), fill(folder, with: meeting, isAllowed), settle(name, as: meeting.card, in: home) {
                present.insert(mark.id)
            } else {
                allGone = remove(name, folder, from: home) && allGone
            }
        }
        for id in library.ids() where !present.contains(id) {
            guard isAllowed() else { break }
            guard let meeting = library.meeting(id) else { continue }
            allGone = make(meeting, in: home, isAllowed) && allGone
        }
        return allGone
    }

    /// Takes every copy away, and the folder itself if Yap made it and nothing else is in it. False
    /// when a copy is still there.
    @discardableResult
    func removeAll() -> Bool {
        guard let home = openHome(create: false) else { return true }
        defer { close(home) }
        var allGone = true
        forEachCopy(in: home) { name, folder, _ in allGone = remove(name, folder, from: home) && allGone }
        let isOurs = fgetxattr(home, Self.homeMarkName, nil, 0, 0, 0) >= 0
        if allGone, isOurs, let (above, name) = NoFollowFile.split(url.path), let parent = NoFollowFile.openFolder(above) {
            unlinkat(home, ".DS_Store", 0)
            // Only ever an empty one.
            unlinkat(parent, name, AT_REMOVEDIR)
            close(parent)
        }
        return allGone
    }

    private func openHome(create: Bool) -> Int32? {
        guard let path = NoFollowFile.canonicalPath(url) else { return nil }
        if let home = NoFollowFile.openFolder(path) { return home }
        if create, errno == ENOENT, let home = NoFollowFile.openFolder(path, create: true) {
            _ = fsetxattr(home, Self.homeMarkName, "1", 1, 0, 0)
            return home
        }
        if errno != ENOENT { Log.info("meetings folder: not usable (\(errno))") }
        return nil
    }

    /// One at a time: there can be more of them than files a process may have open.
    private func forEachCopy(in home: Int32, _ body: (_ name: String, _ folder: Int32, _ mark: Mark) -> Void) {
        for name in NoFollowFile.names(in: home) ?? [] {
            let folder = openat(home, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { continue }
            if let mark = mark(of: folder) { body(name, folder, mark) }
            close(folder)
        }
    }

    // MARK: The mark

    private func mark(of folder: Int32) -> Mark? {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = fgetxattr(folder, Self.markName, &bytes, bytes.count, 0, 0)
        guard count > 0 else { return nil }
        return try? JSONDecoder().decode(Mark.self, from: Data(bytes[..<count]))
    }

    private func set(_ mark: Mark, on folder: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(mark) else { return false }
        return data.withUnsafeBytes { fsetxattr(folder, Self.markName, $0.baseAddress, $0.count, 0, 0) == 0 }
    }

    // MARK: Making a copy

    /// Under a hidden name until it is complete. False when it was not made and could not be
    /// taken away again.
    private func make(_ meeting: MeetingSurfaceLibrary.Meeting, in home: Int32, _ isAllowed: () -> Bool) -> Bool {
        let name = Self.temporaryPrefix + meeting.card.id
        guard mkdirat(home, name, 0o700) == 0 || errno == EEXIST else { return true }
        let folder = openat(home, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return true }
        defer { close(folder) }
        if fill(folder, with: meeting, isAllowed), settle(name, as: meeting.card, in: home) { return true }
        return remove(name, folder, from: home)
    }

    /// Puts the meeting as it is now into `folder`. False when it may not be shown any more, or
    /// could not be written; the caller then takes the folder away.
    private func fill(_ folder: Int32, with meeting: MeetingSurfaceLibrary.Meeting, _ isAllowed: () -> Bool) -> Bool {
        let id = meeting.card.id
        guard set(Mark(id: id, stamp: ""), on: folder),
              let doc = meeting.session.transcript(), let manifest = meeting.session.manifest(),
              NoFollowFile.replace(MeetingPackage.transcriptName, in: folder, with: Data(Self.markdown(of: doc, manifest).utf8))
        else { return false }

        // The sound goes along whole or not at all, so only when it is certain that there is
        // nothing in it that was never for the recording.
        var kept: String?
        if RecordingExclusions.ofSound(in: doc, manifest: manifest)?.isEmpty == true, let audio = meeting.session.openAudio() {
            defer { close(audio.file) }
            guard place(audio.file, as: audio.name, in: folder, isAllowed) else { return false }
            kept = audio.name
        }
        for name in MeetingPackage.audioNames where name != kept {
            guard NoFollowFile.remove(name, in: folder) else { return false }
        }
        // Sealed, forgotten, changed or locked while it was copied: then this copy is of something
        // else than what may be shown now.
        guard isAllowed(), library.meeting(id)?.stamp == meeting.stamp else { return false }
        return set(Mark(id: id, stamp: meeting.stamp), on: folder)
    }

    /// A clone, which takes no room, where the file system can make one, and else a copy.
    private func place(_ audio: Int32, as name: String, in folder: Int32, _ isAllowed: () -> Bool) -> Bool {
        let temporary = ".\(name).tmp"
        unlinkat(folder, temporary, 0)
        if fclonefileat(audio, folder, temporary, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) != 0,
           !Self.copy(audio, to: temporary, in: folder, isAllowed) {
            unlinkat(folder, temporary, 0)
            return false
        }
        guard fchmodat(folder, temporary, 0o600, AT_SYMLINK_NOFOLLOW) == 0, renameat(folder, temporary, folder, name) == 0 else {
            unlinkat(folder, temporary, 0)
            return false
        }
        return true
    }

    /// Makes `name`, and stops half way once it is not allowed any more.
    static func copy(_ audio: Int32, to name: String, in folder: Int32, _ isAllowed: () -> Bool) -> Bool {
        let file = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return false }
        defer { close(file) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var offset: off_t = 0
        while isAllowed() {
            let count = pread(audio, &buffer, buffer.count, offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return count == 0 }
            var written = 0
            while written < count {
                let more = buffer.withUnsafeBytes { write(file, $0.baseAddress! + written, count - written) }
                if more < 0, errno == EINTR { continue }
                guard more > 0 else { return false }
                written += more
            }
            offset += off_t(count)
        }
        return false
    }

    // MARK: Its name

    /// Gives the copy the meeting's name, or that with a number when another has it.
    private func settle(_ current: String, as card: MeetingCard, in home: Int32) -> Bool {
        let base = Self.name(for: card)
        for number in 1...99 {
            let name = (number == 1 ? base : "\(base) \(number)") + ".\(MeetingPackage.fileExtension)"
            if name == current || renameatx_np(home, current, home, name, UInt32(RENAME_EXCL)) == 0 { return true }
            guard errno == EEXIST else { return false }
        }
        return false
    }

    static func name(for card: MeetingCard, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        // By scalar and not by character: a slash with an accent on it is still a slash to the
        // file system.
        var title = String.UnicodeScalarView()
        for scalar in card.title.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: continue
            default: title.append("/:\\".unicodeScalars.contains(scalar) ? "-" : scalar)
            }
        }
        var short = String(title)
        // 255 bytes is the most a name can have, and the date, a number and the type go with it.
        while short.utf8.count > 180 { short.removeLast() }
        short = short.trimmingCharacters(in: .whitespaces)
        let date = formatter.string(from: card.created)
        return short.isEmpty ? date : "\(date) \(short)"
    }

    // MARK: Taking a copy away

    /// Only what Yap put there. A folder with something else in it stays, and is not Yap's any more.
    private func remove(_ name: String, _ folder: Int32, from home: Int32) -> Bool {
        let files = [MeetingPackage.transcriptName] + MeetingPackage.audioNames
        guard files.filter({ !NoFollowFile.remove($0, in: folder) && !Self.isFolder($0, in: folder) }).isEmpty else {
            if !hasSaidStuck { Log.info("meetings folder: a copy could not be removed, will be tried again") }
            hasSaidStuck = true
            return false
        }
        hasSaidStuck = false
        unlinkat(folder, ".DS_Store", 0)
        if unlinkat(home, name, AT_REMOVEDIR) != 0 { fremovexattr(folder, Self.markName, 0) }
        return true
    }

    /// Yap makes none in there, so it is somebody else's.
    private static func isFolder(_ name: String, in folder: Int32) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    // MARK: The transcript

    /// The transcript without any turn that reaches into something that was never for the
    /// recording, by the rule for lines dragged out of Yap (`TranscriptClip`), only that a turn goes
    /// whole here.
    static func markdown(of doc: MeetingTranscriptDocument, _ manifest: [MeetingManifestEvent]) -> String {
        let excluded = RecordingExclusions.known(in: doc, manifest: manifest)
        var shown = doc
        shown.segments = doc.segments.filter { !$0.isProvisional && !reaches($0, into: excluded) }
        shown.soundEvents = doc.soundEvents.filter { !RecordingExclusions.touch(excluded, $0.start, $0.end) }
        let missing = doc.segments.count - shown.segments.count
        guard missing > 0 else { return shown.renderMarkdown() }
        return shown.renderMarkdown() + "\n*Left out, being next to a dictation: \(missing)*\n"
    }

    private static func reaches(_ turn: MeetingSegment, into excluded: [ClosedRange<Double>]) -> Bool {
        guard !excluded.isEmpty else { return false }
        let isHeard = !turn.words.isEmpty && turn.words.allSatisfy { $0.isTimed == true }
        let slack = isHeard ? 0 : MeetingASRRunner.longestPieceSeconds
        return !(turn.end > turn.start) || RecordingExclusions.touch(excluded, turn.start - slack, turn.end + slack)
            || turn.words.contains { RecordingExclusions.touch(excluded, $0.start, $0.end) }
    }
}
