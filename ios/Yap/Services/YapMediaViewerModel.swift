import Combine
import SwiftUI
import UIKit
import YapCore

/// What the viewer asks of the controller that shows it.
@MainActor
protocol YapMediaViewerHost: AnyObject {
    /// Another moment is to be shown than the one the pager is on.
    func show(page id: UUID, isFading: Bool)
    /// A page may have another picture now, or none.
    func pagesChanged()
    func privacyLockChanged(isLocked: Bool)
    func redactingChanged()
    /// Up or down with what is known about the moment. `isAtWords` when it was asked for from the
    /// words over the picture.
    func setInspector(open: Bool, isAtWords: Bool)
    func share(_ moments: [YapVisualMoment], original: Bool)
    func showLiftedStickers(_ lifted: YapLiftedSticker)
    func showCard(of moment: YapVisualMoment, as kind: YapPhotoCardKind)
    func close()
}

/// The viewer's state: which moment is shown, and what was read, copied or is being played of it.
/// All of that is let go of the moment another one is shown, it is locked, or Privacy Lock comes on.
///
/// It follows the capture service by the few things it needs of it. The level of the microphone,
/// which changes many times a second, is not among them.
@MainActor
final class YapMediaViewerModel: ObservableObject {
    let app: YapAppModel
    let scope: YapMomentScope
    let clip = YapClipPlayback()
    let visual = YapVisualCaptureService.shared
    weak var host: YapMediaViewerHost?

    /// The moments a swipe goes through, oldest first.
    @Published private(set) var order: [UUID] = []
    @Published private(set) var currentID: UUID
    /// The record of the one that is shown.
    @Published private(set) var moment: YapVisualMoment?
    /// Wherever it was opened from, nothing of the photo or the clip is here under the lock.
    @Published private(set) var isPrivacyLocked = true
    @Published private(set) var access = YapMomentAccess()
    @Published private(set) var words = YapSealedWords()
    @Published private(set) var transcript: YapMomentTranscript?
    /// Where its lines of text are, for the double tap.
    @Published private(set) var lines: [YapRedactionRect] = []
    /// The words selected on the photo.
    @Published var selection = ""
    @Published var isChromeVisible = true
    @Published var isInspectorOpen = false
    /// The picture is held, to see the original.
    @Published var isPeeking = false
    @Published private(set) var notice: String?
    @Published private(set) var pendingDeletion: YapPendingMomentDeletion?
    @Published private(set) var captioningID: UUID?
    @Published private(set) var captionPartial = ""
    @Published private(set) var isLiftingSticker = false
    /// The photo without blocks, while they are being placed.
    @Published private(set) var redacting: UIImage? {
        didSet {
            // The blocks are on, or were given up: nothing keeps the photo here any longer.
            if redacting == nil { endHoldForBlocks() }
            if (redacting == nil) != (oldValue == nil) { host?.redactingChanged() }
        }
    }

    private var moments: [UUID: YapVisualMoment] = [:]
    private var index: [UUID: Int] = [:]
    /// The photo that goes nowhere for as long as blocks are placed on it.
    private var heldForBlocks: UUID?
    private var settling: Task<Void, Never>?
    private var lifting: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    private var isClosed = false
    private var hasBegun = false

    init(app: YapAppModel, id: UUID, scope: YapMomentScope) {
        self.app = app
        self.scope = scope
        self.currentID = id
        clip.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
        clip.deactivateAudioSession = { [speech = app.speechService] in speech.releaseAudioSession($0) }
        clip.isPrivacyLocked = { YapVisualCaptureService.shared.isLockedNow() }
        clip.onNotice = { [weak self] in self?.say($0) }
        visual.refreshPrivacyLock()
        follow()
    }

