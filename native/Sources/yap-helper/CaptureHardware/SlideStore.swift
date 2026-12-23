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

    private static func isOnDisk(id: String, root: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let prefix = id + "."
        return names.contains { name in
            let visible = String(name.drop { $0 == "." })
            return visible.hasPrefix(prefix)
        }
    }

    /// Seals one slide, which is kept under a new name from then on. Throws while anything of the
    /// readable one is left. Returns whether there was anything to do.
    private static func sealSlide(
        _ record: AmbientLocalAttachmentRecord, root: URL, backend: AmbientVaultKeyBackend
    ) throws -> Bool {
        if let media = fileURL(id: record.id, fileExtension: record.fileExtension, root: root),
           PhoneSyncFileStamp.of(media) != nil
        {
            guard let attachment = attachment(record, root: root), let item = MediaViewerItem(attachment) else {
                throw AmbientLocalAttachmentError.slideNotSealed
            }
            guard !MediaMomentFiles(item).isLocked else { return false }
            var environment = MediaMomentEnvironment()
            environment.backend = backend
            do { try MediaMomentStore.lock(item, environment: environment) } catch {
                // Forgotten meanwhile: there is nothing to seal any more.
                guard isOnDisk(id: record.id, root: root) else { return true }
                throw error
            }
        }
        // The lock does not say when the old one would not go. One that has lost its picture is only words.
        if isOnDisk(id: record.id, root: root) { remove(id: record.id, root: root) }
        guard !isOnDisk(id: record.id, root: root) else { throw AmbientLocalAttachmentError.slideNotSealed }
        return true
    }

    /// Seals the slides of a recording that is being sealed, known by any of `sessions`. Throws when
    /// one could not be, and then the recording must not be sealed either: that one is as it was, and
    /// those before it are sealed, each under a key of its own.
    static func sealSlides(
        of sessions: Set<String>, root: URL = rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws {
        sealing.lock()
        defer { sealing.unlock() }
        var sealed = 0
        defer { if sealed > 0 { NotificationCenter.default.post(name: .yapSlidesChanged, object: nil) } }
        for record in slides(in: root) {
            guard let session = record.meetingId ?? record.sessionId,
                  sessions.contains(where: { PhoneSyncText.sameID($0, session) })
            else { continue }
            do {
                if try sealSlide(record, root: root, backend: backend) { sealed += 1 }
            } catch {
                Log.info("slides: could not seal one (code=\(AmbientVault.failureCode(error)))")
                throw AmbientLocalAttachmentError.slideNotSealed
            }
        }
    }

    struct SlideSweep: Equatable, Sendable {
        var sealed = 0
        /// Could not be sealed, and were deleted.
        var removed = 0
        /// Could be neither sealed nor deleted.
        var readable = 0
    }

    /// Leaves no slide readable whose recording is sealed. There is one only when sealing the
    /// recording was cut short. One that cannot be sealed now is deleted, as everything readable in a
    /// sealed folder is (`AmbientVault.removeUnsealedArtifacts`).
    @discardableResult
    static func sweepSealedSlides(
        root: URL = rootDirectory, meetingsRoot: URL = MeetingStore.rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) -> SlideSweep {
        sealing.lock()
        defer { sealing.unlock() }
        var swept = SlideSweep()
        for record in slides(in: root) {
            guard let session = record.meetingId ?? record.sessionId,
                  AmbientVault.isSessionEncrypted(in: meetingsRoot.appendingPathComponent(session, isDirectory: true))
            else { continue }
            do {
                if try sealSlide(record, root: root, backend: backend) { swept.sealed += 1 }
            } catch {
                Log.info("slides: could not seal one (code=\(AmbientVault.failureCode(error)))")
                remove(id: record.id, root: root)
                if isOnDisk(id: record.id, root: root) { swept.readable += 1 } else { swept.removed += 1 }
            }
        }
        if swept != SlideSweep() {
            Log.info("slides: of sealed recordings, sealed \(swept.sealed), removed \(swept.removed), left \(swept.readable)")
            NotificationCenter.default.post(name: .yapSlidesChanged, object: nil)
        }
        return swept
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
