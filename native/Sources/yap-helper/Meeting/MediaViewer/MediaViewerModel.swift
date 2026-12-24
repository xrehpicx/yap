import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

// MARK: - The open photo or clip, and everything done to it

/// The state of the viewer. It shows one photo or clip at a time, and lets go of everything of the
/// one before (its picture, its full size, its words, its player, its files staged for sharing)
/// before the next is read.
@MainActor
final class MediaViewerModel: ObservableObject, MediaCanvasDelegate {
    enum Phase: Equatable {
        case loading
        case ready
        /// Its file is gone, or is not a picture.
        case failed
        /// Its own file is a placeholder. Nothing of it is in memory.
        case locked
    }

    struct Toast: Equatable, Identifiable {
        let id = UUID()
        var text: String
        var symbol: String
    }

    @Published private(set) var strip = MediaFilmstrip()
    @Published private(set) var phase: Phase = .loading
    /// The 1,600 px picture, and the full size once the user has zoomed in. As it was taken: this is
    /// what is read, and what is shown while it is held.
    @Published private(set) var image: NSImage?
    /// The same picture in its look. Nil when it has none, or is to be shown without.
    @Published private(set) var graded: NSImage?
    /// The picture is held, to see it as it was taken.
    @Published private(set) var isPeeking = false
    @Published private(set) var analysis: ImageAnalysis?
    @Published private(set) var textRegions: [CGRect] = []
    @Published private(set) var clip: MediaClipPlayback?
    @Published private(set) var draft: MediaRedactionDraft?
    @Published private(set) var mosaic: CGImage?
    @Published private(set) var isRedacted = false
    /// The photo is locked on disk and open in memory only.
    @Published private(set) var isUnlockedForNow = false
    @Published private(set) var isBusy = false
    @Published private(set) var transcript: MediaTranscriptContext?
    @Published private(set) var playingLine: String?
    @Published private(set) var selectedText = ""
    @Published private(set) var verdict: MediaInsertionVerdict = .copy
    @Published private(set) var toast: Toast?
    @Published var chromeVisible = true
    @Published var railOpen: Bool {
        didSet { UserDefaults.standard.set(railOpen, forKey: Self.railKey) }
    }
    static let railKey = "yap.mediaViewer.railOpen"

    let fullResolution = MediaFullResolution()
    let lockKey: MediaLockCopy.Key
    private(set) weak var store: AppStore?
    /// The Ambient moment unlocked right now. Held weakly: locking it takes its words from here too.
    weak var unlockedSession: UnlockedAmbientSession?
    /// Pictures supplied by a preview, by `MediaViewerItem.id`, so a render never reads a file.
    var previewImages: [String: NSImage] = [:]
    var environment = MediaMomentEnvironment()
    var onClose: (() -> Void)?

    private weak var canvas: MediaCanvasView?
    private var unlocked: UnlockedMediaMoment?
    private var insertion: MediaInsertionTarget?
    private var successor: String?
    private var generation = 0
    private var work: [Task<Void, Never>] = []
    private var toastWork: DispatchWorkItem?
    private var idleWork: DispatchWorkItem?
    private var audio: MeetingAudioPlayer?
    private var pointerOnChrome = false
    /// What was chosen for a look is written down in the order it was chosen in.
    private var lookWork: Task<Void, Never>?
    /// The look `graded` is drawn in.
    private var gradedIn: YapLookRecipe?

    init(store: AppStore?, lockKey: MediaLockCopy.Key = MediaLockCopy.currentKey()) {
        self.store = store
        self.lockKey = lockKey
        railOpen = UserDefaults.standard.object(forKey: Self.railKey) as? Bool ?? true
        fullResolution.onReady = { [weak self] image in
            guard let self, self.draft == nil else { return }
            self.start { isCurrent in _ = await self.put(image, while: isCurrent) }
        }
    }

    var item: MediaViewerItem? { strip.current }

    // MARK: What may be shown

    /// Every photo and clip that may be shown right now, by the rules the timeline follows: what
    /// belongs to a sealed moment that is not the unlocked one is not among them.
    static func visibleItems(in store: AppStore) -> [MediaViewerItem] {
        let moments = AmbientTimelineStore.moments(from: store.meetingSessions)
        let unlocked = store.ambientMediaUnlockedSessionId
        let ambient = AmbientTimelineStore.visiblePhotos(
            store.ambientSyncedMedia, moments: moments, unlockedSessionId: unlocked)
        let files = AmbientTimelineStore.visibleAttachments(
            store.attachments.visible, moments: moments, unlockedSessionId: unlocked)
        // A meeting's pictures are the meeting's, and are shown there whatever Ambient says.
        return (ambient + store.meetingSyncedMedia).map { MediaViewerItem($0) } + files.compactMap { MediaViewerItem($0) }
    }