    /// Each of these is told of a change before it can be read from where it is kept, so all of them
    /// go by what they are given.
    private func follow() {
        app.$settings.map(\.privacyLockEnabled).combineLatest(visual.$isPrivacyLocked) { $0 || $1 }
            .removeDuplicates()
            .sink { [weak self] in self?.lockChanged($0) }
            .store(in: &subscriptions)
        visual.$access.removeDuplicates()
            .sink { [weak self] in self?.accessChanged($0) }
            .store(in: &subscriptions)
        visual.$moments
            .sink { [weak self] in self?.momentsChanged($0) }
            .store(in: &subscriptions)
        visual.$pendingDeletion.removeDuplicates()
            .sink { [weak self] in self?.pendingDeletion = $0 }
            .store(in: &subscriptions)
        visual.$failedDeletions.dropFirst()
            .sink { [weak self] _ in self?.say("Couldn't delete. Try again.") }
            .store(in: &subscriptions)
        visual.$captioningID.removeDuplicates()
            .sink { [weak self] in self?.captioningID = $0 }
            .store(in: &subscriptions)
        visual.$captionPartial.removeDuplicates()
            .sink { [weak self] in self?.captionPartial = $0 }
            .store(in: &subscriptions)
        // What the sheet says of it besides: held, being read, left in Photos.
        Publishers.Merge3(
            visual.$hold.dropFirst().map { _ in () }, visual.$readingIDs.dropFirst().map { _ in () },
            visual.$photosLeftovers.dropFirst().map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.objectWillChange.send() }
        .store(in: &subscriptions)
        visual.$sealedRevision.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.readWords() }
            .store(in: &subscriptions)
        // A meeting that is still being recorded says more.
        app.$turns.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateTranscript() }
            .store(in: &subscriptions)
        YapLookSwitches.shared.$rules.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.lookChanged() }
            .store(in: &subscriptions)
        clip.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.visual.refreshPrivacyLock() }
            .store(in: &subscriptions)
    }

    /// The viewer is up: the moment it was opened on is read.
    func begin() {
        hasBegun = true
        settle()
    }

    // MARK: What Is Shown

    func moment(_ id: UUID) -> YapVisualMoment? { moments[id] }

    /// The one before it, or after it, in the order they were taken.
    func neighbour(of id: UUID, by step: Int) -> UUID? {
        guard !isPrivacyLocked, let place = index[id], order.indices.contains(place + step) else { return nil }
        return order[place + step]
    }

    func place(of id: UUID) -> Int? { index[id] }

    /// The content of a moment may be shown: no lock is on it, or Face ID has opened it.
    func isOpen(_ id: UUID) -> Bool {
        !isPrivacyLocked && moments[id].map(access.allows) ?? false
    }

    var isOpen: Bool { isOpen(currentID) }

    /// The look a moment is shown in, or `nil` when it is shown as it was taken.
    func drawnLook(_ moment: YapVisualMoment) -> YapLookRecipe? {
        moment.drawnLook(YapLookSwitches.shared.rules, words: moment.id == currentID ? words : nil)
    }

    /// The pager came to rest on another one.
    func turned(to id: UUID) {
        guard id != currentID, moments[id] != nil else { return }
        let before = currentID
        if captioningID == before { visual.finishVoiceCaption() }
        evict()
        currentID = id
        moment = moments[id]
        if YapMediaZoomSources.shared.current != nil { YapMediaZoomSources.shared.current = id }
        visual.closeLockedMoment(before)
        settle()
    }

    /// Goes to one that is in the order, from the filmstrip.
    func go(to id: UUID) {
        guard id != currentID, index[id] != nil else { return }
        host?.show(page: id, isFading: false)
    }

    private func momentsChanged(_ all: [YapVisualMoment]) {
        guard !isClosed else { return }
        let before = moment, orderBefore = order
        moments = Dictionary(all.map { ($0.id, $0) }) { first, _ in first }
        let next = scope.ordered(all, calendar: .current)
        if next != order {
            order = next
            index = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($0.element, $0.offset) })
        }
        guard moments[currentID] != nil else {
            // Deleted: the next one takes its place, or the one before it.
            var left = orderBefore, gone = currentID, neighbour: UUID?
            while let found = YapMomentScope.neighbour(afterRemoving: gone, in: left) {
                left.removeAll { $0 == gone }
                if index[found] != nil {
                    neighbour = found
                    break
                }
                gone = found
            }
            moment = nil
            evict()
            // Under Privacy Lock there is no pager to turn: it begins there once the lock is off.
            if isPrivacyLocked, let neighbour {
                currentID = neighbour
                moment = moments[neighbour]
                return
            }
            if let neighbour { host?.show(page: neighbour, isFading: true) } else { host?.close() }
            return
        }
        if moment != moments[currentID] { moment = moments[currentID] }
        guard let before, let moment else { return }
        if before.imageFilename != moment.imageFilename || before.isLocked != moment.isLocked {
            // Covered, uncovered, or the page's other picture: what was read of the last one is let go
            // of before the new one is read.
            evict()
            settle()
        } else if before.caption != moment.caption || before.ocrText != moment.ocrText {
            DispatchQueue.main.async { [weak self] in self?.readWords() }
        }
        if before.look != moment.look { DispatchQueue.main.async { [weak self] in self?.lookChanged() } }
        host?.pagesChanged()
    }

    private func accessChanged(_ next: YapMomentAccess) {
        let wasOpen = isOpen
        access = next
        // Yap left the screen while blocks were being moved: the photo without them goes.
        if redacting != nil, moment?.isRedacted == true, !next.open.contains(currentID) { redacting = nil }
        if !isOpen { evict() } else if !wasOpen { settle() }
        host?.pagesChanged()
    }

    private func lockChanged(_ isLocked: Bool) {
        isPrivacyLocked = isLocked
        host?.privacyLockChanged(isLocked: isLocked)
        if !isLocked { settle() }
    }

    /// Everything of it that is here goes. The controller has put away what is over it by then, and
    /// takes the pages down after.
    func letGoForPrivacyLock() {
        clip.letGoForPrivacyLock()
        if captioningID != nil { visual.finishVoiceCaption() }
        evict()
        isChromeVisible = true
        isInspectorOpen = false
        notice = nil
        visual.closeLockedMoments()
    }

    /// The viewer is gone.
    func closed() {
        guard !isClosed else { return }
        isClosed = true
        // A caption still being dictated for this photo ends with what was said.
        if visual.captioningID == currentID { visual.finishVoiceCaption() }
        evict()
        endHoldForBlocks()
        subscriptions.removeAll()
        visual.closeLockedMoments()
    }

    // MARK: Holding On and Letting Go

    /// Everything that was read, copied or is being played of the moment shown.
    private func evict() {
        settling?.cancel()
        letGoOfSticker()
        clip.evict()
        letGoOfWords()
    }

    private func letGoOfSticker() {
        lifting?.cancel()
        lifting = nil
        isLiftingSticker = false
    }

    private func letGoOfWords() {
        words = YapSealedWords()
        lines = []
        transcript = nil
        selection = ""
        isPeeking = false
        if redacting != nil { redacting = nil }
    }

    /// Reads the moment once the pager has rested on it for a moment. A flick through ten of them
    /// reads none of the nine.
    private func settle() {
        settling?.cancel()
        guard hasBegun, !isClosed, isOpen else { return }
        let id = currentID
        settling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.currentID == id, self.isOpen, let moment = self.moment,
                  !self.visual.isLockedNow() else { return }
            self.readWords()
            self.host?.pagesChanged()
            guard moment.isVideo else { return }
            await self.clip.load(moment, store: self.visual.store, access: self.access, look: self.drawnLook(moment))
            guard !Task.isCancelled, self.currentID == id, self.clip.momentID == id else { return }
            self.clip.follow(self.transcript)
        }
    }

    private func readWords() {
        guard isOpen, let moment else { return }
        words = visual.words(of: moment)
        updateTranscript()
    }

    private func updateTranscript() {
        guard isOpen, let moment else { return }
        let next = YapMomentTranscript.around(
            moment, turns: app.turns, privacyLockEnabled: isPrivacyLocked, isUnlocked: access.open.contains(moment.id)
        )
        guard next != transcript else { return }
        transcript = next
        if clip.momentID == moment.id { clip.follow(next) }
    }

    private func lookChanged() {
        host?.pagesChanged()
        guard let moment, moment.isVideo, clip.momentID == moment.id else { return }
        let look = drawnLook(moment)
        Task { await clip.setLook(look) }
    }

    /// Where the text is on the photo that is shown, once there is nothing more urgent. As it was
    /// taken, and not in its look. Not of a clip: it has no words to zoom to.
    func readLines(of loaded: UIImage?, id: UUID) async {
        guard id == currentID, moment?.isVideo == false, let picture = loaded?.cgImage else { return }
        let found = await Task.detached(priority: .utility) {
            YapPageVision.targets(in: picture, faces: false).map(\.rect)
        }.value
        guard !Task.isCancelled, isOpen, currentID == id else { return }
        lines = found
    }

    /// A page's picture as it was taken, and in its look when it is shown in one. `nil` under a lock.
    func picture(of moment: YapVisualMoment) async -> (original: UIImage, graded: UIImage?)? {
        guard isOpen(moment.id), !visual.isLockedNow() else { return nil }
        let loaded: UIImage?
        if moment.isLocked {
            // Not through the loader, which keeps what it has decoded.
            let data = visual.store.visualMomentImageData(for: moment, access: access)
            loaded = await Task.detached(priority: .userInitiated) {
                data.flatMap { YapVisualImageProcessor.decode($0) }.map { UIImage(cgImage: $0) }
            }.value
        } else {
            loaded = await YapVisualImageLoader.shared.image(
                filename: moment.imageFilename, maxPixel: YapVisualImageProcessor.maxLongEdge
            )
        }
        guard let loaded, !Task.isCancelled else { return nil }
        // Drawn before it is shown, so that it is not seen changing. Of a clip that is its first frame.
        guard let look = drawnLook(moment), let picture = loaded.cgImage else { return (loaded, nil) }
        let graded = await Task.detached(priority: .userInitiated) {
            UIImage(cgImage: YapLookRenderer.image(picture, in: look))
        }.value
        guard !Task.isCancelled else { return nil }
        return (loaded, graded)
    }

    // MARK: What It Says

    /// `Today, 2:14 PM`.
    var title: String {
        guard let moment else { return "" }
        return "\(Self.days.string(from: moment.capturedAt)), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))"
    }

    private static let days: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    /// The meeting it was taken in, or Ambient. Of one behind its lock only that it is locked.
    var place: String {
        guard isOpen, let id = moment?.meetingId else {
            return YapMomentPlace.label(isInMeeting: false, meetingTitle: nil, isOpen: isOpen)
        }
        let meetings = app.meetings.hidingGeneratedTitles(app.settings.privacyLockEnabled)
        let title = (meetings.first { $0.id == id } ?? app.activeMeeting.flatMap { $0.id == id ? $0 : nil })?.title
        return YapMomentPlace.label(isInMeeting: true, meetingTitle: title, isOpen: isOpen)
    }

    /// The line over the picture.
    var pill: YapMomentContextPill? {
        guard redacting == nil, !isInspectorOpen else { return nil }
        return YapMomentContextPill.make(
            transcript: transcript, caption: words.caption,
            clipSeconds: moment?.isVideo == true && clip.momentID == currentID ? clip.time : nil,
            privacyLockEnabled: isPrivacyLocked, isOpen: isOpen, isChromeVisible: isChromeVisible,
            hasSelection: !selection.isEmpty, isScrubbing: clip.isScrubbing
        )
    }

    /// The phrase being said `seconds` into the clip, for the finger that is on it.
    func phrase(at seconds: Double) -> String? {
        guard isOpen, let transcript, let id = transcript.activeID(at: seconds),
              let line = transcript.lines.first(where: { $0.id == id }) else { return nil }
        return "\(line.speaker) · “\(line.text)”"
    }

    func say(_ text: String) {
        notice = text
        AccessibilityNotification.Announcement(text).post()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.notice == text { self?.notice = nil }
        }
    }

    // MARK: Actions

    /// Asked again as each of them is done: the button may have been up since before the lock.
    private var mayAct: Bool { isOpen && !visual.isLockedNow() }

    func tapped() {
        if isInspectorOpen {
            host?.setInspector(open: false, isAtWords: false)
        } else if !UIAccessibility.isVoiceOverRunning || !isChromeVisible {
            isChromeVisible.toggle()
        }
    }

    func openInspector(atWords: Bool = false) {
        guard !isPrivacyLocked, moment != nil, redacting == nil else { return }
        host?.setInspector(open: true, isAtWords: atWords)
    }

    func share(original: Bool = false) {
        guard mayAct, let moment else { return }
        host?.share([moment], original: original)
    }

    func saveToPhotos() {
        guard let moment else { return }
        Task {
            switch await visual.saveToPhotos(moment) {
            case .saved:
                YapHaptics.success()
                say("Saved to Photos")
            case .noPermission:
                YapHaptics.warning()
                say("Photos access is off")
            case .refusedByPrivacyLock, .failed:
                YapHaptics.warning()
                if !isPrivacyLocked { say("Couldn't save") }
            }
        }
    }

    /// No question first: it can be brought back for a few seconds.
    func delete() {
        guard let moment, !isPrivacyLocked else { return }
        guard visual.deleteSoon([moment]) else {
            YapHaptics.warning()
            say("Couldn't delete. Try again.")
            return
        }
        YapHaptics.medium()
        AccessibilityNotification.Announcement("Deleted. Undo is available.").post()
    }

    func undoDeletion() {
        let ids = pendingDeletion?.ids ?? []
        visual.undoDeletion()
        YapHaptics.light()
        if ids.count == 1, let id = ids.first, index[id] != nil { host?.show(page: id, isFading: true) }
    }

    func copy(_ text: String) {
        guard mayAct else { return }
        app.copyToClipboard(text)
        say("Copied")
    }

    /// What Copy Text puts on the clipboard: the caption and the text in the photo.
    var copyableText: String? {
        let parts = [words.caption, words.ocrText].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// It is not typed into anything from here: it waits for the keyboard.
    func sendToKeyboard(_ text: String) {
        guard mayAct, visual.sendToKeyboard(text, source: .photo) else {
            YapHaptics.warning()
            say("That couldn't be left for the keyboard")
            return
        }
        YapHaptics.success()
        say(YapIncomingChipPayload.confirmation)
    }

    func setCover(_ isCover: Bool) {
        guard mayAct, let moment else { return }
        YapHaptics.light()
        visual.setDayCover(moment, isCover)
    }

    func setCaption(_ caption: String, of id: UUID) {
        guard isOpen(id), !visual.isLockedNow() else { return }
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if id == currentID, trimmed == (words.caption ?? "") { return }
        visual.setCaption(id, trimmed)
    }

    func unlock() {
        guard let moment else { return }
        Task { _ = await visual.openLocked(moment) }
    }

    /// Lock needs one tap and nothing else. Opening needs Face ID.
    func toggleLock() {
        guard let moment, !isPrivacyLocked else { return }
        if moment.isLocked, !isOpen {
            unlock()
            return
        }
        guard visual.lock(moment) else {
            YapHaptics.warning()
            say(YapMomentAuthenticator.isAvailable ? "That couldn't be locked" : "Set a passcode on this iPhone first")
            return
        }
        evict()
        host?.setInspector(open: false, isAtWords: false)
        YapHaptics.success()
        say(YapMomentAuthenticator.lockedLabel)
    }

    func removeLock() {
        guard mayAct, let moment else { return }
        say(visual.removeLock(moment.id) ? "Lock removed" : "The lock couldn't be removed")
    }

    // MARK: Blocks

    /// The editor, on the photo as it was before any block. Seeing that again takes Face ID.
    ///
    /// From here on the photo goes nowhere until the editor is closed, wherever it was opened from
    /// and whatever Yap is asked to send meanwhile.
    func startRedacting(_ moment: YapVisualMoment) {
        guard heldForBlocks == nil, mayAct, moment.id == currentID else { return }
        heldForBlocks = moment.id
        visual.beginEditing(moment.id)
        Task {
            var isPlacing = false
            defer { if !isPlacing { endHoldForBlocks() } }
            if moment.isRedacted {
                guard await visual.openLocked(moment, reason: "Show the photo without its blocks.") else { return }
            }
            guard let data = visual.photoForRedaction(of: moment) else { return }
            let picture = await Task.detached(priority: .userInitiated) {
                YapVisualImageProcessor.decode(data).map { UIImage(cgImage: $0) }
            }.value
            // As it is now. Yap may have left the screen while the photo was being decoded, and
            // what Face ID allowed went with it: that the page is still open says nothing of that.
            guard let picture, mayAct, currentID == moment.id, let current = visual.moment(moment.id),
                  current.imageFilename == moment.imageFilename, visual.access.allowsOriginal(of: current) else { return }
            host?.setInspector(open: false, isAtWords: false)
            selection = ""
            clip.pause()
            isPlacing = true
            redacting = picture
        }
    }

    func saveBlocks(_ recipe: YapRedactionRecipe) async -> Bool {
        guard mayAct, let moment, await visual.redact(moment, with: recipe) else { return false }
        // What was read from before the blocks goes here and now, and the editor with it.
        evict()
        settle()
        host?.pagesChanged()
        say(recipe.isEmpty ? "Blocks removed" : "Covered")
        return true
    }

    func endRedacting() {
        redacting = nil
        if moment?.isLocked == false { visual.closeLockedMoment(currentID) }
    }

    private func endHoldForBlocks() {
        guard let id = heldForBlocks else { return }
        heldForBlocks = nil
        visual.endEditing(id)
    }

    func restoreOriginal(_ moment: YapVisualMoment) {
        Task {
            guard await visual.openLocked(moment, reason: "Show the photo without its blocks."), !visual.isLockedNow() else { return }
            say(visual.removeRedaction(moment) ? "Blocks removed" : "The blocks couldn't be removed")
        }
    }

    func makeCard(_ kind: YapPhotoCardKind) {
        guard mayAct, let moment, YapPostcardComposer.isOffered(for: moment) else { return }
        clip.pause()
        host?.showCard(of: moment, as: kind)
    }

    func openLiftedStickers() {
        guard !visual.isLockedNow() else { return }
        host?.showLiftedStickers(YapLiftedSticker())
    }

    func liftSticker(_ moment: YapVisualMoment) {
        guard mayAct, !visual.isLockedNow(),
              YapStickerLift.isOffered(for: moment, isPrivacyLocked: isPrivacyLocked),
              lifting == nil else { return }
        YapHaptics.light()
        say("Lifting…")
        let store = visual.store
        let caption = words.caption
        let unlocked = store.confirmedUnlockedGeneration
        isLiftingSticker = true
        lifting = Task { [weak self] in
            defer {
                self?.lifting = nil
                self?.isLiftingSticker = false
            }
            guard let self,
                  let pair = await self.picture(of: moment),
                  let cgImage = (pair.graded ?? pair.original).cgImage else { return }
            do {
                let sticker = try await YapStickerCutoutService.lift(cgImage, caption: caption, store: store) {
                    unlocked == nil || store.confirmedUnlockedGeneration != unlocked
                }
                guard !Task.isCancelled, self.mayAct, !self.visual.isLockedNow(), self.currentID == moment.id else { return }
                self.notice = nil
                YapHaptics.success()
                self.host?.showLiftedStickers(YapLiftedSticker(newest: sticker.id, isOnKeyboard: sticker.isOnKeyboard))
            } catch {
                guard !Task.isCancelled, self.mayAct, !self.visual.isLockedNow(), self.currentID == moment.id else { return }
                YapHaptics.warning()
                self.say((error as? YapStickerLiftError ?? .notSaved).message)
            }
        }
    }

    // MARK: Elsewhere

    /// Shows where it was taken, or where a line was heard: its meeting, or the Ambient timeline.
    func jump(toMeeting meeting: UUID?) {
        host?.close()
        // The camera may be under this page, and is over the tabs.
        visual.isCameraPresented = false
        if let meeting {
            app.showMeetingsTab(.meetings, route: .meeting(YapMeetingLibrary.localID(meeting)))
        } else {
            app.open(.ambient)
        }
    }
}

