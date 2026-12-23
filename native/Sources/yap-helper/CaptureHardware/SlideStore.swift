import Foundation

/// Slides on disk. A slide is an attachment of its meeting with what was read on it in its sidecar,
/// and nowhere else: removing one, by hand or by Forget, removes its words with it.
///
/// Nothing readable is written while the Ambient Vault is on or into a sealed recording. A slide
/// whose recording is sealed later is sealed with it, under a key of its own that only this Mac's
/// Secure Enclave opens, and its words are gone. When it cannot be, the recording is not sealed.
extension AmbientLocalAttachmentStore {
    /// The most that is kept of what was read on a slide, in bytes: a sidecar has a limit.
    static let maxSlideText = 16 * 1024

    static func clippedSlideText(_ text: String) -> String? {
        // Six bytes each in a sidecar, and nothing one could search for.
        let plain = text.unicodeScalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(plain)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count > maxSlideText else { return trimmed }
        var kept = ""
        var bytes = 0
        for character in trimmed {
            bytes += character.utf8.count
            if bytes > maxSlideText { break }
            kept.append(character)
        }
        return kept
    }

    /// Keeps one slide of the meeting recorded in `session`. `allowed` is asked before anything is
    /// written and again when it is there: a lock that comes on meanwhile takes it back.
    static func keepSlide(
        _ data: Data, fileExtension: String, text: String, meeting: MeetingCaptureSignal.Live, seconds: Double,
        capturedAt: Date = Date(), root: URL = rootDirectory, allowed: () -> Bool
    ) throws -> AmbientLocalAttachment {
        func mayKeep() -> Bool { allowed() && !AmbientVault.isSessionEncrypted(in: meeting.directory) }
        guard mayKeep() else { throw AmbientLocalAttachmentError.withheld }
        let kept = try ingest(
            data: data, fileExtension: fileExtension, as: .slide,
            target: .meeting(id: meeting.id, timestampSeconds: seconds), capturedAt: capturedAt,
            slideText: clippedSlideText(text), root: root)
        guard mayKeep() else {
            remove(id: kept.id, root: root)
            throw AmbientLocalAttachmentError.withheld
        }
        return kept
    }

    private static func slides(in root: URL) -> [AmbientLocalAttachmentRecord] {
        guard !TestDataGuard.refusesToTouch(root) else { return [] }
        return records(in: root).filter { $0.source == AmbientLocalAttachment.Source.slide.rawValue }
    }

    /// One at a time: two that seal the same slide would keep it twice.
    private static let sealing = NSLock()

    /// Throws when the folder cannot be listed: then nobody can say that it is gone.
    private static func isOnDisk(id: String, root: URL) throws -> Bool {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let prefix = id + "."
        return names.contains { name in
            let visible = String(name.drop { $0 == "." })
            return visible.hasPrefix(prefix)
        }
    }

    /// Removes the readable copy of a slide, and throws unless it is gone.
    private static func clear(id: String, root: URL) throws {
        if try isOnDisk(id: id, root: root) { remove(id: id, root: root) }
        guard try !isOnDisk(id: id, root: root) else { throw AmbientLocalAttachmentError.slideNotSealed }
    }

    private static func files(of record: AmbientLocalAttachmentRecord, root: URL) -> MediaMomentFiles? {
        fileURL(id: record.id, fileExtension: record.fileExtension, root: root)
            .map { MediaMomentFiles(id: record.id, media: $0) }
    }

    /// The slides kept sealed under a new name already, whose readable copy would not go then.
    private static func resealed(_ records: [AmbientLocalAttachmentRecord], root: URL) -> Set<String> {
        var old: Set<String> = []
        for record in records {
            guard let files = files(of: record, root: root), let vault = files.loadVault(),
                  PhoneSyncFileStamp.of(files.sealed) != nil, let replaced = vault.replaces, replaced != record.id
            else { continue }
            old.insert(replaced)
        }
        return old
    }

