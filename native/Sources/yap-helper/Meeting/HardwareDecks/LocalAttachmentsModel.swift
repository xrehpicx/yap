import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Local attachments, as the app sees them

/// What was attached on this Mac and may be shown right now. Its own observable, so a file being
/// dropped redraws the views that show attachments and nothing else.
final class LocalAttachmentsModel: ObservableObject {
    /// Something to tell the user about an attach that just happened, for a moment.
    struct Notice: Equatable, Identifiable {
        let id = UUID()
        var text: String
        var isError = false
    }

    /// What may be shown, oldest first. Never an Ambient attachment the vault withholds.
    @Published private(set) var visible: [AmbientLocalAttachment] = []
    /// How many of Ambient's the vault withholds: a count, never a name.
    @Published private(set) var withheld = 0
    /// Bumped whenever `visible` changes, for views that key their work on it.
    @Published private(set) var revision = 0
    @Published var notice: Notice?
    /// True while a file is being copied in.
    @Published private(set) var isAttaching = false

    /// Where attachments are kept. A test names its own.
    var root: URL = AmbientLocalAttachmentStore.rootDirectory
    var meetingsRoot: URL = MeetingStore.rootDirectory
    /// Thumbnails supplied by a preview, by attachment id, so a render never reads a file.
    var previewImages: [String: NSImage] = [:]
    /// Set by a preview: nothing is read from disk while it is.
    private(set) var isPreview = false
    /// Locked until the app says how the Ambient Vault stands, so nothing is shown before it has.
    private(set) var privacy = AmbientLocalAttachmentPrivacy(ambientVaultLocked: true, unlockedSessionId: nil)
    private var generation = 0
    private var noticeWork: DispatchWorkItem?
    private var slides: AnyCancellable?