    private var visibleItems: [MediaViewerItem] { store.map(Self.visibleItems(in:)) ?? strip.items }

    // MARK: Opening and moving

    func open(_ item: MediaViewerItem, among items: [MediaViewerItem]? = nil, insertion: MediaInsertionTarget? = nil) {
        strip = MediaFilmstrip(opening: item, among: items ?? visibleItems)
        self.insertion = insertion
        successor = nil
        verdict = insertion?.verdict() ?? .copy
        chromeVisible = true
        load()
        noteActivity()
    }

    func step(by delta: Int) {
        guard draft == nil, strip.step(by: delta) else { return }
        successor = nil
        load()
    }

    func select(_ id: String) {
        guard draft == nil, strip.select(id) else { return }
        successor = nil
        load()
    }

    /// The lists changed: something arrived, was locked away, forgotten or redacted.
    func itemsChanged() {
        guard store != nil, let open = item else { return }
        let outcome = strip.reconcile(with: visibleItems, successor: successor)
        switch outcome {
        case .unchanged: applyLook()
        case .reload:
            successor = nil
            load()
        case .gone:
            MediaImages.evict(open)
            onClose?()
        }
    }

    /// Lets go of the open one, and of all that was read of it. Nothing decoded outlives this.
    func releaseCurrent() {
        generation &+= 1
        work.forEach { $0.cancel() }
        work = []
        fullResolution.evict()
        clip?.close()
        clip = nil
        image = nil
        graded = nil
        isPeeking = false
        analysis = nil
        textRegions = []
        draft = nil
        mosaic = nil
        transcript = nil
        playingLine = nil
        selectedText = ""
        unlocked = nil
        isUnlockedForNow = false
        isRedacted = false
        isBusy = false
        audio?.reset()
        audio = nil
    }

    /// The Ambient moment that was unlocked is locked again: nothing of the open day stays decoded,
    /// at any size, and nothing staged stays on disk.
    func ambientLocked() {
        let items = strip.items
        close()
        items.forEach(MediaImages.evict)
    }

    /// The viewer closed. What it decoded and what it staged for sharing go now, not later.
    func close() {
        releaseCurrent()
        strip = MediaFilmstrip()
        insertion = nil
        successor = nil
        idleWork?.cancel()
        toastWork?.cancel()
        toast = nil
        MediaImages.evictLarge()
        MediaStaging.removeAll()
    }

    private func start(_ body: @escaping @MainActor (_ isCurrent: @MainActor () -> Bool) async -> Void) {
        let wanted = generation
        work.append(Task { [weak self] in
            await body { self?.generation == wanted && !Task.isCancelled }
        })
    }

    private func load() {
        releaseCurrent()
        phase = .loading
        guard let item else { return }
        if let preview = previewImages[item.id] {
            image = preview
            applyLook()
            phase = .ready
            loadTranscript(for: item)
            return
        }
        let files = MediaMomentFiles(item)
        start { [weak self] isCurrent in
            let status = await Task.detached(priority: .userInitiated) {
                (locked: files.isLocked, redacted: files.loadRecipe() != nil)
            }.value
            guard let self, isCurrent() else { return }
            self.isRedacted = status.redacted
            guard !status.locked else {
                let placeholder = await MediaImages.placeholder(item)
                guard isCurrent() else { return }
                self.image = placeholder
                self.phase = .locked
                return
            }
            if item.isClip {
                guard PhoneSyncFileStamp.of(item.fileURL) != nil else {
                    self.phase = .failed
                    return
                }
                self.show(MediaClipPlayback(url: item.fileURL), of: item)
                return
            }
            self.loadTranscript(for: item)
            let picture = await MediaImages.display(item)
            guard isCurrent() else { return }
            if let picture { guard await self.put(picture, while: isCurrent) else { return } }
            self.phase = picture == nil ? .failed : .ready
            if picture != nil { self.readPicture { MediaImages.read(item.fileURL) } }
        }
    }

    // MARK: Look