    /// Whether a slide marked as locked shows nothing: no words, and no picture but the drawn one.
    private static func showsNothing(_ record: AmbientLocalAttachmentRecord, _ files: MediaMomentFiles) -> Bool {
        guard record.slideText == nil, !files.hasOriginal, !files.hasRecipe, let vault = files.loadVault() else {
            return false
        }
        return PhoneSyncFileStamp.of(files.media) == nil || vault.placeholder.matches(files.media)
    }

    /// Seals one slide, which is kept under a new name from then on. Throws while anything of the
    /// readable one is left. Returns whether there was anything to do.
    private static func sealSlide(
        _ record: AmbientLocalAttachmentRecord, isResealed: Bool, root: URL, backend: AmbientVaultKeyBackend
    ) throws -> Bool {
        guard let files = files(of: record, root: root) else { throw AmbientLocalAttachmentError.slideNotSealed }
        if files.isLocked {
            guard showsNothing(record, files) else { throw AmbientLocalAttachmentError.slideNotSealed }
            return false
        }
        // Sealed by an earlier try: a second sealed copy would be one too many.
        if !isResealed {
            if PhoneSyncFileStamp.of(files.media) != nil {
                guard let attachment = attachment(record, root: root), let item = MediaViewerItem(attachment) else {
                    throw AmbientLocalAttachmentError.slideNotSealed
                }
                var environment = MediaMomentEnvironment()
                environment.backend = backend
                do { try MediaMomentStore.lock(item, environment: environment) } catch {
                    // Forgotten meanwhile: there is nothing to seal any more.
                    guard try isOnDisk(id: record.id, root: root) else { return true }
                    throw error
                }
            } else if files.hasOriginal {
                throw AmbientLocalAttachmentError.slideNotSealed
            }
        }
        // The lock does not say when the old one would not go. One that has lost its picture is only words.
        try clear(id: record.id, root: root)
        return true
    }

    /// The slides in `census`, by the recording each is of. One that names none cannot be placed.
    private static func slides(in census: inout Census) -> [(record: AmbientLocalAttachmentRecord, session: String)] {
        var found: [(record: AmbientLocalAttachmentRecord, session: String)] = []
        for record in census.records where record.source == AmbientLocalAttachment.Source.slide.rawValue {
            if let session = record.meetingId ?? record.sessionId {
                found.append((record, session))
            } else {
                census.unplaced.insert(record.id)
            }
        }
        return found
    }