    init() {
        // A slide is kept without anyone attaching it.
        slides = NotificationCenter.default.publisher(for: .yapSlidesChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
    }

    /// Ambient's attachments, oldest first.
    var ambient: [AmbientLocalAttachment] { visible.filter { !$0.isMeetings } }

    /// What was attached to one meeting, oldest first.
    func meeting(_ id: String?) -> [AmbientLocalAttachment] {
        guard let id, !id.isEmpty else { return [] }
        return visible.filter { $0.meetingId.map { PhoneSyncText.sameID($0, id) } ?? false }
    }

    /// Fixed attachments for an off-screen render.
    func applyPreview(_ attachments: [AmbientLocalAttachment], images: [String: NSImage] = [:], withheld: Int = 0) {
        isPreview = true
        privacy = .open
        previewImages = images
        set(visible: attachments.sorted { $0.capturedAt < $1.capturedAt }, withheld: withheld)
    }

    private func set(visible next: [AmbientLocalAttachment], withheld count: Int) {
        if withheld != count { withheld = count }
        guard visible != next else { return }
        let still = Set(next.map(\.id))
        let gone = visible.filter { !still.contains($0.id) }
        AmbientAttachmentThumbnailCache.evict(gone)
        // One open in Quick Look closes with it.
        AttachmentQuickLook.shared.close(ifShowing: gone.map(\.fileURL))
        visible = next
        revision &+= 1
    }

    /// Reads the folder again, off the main thread, under `privacy`. What the vault now
    /// withholds leaves this instant, before anything is read.
    func reload(privacy next: AmbientLocalAttachmentPrivacy? = nil) {
        if let next { privacy = next }
        guard !isPreview else { return }
        generation &+= 1
        let generation = generation, privacy = privacy, root = root, meetingsRoot = meetingsRoot
        // Whatever the rule now withholds leaves this instant, before anything is read.
        let kept = visible.filter { privacy.allows($0) }
        if kept.count != visible.count { set(visible: kept, withheld: withheld + visible.count - kept.count) }
        guard !TestDataGuard.refusesToTouch(root) else { return }
        Task.detached(priority: .utility) { [weak self] in
            let loaded = AmbientLocalAttachmentStore.load(root: root, meetingsRoot: meetingsRoot, privacy: privacy)
            await MainActor.run { [weak self] in
                // A reload asked for since (a lock, a Forget) is the one that counts.
                guard let self, self.generation == generation else { return }
                self.set(visible: loaded.visible, withheld: loaded.withheld)
            }
        }
    }

    /// The unlocked moment was locked again: what was kept with it leaves this instant.
    func lock(sessionId: String) {
        if privacy.unlockedSessionId == sessionId {
            privacy.unlockedSessionId = nil
            // What was attached while it was heard is locked with it again.
            if let span = privacy.unlockedSpan { privacy.sealedSpans.append(span) }
            privacy.unlockedSpan = nil
        }
        let kept = visible.filter { privacy.allows($0) && ($0.isMeetings || $0.sessionId != sessionId) }
        if kept.count != visible.count { set(visible: kept, withheld: withheld + visible.count - kept.count) }
        reload()
    }

    /// Tells the user something for a few seconds.
    func say(_ text: String, isError: Bool = false) {
        noticeWork?.cancel()
        let notice = Notice(text: text, isError: isError)
        self.notice = notice
        let work = DispatchWorkItem { [weak self] in
            if self?.notice?.id == notice.id { self?.notice = nil }
        }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 4.5 : 2.6), execute: work)
    }

    /// Copies `urls` in as attachments. Each is read off the main thread; the list is read again
    /// when they are in. Tells the user how many were attached, and why any was not. A temporary
    /// capture (`QuickCaptureScratch`) is removed once read; a file of the user's never is.
    func attach(
        urls: [URL],
        as source: AmbientLocalAttachment.Source = .droppedFile,
        target: AmbientLocalAttachment.Target,
        capturedAt: Date = Date(),
        displayName: String? = nil,
        completion: (([AmbientLocalAttachment]) -> Void)? = nil
    ) {
        guard !urls.isEmpty else {
            completion?([])
            return
        }
        guard !isPreview else {
            completion?([])
            return
        }
        isAttaching = true
        let root = root
        Task.detached(priority: .userInitiated) { [weak self] in
            var attached: [AmbientLocalAttachment] = []
            var failure: AmbientLocalAttachmentError?
            for (offset, url) in urls.enumerated() {
                // Dragged out of another app, it has only Yap's temporary name: it goes by its kind.
                let temporary = QuickCaptureScratch.holds(url)
                do {
                    // Dropped together, they still read in the order they were dropped.
                    attached.append(try AmbientLocalAttachmentStore.ingest(
                        fileAt: url, as: source, target: target,
                        capturedAt: capturedAt.addingTimeInterval(Double(offset) * 0.001),
                        displayName: displayName ?? (temporary ? "" : nil), root: root))
                } catch let error as AmbientLocalAttachmentError {
                    failure = failure ?? error
                } catch {
                    failure = failure ?? .writeFailed
                }
                if temporary { QuickCaptureScratch.remove(url) }
            }
            let done = attached, failed = failure
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isAttaching = false
                self.finish(attached: done, failure: failed, asked: urls.count)
                completion?(done)
            }
        }
    }

    /// Keeps `data` (a photo just taken) as an attachment.
    func attach(
        data: Data,
        fileExtension: String,
        as source: AmbientLocalAttachment.Source,
        target: AmbientLocalAttachment.Target,
        capturedAt: Date = Date(),
        displayName: String? = nil,
        completion: ((AmbientLocalAttachment?) -> Void)? = nil
    ) {
        guard !isPreview else {
            completion?(nil)
            return
        }
        isAttaching = true
        let root = root
        Task.detached(priority: .userInitiated) { [weak self] in
            var attached: AmbientLocalAttachment?
            var failure: AmbientLocalAttachmentError?
            do {
                attached = try AmbientLocalAttachmentStore.ingest(
                    data: data, fileExtension: fileExtension, as: source, target: target, capturedAt: capturedAt,
                    displayName: displayName, root: root)
            } catch let error as AmbientLocalAttachmentError {
                failure = error
            } catch {
                failure = .writeFailed
            }
            let done = attached, failed = failure
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isAttaching = false
                self.finish(attached: done.map { [$0] } ?? [], failure: failed, asked: 1)
                completion?(done)
            }
        }
    }

    private func finish(attached: [AmbientLocalAttachment], failure: AmbientLocalAttachmentError?, asked: Int) {
        if !attached.isEmpty {
            // Shown at once; the reload that follows settles what the vault allows.
            let allowed = attached.filter { privacy.allows($0) }
            let merged = (visible + allowed).sorted {
                $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id
            }
            set(visible: merged, withheld: withheld + attached.count - allowed.count)
            reload()
        }
        if let failure {
            let text = failure.errorDescription ?? "Yap couldn’t attach that."
            say(attached.isEmpty ? text : "Attached \(attached.count) of \(asked). \(text)", isError: true)
        } else if !attached.isEmpty {
            let what = attached.count == 1 ? "Attached \(attached[0].kindLabel.lowercased())" : "Attached \(attached.count) files"
            // Said plainly, so a file that vanishes behind the vault is not taken for lost.
            let locked = attached.contains { !privacy.allows($0) }
            say(locked ? "\(what). Locked in the Ambient Vault" : what)
        }
    }

    /// Deletes one attachment from this Mac, and from the page at once.
    func remove(_ attachment: AmbientLocalAttachment) {
        set(visible: visible.filter { $0.id != attachment.id }, withheld: withheld)
        guard !isPreview else { return }
        let root = root
        Task.detached(priority: .utility) { [weak self] in
            AmbientLocalAttachmentStore.remove(id: attachment.id, root: root)
            await MainActor.run { [weak self] in self?.reload() }
        }
    }
}