// MARK: - Leaving Yap

/// The copy of a moment that goes to a share sheet or to Photos: as it is shown, with its blocks in
/// it, and in its look when it is asked for in one.
enum YapMomentExport {
    static func jpeg(of moment: YapVisualMoment, in look: YapLookRecipe?, access: YapMomentAccess, store: YapSharedStore) -> Data? {
        guard let data = store.visualMomentImageData(for: moment, access: access) else { return nil }
        guard let look, let picture = YapVisualImageProcessor.decode(data) else { return data }
        return YapLookRenderer.jpegData(picture, in: look)
    }

    /// A clip is shared as it was filmed.
    static func staged(
        _ moment: YapVisualMoment, in look: YapLookRecipe?, access: YapMomentAccess, store: YapSharedStore
    ) -> YapStagedMoment? {
        guard !moment.isVideo, let look else { return store.stageVisualMoment(moment, access: access) }
        return jpeg(of: moment, in: look, access: access, store: store).flatMap { YapStagedMoment(jpegData: $0) }
    }
}

/// The share sheet, for the viewer and the grid. The copies are made as Share is tapped and deleted
/// as the sheet goes. It is Yap's to put away again: when Privacy Lock comes on it goes at once, with
/// the preview at its top.
@MainActor
final class YapMomentSharer {
    private weak var sheet: UIActivityViewController?
    private var staged: [YapStagedMoment] = []
    private var staging: Task<Void, Never>?
    private var subscription: AnyCancellable?
    private var visual: YapVisualCaptureService { .shared }