    /// Seals the slides of a recording that is being sealed, known by any of `sessions`. Throws when
    /// one could not be, and then the recording must not be sealed either: that one is as it was, and
    /// those before it are sealed, each under a key of its own.
    ///
    /// It throws as well when the folder cannot be listed, and when there is a picture or a sidecar
    /// in it that nothing readable places: that may be a slide of this recording. Only for one that
    /// `cannotOwnSlides` is that no reason: a slide known to be its own still is.
    static func sealSlides(
        of sessions: Set<String>, cannotOwnSlides: Bool = false, root: URL = rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws {
        guard !TestDataGuard.refusesToTouch(root) else { return }
        sealing.lock()
        defer { sealing.unlock() }
        var sealed = 0
        defer { if sealed > 0 { NotificationCenter.default.post(name: .yapSlidesChanged, object: nil) } }
        do {
            var census = Census()
            do { census = try self.census(in: root) } catch {
                guard cannotOwnSlides else { throw error }
                Log.info("slides: could not list them (code=\(AmbientVault.failureCode(error)))")
            }
            let slides = slides(in: &census)
            let resealed = resealed(census.records, root: root)
            for name in census.unplaced where !cannotOwnSlides {
                guard resealed.contains(name) else { throw AmbientLocalAttachmentError.slideNotSealed }
                try clear(id: name, root: root)
                sealed += 1
            }
            for (record, session) in slides where sessions.contains(where: { PhoneSyncText.sameID($0, session) }) {
                let isResealed = resealed.contains(record.id)
                if try sealSlide(record, isResealed: isResealed, root: root, backend: backend) { sealed += 1 }
            }
        } catch {
            Log.info("slides: could not seal those of a recording (code=\(AmbientVault.failureCode(error)))")
            throw AmbientLocalAttachmentError.slideNotSealed
        }
    }

    struct SlideSweep: Equatable, Sendable {
        var sealed = 0
        /// Could not be sealed, and were deleted.
        var removed = 0
        /// Could be neither sealed nor deleted.
        var readable = 0
        /// Pictures and sidecars that nothing readable places. They may be anybody's, so they stay.
        var unplaced = 0
        /// The folder could not be listed.
        var isUnread = false
    }

    /// Leaves no slide readable whose recording is sealed. There is one only when sealing the
    /// recording was cut short. One that cannot be sealed now is deleted, as everything readable in a
    /// sealed folder is (`AmbientVault.removeUnsealedArtifacts`). What it cannot place or read is told
    /// as long as any recording is sealed.
    @discardableResult
    static func sweepSealedSlides(
        root: URL = rootDirectory, meetingsRoot: URL = MeetingStore.rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) -> SlideSweep {
        var swept = SlideSweep()
        guard !TestDataGuard.refusesToTouch(root) else { return swept }
        sealing.lock()
        defer { sealing.unlock() }
        do {
            var census = try census(in: root)
            let slides = slides(in: &census)
            let resealed = resealed(census.records, root: root)
            for name in census.unplaced {
                if resealed.contains(name), (try? clear(id: name, root: root)) != nil {
                    swept.sealed += 1
                } else {
                    swept.unplaced += 1
                }
            }
            for (record, session) in slides {
                let folder = meetingsRoot.appendingPathComponent(session, isDirectory: true)
                guard AmbientVault.isSessionEncrypted(in: folder) else { continue }
                let isResealed = resealed.contains(record.id)
                do {
                    if try sealSlide(record, isResealed: isResealed, root: root, backend: backend) { swept.sealed += 1 }
                } catch {
                    Log.info("slides: could not seal one (code=\(AmbientVault.failureCode(error)))")
                    // A locked one has a sealed copy, which is not thrown away.
                    let isLocked = files(of: record, root: root)?.isLocked ?? false
                    if !isLocked, (try? clear(id: record.id, root: root)) != nil {
                        swept.removed += 1
                    } else {
                        swept.readable += 1
                    }
                }
            }
        } catch {
            Log.info("slides: could not list them (code=\(AmbientVault.failureCode(error)))")
            swept.isUnread = true
        }
        if swept.unplaced > 0 || swept.isUnread, !hasSealedRecording(in: meetingsRoot) {
            swept.unplaced = 0
            swept.isUnread = false
        }
        if swept != SlideSweep() {
            Log.info("slides: of sealed recordings, sealed \(swept.sealed), removed \(swept.removed), "
                + "left \(swept.readable), could not place \(swept.unplaced)")
            NotificationCenter.default.post(name: .yapSlidesChanged, object: nil)
        }
        return swept
    }

    /// In doubt there is one.
    private static func hasSealedRecording(in meetingsRoot: URL) -> Bool {
        guard PhoneSyncFileStamp.isDirectory(meetingsRoot) else { return false }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: meetingsRoot.path) else { return true }
        return names.contains { name in
            AmbientVault.isSessionEncrypted(in: meetingsRoot.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// The recordings with a slide that has every one of `terms`, newest slide first. Read from the
    /// sidecars each time, so that there is no second copy of the words to forget.
    static func sessions(withSlidesSaying terms: [String], root: URL = rootDirectory) -> [String] {
        let wanted = terms.map(SlideDetector.words).filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return [] }
        var found: [(session: String, at: String)] = []
        for record in slides(in: root) {
            guard let session = record.meetingId ?? record.sessionId, let text = record.slideText else { continue }
            let words = " " + SlideDetector.words(text)
            if wanted.allSatisfy({ words.contains(" " + $0) }) { found.append((session, record.capturedAt)) }
        }
        var seen: Set<String> = []
        return found.sorted { $0.at > $1.at }.map(\.session).filter { seen.insert($0).inserted }
    }
}

extension Notification.Name {
    /// A slide was kept: whoever lists attachments reads them again.
    static let yapSlidesChanged = Notification.Name("yapSlidesChanged")
}