// MARK: - Where a new attachment goes

extension AppStore {
    /// Where something attached right now belongs: the meeting being recorded, at its clock, or
    /// else Ambient, with the open episode when there is one.
    var liveAttachmentTarget: AmbientLocalAttachment.Target {
        if isRecordingMeeting, let id = activeMeetingId {
            return .meeting(id: id, timestampSeconds: meetingElapsedSeconds)
        }
        return .ambient(sessionId: ambientSnapshot.activeEpisodeId)
    }

    /// What a new attachment goes into: `Ambient`, or the title of the meeting being recorded.
    var attachmentTargetLabel: String {
        guard isRecordingMeeting, activeMeetingId != nil else { return "Ambient" }
        let title = meetingActiveTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Meeting" : title
    }

    /// The Ambient Vault as it stands for attachments right now.
    var attachmentPrivacy: AmbientLocalAttachmentPrivacy { attachments.privacy }

    /// Attaches dropped files to whatever is live: the meeting being recorded, else Ambient.
    func attachToLive(urls: [URL], as source: AmbientLocalAttachment.Source = .droppedFile) {
        attachments.attach(urls: urls, as: source, target: liveAttachmentTarget)
    }

    /// Opens the system's file picker and attaches what is chosen to `target`.
    func chooseFilesToAttach(target: AmbientLocalAttachment.Target? = nil, capturedAt: Date = Date()) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.message = "Choose files to attach"
        panel.prompt = "Attach"
        let resolved = target ?? liveAttachmentTarget
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            self?.attachments.attach(urls: panel.urls, target: resolved, capturedAt: capturedAt)
        }
    }
}

// MARK: - Dropping files

/// Reads the files out of a drop: files from Finder as they are, and a picture, PDF, movie or
/// sound dragged out of another app (which offers no file) through a temporary copy.
enum AttachmentDrop {
    /// What a deck, a timeline or a meeting accepts: files of any kind, and the kinds of content
    /// another app can drag out without a file behind them.
    static let contentTypes: [UTType] = [.image, .pdf, .movie, .audio]
    static let types: [UTType] = [.fileURL] + contentTypes

    /// The type to read out of a drag that offers no file: the first one it has that Yap keeps.
    static func contentType(among identifiers: [String]) -> UTType? {
        identifiers.lazy.compactMap { UTType($0) }.first { type in
            contentTypes.contains { type.conforms(to: $0) }
        }
    }

    private static func offersFile(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }

    static func accepts(_ provider: NSItemProvider) -> Bool {
        offersFile(provider) || contentType(among: provider.registeredTypeIdentifiers) != nil
    }

    /// The files in `providers`, in the order they were dropped, handed to `completion` on the
    /// main thread. A temporary copy sits in `QuickCaptureScratch`; attaching it removes it.
    static func urls(from providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var found: [(Int, URL)] = []
        func keep(_ url: URL, at index: Int) {
            lock.lock()
            found.append((index, url))
            lock.unlock()
        }
        for (index, provider) in providers.enumerated() {
            if offersFile(provider) {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url, url.isFileURL { keep(url, at: index) }
                    group.leave()
                }
            } else if let type = contentType(among: provider.registeredTypeIdentifiers) {
                group.enter()
                _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                    // The file is the system's, and is gone when this returns.
                    if let url, let copy = scratchCopy(of: url, type: type) { keep(copy, at: index) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            completion(found.sorted { $0.0 < $1.0 }.map(\.1))
        }
    }

    /// A copy of dragged content under a name of Yap's own, or nil when it is not a plain file.
    /// One past the size limit is not copied at all: a file one byte over stands in for it, so
    /// the store says why it was turned away.
    static func scratchCopy(of url: URL, type: UTType, limit: Int = AmbientLocalAttachmentStore.maxBytes) -> URL? {
        guard let stamp = PhoneSyncFileStamp.of(url), stamp.size > 0 else { return nil }
        let ext = AmbientLocalAttachmentStore.sanitizedExtension(
            type.preferredFilenameExtension ?? url.pathExtension)
        guard let copy = QuickCaptureScratch.url(extension: ext) else { return nil }
        if stamp.size > Int64(limit) {
            guard FileManager.default.createFile(atPath: copy.path, contents: nil),
                  truncate(copy.path, off_t(limit) + 1) == 0
            else { return nil }
            return copy
        }
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        } catch {
            return nil
        }
    }

    /// Handles a drop: reads its files and hands them on. Returns whether it held any.
    static func handle(_ providers: [NSItemProvider], attach: @escaping ([URL]) -> Void) -> Bool {
        let usable = providers.filter(accepts)
        guard !usable.isEmpty else { return false }
        urls(from: usable) { urls in
            if !urls.isEmpty { attach(urls) }
        }
        return true
    }
}