    /// How the open photo is shown. Nil for one without a look, and for an attachment of this Mac.
    var lookState: YapLookState? {
        guard case .photo(let photo) = item?.content, phase == .ready else { return nil }
        return photo.lookState(words: unlocked?.details.ocrText)
    }

    var lookOptions: [YapLookState] {
        guard case .photo(let photo) = item?.content else { return [] }
        return photo.lookOptions(words: unlocked?.details.ocrText)
    }

    private var drawnLook: YapLookRecipe? {
        guard case .photo(let photo) = item?.content else { return nil }
        return photo.drawnLook(words: unlocked?.details.ocrText)
    }

    /// What the canvas shows: the picture in its look, but while it is held or being redacted.
    var shownImage: NSImage? { draft != nil || isPeeking ? image : graded ?? image }

    private static func drawn(_ picture: CGImage, in look: YapLookRecipe) async -> NSImage {
        let source = Picture(image: picture)
        let drawn = await Task.detached(priority: .userInitiated) {
            Picture(image: YapLookRenderer.image(source.image, in: look))
        }.value
        return MediaImages.nsImage(drawn.image)
    }

    /// Puts a picture up with its look on it already, so it is never seen changing. False when
    /// another one was opened meanwhile.
    private func put(_ picture: NSImage, while isCurrent: @MainActor () -> Bool) async -> Bool {
        let look = drawnLook
        var next: NSImage?
        if let look, let source = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            next = await Self.drawn(source, in: look)
        }
        guard isCurrent(), draft == nil else { return false }
        image = picture
        graded = next
        gradedIn = look
        // The look was changed while this was being drawn.
        if drawnLook != look { applyLook() }
        return true
    }

    /// Draws the open picture again, when its look is another one now.
    private func applyLook() {
        guard let image, draft == nil, drawnLook != gradedIn else { return }
        guard drawnLook != nil else {
            graded = nil
            gradedIn = nil
            return
        }
        start { [weak self] isCurrent in _ = await self?.put(image, while: isCurrent) }
    }

    /// Shows the photo in its look, or as it was taken, and keeps that beside it.
    func setLook(_ state: YapLookState) {
        guard let item, case .photo(let photo) = item.content, let look = photo.look, state != lookState else { return }
        let choice = YapLookBypass.choice(for: state)
        // What was drawn small in the look it had is not needed again.
        AmbientPhotoImageCache.evict([photo])
        strip.setLook(look.choosing(choice), of: item.id)
        applyLook()
        let store = store
        let before = lookWork
        lookWork = Task { [weak self, weak store] in
            await before?.value
            let result = await Task.detached(priority: .userInitiated) {
                Result { try MediaMomentStore.setLook(item, choice: choice) }
            }.value
            if case .failure(let error) = result, let self {
                self.strip.setLook(look, of: item.id)
                self.applyLook()
                self.say(error.localizedDescription, symbol: "exclamationmark.triangle")
            }
            store?.reloadSyncedMedia()
        }
    }

    func canvas(isHeld: Bool) {
        isPeeking = isHeld && draft == nil && graded != nil
    }

    private func show(_ playback: MediaClipPlayback, of item: MediaViewerItem) {
        clip = playback
        phase = .ready
        // A clip's words reach as far as the clip does, so they wait until its length is known.
        start { [weak self, weak playback] isCurrent in
            for _ in 0..<50 where isCurrent() && playback?.duration == 0 && playback?.failed == false {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard isCurrent(), let playback else { return }
            self?.loadTranscript(for: item, duration: playback.duration)
        }
    }

    /// Reads the words in the picture for Live Text, and finds its lines and faces. The large
    /// decode it takes is let go of as soon as it is read.
    private func readPicture(_ bytes: @escaping @Sendable () -> Data?) {
        start { [weak self] isCurrent in
            guard let picture = await MediaImages.decoded(bytes, maxPixels: MediaImages.analysisPixels), isCurrent()
            else { return }
            let analysis = await MediaLiveText.analyze(picture)
            guard isCurrent() else { return }
            self?.analysis = analysis
            let regions = await Self.regions(in: picture)
            guard isCurrent() else { return }
            self?.textRegions = regions.text
        }
    }

    private struct Picture: @unchecked Sendable { let image: CGImage }

    private static func regions(in image: CGImage) async -> (text: [CGRect], faces: [CGRect]) {
        let picture = Picture(image: image)
        return await Task.detached(priority: .utility) { MediaVision.regions(in: picture.image) }.value
    }

    // MARK: What was said around it

    private func loadTranscript(for item: MediaViewerItem, duration: Double = 0) {
        guard let store else { return }
        let open = unlockedSession
        let records = MediaTranscriptWindow.sessions(
            for: item, in: store.meetingSessions, ambientVaultLocked: store.attachments.privacy.ambientVaultLocked,
            unlockedSessionId: open?.sessionId)
        let doc = open?.doc
        start { [weak self] isCurrent in
            let context = await Task.detached(priority: .utility) {
                MediaTranscriptWindow.load(for: item, from: records, duration: duration, unlocked: doc)
            }.value
            // It may have been locked again while it was being read.
            guard let self, isCurrent() else { return }
            if let context, context.sessionId == doc?.id, self.unlockedSession == nil { return }
            self.transcript = context
        }
    }

    /// A clip is open, or on its way: Space is its play button.
    var isShowingClip: Bool { clip != nil || item?.isClip == true }

    func togglePlayback() {
        audio?.pause()
        playingLine = nil
        clip?.togglePlayback()
    }

    /// Goes to a line: in the clip when it was said during it, else in the session's own audio.
    func play(_ line: MediaTranscriptLine) {
        guard let transcript else { return }
        if let clip, line.end > transcript.captureTime, line.start < transcript.captureTime + clip.duration {
            audio?.pause()
            playingLine = nil
            clip.play(from: line.start - transcript.captureTime)
            return
        }
        guard let time = transcript.audioTime(line), let store,
              let record = store.meetingSessions.first(where: { $0.id == transcript.sessionId })
        else { return say("The audio of this moment wasn’t kept", symbol: "speaker.slash") }
        clip?.pause()
        if playingLine == line.id, audio?.isPlaying == true {
            audio?.pause()
            playingLine = nil
            return
        }
        let player = audio ?? MeetingAudioPlayer()
        audio = player
        let range: (Double) -> ClosedRange<Double>? = { length in
            let end = min(length, time + max(1, line.end - line.start))
            return end > time ? time...end : nil
        }
        if record.isEncrypted {
            guard let open = unlockedSession, open.sessionId == record.id else { return }
            player.playClipDecrypted(
                id: line.id, sessionId: record.id, audioData: { [weak open] in open?.decryptAudioData() },
                waveform: open.waveform, fallbackDuration: record.durationSeconds, revision: record.endedAt ?? "",
                resolveRange: range)
        } else {
            player.playClip(
                id: line.id, sessionId: record.id,
                directory: URL(fileURLWithPath: record.directoryPath, isDirectory: true),
                fallbackDuration: record.durationSeconds, revision: record.endedAt ?? "", resolveRange: range)
        }
        playingLine = line.id
        start { [weak self, weak player] isCurrent in
            // The mark on the line goes when its audio ends, or turns out not to be there.
            repeat { try? await Task.sleep(nanoseconds: 200_000_000) } while isCurrent()
                && (player?.isLoading == true || player?.loadingClipId == line.id || player?.isPlaying == true)
            guard isCurrent(), let self, self.playingLine == line.id else { return }
            if player?.isAvailable == false { self.say("The audio of this moment wasn’t kept", symbol: "speaker.slash") }
            self.playingLine = nil
        }
    }

    /// Opens the whole transcript at a line, in Yap's own window.
    func openTranscript(at line: MediaTranscriptLine) {
        guard let transcript, let store else { return }
        store.openOpenLoopSession(id: transcript.sessionId, at: line.start)
        onClose?()
        NSApp.activate()
    }

    // MARK: Zoom

    func attach(_ canvas: MediaCanvasView) { self.canvas = canvas }

    func zoom(by factor: CGFloat) {
        guard let canvas else { return }
        canvas.setZoom(canvas.zoom * factor)
    }

    func resetZoom() { canvas?.setZoom(1) }

    func canvas(didZoomTo zoom: CGFloat) {
        guard zoom > MediaFullResolution.threshold, draft == nil, phase == .ready, let item, !item.isClip,
              previewImages[item.id] == nil
        else { return }
        if let unlocked {
            fullResolution.request(item.id) { pixels in
                await MediaViewerModel.picture(of: unlocked, maxPixels: pixels)
            }
        } else {
            let url = item.fileURL
            fullResolution.request(item.id) { pixels in
                await MediaImages.decoded({ MediaImages.read(url) }, maxPixels: pixels)
            }
        }
    }

    nonisolated private static func picture(of moment: UnlockedMediaMoment, maxPixels: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            moment.picture(maxPixels: maxPixels).map(Picture.init(image:))
        }.value?.image
    }

    // MARK: Chrome

    func canvasWasTapped() {
        guard draft == nil else { return }
        chromeVisible.toggle()
        if chromeVisible { noteActivity() }
    }

    func setPointerOnChrome(_ inside: Bool) {
        pointerOnChrome = inside
        noteActivity()
    }

    /// The pointer moved or a key was pressed: the controls come back, and go again after a while
    /// with nothing happening. They stay while they are in use, and for VoiceOver.
    func noteActivity() {
        if !chromeVisible { chromeVisible = true }
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pointerOnChrome, self.draft == nil, self.phase == .ready, !self.isBusy,
                  !NSWorkspace.shared.isVoiceOverEnabled
            else { return }
            self.chromeVisible = false
        }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
    }

    func say(_ text: String, symbol: String = "checkmark") {
        toastWork?.cancel()
        toast = Toast(text: text, symbol: symbol)
        if let app = NSApp {
            NSAccessibility.post(
                element: app, notification: .announcementRequested,
                userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    // MARK: Words, and putting them somewhere

    func canvas(didSelectText text: String) {
        selectedText = text
        if !text.isEmpty { refreshVerdict() }
    }

    /// Asks again whether the field the user came from is still there to type into.
    func refreshVerdict() {
        let next = insertion?.verdict() ?? .copy
        if next != verdict { verdict = next }
    }

    var primaryTitle: String { verdict.title(selection: selectedText) }

    /// The words in the picture, for the side rail: what is kept with it, else what Live Text read.
    var allText: String {
        guard phase == .ready else { return "" }
        if let details = unlocked?.details { return details.ocrText ?? "" }
        let stored = item?.storedText ?? ""
        return stored.isEmpty ? (analysis?.transcript ?? "") : stored
    }

    /// Inserts the selected words when that is still possible at this very moment, else copies.
    func insertOrCopy() {
        refreshVerdict()
        guard verdict.inserts(selectedText), case .insert(let name) = verdict, let insertion else {
            copy(original: selectedText.isEmpty && NSEvent.modifierFlags.contains(.option))
            return
        }
        let text = selectedText
        Task { [weak self] in
            let done = await insertion.insert(text)
            guard let self else { return }
            if done {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                self.say("Inserted in \(name)")
            } else {
                Self.putOnPasteboard(text)
                self.refreshVerdict()
                self.say("Couldn’t insert it, so it’s copied", symbol: "doc.on.doc")
            }
        }
    }

    private static func putOnPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// ⌘C: the selected words, or the picture as it is shown when none are selected. `original` is
    /// ⌥⌘C: the picture as it was taken, whatever is selected.
    func copy(original: Bool = false) {
        if draft == nil, !original, !selectedText.isEmpty {
            Self.putOnPasteboard(selectedText)
            say("Text copied", symbol: "doc.on.doc")
            return
        }
        guard let item, phase == .ready else { return }
        if item.isClip || unlocked?.details.isClip == true {
            guard unlocked == nil else { return say("Remove the lock to copy this clip", symbol: "lock") }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([item.fileURL as NSURL])
            say("Clip copied", symbol: "doc.on.doc")
            return
        }
        start { [weak self] isCurrent in
            guard let picture = await self?.exportPicture(original: original), isCurrent() else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([MediaImages.nsImage(picture)])
            self?.say(original && self?.drawnLook != nil ? "Original copied" : "Picture copied", symbol: "doc.on.doc")
        }
    }

    /// The picture as it leaves Yap, at its full size: every covered part is a solid block. What
    /// Copy, Share and Export all use, also in the middle of redacting. In its look, unless the
    /// `original` was asked for: that is the picture as it was taken, blocks and all.
    func exportPicture(original: Bool = false) async -> CGImage? {
        let look = original ? nil : drawnLook
        guard let picture = await untouchedPicture() else { return nil }
        guard let look else { return picture }
        return await Self.drawn(picture, in: look).cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func untouchedPicture() async -> CGImage? {
        guard let item else { return nil }
        if let preview = previewImages[item.id] { return preview.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        if let draft {
            let files = MediaMomentFiles(item), rects = draft.rects
            return await Task.detached(priority: .userInitiated) { () -> Picture? in
                let source = files.loadRecipe() == nil ? files.media : files.original
                guard let image = MediaImages.read(source)
                    .flatMap({ MediaImages.decode($0, maxPixels: MediaImages.fullPixels) })
                else { return nil }
                return MediaRedactionRenderer.flatten(image, rects: rects).map(Picture.init(image:))
            }.value?.image
        }
        if let unlocked { return await Self.picture(of: unlocked, maxPixels: MediaImages.fullPixels) }
        let url = item.fileURL
        return await MediaImages.decoded({ MediaImages.read(url) }, maxPixels: MediaImages.fullPixels)
    }

    // MARK: Share, export, Finder

    private var exportName: String {
        guard let item else { return "Photo" }
        let time = AmbientFormat.time.string(from: item.capturedAt).replacingOccurrences(of: ":", with: ".")
        return "\(item.kindLabel) \(time)"
    }

    var canShare: Bool { phase == .ready && !(isUnlockedForNow && unlocked?.details.isClip == true) }

    /// What a card is made of, or nil when there is to be none: a clip, a photo with a lock of its own, and
    /// anything of a sealed moment, unlocked right now or not.
    var cardPicture: DayCardSource.Picture? {
        guard let item, let store, phase == .ready, draft == nil, unlocked == nil, !item.isClip else { return nil }
        let sealed = Set(store.meetingSessions.lazy.filter(\.isEncrypted).map(\.id))
        if let id = item.meetingId, sealed.contains(id) { return nil }
        let moments = AmbientTimelineStore.moments(from: store.meetingSessions)
        switch item.content {
        case .photo(let photo):
            guard !AmbientTimelineStore.visiblePhotos([photo], moments: moments, unlockedSessionId: nil).isEmpty else { return nil }
            return DayCardSource.Picture(photo)
        case .attachment(let attachment):
            guard !AmbientTimelineStore.visibleAttachments([attachment], moments: moments, unlockedSessionId: nil).isEmpty else { return nil }
            return DayCardSource.Picture(attachment)
        }
    }

    func makeCard(_ kind: DayCardModel.Kind) {
        guard let picture = cardPicture else { return }
        let time = picture.capturedAt.timeIntervalSince1970
        let there = AmbientTraceCoalescer.stays(store?.trace.events(on: picture.capturedAt) ?? [])
            .filter { $0.precision != .desk && $0.start <= time && ($0.end ?? .infinity) >= time }
        let stay = there.last { $0.precision == .city } ?? there.last
        let previews = item.flatMap { previewImages[$0.id] }?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            .map { [picture.id: YapCardImage(image: $0)] } ?? [:]
        DayCardDesk.shared.open(
            .photo(picture, as: kind, place: stay.map { ($0.label, $0.precision == .city) }), previews: previews, store: store)
    }

    func share(from view: NSView) {
        guard let item, canShare else { return }
        let name = exportName
        let inMemory = unlocked != nil
        start { [weak self, weak view] isCurrent in
            let picture = item.isClip ? nil : await self?.exportPicture()
            // Asked before anything is written: closed, locked or moved on meanwhile, nothing is staged.
            guard isCurrent(), let view else { return }
            var shared: Any?
            if item.isClip {
                shared = MediaStaging.stage(copyOf: item.fileURL, name: name)
            } else if let picture {
                // One that is locked on disk is handed over from memory, and never written.
                shared = inMemory ? MediaImages.nsImage(picture) : MediaStaging.stage(picture, name: name)
            }
            guard let shared else { return }
            NSSharingServicePicker(items: [shared]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        }
    }

    func export() {
        guard let item, phase == .ready else { return }
        let isClip = item.isClip || unlocked?.details.isClip == true
        let ext = isClip ? (unlocked?.details.fileExtension ?? item.fileURL.pathExtension) : "jpg"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(exportName).\(ext)"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        let memory = unlocked
        let finish: (Data?) -> Void = { [weak self] data in
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                let saved = data.map { (try? $0.write(to: url, options: .atomic)) != nil } ?? false
                self?.say(saved ? "Exported" : "Yap couldn’t save it there", symbol: saved ? "checkmark" : "exclamationmark.triangle")
            }
        }
        start { [weak self] isCurrent in
            if isClip {
                let data = memory?.data ?? MediaImages.read(item.fileURL)
                if isCurrent() { finish(data) }
            } else if let picture = await self?.exportPicture(), isCurrent() {
                finish(MediaImages.encode(picture, as: ext)?.data)
            }
        }
    }

    /// The picture's own file, which for a redacted one is the redacted copy.
    func revealInFinder() {
        guard let item, phase == .ready, !isUnlockedForNow, PhoneSyncFileStamp.of(item.fileURL) != nil else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.fileURL])
    }

    // MARK: Redaction

    var canRedact: Bool {
        phase == .ready && !isUnlockedForNow && !isBusy && item.map { !$0.isClip } == true
    }

    func beginRedaction() {
        guard canRedact, let item, draft == nil else { return }
        canvas?.setZoom(1)
        fullResolution.evict()
        isBusy = true
        let files = MediaMomentFiles(item)
        start { [weak self] isCurrent in
            let recipe = await Task.detached { files.loadRecipe() }.value
            let source = recipe == nil ? files.media : files.original
            // The original, without which what is covered could not be changed.
            guard let picture = await MediaImages.decoded(
                { MediaImages.read(source) }, maxPixels: AmbientPhotoImageCache.lightboxPixels), isCurrent(), let self
            else {
                if isCurrent() { self?.isBusy = false }
                return
            }
            self.isBusy = false
            self.draft = MediaRedactionDraft(rects: recipe?.rects ?? [])
            self.mosaic = MediaRedactionRenderer.mosaic(picture)
            self.image = MediaImages.nsImage(picture)
            self.graded = nil
            self.gradedIn = nil
            self.isPeeking = false
            self.selectedText = ""
            self.chromeVisible = true
            let regions = await Self.regions(in: picture)
            guard isCurrent() else { return }
            self.draft?.regions = regions.text + regions.faces
        }
    }

    func canvas(didDraw rect: CGRect) { draft?.add(rect) }
    func canvas(didPressAt point: CGPoint) { draft?.select(at: point) }
    func undoRedaction() { draft?.undo() }
    func deleteRedaction() { draft?.removeSelected() }

    /// Leaves without changing anything.
    func cancelRedaction() {
        guard draft != nil, !isBusy else { return }
        load()
    }

    func finishRedaction() {
        guard let draft, let item, !isBusy else { return }
        guard draft.hasChanges else { return cancelRedaction() }
        let rects = draft.rects
        change(item, done: rects.isEmpty ? "Redaction removed" : "Redacted") { environment in
            try MediaMomentStore.redact(item, rects: rects, environment: environment)
        }
    }

    func removeRedaction() {
        guard let item, isRedacted, draft == nil, !isBusy else { return }
        change(item, done: "Redaction removed") { try MediaMomentStore.redact(item, rects: [], environment: $0) }
    }

    // MARK: Lock

    var canLock: Bool { phase == .ready && draft == nil && !isBusy && !isUnlockedForNow && lockKey != .none }

    /// Seals the open one. What was decoded of it is let go of first, not once it is sealed.
    func lock() {
        guard let item, canLock else { return }
        MediaStaging.removeAll()
        releaseCurrent()
        phase = .loading
        change(item, done: MediaLockCopy.status(lockKey), symbol: "lock.fill") {
            try MediaMomentStore.lock(item, environment: $0)
        }
    }

    /// Drops an unlocked one from memory again.
    func lockAgain() {
        guard isUnlockedForNow, draft == nil else { return }
        MediaStaging.removeAll()
        load()
    }

    func unlock() {
        guard let item, phase == .locked, !isBusy else { return }
        isBusy = true
        let environment = environment
        let reason = "open this \(item.kindLabel.lowercased())"
        start { [weak self] isCurrent in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try MediaMomentStore.unlock(item, reason: reason, environment: environment) }
            }.value
            // Moved on, or closed, while Touch ID was asking: what was opened goes straight away.
            guard let self, isCurrent() else { return }
            self.isBusy = false
            switch result {
            case .success(let moment): await self.show(moment, of: item, isCurrent: isCurrent)
            case .failure(let error as AmbientVaultError) where error == .authenticationCanceled: break
            case .failure(let error): self.say(error.localizedDescription, symbol: "exclamationmark.triangle")
            }
        }
    }

    private func show(_ moment: UnlockedMediaMoment, of item: MediaViewerItem, isCurrent: @MainActor () -> Bool) async {
        unlocked = moment
        isUnlockedForNow = true
        isRedacted = moment.details.redaction != nil
        if moment.details.isClip {
            show(MediaClipPlayback(data: moment.data, fileExtension: moment.details.fileExtension), of: item)
            return
        }
        loadTranscript(for: item)
        // Never put in a cache: it lasts as long as it is open here.
        let picture = await Self.picture(of: moment, maxPixels: AmbientPhotoImageCache.lightboxPixels)
        guard isCurrent() else { return }
        guard let picture else {
            phase = .failed
            return
        }
        guard await put(MediaImages.nsImage(picture), while: isCurrent) else { return }
        phase = .ready
        let analysis = await MediaLiveText.analyze(picture)
        if isCurrent() { self.analysis = analysis }
    }

    /// Puts it back as it was before it was locked.
    func removeLock() {
        guard let item, let unlocked, !isBusy else { return }
        change(item, done: "Lock removed", symbol: "lock.open") { _ in
            try MediaMomentStore.removeLock(item, unlocked: unlocked)
        }
    }

    // MARK: Changing it on disk

    /// Runs `body` off the main thread, then has every list that shows `item` read it again.
    private func change(
        _ item: MediaViewerItem, done: String, symbol: String = "checkmark",
        _ body: @escaping @Sendable (MediaMomentEnvironment) throws -> String
    ) {
        isBusy = true
        let environment = environment
        MediaImages.withhold(item)
        // Not one of `work`: once begun it ends, and the lists are read again, whatever is opened
        // or closed meanwhile.
        let store = store
        Task { [weak self, weak store] in
            let result = await Task.detached(priority: .userInitiated) { Result { try body(environment) } }.value
            MediaImages.release(item, keptAs: try? result.get())
            MediaStaging.removeAll()
            // What agents were told of this moment's photos may name what has just been covered.
            if case .success = result, let session = item.ambientSessionId {
                AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: session)
            }
            defer {
                if case .success = result {
                    store?.attachments.reload()
                    store?.reloadSyncedMedia()
                    store?.homeDayCoversChanged()
                }
            }
            guard let self else { return }
            self.isBusy = false
            switch result {
            case .success(let id):
                if self.item?.id == item.id {
                    if case .attachment = item.content, self.store != nil, "a-\(id)" != item.id {
                        // Kept under a new name: opened as soon as the lists have it.
                        self.successor = "a-\(id)"
                        self.releaseCurrent()
                        self.phase = .loading
                    } else {
                        self.load()
                    }
                }
                self.say(done, symbol: symbol)
            case .failure(let error):
                Log.info("media: a photo could not be changed (code=\(AmbientVault.failureCode(error)))")
                if self.item?.id == item.id { self.load() }
                self.say(error.localizedDescription, symbol: "exclamationmark.triangle")
            }
        }
    }
}

