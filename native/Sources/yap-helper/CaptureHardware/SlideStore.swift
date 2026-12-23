import Foundation

/// Slides on disk. A slide is an attachment of its meeting with what was read on it in its sidecar,
/// and nowhere else: removing one, by hand or by Forget, removes its words with it.
///
/// Nothing readable is written while the Ambient Vault is on or into a sealed recording. A slide
/// whose recording is sealed later is sealed too, under a key of its own that only this Mac's
/// Secure Enclave opens, and its words are gone.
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

    /// Seals every slide that is still readable though its recording is sealed. Returns how many
    /// could not be. They are tried again at the next launch.
    @discardableResult
    static func sealSlides(
        root: URL = rootDirectory, meetingsRoot: URL = MeetingStore.rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) -> Int {
        var failed = 0
        var sealed = 0
        var environment = MediaMomentEnvironment()
        environment.backend = backend
        for record in slides(in: root) {
            guard let session = record.meetingId ?? record.sessionId,
                  AmbientVault.isSessionEncrypted(in: meetingsRoot.appendingPathComponent(session, isDirectory: true)),
                  let attachment = attachment(record, root: root), let item = MediaViewerItem(attachment),
                  !MediaMomentFiles(item).isLocked
            else { continue }
            do {
                try MediaMomentStore.lock(item, environment: environment)
                sealed += 1
            } catch {
                failed += 1
                Log.info("slides: could not seal one (code=\(AmbientVault.failureCode(error)))")
            }
        }
        if sealed > 0 { NotificationCenter.default.post(name: .yapSlidesChanged, object: nil) }
        return failed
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