    init() {
        subscription = YapVisualCaptureService.shared.$isPrivacyLocked.filter { $0 }
            .sink { [weak self] _ in self?.dismiss() }
    }

    /// - Parameter presenter: asked once the copies are there.
    func share(_ moments: [YapVisualMoment], original: Bool = false, from presenter: @escaping () -> UIViewController?) {
        guard sheet == nil, !visual.isLockedNow() else { return }
        dropCopies()
        staging?.cancel()
        let store = visual.store, access = visual.access
        let items = moments.map { moment in
            (moment, original ? nil : moment.drawnLook(YapLookSwitches.shared.rules, words: visual.words(of: moment)))
        }
        staging = Task { [weak self] in
            let copies = await Task.detached(priority: .userInitiated) {
                items.compactMap { YapMomentExport.staged($0.0, in: $0.1, access: access, store: store) }
            }.value
            // Asked again: the lock may have come on while they were being made.
            guard let self, !Task.isCancelled, !copies.isEmpty, !self.visual.isLockedNow(), let presenter = presenter() else {
                copies.forEach { $0.remove() }
                return
            }
            self.staged = copies
            self.present(copies.map(\.url), from: presenter)
        }
    }

    /// Hands over cards that were made for it (`YapCardSession`). They are deleted as the sheet goes, and
    /// when it does not come up.
    func share(cards copies: [YapStagedMoment], from presenter: UIViewController?) {
        guard sheet == nil, !copies.isEmpty, !visual.isLockedNow(), let presenter else { return copies.forEach { $0.remove() } }
        dropCopies()
        staged = copies
        present(copies.map(\.url), from: presenter)
    }

    private func present(_ urls: [URL], from presenter: UIViewController) {
        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        // "Save to Photos" is Yap's own, which Privacy Lock can still call off.
        sheet.excludedActivityTypes = [.saveToCameraRoll]
        sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in
            Task { @MainActor in self?.dropCopies() }
        }
        // Dark over the viewer, as the page is.
        sheet.overrideUserInterfaceStyle = presenter.traitCollection.userInterfaceStyle
        sheet.presentationController?.traitOverrides.userInterfaceStyle = presenter.traitCollection.userInterfaceStyle
        if let popover = sheet.popoverPresentationController, let view = presenter.view {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 80, width: 1, height: 1)
        }
        self.sheet = sheet
        presenter.present(sheet, animated: true)
    }

    func dismiss() {
        staging?.cancel()
        sheet?.presentingViewController?.dismiss(animated: false)
        sheet = nil
        dropCopies()
    }

    private func dropCopies() {
        staged.forEach { $0.remove() }
        staged = []
    }
}