// MARK: - Files on their way to another app

/// Copies made for the share sheet, which needs a file. Kept in a folder only this user can open,
/// and removed the moment their photo is locked or redacted or the viewer closes.
enum MediaStaging {
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())", isDirectory: true)
    }
    private static let prefix = "yap-share-"

    private static func place(_ name: String, ext: String) -> URL? {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard PrivateDirectory.secure(root, create: true), PrivateDirectory.secure(folder, create: true) else { return nil }
        return folder.appendingPathComponent("\(name).\(ext)", isDirectory: false)
    }

    /// `picture` as a file. It is what is shown: anything redacted is already a solid block in it.
    static func stage(_ picture: CGImage, name: String) -> URL? {
        guard let copy = MediaImages.encode(picture, as: "jpg"), let url = place(name, ext: copy.ext),
              PhoneSyncMediaFiles.write(copy.data, to: url)
        else { return nil }
        return url
    }

    static func stage(copyOf file: URL, name: String) -> URL? {
        guard PhoneSyncFileStamp.of(file) != nil, let url = place(name, ext: file.pathExtension),
              (try? FileManager.default.copyItem(at: file, to: url)) != nil
        else { return nil }
        return url
    }

    static func removeAll() { try? FileManager.default.removeItem(at: root) }

    /// Removes what a Yap that is not running any more left staged.
    static func removeLeftovers() {
        let folder = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = pid_t(name.dropFirst(prefix.count)), pid > 0, pid != getpid(), kill(pid, 0) != 0, errno == ESRCH
            else { continue }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name, isDirectory: true))
        }
    }
}
