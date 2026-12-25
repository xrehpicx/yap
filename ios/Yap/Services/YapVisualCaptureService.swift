import AVFoundation
import Combine
import Foundation
import Photos
import UIKit
import YapCore
import YapVision

/// Photos and video clips taken in Yap: whiteboards, slides, moments and Vibes covers.
///
/// One shutter press does all of this without another tap:
///
///   1. The camera's file is turned upright, scaled to 1600 pixels and stored as a JPEG of at
///      most 1 MB in the App Group (`visual-moments/<id>.jpg`), with its colors read off it.
///      The moment is in the timeline from here on.
///   2. Apple Vision reads the text in it, on this iPhone, off the main thread.
///   3. The text joins Quick Catch-Up, a cover shows in Vibes, and the photo goes to the
///      paired Mac (`YapVisualMediaSync`).
///
/// A clip is kept the same way, as a movie beside its first frame (`capture(clip:kind:)`).
/// The frame is its photo everywhere a photo is shown small, and its text is read like a
/// photo's. The movie stays on this iPhone: it is not sent to the Mac.
///
/// Nothing that was written in a photo or said about it is ever logged.
@MainActor
final class YapVisualCaptureService: ObservableObject {
    static let shared = YapVisualCaptureService()

    /// Newest first.
    @Published private(set) var moments: [YapVisualMoment] = []
    /// Goes up whenever a photo is added, changed or removed.
    private(set) var revision = 0
    /// The camera is on screen. Set by the Ambient tab's camera button, the capture intent
    /// and `yap://camera`; a request made before there is a window is kept until there is.
    @Published var isCameraPresented = false
    /// Photos whose text is still being read.
    @Published private(set) var readingIDs: Set<UUID> = []
    /// The photo a voice caption is being recorded for, and what has been heard so far.
    @Published private(set) var captioningID: UUID?
    @Published private(set) var captionPartial = ""
    @Published private(set) var captionLevel: Double = 0
    /// The locked moments that are open, each since its own Face ID.
    @Published private(set) var access = YapMomentAccess()
    /// Goes up when the words of a locked moment changed, which its record does not show.
    @Published private(set) var sealedRevision = 0
    /// Privacy Lock is on, or the saved settings do not say for certain that it is off. What the
    /// camera draws goes by this, many times a second; whatever is stored or sent asks the settings
    /// themselves, as they are then (`isLockedNow`).
    @Published private(set) var isPrivacyLocked: Bool
    /// How often the lock went on while Yap ran, also when it could not be saved.
    private var locksSeen = 0
    /// Which surface the camera is asked to show. A link can ask while it is open.
    @Published var requestedSurface: YapCameraSurface = .capture
    /// Photos that were deleted and can still be brought back (`deleteSoon`). They are not among
    /// `moments`.
    @Published private(set) var pendingDeletion: YapPendingMomentDeletion? {
        didSet { Self.deletions.note(pendingDeletion) }
    }
    /// The same, for Catch-Up, which reads the photos off the disk and not on the main thread.
    nonisolated static let deletions = YapPendingDeletionLedger()
    /// Goes up when photos that were to be deleted could not be, and are back.
    @Published private(set) var failedDeletions = 0
    private var deletionTimer: Task<Void, Never>?
    /// The look the camera takes photos in, as the lamp has it.
    @Published var lookSelection = YapLookSelection(stored: UserDefaults.standard.string(forKey: lookKey) ?? "") {
        didSet { UserDefaults.standard.set(lookSelection.stored, forKey: Self.lookKey) }
    }
    private static let lookKey = "yap.camera.look"

    /// The key to the words of locked moments.
    let momentKeys: YapMomentKeyStoring = YapKeychainMomentKey()
    let store: YapSharedStore
    let mediaSync: YapVisualMediaSync
    let images = YapVisualImageLoader.shared

    private weak var app: YapAppModel?
    private var subscriptions = Set<AnyCancellable>()
    private var captionStop: Task<Void, Never>?
    /// The Primary Sync Mac the photos were last sent to, to see when it becomes another.
    private var primaryMacID: UUID?
    /// The copies to Photos that are under way ("Save Snaps to Photos"). Each gets its
    /// ticket as the shutter is pressed, is asked again before every step it takes, and
    /// makes its request to the Photos library through the gate, in one step with being
    /// allowed to. All of them are called off when Privacy Lock comes on.
    private let photoSaves: YapPhotoSaveGate
    /// Which copy to Photos is which photo's. Good for the photo as it is and no other version of
    /// it: covering, locking or deleting it calls the copy off.
    private var momentPhotoSaves: YapMomentPhotoSaves
    private var photoSaveTasks: [YapPhotoSaveGate.Ticket: Task<Void, Never>] = [:]
    /// The photos that go nowhere for now, neither to the Mac nor to Photos: "Saved · Undo ·
    /// Lock" is up, their page was opened from it, or blocks are being placed on them. Written
    /// down each time it changes. All of them, until what was held before has been read, and
    /// while this cannot be written down.
    @Published private(set) var hold = YapCaptureHold.unread {
        didSet {
            guard hold != oldValue, !isKeepingHold else { return }
            keepHold()
        }
    }
    private var isKeepingHold = false
    /// The copies in Photos that were not to be there and that Yap could not take out again. Each
    /// is the user's to delete.
    @Published private(set) var photosLeftovers: [YapPhotosLeftover] = []
    private var leftoverAlert: Task<Void, Never>?
    /// What could not be written down of the copies to Photos, until it can be. On disk each says
    /// until then that a copy may be there.
    private var unsavedPhotosCopies: [UUID: YapPhotosCopyRecord] = [:]
    private var holdExpiry: [UUID: Task<Void, Never>] = [:]

    /// A voice caption is a short note: it ends by itself after a pause, and at the latest
    /// after this long.
    static let captionLimit: TimeInterval = 12
    static let captionSilence: TimeInterval = 1.4

    init(store: YapSharedStore = .shared) {
        self.store = store
        self.isPrivacyLocked = !store.isPrivacyLockConfirmedOff()
        self.mediaSync = YapVisualMediaSync(store: store)
        let gate = YapPhotoSaveGate(settings: { store.loadSettings() }, isHoldSaved: false)
        self.photoSaves = gate
        self.momentPhotoSaves = YapMomentPhotoSaves(gate: gate)
        self.moments = Array(store.loadVisualMoments().reversed())
        self.photosLeftovers = store.photosLeftovers()
        mediaSync.onRecordsChanged = { [weak self] in
            self?.reload()
        }
    }

    /// Called once by the app model. From here on photos follow the sync with the Mac.
    func attach(to app: YapAppModel) {
        self.app = app
        subscriptions.removeAll()
        YapStagedMoment.removeLeftovers()
        YapLookSwitches.shared.attach(to: app)
        mediaSync.isAutoSyncEnabled = { [weak app] in
            app?.settings.autoSyncEnabled ?? true
        }
        mediaSync.isHeldForUpdate = { [weak app] in
            app?.sync.peerUpdateRequirement != nil
        }
        mediaSync.extraHost = { [weak app] in
            app?.sync.extraHost() ?? ""
        }
        readHold()
        mediaSync.captureHold = { [weak self] in
            self?.readHold()
            return self?.hold ?? .unread
        }
        // Clips from the locked camera, which are too large to be handed over as photos are.
        YapLockedCaptureIntake.takeClip = { [weak self] url, file in
            await self?.takeIn(lockedClip: url, file) ?? false
        }
        // No photo leaves this iPhone while Privacy Lock is on.
        mediaSync.isPrivacyLockEnabled = { [weak self] in
            self?.isLockedNow() ?? true
        }
        // Nor while "Sync Visual Captures to Paired Mac" is off.
        mediaSync.isMediaSyncEnabled = { [weak app] in
            app?.settings.syncVisualMediaToMac ?? false
        }
        // Switched back on: the photos deleted while it was off, and that the Mac may still
        // have, are taken back now.
        app.$settings
            .map(\.syncVisualMediaToMac)
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in
                // `settings` still holds the old value while it is being published.
                DispatchQueue.main.async {
                    self?.mediaSync.takeBackPending()
                }
            }
            .store(in: &subscriptions)
        // And whatever was still to be taken back when Yap last ran, with what a lock or blocks
        // were still to be followed by.
        finishProtecting()
        mediaSync.takeBackPending()
        // Or somebody who never changed a setting would be locked out of the camera's looks.
        store.saveSettingsOnNewInstall()
        // The gate goes by the lock as the app has it, from here on.
        privacyLockChanged(to: app.settings.privacyLockEnabled)
        app.$settings
            .map(\.privacyLockEnabled)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] locked in
                guard let self else { return }
                // Nor is a photo copied to Photos, a copy that was under way included. The
                // switch in Settings has done this already, together with saving the
                // setting (`setPrivacyLock`); this is for a lock that arrives any other
                // way, such as settings taken over from the shared store.
                self.privacyLockChanged(to: locked)
                if locked {
                    self.closeLockedMoments()
                    self.mediaSync.pauseForPrivacyLock()
                } else {
                    // `settings` still holds the old value while it is being published.
                    DispatchQueue.main.async {
                        self.mediaSync.uploadPendingSoon(after: 1, reason: .afterUnlock)
                    }
                }
            }
            .store(in: &subscriptions)
        // The locked camera is told which meeting is being recorded as soon as that changes,
        // and once now. A meeting can start or end with Yap off screen, from the Action
        // Button or the Live Activity, and the camera opened next must name the right one
        // in its photos.
        app.$activeMeeting
            .map { $0?.id }
            .removeDuplicates()
            .sink { meetingId in
                YapLockedCameraHandoff.publishContext(meetingId: meetingId)
            }
            .store(in: &subscriptions)
        // And how the user's camera is drawn, and whether Privacy Lock is on: here, or as another
        // process saved it.
        app.$settings
            .map { [AnyHashable($0.cameraTheme), AnyHashable($0.hardwareDeckStyle), AnyHashable($0.privacyLockEnabled)] }
            .combineLatest($isPrivacyLocked)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .dropFirst()
            // Both still hold their old value while they are being published.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cameraChanged() }
            .store(in: &subscriptions)
        // What the locked camera took while Privacy Lock was on waits in its folder until it is off.
        app.$settings
            .map(\.privacyLockEnabled)
            .combineLatest($isPrivacyLocked)
            .map { $0 || $1 }
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { _ in YapLockedCameraHandoff.importPending() }
            .store(in: &subscriptions)
        // The capture intent asks here. One that ran before this line is answered now.
        YapCameraLaunchRequests.shared.install { [weak self] in
            self?.openCamera(from: .intent, surface: YapCameraLaunchRequests.shared.requestedSurface)
        }
        // A sync that went through means the Mac is in reach: send what is waiting.
        app.sync.$state
            .map(\.lastSyncedAt)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] synced in
                guard synced != nil else { return }
                self?.mediaSync.uploadPendingSoon(after: 0.6, reason: .afterSync)
            }
            .store(in: &subscriptions)
        // Photos go to the Primary Sync Mac. When that is another Mac than it was, or none
        // (unpaired here, a token it no longer takes, another Mac made the primary), the
        // photos were sent to a Mac that is the primary no longer, and the next one may have
        // none of them. With several Macs paired Yap stays paired through that, so it is the
        // primary that is followed, not whether there is a pairing.
        //
        // What Privacy Lock hides of that Mac's covers is kept. `YapSyncManager` forgets
        // that together with the Vibes, when the user unpairs.
        primaryMacID = app.sync.state.primaryMac?.id
        app.sync.$state
            .map { $0.primaryMac?.id }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] primary in
                guard let self else { return }
                let previous = self.primaryMacID
                self.primaryMacID = primary
                guard self.mediaSync.primaryMacChanged(from: previous, to: primary) else { return }
                self.store.resetVisualMomentSync()
                self.reload()
            }
            .store(in: &subscriptions)
        // A dictation started elsewhere takes the microphone, and the caption's recording
        // with it. That dictation is not this one's to stop.
        app.$isDictating
            .filter { $0 }
            .sink { [weak self] _ in
                self?.voiceCaptionWasPreempted()
            }
            .store(in: &subscriptions)
        // Off the screen, no locked moment stays open. What is held stays held: Yap can go on
        // running there, for a meeting or a sync, and nobody is looking at Undo and Lock. Not
        // already as Yap stops being active: Face ID's own prompt does that.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.closeLockedMoments()
                // Yap may not get another turn.
                self.commitDeletion()
                self.holdExpiry.values.forEach { $0.cancel() }
                self.holdExpiry.removeAll()
                self.hold.leave()
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.finishProtecting()
                self?.reload()
                self?.resumeHolds()
                self?.copyWhatIsDue()
                self?.readPhotosLeftovers()
                self?.tellOfPhotosLeftovers()
            }
            .store(in: &subscriptions)
        #if DEBUG && targetEnvironment(simulator)
        YapSampleMoments.addIfAsked(to: app)
        #endif
    }

    /// A lock, blocks or a deletion that Yap was ended in the middle of: the photo from before is
    /// deleted, and the Mac is asked to drop its copy. So it is for every photo a Mac was sent that
    /// was called back since, or is held, locked or covered by now, whatever could be written down
    /// of that at the time.
    private func finishProtecting() {
        guard store.finishProtectingVisualMoments(hold: hold) else { return }
        yapLog(.app, "camera.protecting_finished", [:])
        reload()
        mediaSync.takeBackPending()
    }

    func reload() {
        let loaded = YapPendingMomentDeletion.visible(store.loadVisualMoments().reversed(), pending: pendingDeletion)
        if loaded != moments {
            // A photo that is gone (deleted, cleared, or removed to make room for a new
            // one) must not stay decoded in memory.
            for filename in YapVisualMoment.imageFilenames(removedFrom: moments, in: loaded) {
                images.forget(filename: filename)
            }
            moments = loaded
            revision += 1
            // Catch-Up in the Live Activity is made of the photos too.
            app?.refreshLiveActivity()
        }
    }

    // MARK: - The Locked Camera

    /// The user has changed how their camera looks or what it is set to: the locked camera is told.
    func cameraChanged() {
        YapLockedCameraHandoff.publishContext(meetingId: app?.activeMeeting?.id)
    }

    /// Puts into `context` how the user's own camera is drawn and set, for the locked camera. Nothing
    /// that is theirs to keep: not a recipe's name, not a look, which is made from a day's Vibes.
    func describeCamera(in context: inout YapCameraCaptureContext) {
        let defaults = UserDefaults.standard
        // Asked of the saved settings: with no telling, it is on.
        context.isPrivacyLocked = isLockedNow()
        context.selectedThemeID = app?.settings.cameraTheme ?? .default
        context.deckStyle = app?.settings.hardwareDeckStyle ?? .default
        context.opticsNatural = defaults.bool(forKey: YapCameraCraft.naturalKey)
        context.aspectRatio = defaults.string(forKey: YapCameraCraft.ratioKey).flatMap(YapCameraAspectRatio.init(rawValue:)) ?? .native
        // As Yap's own camera records: the sharpest there is.
        context.clipQuality = .uhd4K
    }

    // MARK: - Opening the Camera

    enum CameraSource: String {
        case ambientTab = "ambient_tab"
        case meetingsTab = "meetings_tab"
        case intent
        case link
        /// "Open Yap" in the locked camera.
        case lockedCamera = "locked_camera"
    }

    /// What the camera was opened for: a photo, or a clip, when it says how one is taken.
    private(set) var requestedMedia: YapCaptureMedia = .photo

    func openCamera(from source: CameraSource, media: YapCaptureMedia = .photo, surface: YapCameraSurface = .capture) {
        yapLog(.app, "camera.open", [
            "source": source.rawValue, "meeting": app?.activeMeeting != nil, "media": media.rawValue,
            "surface": surface.rawValue
        ])
        requestedMedia = media
        requestedSurface = surface
        isCameraPresented = true
    }

    /// Yap is using the microphone, or is about to: Ambient Listening, a meeting, a
    /// dictation, a voice caption, the keyboard's voice bridge keeping it warm. A clip
    /// taken now is the picture alone (`YapClipAudio`), so that it cannot take the
    /// microphone from any of them.
    var isMicrophoneInUse: Bool {
        guard let app else { return true }
        return app.isAmbientListening || app.activeMeeting != nil
            || app.isDictating || app.islandDictation != nil || captioningID != nil || app.chats.voice.isRecording
            || app.speechService.isEngineHot || app.speechService.isAmbientCapturing
    }

    /// The user has said that Yap may not use the microphone.
    var isMicrophoneDenied: Bool {
        [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    /// What a photo is, when there is no page in it to say so: a whiteboard while a meeting is
    /// being recorded, on this iPhone or on the Mac photos go to, and a moment otherwise.
    ///
    /// A whiteboard taken during the Mac's meeting is filed with that meeting there, and
    /// the Mac takes it with its Ambient Vault locked too: the vault holds an Ambient
    /// photo, not what was written down for a meeting. The Mac's meeting counts only when
    /// the photo will reach it (`effectiveRemoteSession`).
    var defaultKind: YapVisualMomentKind {
        captureDestination.isMeetingUnderWay ? .whiteboard : .ambientPhoto
    }

    var isMeetingActive: Bool {
        app?.activeMeeting != nil
    }

    // MARK: - Where a Photo Goes

    /// The Mac's session a photo taken now goes to, or `nil`: the Mac is recording and
    /// said so just now, it is the Primary Sync Mac, Privacy Lock is off and "Sync Visual
    /// Captures to Paired Mac" is on (`YapCaptureDestination.effectiveRemoteSession`).
    ///
    /// Everything the camera says or decides about the Mac goes by this and nothing else:
    /// the pill at the top, the line under "Saved", and `defaultKind`.
    var effectiveRemoteSession: YapRemoteMacSession? {
        guard let app else { return nil }
        return YapCaptureDestination.effectiveRemoteSession(
            app.remoteMacSession,
            primaryMacID: app.sync.state.primaryMac?.id,
            privacyLockEnabled: app.settings.privacyLockEnabled,
            mediaSyncEnabled: app.settings.syncVisualMediaToMac
        )
    }

    /// What is being recorded right now and so where a photo taken now ends up: on this
    /// iPhone, and on the Mac when the photo goes there.
    var captureDestination: YapCaptureDestination {
        guard let app else { return YapCaptureDestination() }
        return YapCaptureDestination(
            localMeetingTitle: app.activeMeeting?.title,
            isLocalAmbient: app.isAmbientListening,
            remoteSession: effectiveRemoteSession
        )
    }

    /// `Meeting & Mac Ambient`, `Ambient & Mac Meeting`, `Meeting`: the line under "Saved"
    /// for a photo of `kind` taken now. `nil` when nothing is being recorded anywhere.
    func captureDestinationLabel(for kind: YapVisualMomentKind) -> String? {
        captureDestination.label(for: kind)
    }

    /// `Meeting`, `Ambient`: the line under "Saved" for a clip of `kind` taken now. A
    /// clip stays on this iPhone, so the Mac is never named in it.
    func clipDestinationLabel(for kind: YapVisualMomentKind) -> String? {
        guard let app else { return nil }
        return YapCaptureDestination(
            localMeetingTitle: app.activeMeeting?.title,
            isLocalAmbient: app.isAmbientListening,
            remoteSession: nil
        ).label(for: kind)
    }

    // MARK: - Look

    /// The looks the lamp can be lit in: today's, and those of the last week. None under Privacy
    /// Lock, and none while "Day Look" is off.
    var looks: [YapLookRecipe] { looks(isPrivacyLocked: isPrivacyLocked) }

    private func looks(isPrivacyLocked: Bool) -> [YapLookRecipe] {
        guard let app else { return [] }
        return YapLookStrip.looks(
            days: app.vibes.snapshot.days, calendar: .current, isPrivacyLocked: isPrivacyLocked,
            rules: YapLookRules(app.settings)
        )
    }

    /// Leave to use a look, from the settings as they are saved now. `nil` under Privacy Lock.
    ///
    /// What the camera takes is kept by it as well: the same one later on means that the lock has not
    /// been on in between, neither here nor as saved by another process.
    func lookPermit() -> YapLookPermit? {
        guard app?.settings.privacyLockEnabled == false else { return nil }
        return store.lookPermit(locksSeen: locksSeen)
    }

    /// Privacy Lock is on, or there is no telling, as of now. Asked of the saved settings, by whatever
    /// shows, copies or changes a photo, as it does.
    func isLockedNow() -> Bool {
        app?.settings.privacyLockEnabled != false || !store.isPrivacyLockConfirmedOff()
    }

    /// Looks at Privacy Lock again: when the camera comes up, and whenever anything was saved, here or
    /// by Yap Keyboard.
    ///
    /// - Parameter enabled: the lock as the app has it, while its settings still hold the old one.
    func refreshPrivacyLock(enabled: Bool? = nil) {
        let isLocked = enabled ?? (app?.settings.privacyLockEnabled != false) || !store.isPrivacyLockConfirmedOff()
        guard isPrivacyLocked != isLocked else { return }
        isPrivacyLocked = isLocked
        guard isLocked else { return }
        images.forgetAll()
        commitDeletion()
    }

    /// The look for a photo or a clip, asked for as the shutter is pressed.
    func lookAtShutter() -> YapCaptureLook {
        let permit = lookPermit()
        return YapCaptureLook(permit == nil ? nil : chosenLook(), permit: permit)
    }

    /// With the lamp out it still has its day's, switched off, so that it can be turned on later.
    private func chosenLook() -> YapLookRecipe? {
        let looks = looks(isPrivacyLocked: false)
        let today = YapVibesDates.dayKey(for: Date(), calendar: .current)
        guard lookSelection == .original else { return lookSelection.look(in: looks, today: today) }
        return looks.first { $0.day == today }?.choosing(.off)
    }

    /// Shows a photo in its look, or as it was taken. Its file stays as it is either way.
    func setLook(_ id: UUID, _ choice: YapLookChoice?) {
        guard moment(id)?.look != nil, !isLockedNow() else { return }
        change(id) { $0.look?.choice = choice }
        mediaSync.uploadPendingSoon(reason: .afterEdit)
    }

    // MARK: - Capture

    /// Stores what the camera just took and returns the new moment, already in the timeline.
    /// Its text is read afterwards and arrives through `moments`. `nil` when the data is
    /// not a photo or could not be written.
    ///
    /// - Parameter capturedAt: when the photo was taken, for one that was not taken just
    ///   now: a photo from the locked camera is brought in the next time Yap runs, and
    ///   belongs in the timeline where it was taken. `nil` is now.
    /// - Parameter meetingId: the meeting the photo was taken in, for one that says so
    ///   itself: a photo from the locked camera names the meeting that was being recorded
    ///   as it was taken, and stays that meeting's when it is brought in after the meeting
    ///   has ended. `nil` is the meeting being recorded now, if any.
    /// - Parameter flattensPage: look for a page in it, and lay it flat. The original is kept
    ///   beside it. `nil` looks for one in a whiteboard or a slide, and nowhere else.
    /// - Parameter subject: what it is of, when the caller knows.
    /// - Parameter shutterLook: its look, from the moment the shutter was pressed. `nil` is now, and
    ///   none for a photo that was not taken just now.
    /// - Parameter capturedWhileLocked: it is from the locked camera, and says so for good.
    /// - Parameter isFromLibrary: it is in the user's photo library already (`importFromLibrary`),
    ///   and is never copied to it, whatever "Save Snaps to Photos" says.
    /// Returns `nil`, with nothing kept, under Privacy Lock.
    ///
    /// - Parameter undoFor: how long "Saved · Undo · Lock" will be up for it. The photo goes
    ///   nowhere until `releaseCapture`. `nil`, for a photo with no pill, holds nothing.
    @discardableResult
    func capture(
        photoData: Data,
        kind requestedKind: YapVisualMomentKind,
        useAsDayCover: Bool = false,
        capturedAt: Date? = nil,
        meetingId recordedMeetingId: UUID? = nil,
        flattensPage: Bool? = nil,
        subject knownSubject: YapVisualSubject? = nil,
        look shutterLook: YapCaptureLook? = nil,
        capturedWhileLocked: Bool = false,
        isFromLibrary: Bool = false,
        sharedBy: String? = nil,
        undoFor: TimeInterval? = nil
    ) async -> YapVisualMoment? {
        guard !isLockedNow() else { return nil }
        let startedAt = Date()
        let looksForPage = flattensPage ?? requestedKind.isMeetingMaterial
        // What is kept on Scan was there to be read. As the lamp is while the shutter is pressed.
        let subject = knownSubject
            ?? (capturedAt == nil && !isFromLibrary && isCameraPresented && requestedSurface == .scan ? .document : nil)
        let look = shutterLook ?? (capturedAt == nil ? lookAtShutter() : .unattested)
        let meetingId = YapCaptureAttribution.meetingId(recorded: recordedMeetingId, active: app?.activeMeeting?.id)
        // "Save Snaps to Photos" is settled now, as the shutter is pressed, and not once
        // the photo has been prepared: Privacy Lock coming on in between calls the copy
        // off for good, even when the lock is off again by the time the photo is ready.
        let photoSave = isFromLibrary ? nil : beginPhotoSave()
        let prepared = await Task.detached(priority: .userInitiated) {
            await Self.prepare(photoData, looksForPage: looksForPage)
        }.value
        guard let prepared else {
            abandonPhotoSave(photoSave)
            yapLog(.app, "camera.capture_failed", ["kind": requestedKind.rawValue, "stage": "prepare"])
            return nil
        }
        // Privacy Lock came on while the photo was being prepared: nothing is kept. One from the locked
        // camera is still in its folder, and comes in once the lock is off.
        guard !isLockedNow() else {
            abandonPhotoSave(photoSave)
            yapLog(.app, "camera.capture_failed", ["kind": requestedKind.rawValue, "stage": "locked"])
            return nil
        }
        let photo = prepared.photo
        let palette = prepared.palette
        // A page says what it is by its shape. Without one the photo is what it was taken as.
        let kind = YapCaptureKindPolicy.kind(
            pageAspect: prepared.original == nil ? nil : Double(photo.pixelWidth) / Double(max(1, photo.pixelHeight)),
            ordinary: requestedKind
        )

        let moment = YapVisualMoment(
            capturedAt: capturedAt ?? startedAt,
            kind: kind,
            meetingId: meetingId,
            useAsDayCover: useAsDayCover || kind == .dayCover,
            dominantPalette: palette,
            page: prepared.quad.map { YapVisualPage(quad: $0, otherFilename: YapVisualMoment.imageFilename(for: UUID())) },
            // Asked again here: Privacy Lock may have come on while the photo was being prepared.
            look: look.look(under: lookPermit()),
            subject: subject,
            capturedWhileLocked: capturedWhileLocked,
            sharedBy: sharedBy
        )
        // Before it is in the store, where a pass that is running would find it.
        if let undoFor { holdCapture(moment.id, for: undoFor) }
        guard store.addVisualMoment(moment, jpegData: photo.jpegData, otherJPEG: prepared.original?.jpegData) else {
            abandonPhotoSave(photoSave)
            dropHold(moment.id)
            yapLog(.app, "camera.capture_failed", ["kind": kind.rawValue, "stage": "store"])
            return nil
        }
        reload()
        // Sizes and timings only.
        yapLog(.app, "camera.captured", [
            "kind": kind.rawValue,
            "bytes": photo.jpegData.count,
            "width": photo.pixelWidth,
            "height": photo.pixelHeight,
            "cover": moment.useAsDayCover,
            "flattened": moment.page != nil,
            "meeting": meetingId != nil,
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])

        // "Save Snaps to Photos": a copy in the Photos library as well, when this photo
        // was given a ticket for one as it was taken. The ticket is asked again at every
        // step of the save, and is no good any more if Privacy Lock came on meanwhile. While
        // its pill is up the ticket only waits: `releaseCapture` makes the copy.
        if let photoSave {
            momentPhotoSaves.take(photoSave, for: moment.id)
            if !hold.isHeld(moment.id) {
                saveToPhotos(jpegData: photo.jpegData, of: moment, ticket: photoSave)
            }
        }

        // "Automatic Text Recognition" off: the photo is kept as it is, unread.
        if kind.readsText, app?.settings.visualCaptureAutoOCR ?? true {
            readText(of: moment, jpegData: photo.jpegData)
        } else {
            mediaSync.uploadPendingSoon(after: Self.uploadDelayAfterCapture, reason: .afterCapture)
        }
        return moment
    }

    /// Takes in a photo from the user's library, picked in the system's photo picker. It is kept
    /// like one that was just taken: upright, small, without where and when it was taken in it, read
    /// by Vision, and sent to the paired Mac when photos are.
    ///
    /// It is never copied back to Photos, and has no look: the day's is for what the camera sees.
    ///
    /// - Parameter capturedAt: `nil` is now. The day it is added to is the one it is looked for on.
    @discardableResult
    func importFromLibrary(
        photoData: Data, kind: YapVisualMomentKind = .ambientPhoto, capturedAt: Date? = nil, undoFor: TimeInterval? = nil
    ) async -> YapVisualMoment? {
        guard YapLibraryImport.accepts(byteCount: photoData.count) else {
            yapLog(.app, "camera.capture_failed", ["kind": kind.rawValue, "stage": "size", "bytes": photoData.count])
            return nil
        }
        return await capture(
            photoData: photoData, kind: kind, capturedAt: capturedAt, look: .unattested, isFromLibrary: true, undoFor: undoFor
        )
    }

    /// A photo ready to be kept.
    private struct PreparedPhoto: Sendable {
        /// The flat page, or the photo when there is no page in it.
        var photo: YapVisualImageProcessor.Prepared
        /// The photo with the page in it. `nil` when there is none.
        var original: YapVisualImageProcessor.Prepared?
        var quad: YapPageQuad?
        var palette: YapVibesPalette?
    }

    private nonisolated static func prepare(_ photoData: Data, looksForPage: Bool) async -> PreparedPhoto? {
        guard let original = YapVisualImageProcessor.prepare(imageData: photoData) else { return nil }
        // From the camera's own file and not from what is kept: the page is a part of it.
        if looksForPage, let still = YapVisualImageProcessor.decode(photoData, maxPixel: YapPageVision.workingEdge),
           let quad = await YapPageVision.page(in: still), let flat = YapPageVision.flatten(still, to: quad),
           let page = YapVisualImageProcessor.prepare(cgImage: flat) {
            return PreparedPhoto(
                photo: page, original: original, quad: quad,
                palette: YapVisualImageProcessor.palette(jpegData: page.jpegData)
            )
        }
        return PreparedPhoto(photo: original, palette: YapVisualImageProcessor.palette(jpegData: original.jpegData))
    }

    /// Takes in a clip from the locked camera. Copied and not moved: its folder is the
    /// system's, and the file is deleted there once this has it.
    private func takeIn(lockedClip url: URL, _ file: YapLockedCaptureFile) async -> Bool {
        // From before it is read: a lock that comes on from here on keeps the clip in its folder.
        guard !isLockedNow(), let permit = lookPermit() else { return false }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("yap-clip-\(UUID().uuidString).mov")
        let isCopied = await Task.detached(priority: .utility) {
            (try? FileManager.default.copyItem(at: url, to: copy)) != nil
        }.value
        guard isCopied else { return false }
        return await capture(
            clip: YapRecordedClip(url: copy, startedAt: file.capturedAt, hasAudio: false),
            kind: file.kind, meetingId: file.meetingId, look: file.shutterLook, capturedWhileLocked: file.capturedWhileLocked,
            permit: permit
        ) != nil
    }

    // MARK: - While the Pill Is Up

    /// What Yap was holding when it was last ended is held still. Asked again for as long as it
    /// cannot be read, which is until the iPhone has been unlocked once, or what is held now
    /// cannot be written. Nothing goes until both are done.
    private func readHold() {
        guard hold.isBlocked else { return }
        keepHold()
    }

    /// Reads and writes the hold (`YapMomentPhotoSaves.keep`). When it cannot be written, whatever
    /// is on its way to Photos or to the Mac is called off here and now, and the gate lets nothing
    /// more through until it has been.
    private func keepHold() {
        let before = hold.record
        var next = hold
        let calledOff = momentPhotoSaves.keep(&next, in: store, isUnlocked: UIApplication.shared.isProtectedDataAvailable)
        isKeepingHold = true
        hold = next
        isKeepingHold = false
        guard hold.record != before else { return }
        if hold.record == .unsaved {
            calledOff.forEach { stopPhotoSave($0) }
            mediaSync.callBackAll()
            yapLog(.app, "camera.hold_not_saved", ["held": hold.ids.count, "copies": calledOff.count])
        }
        guard !hold.isBlocked else { return }
        let lost = hold.ids.filter { hold.reason($0) == .recordLost }.count
        if lost > 0 { yapLog(.app, "camera.hold_record_lost", ["held": lost]) }
        // What is held is known now, and what a Mac has of it is to be taken back.
        finishProtecting()
        // What was due meanwhile, and held by nothing else, goes now.
        copyWhatIsDue()
        mediaSync.uploadPendingSoon(after: 0.3, reason: .afterCapture)
    }

    /// The user has made room, or thinks so. Whether what is held is written down now.
    func keepHoldAgain() -> Bool {
        readHold()
        return !hold.isBlocked
    }

    /// "Saved · Undo · Lock" is up for `id`. It goes nowhere until `releaseCapture`, or until
    /// its time is up should nobody say so. That time only passes while Yap is on the screen.
    func holdCapture(_ id: UUID, for duration: TimeInterval) {
        if UIApplication.shared.applicationState == .active { resumeHolds() }
        hold.hold(id, for: duration)
        guard !hold.isAway else { return }
        expireHold(id, after: duration + YapCaptureHold.slack)
    }

    /// The photo was opened from its pill: held until its page is closed, however long that is.
    func holdOpenCapture(_ id: UUID) {
        holdExpiry.removeValue(forKey: id)?.cancel()
        hold.holdOpen(id)
    }

    private func expireHold(_ id: UUID, after seconds: TimeInterval) {
        holdExpiry[id]?.cancel()
        holdExpiry[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.releaseCapture(id)
        }
    }

    /// Yap is in front of the user again, and the pills go on where they were.
    private func resumeHolds() {
        readHold()
        guard hold.isAway else { return }
        for (id, left) in hold.comeBack() { expireHold(id, after: left) }
    }

    /// The pill is gone, or the page that was opened from it: the photo goes to the Mac, and to
    /// Photos when it was to be copied there. Not while something else holds it, and never while
    /// Yap is off the screen.
    func releaseCapture(_ id: UUID) {
        guard hold.release(id) else { return }
        holdExpiry.removeValue(forKey: id)?.cancel()
        sendOff(id)
    }

    /// Blocks are being placed on it. Whatever else asks, it does not go without them, and what
    /// is on its way without them, to Photos or to the Mac, is called off here and now. A copy
    /// that may have reached the Mac all the same is taken back with the blocks.
    func beginEditing(_ id: UUID) {
        var next = hold
        stopPhotoSave(next.beginEditing(id, callingOff: &momentPhotoSaves))
        hold = next
        mediaSync.callBack(id)
    }

    /// The blocks are on, or were given up.
    func endEditing(_ id: UUID) {
        guard hold.endEditing(id) else { return }
        sendOff(id)
    }

    /// The user's word on a photo that waits for it (`YapCaptureHold.Reason`): it may go as it is.
    func sendAsItIs(_ id: UUID) {
        guard hold.letGo(id) else { return }
        sendOff(id)
    }

    /// The same for all that waits because what was held could not be made out.
    func sendAllThatWereLostTrackOf() {
        hold.letGoOfLost().forEach(sendOff)
    }

    /// Undone, deleted or locked: it is not held any more, and does not go either.
    private func dropHold(_ id: UUID) {
        holdExpiry.removeValue(forKey: id)?.cancel()
        hold.drop(id)
    }

    /// To Photos and to the Mac. As it is now: one that was covered meanwhile goes with its
    /// blocks, and one that was locked or undone does not go.
    private func sendOff(_ id: UUID) {
        // That it is let go of could not be written down: it goes once it is (`keepHold`).
        guard !hold.isHeld(id) else { return }
        copyToPhotos(id)
        mediaSync.uploadPendingSoon(after: 0.3, reason: .afterCapture)
    }

    /// Every copy to Photos that waited for something to be written down: the hold, or that it is
    /// about to be made.
    private func copyWhatIsDue() {
        for id in momentPhotoSaves.ids where !hold.isHeld(id) { copyToPhotos(id) }
    }

    /// Makes the copy to Photos the photo has a ticket for, unless it is being made.
    private func copyToPhotos(_ id: UUID) {
        guard let ticket = momentPhotoSaves.ticket(for: id), photoSaveTasks[ticket] == nil else { return }
        if let current = moment(id), !current.isLocked, !current.isVideo,
           let jpeg = store.visualMomentImageData(for: current) {
            saveToPhotos(jpegData: jpeg, of: current, ticket: ticket)
        } else {
            cancelPhotoSave(of: id)
        }
    }

    /// Calls the copy to Photos off, when it has not been made yet: the gate no longer knows the
    /// ticket, and the save makes no request to the Photos library at whichever step it is. One
    /// whose request the library has by then takes the photo out again (`addToPhotos`).
    private func cancelPhotoSave(of id: UUID) {
        guard let ticket = momentPhotoSaves.callOff(id) else { return }
        photoSaveTasks.removeValue(forKey: ticket)?.cancel()
    }

    /// The photo is about to be locked: a copy that is under way has it as it was, and is called
    /// off before anything else. Returns whether one was under way. The version that comes has a
    /// ticket of its own, which nothing uses yet.
    private func supersedePhotoSave(of id: UUID) -> Bool {
        stopPhotoSave(momentPhotoSaves.supersede(id))
    }

    /// The save under a ticket that was called off. Returns whether it was running.
    @discardableResult
    private func stopPhotoSave(_ ticket: YapPhotoSaveGate.Ticket?) -> Bool {
        guard let ticket, let task = photoSaveTasks.removeValue(forKey: ticket) else { return false }
        task.cancel()
        return true
    }

    /// Stores the clip the camera just recorded and returns the new moment, already in
    /// the timeline. Its first frame is its photo; the text in that frame is read
    /// afterwards, as a photo's is. `nil` when the file is not a clip or could not be
    /// kept, and then nothing of it is left behind.
    ///
    /// The clip is not sent to the Mac and not copied to Photos: it stays in Yap.
    ///
    /// - Parameter recordedMeetingId: the meeting that was being recorded as the clip
    ///   began. The clip is that meeting's, also when it has been stopped since.
    /// - Parameter shutterLook: its look, from the moment it began. `nil` is now.
    /// - Parameter permit: `lookPermit()` from before the clip began. The clip is deleted when Privacy
    ///   Lock was on at any time from then until it is stored. The locked camera cannot tell, and a
    ///   clip of its has the one from when it is taken in.
    @discardableResult
    func capture(
        clip: YapRecordedClip,
        kind requestedKind: YapVisualMomentKind,
        meetingId recordedMeetingId: UUID? = nil,
        look shutterLook: YapCaptureLook? = nil,
        capturedWhileLocked: Bool = false,
        sharedBy: String? = nil,
        permit: YapLookPermit?
    ) async -> YapVisualMoment? {
        let look = shutterLook ?? lookAtShutter()
        // A day's cover is a picture, and the Mac's cover of the day is a photo it was
        // sent. A clip taken with Cover selected is a moment.
        let kind = Self.clipKind(for: requestedKind)
        let startedAt = Date()
        let meetingId = YapCaptureAttribution.meetingId(recorded: recordedMeetingId, active: app?.activeMeeting?.id)
        var read = await YapVisualVideoProcessor.prepare(movieAt: clip.url)
        if read == nil, UIApplication.shared.applicationState != .active {
            // The lock button ended the clip, and in the background iOS may refuse to decode
            // its first frame. The clip is whole: it is read again once Yap is back.
            yapLog(.app, "camera.clip_waits", ["kind": kind.rawValue])
            while UIApplication.shared.applicationState != .active {
                guard await YapPolling.pause(0.5) else { break }
            }
            read = await YapVisualVideoProcessor.prepare(movieAt: clip.url)
        }
        guard let prepared = read else {
            try? FileManager.default.removeItem(at: clip.url)
            yapLog(.app, "camera.capture_failed", ["kind": kind.rawValue, "stage": "prepare", "video": true])
            return nil
        }
        // Reading it can take until Yap is back on screen. Privacy Lock can have come on since it
        // began, and have gone off again.
        guard let permit, lookPermit() == permit else {
            try? FileManager.default.removeItem(at: clip.url)
            yapLog(.app, "camera.clip_discarded", ["kind": kind.rawValue])
            return nil
        }
        let id = UUID()
        let moment = YapVisualMoment(
            id: id,
            capturedAt: clip.startedAt,
            kind: kind,
            meetingId: meetingId,
            dominantPalette: prepared.palette,
            video: YapVisualVideo(
                filename: YapVisualVideo.filename(for: id),
                durationSeconds: prepared.durationSeconds,
                pixelWidth: prepared.pixelWidth,
                pixelHeight: prepared.pixelHeight,
                hasAudio: clip.hasAudio,
                byteCount: prepared.byteCount
            ),
            // The day's look, leaning to the room it was filmed in. None when Privacy Lock was on at
            // any time since it began.
            look: look.look(under: lookPermit()).map {
                YapRoomLook.recipe($0, liveliness: YapLookStrip.liveliness(
                    turns: app?.turns ?? [], from: clip.startedAt, seconds: prepared.durationSeconds
                ))
            },
            capturedWhileLocked: capturedWhileLocked,
            sharedBy: sharedBy
        )
        guard store.addVisualMoment(moment, posterJPEG: prepared.poster.jpegData, movieAt: clip.url) else {
            yapLog(.app, "camera.capture_failed", ["kind": kind.rawValue, "stage": "store", "video": true])
            return nil
        }
        // Yap Keyboard can have saved the lock while the clip was being written. It is nowhere but
        // here, so that deleting it here is all there is to do.
        guard lookPermit() == permit else {
            let isDeleted = store.deleteVisualMoment(id: id)
            reload()
            yapLog(.app, "camera.clip_discarded", ["kind": kind.rawValue, "stored": !isDeleted])
            return nil
        }
        reload()
        // Sizes and timings only.
        yapLog(.app, "camera.captured", [
            "kind": kind.rawValue,
            "video": true,
            "bytes": prepared.byteCount,
            "seconds": Int(prepared.durationSeconds.rounded()),
            "width": prepared.pixelWidth,
            "height": prepared.pixelHeight,
            "sound": clip.hasAudio,
            "meeting": meetingId != nil,
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])
        if kind.readsText, app?.settings.visualCaptureAutoOCR ?? true {
            readText(of: moment, jpegData: prepared.poster.jpegData)
        }
        return moment
    }

    /// What a clip taken in a mode is kept as: the mode's own kind, except that a clip
    /// is never a day's cover.
    static func clipKind(for kind: YapVisualMomentKind) -> YapVisualMomentKind {
        kind == .dayCover ? .ambientPhoto : kind
    }

    /// How long a new photo waits before it goes to the Mac: long enough for an Undo right
    /// after the shutter to keep it from being sent at all, and short enough that it is
    /// on the Mac by the time anyone looks there.
    static let uploadDelayAfterCapture: TimeInterval = YapCaptureUndo.uploadDelay

    // MARK: - Undo

    /// Takes back the photo that was just taken, from "Undo" in the camera.
    ///
    /// A caption being dictated for it is dropped, and so is its copy to Photos when that
    /// has not been made yet. The photo is deleted here like any other, which takes it
    /// back from the Mac too when it has gone there or is on its way (`delete`). While the
    /// pill is up nothing was sent, and nothing is asked of the Mac.
    ///
    /// Returns whether it is gone.
    func undoCapture(_ moment: YapVisualMoment) -> Bool {
        // Calls the copy to Photos off, and drops the hold.
        guard remove(moment) else { return false }
        yapLog(.app, "camera.undone", ["kind": moment.kind.rawValue])
        return true
    }

    // MARK: - Save Snaps to Photos

    /// The ticket for copying the photo being taken to Photos, or `nil` when it is not to
    /// be copied: the switch is off, or Privacy Lock is on, when a photo taken in Yap stays
    /// in Yap. Both are asked of the app's settings and of the saved ones.
    private func beginPhotoSave() -> YapPhotoSaveGate.Ticket? {
        guard let settings = app?.settings, YapPhotosSavePolicy.refusal(for: settings) == nil else {
            return nil
        }
        return photoSaves.begin()
    }

    /// The photo was never stored, so there is nothing to copy.
    private func abandonPhotoSave(_ ticket: YapPhotoSaveGate.Ticket?) {
        guard let ticket else { return }
        photoSaves.finish(ticket)
    }

    /// The switch in Settings: Privacy Lock goes on or off, and `save` writes the setting.
    ///
    /// Turning it on, the gate is locked out, every copy to Photos that is under way is
    /// called off and the setting is written, as one step that no copy can make its
    /// request to the Photos library in the middle of. One that is waiting on the
    /// permission prompt, or on the Photos library, finds this out at its next step and
    /// stops there. Turning the lock off again does not bring it back.
    func setPrivacyLock(_ enabled: Bool, saving save: () -> Void) {
        if enabled { locksSeen += 1 }
        let cancelled = photoSaves.setPrivacyLock(enabled, write: save)
        if enabled {
            dropPhotoSaveTasks(cancelled: cancelled)
            // Nothing that was decoded stays in memory, and nothing that was deleted waits for an
            // Undo nobody can see.
            images.forgetAll()
            commitDeletion()
        }
        refreshPrivacyLock(enabled: enabled)
    }

    /// Privacy Lock is on or off now, however that came about. The setting is saved
    /// already.
    private func privacyLockChanged(to enabled: Bool) {
        setPrivacyLock(enabled, saving: {})
    }

    private func dropPhotoSaveTasks(cancelled: Int) {
        for task in photoSaveTasks.values {
            task.cancel()
        }
        photoSaveTasks.removeAll()
        momentPhotoSaves.removeAll()
        if cancelled > 0 {
            yapLog(.app, "camera.photos_save_cancelled", ["count": cancelled])
        }
    }

    /// Adds the photo to the Photos library. iOS asks for permission to add, and only to
    /// add, the first time; turned down, the photo is in Yap all the same.
    private func saveToPhotos(jpegData: Data, of moment: YapVisualMoment, ticket: YapPhotoSaveGate.Ticket) {
        let gate = photoSaves
        let store = store
        let id = moment.id
        let kind = moment.kind.rawValue
        photoSaveTasks[ticket] = Task.detached(priority: .utility) { [weak self] in
            let end = await Self.addToPhotos(.photo(jpegData), of: id, gate: gate, ticket: ticket, store: store)
            // One that is still due keeps its ticket, for another try (`copyWhatIsDue`).
            if !end.isDue { gate.finish(ticket) }
            yapLog(.app, "camera.photos_save", [
                "kind": kind, "saved": end.why == nil, "why": end.why, "left_in_photos": end.leftover != nil,
                "written": end.unsaved == nil && !end.isDue
            ])
            await self?.photoSaveEnded(ticket, end)
        }
    }

    /// "Save to Photos": this one photo or clip, as it is shown, because the user asked for it. In its
    /// look when it has one that is on, and with its blocks.
    ///
    /// It goes the way the automatic copy goes, and is called off by the same things. Only the
    /// switch for the automatic one has no say in it.
    func saveToPhotos(_ moment: YapVisualMoment) async -> YapPhotosSaveOutcome {
        guard !isLockedNow() else { return .refusedByPrivacyLock }
        guard let current = self.moment(moment.id), access.allows(current), !hold.isEditing(current.id) else { return .failed }
        // Its copy is on its way already, and one is enough.
        if momentPhotoSaves.ticket(for: current.id) != nil { return .saved }
        guard let ticket = photoSaves.beginExplicit() else { return .refusedByPrivacyLock }
        momentPhotoSaves.take(ticket, for: current.id)
        let gate = photoSaves, store = store, access = access
        let look = current.isVideo ? nil : current.drawnLook(YapLookSwitches.shared.rules, words: words(of: current))
        let work = Task.detached(priority: .userInitiated) { () -> YapPhotosCopyEnd in
            // Kept for as long as the library reads it, and deleted with this.
            var staged: YapStagedMoment?
            defer { staged?.remove() }
            let what: PhotosResource
            if current.isVideo {
                staged = store.stageVisualMoment(current, access: access)
                guard let staged else { return YapPhotosCopyEnd(why: "unreadable") }
                what = .clip(staged.url)
            } else {
                guard let data = YapMomentExport.jpeg(of: current, in: look, access: access, store: store) else {
                    return YapPhotosCopyEnd(why: "unreadable")
                }
                what = .photo(data)
            }
            return await Self.addToPhotos(what, of: current.id, gate: gate, ticket: ticket, store: store)
        }
        photoSaveTasks[ticket] = Task {
            await withTaskCancellationHandler { _ = await work.value } onCancel: { work.cancel() }
        }
        var end = await work.value
        // One that could not be written down is not tried again by itself: the user is told.
        end.isDue = false
        gate.finish(ticket)
        photoSaveEnded(ticket, end)
        yapLog(.app, "camera.photos_save", [
            "kind": current.kind.rawValue, "video": current.isVideo, "asked": true, "saved": end.why == nil, "why": end.why,
            "left_in_photos": end.leftover != nil
        ])
        switch end.why {
        case nil: return .saved
        case "permission": return .noPermission
        default: return isLockedNow() ? .refusedByPrivacyLock : .failed
        }
    }

    /// "Save to Photos" for a card (`YapDayCards`). It goes the way a photo's own copy goes, and Privacy
    /// Lock calls it off the same way, up to the very change in the library.
    func saveToPhotos(card png: Data) async -> YapPhotosSaveOutcome {
        guard !isLockedNow(), let ticket = photoSaves.beginExplicit() else { return .refusedByPrivacyLock }
        let gate = photoSaves, store = store
        // A card is of no one photo: whatever is noted of its copy names none.
        let work = Task.detached(priority: .userInitiated) {
            await Self.addToPhotos(.photo(png), of: UUID(), gate: gate, ticket: ticket, store: store)
        }
        photoSaveTasks[ticket] = Task {
            await withTaskCancellationHandler { _ = await work.value } onCancel: { work.cancel() }
        }
        var end = await work.value
        end.isDue = false
        gate.finish(ticket)
        photoSaveEnded(ticket, end)
        switch end.why {
        case nil: return .saved
        case "permission": return .noPermission
        default: return isLockedNow() ? .refusedByPrivacyLock : .failed
        }
    }

    private func photoSaveEnded(_ ticket: YapPhotoSaveGate.Ticket, _ end: YapPhotosCopyEnd) {
        photoSaveTasks[ticket] = nil
        if !end.isDue { momentPhotoSaves.ended(ticket) }
        if let leftover = end.leftover {
            // Told of at once, whether or not it could be written down.
            if !photosLeftovers.contains(where: { $0.id == leftover.id }) { photosLeftovers.append(leftover) }
            tellOfPhotosLeftovers()
        }
        if let unsaved = end.unsaved { keepPhotosCopy(unsaved) }
    }

    /// Writes down what is to be known of a copy, or has it wait for the next time.
    private func keepPhotosCopy(_ record: YapPhotosCopyRecord) {
        unsavedPhotosCopies[record.id] = store.keepPhotosCopy(record) ? nil : record
    }

    /// Tries again what could not be written down, and takes in what could not be read before.
    private func readPhotosLeftovers() {
        unsavedPhotosCopies.values.forEach(keepPhotosCopy)
        let known = Set(photosLeftovers.map(\.id)).union(unsavedPhotosCopies.keys)
        photosLeftovers += store.photosLeftovers().filter { !known.contains($0.id) }
    }

    /// The save itself. Privacy Lock can come on during either of its two waits, so the
    /// gate is asked before iOS is asked for permission and before the change is handed to
    /// the Photos library (`YapSharedStore.savePhotosCopy`), to stop early. What decides is
    /// the third time, inside the library's change block, the last moment the photo can
    /// still be kept back: there the
    /// gate is asked and the request is made in one step under the gate's lock
    /// (`performIfAuthorized`), the lock that turning Privacy Lock on takes. So the
    /// request is made before the lock came on or it is not made. The same goes for blocks being
    /// placed on the photo, for locking or deleting it, and for a hold that cannot be written.
    ///
    /// The library then takes a moment to save it, which nothing can stop. Whatever called the copy
    /// off meanwhile is found out right after (`requestEnded`), and the copy is taken out again. That
    /// it may be there is on disk from before the library is asked: Yap can be ended at any point.
    private nonisolated static func addToPhotos(
        _ what: PhotosResource,
        of momentID: UUID,
        gate: YapPhotoSaveGate,
        ticket: YapPhotoSaveGate.Ticket,
        store: YapSharedStore
    ) async -> YapPhotosCopyEnd {
        if let refusal = gate.refusal(for: ticket) {
            return YapPhotosCopyEnd(why: refusal.rawValue)
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return YapPhotosCopyEnd(why: "permission")
        }
        return await store.savePhotosCopy(of: momentID, under: ticket, at: gate, save: { ask in
            try await PHPhotoLibrary.shared().performChanges {
                ask {
                    let request = PHAssetCreationRequest.forAsset()
                    switch what {
                    case .photo(let data): request.addResource(with: .photo, data: data, options: nil)
                    case .clip(let copy): request.addResource(with: .video, fileURL: copy, options: nil)
                    }
                    return request.placeholderForCreatedAsset?.localIdentifier
                }
            }
        }, takeOut: takeOutOfPhotos)
    }

    /// What the library is given. A clip is a copy, never the file Yap keeps.
    private enum PhotosResource: Sendable {
        case photo(Data)
        case clip(URL)
    }

    /// Deletes one photo from the library. Returns whether it is gone.
    ///
    /// iOS lets only an app that may read the library delete from it, one it added itself included.
    /// Yap asks to add and nothing more, and does not ask for more here: it looks whether it may,
    /// which prompts for nothing, and where it may not the user is told instead.
    private nonisolated static func takeOutOfPhotos(_ assetID: String?) async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard let assetID, status == .authorized || status == .limited else { return false }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard assets.count > 0 else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            return true
        } catch {
            return false
        }
    }

    /// Says once of each copy that stayed in Photos that it is there, over whatever is on the
    /// screen: the editor its photo is open in, the camera, or the timeline it was deleted from.
    private func tellOfPhotosLeftovers() {
        guard leftoverAlert == nil, photosLeftovers.contains(where: { !$0.isSeen }) else { return }
        leftoverAlert = Task { @MainActor [weak self] in
            defer { self?.leftoverAlert = nil }
            // A page or a menu that is on its way in or out takes nothing over it: a little later.
            // Off the screen it waits for Yap to be back, which asks here again.
            while await YapPolling.pause(0.5), UIApplication.shared.applicationState != .background {
                if self?.presentPhotosLeftovers() != false { return }
            }
        }
    }

    /// Returns whether it is up.
    private func presentPhotosLeftovers() -> Bool {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
        guard var top = window?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        guard !(top is UIAlertController), !top.isBeingPresented, !top.isBeingDismissed else { return false }
        let unseen = photosLeftovers.filter { !$0.isSeen }
        guard !unseen.isEmpty else { return true }
        let alert = UIAlertController(
            title: YapPhotosLeftover.title(for: unseen), message: YapPhotosLeftover.message(for: unseen), preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.sawPhotosLeftovers(Set(unseen.map(\.id)))
        })
        top.present(alert, animated: true)
        return true
    }

    /// The user has been told of these. One whose photo is here still says so on its page, until the
    /// user says it is gone (`forgetPhotosLeftovers`).
    private func sawPhotosLeftovers(_ ids: Set<UUID>) {
        for var leftover in photosLeftovers where ids.contains(leftover.id) {
            leftover.isSeen = true
            changePhotosLeftover(leftover.id, to: moment(leftover.momentID) == nil ? nil : leftover)
        }
    }

    /// The user says the copies of this photo are gone from Photos.
    func forgetPhotosLeftovers(of id: UUID) {
        for leftover in photosLeftovers where leftover.momentID == id { changePhotosLeftover(leftover.id, to: nil) }
    }

    /// Here and on disk.
    private func changePhotosLeftover(_ id: UUID, to leftover: YapPhotosLeftover?) {
        photosLeftovers = photosLeftovers.compactMap { $0.id == id ? leftover : $0 }
        keepPhotosCopy(YapPhotosCopyRecord(id: id, leftover: leftover))
    }

    /// Reads the photo's text with Apple Vision, away from the main thread.
    private func readText(of moment: YapVisualMoment, jpegData: Data) {
        readingIDs.insert(moment.id)
        let startedAt = Date()
        Task { @MainActor [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                YapVisualTextRecognizer.recognizeText(jpegData: jpegData)
            }.value
            guard let self else { return }
            self.readingIDs.remove(moment.id)
            yapLog(.app, "camera.ocr", [
                "kind": moment.kind.rawValue,
                "ocr_chars": text?.count ?? 0,
                "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
            ])
            // Undone while it was being read: there is nothing left to add the text to.
            guard let current = self.moment(moment.id) else { return }
            if let text, current.redaction == moment.redaction {
                if current.isLocked {
                    // Locked meanwhile: the text goes where the rest of it is.
                    self.amendLockedWords(moment.id) { $0.ocrText = text }
                } else {
                    self.change(moment.id) { $0.ocrText = text }
                }
            }
            // Text that was read before the blocks went on has what is under them in it, and is
            // dropped.
            self.mediaSync.uploadPendingSoon(after: Self.uploadDelayAfterCapture, reason: .afterCapture)
        }
    }

    // MARK: - Changing a Moment

    /// Changes a moment, then brings Catch-Up, Vibes and the Mac up to date with it.
    private func change(_ id: UUID, _ edit: (inout YapVisualMoment) -> Void) {
        guard store.updateVisualMoment(id: id, edit) != nil else { return }
        reload()
        app?.refreshCatchUp()
    }

    /// A cover is a photo, and not one behind a lock. Whatever was made one can stop being it.
    func setDayCover(_ moment: YapVisualMoment, _ isCover: Bool) {
        guard !isLockedNow() else { return }
        // As it is now: it may have been locked since the menu was opened.
        let current = self.moment(moment.id) ?? moment
        guard !isCover || (!current.isLocked && !current.isVideo) else { return }
        change(moment.id) { $0.useAsDayCover = isCover }
        yapLog(.app, "camera.cover", ["on": isCover, "kind": moment.kind.rawValue])
        mediaSync.uploadPendingSoon(reason: .afterEdit)
    }

    func setCaption(_ id: UUID, _ caption: String?) {
        guard !isLockedNow() else { return }
        let trimmed = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard moment(id)?.isLocked != true else {
            amendLockedWords(id) { $0.caption = trimmed.isEmpty ? nil : trimmed }
            return
        }
        change(id) { $0.caption = trimmed.isEmpty ? nil : trimmed }
        mediaSync.uploadPendingSoon(reason: .afterEdit)
    }

    /// Deletes a photo from this iPhone, and from the Mac when the Mac may have it.
    ///
    /// That the Mac is to be asked is on disk before the photo goes. Returns whether it is gone:
    /// when that, or the deletion, could not be written it stays, still held if it was. Under Privacy
    /// Lock it stays as well: nobody can see what they are deleting.
    @discardableResult
    func delete(_ moment: YapVisualMoment) -> Bool {
        guard !isLockedNow() else { return false }
        return remove(moment)
    }

    /// Undo in the camera, which is offered under Privacy Lock too, and photos whose Undo is over.
    private func remove(_ moment: YapVisualMoment) -> Bool {
        if captioningID == moment.id {
            cancelVoiceCaption()
        }
        cancelPhotoSave(of: moment.id)
        access.close(moment.id)
        // The record as it is now, not as the caller last saw it: whether the Mac saved
        // it, and under which id, may have changed since.
        let current = store.loadVisualMoments().first { $0.id == moment.id } ?? moment
        guard store.deleteVisualMoment(current, takingBackFrom: mediaSync.macs(thatMayHave: current)) else {
            yapLog(.app, "camera.delete_failed", ["kind": moment.kind.rawValue])
            // A row that was swiped away comes back, with nothing in it changed.
            objectWillChange.send()
            reload()
            return false
        }
        mediaSync.deleteRemote(moment: current)
        dropHold(moment.id)
        images.forget(filename: moment.imageFilename)
        readingIDs.remove(moment.id)
        reload()
        app?.chats.makima.forget(item: moment.id)
        app?.refreshCatchUp()
        yapLog(.app, "camera.deleted", ["kind": moment.kind.rawValue])
        return true
    }

    // MARK: Deleting, With Undo

    /// Takes photos away at once, and deletes them once Undo has been there for a few seconds.
    ///
    /// Until then each is held as one is that has blocks placed on it (`beginEditing`): what is on
    /// its way of it, to Photos or to the Mac, is called off, and nothing more goes. That is on disk.
    /// Yap ended in that time has them all still, going nowhere.
    ///
    /// Returns whether they are gone from the screen.
    @discardableResult
    func deleteSoon(_ moments: [YapVisualMoment]) -> Bool {
        guard !isLockedNow() else { return false }
        commitDeletion()
        let ids = Set(moments.map(\.id)).intersection(self.moments.map(\.id))
        guard !ids.isEmpty else { return false }
        if let captioningID, ids.contains(captioningID) { cancelVoiceCaption() }
        ids.forEach(beginEditing)
        let seconds = YapPendingMomentDeletion.window(voiceOverRunning: UIAccessibility.isVoiceOverRunning)
        pendingDeletion = YapPendingMomentDeletion(ids: ids, deadline: Date().addingTimeInterval(seconds))
        ids.forEach(closeLockedMoment)
        reload()
        app?.refreshCatchUp()
        deletionTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.commitDeletion()
        }
        return true
    }

    /// They are back, and go on where they were: to the Mac and to Photos, when they were to go there.
    func undoDeletion() {
        guard !isLockedNow(), let pending = pendingDeletion else { return }
        deletionTimer?.cancel()
        pendingDeletion = nil
        // Before they are let go of, which looks for them among the photos there are.
        reload()
        pending.ids.forEach(endEditing)
        app?.refreshCatchUp()
    }

    /// The time for Undo is over: they are deleted for good. One that cannot be is back, as it was,
    /// and `failedDeletions` says so. Returns whether all of them are gone.
    @discardableResult
    func commitDeletion() -> Bool {
        guard let pending = pendingDeletion else { return true }
        deletionTimer?.cancel()
        deletionTimer = nil
        let failed = store.loadVisualMoments().filter { pending.ids.contains($0.id) && !remove($0) }
        pendingDeletion = nil
        guard !failed.isEmpty else { return true }
        reload()
        failed.forEach { endEditing($0.id) }
        app?.refreshCatchUp()
        failedDeletions += 1
        return false
    }

    // MARK: - Locking a Moment

    /// Locks one moment with Face ID. One tap: closing something asks for nothing.
    ///
    /// Everything decoded of it is let go of here, and its page and its player are by whoever
    /// shows it, which follows `access` and the record. What the Mac has of it is taken back.
    /// Returns whether it is locked now. Not without a passcode on this iPhone, and not when it
    /// could not be written. One that could not be locked goes nowhere either, until the user
    /// says so (`sendAsItIs`): it was not meant to be seen.
    @discardableResult
    func lock(_ moment: YapVisualMoment) -> Bool {
        if self.moment(moment.id)?.isLocked == true {
            closeLockedMoment(moment.id)
            return true
        }
        // First of all: a copy that is on its way, to Photos or to the Mac, has the photo without
        // its lock.
        let wasBeingCopied = supersedePhotoSave(of: moment.id)
        mediaSync.callBack(moment.id)
        let current = store.loadVisualMoments().first { $0.id == moment.id } ?? moment
        guard YapMomentAuthenticator.isAvailable else {
            lockFailed(current, wasBeingCopied: wasBeingCopied)
            return false
        }
        if captioningID == moment.id {
            cancelVoiceCaption()
        }
        // What the Mac may have is written down to be taken back in one step with the lock, so
        // that Yap being ended right after it changes nothing about that.
        guard store.lockVisualMoment(id: moment.id, keys: momentKeys, macs: mediaSync.macs(thatMayHave: current)) != nil else {
            lockFailed(current, wasBeingCopied: wasBeingCopied)
            return false
        }
        access.close(moment.id)
        cancelPhotoSave(of: moment.id)
        dropHold(moment.id)
        images.forget(filename: current.imageFilename)
        mediaSync.takeBack(moment.id)
        reload()
        app?.chats.makima.forget(item: moment.id)
        app?.refreshCatchUp()
        yapLog(.app, "camera.locked", ["kind": current.kind.rawValue, "video": current.isVideo])
        return true
    }

    /// It stays as it is, and stays here: neither its pill going nor its page being closed sends
    /// it off now.
    private func lockFailed(_ moment: YapVisualMoment, wasBeingCopied: Bool) {
        yapLog(.app, "camera.lock_failed", ["kind": moment.kind.rawValue])
        if wasBeingCopied { cancelPhotoSave(of: moment.id) }
        // One the Mac has already, or that goes nowhere anyway, has nothing to wait for.
        guard moment.goesToMac, !moment.isSyncedToMac || momentPhotoSaves.ticket(for: moment.id) != nil else { return }
        hold.keep(moment.id, because: .lockFailed)
    }

    /// Face ID, and the moment is open until its page is closed.
    func openLocked(_ moment: YapVisualMoment, reason: String = "Open this locked moment.") async -> Bool {
        guard !isLockedNow() else { return false }
        if access.open.contains(moment.id) { return true }
        guard await YapMomentAuthenticator.authenticate(reason) else { return false }
        // Privacy Lock may have come on, or the moment have gone, behind the prompt.
        // Or Yap have left the screen, which is when every grant ends.
        guard !isLockedNow(), self.moment(moment.id) != nil,
              UIApplication.shared.applicationState != .background else { return false }
        access.grant(moment.id)
        return true
    }

    /// The page of a moment is closed, or shows another: what it was opened for is over.
    func closeLockedMoment(_ id: UUID) {
        guard access.open.contains(id) else { return }
        access.close(id)
    }

    func closeLockedMoments() {
        guard !access.open.isEmpty else { return }
        access.closeAll()
    }

    /// Takes the lock off for good. Only of a moment that is open.
    @discardableResult
    func removeLock(_ id: UUID) -> Bool {
        guard let restored = store.unlockVisualMoment(id: id, access: access, keys: momentKeys) else { return false }
        access.close(id)
        reload()
        app?.refreshCatchUp()
        // Its words were lost with their key: they are read again.
        if restored.trimmedOCRText == nil { readAgain(restored) }
        mediaSync.uploadPendingSoon(reason: .afterEdit)
        yapLog(.app, "camera.lock_removed", ["kind": restored.kind.rawValue])
        return true
    }

    /// The caption and text of a moment. None of a locked one that is not open.
    func words(of moment: YapVisualMoment) -> YapSealedWords {
        store.words(of: moment, access: access, keys: momentKeys)
    }

    private func amendLockedWords(_ id: UUID, _ change: (inout YapSealedWords) -> Void) {
        guard store.amendSealedWords(of: id, keys: momentKeys, change) else { return }
        reload()
        sealedRevision += 1
    }

    private func readAgain(_ moment: YapVisualMoment) {
        guard moment.kind.readsText, app?.settings.visualCaptureAutoOCR ?? true,
              let jpeg = store.visualMomentImageData(for: moment) else { return }
        readText(of: moment, jpegData: jpeg)
    }

    // MARK: - The Page and Its Blocks

    /// Shows the flat page, or the photo it was found in.
    func setFlattened(_ moment: YapVisualMoment, _ usesFlattened: Bool) {
        guard store.setVisualMomentFlattened(id: moment.id, usesFlattened) != nil else { return }
        reload()
        yapLog(.app, "camera.page", ["flattened": usesFlattened])
        mediaSync.uploadPendingSoon(reason: .afterEdit)
    }

    /// The photo blocks are painted on: the one from before any, which takes Face ID once there
    /// are some, or the photo itself.
    func photoForRedaction(of moment: YapVisualMoment) -> Data? {
        moment.isRedacted ? store.unredactedImageData(of: moment, access: access) : store.visualMomentImageData(for: moment)
    }

    /// Paints `recipe` over the photo. What is shown, shared, saved and sent from here on has
    /// opaque blocks in its pixels, the text under them is out of the record, and the Mac is
    /// asked to drop the version it has before it gets this one.
    func redact(_ moment: YapVisualMoment, with recipe: YapRedactionRecipe) async -> Bool {
        guard !moment.isLocked, !moment.isVideo else { return false }
        if recipe.isEmpty { return moment.isRedacted ? removeRedaction(moment) : true }
        guard let base = photoForRedaction(of: moment) else { return false }
        // Now, and not once the blocks are painted: what is on its way has the photo without them
        // (`beginEditing`). The editor has said so already, and says itself when it is done: blocks
        // that could not be painted leave it open, and the photo is then not copied to Photos.
        let isHeldHere = !hold.isEditing(moment.id)
        if isHeldHere { beginEditing(moment.id) }
        defer { if isHeldHere { endEditing(moment.id) } }
        let made = await Task.detached(priority: .userInitiated) { () -> (jpeg: Data, text: String?)? in
            guard let image = YapVisualImageProcessor.decode(base),
                  let painted = YapPageVision.paint(recipe, on: image),
                  let prepared = YapVisualImageProcessor.prepare(cgImage: painted) else { return nil }
            // From the photo without blocks: a line that is half covered is found whole, and
            // left out whole.
            let lines = YapPageVision.targets(in: image, faces: false)
            return (prepared.jpegData, YapRedactionText.visible(lines, under: recipe))
        }.value
        // As it is now: it may have been locked or deleted meanwhile.
        guard let made, let current = store.loadVisualMoments().first(where: { $0.id == moment.id }), !current.isLocked else {
            cancelPhotoSave(of: moment.id)
            return false
        }
        let keepsText = current.kind.readsText
            && (current.ocrText != nil || current.isRedacted || app?.settings.visualCaptureAutoOCR ?? true)
        guard store.redactVisualMoment(
            id: moment.id, recipe: recipe, flattened: made.jpeg, visibleText: keepsText ? made.text : nil,
            macs: mediaSync.macs(thatMayHave: current)
        ) != nil else {
            cancelPhotoSave(of: moment.id)
            return false
        }
        access.close(moment.id)
        images.forget(filename: current.imageFilename)
        mediaSync.takeBack(moment.id)
        hold.settle(moment.id)
        reload()
        app?.chats.makima.forget(item: moment.id)
        app?.refreshCatchUp()
        // How many blocks, and never where or over what.
        yapLog(.app, "camera.redacted", ["kind": current.kind.rawValue, "blocks": recipe.rects.count])
        mediaSync.uploadPendingSoon(reason: .afterEdit)
        return true
    }

    /// Takes the blocks off. Only after Face ID (`openLocked`).
    @discardableResult
    func removeRedaction(_ moment: YapVisualMoment) -> Bool {
        guard let restored = store.removeRedaction(id: moment.id, access: access) else { return false }
        access.close(moment.id)
        reload()
        app?.refreshCatchUp()
        readAgain(restored)
        mediaSync.uploadPendingSoon(reason: .afterEdit)
        return true
    }

    // MARK: - To the Keyboard

    /// Leaves `text` for Yap Keyboard, which offers it as a chip. It is not typed into anything
    /// from here. Returns whether it is there.
    func sendToKeyboard(
        _ text: String, kind: YapIncomingChipPayload.Kind? = nil, source: YapIncomingChipPayload.Source
    ) -> Bool {
        guard let payload = YapIncomingChipPayload(text: text, kind: kind, source: source),
              (try? store.offerToKeyboard(payload)) == true else { return false }
        // What kind and how long. Never the text.
        yapLog(.app, "camera.to_keyboard", ["kind": (payload.kind ?? .text).rawValue, "chars": payload.text.count])
        return true
    }

    /// Clear Timeline: the photos go with the turns they sit between, covers included, as
    /// the days in Vibes that were made of those turns go too.
    ///
    /// Returns whether they are gone. When what a lock, blocks or a deletion were still to take
    /// back from the Mac, or that the photos go, cannot be written down, they stay, and what was
    /// held is held still.
    @discardableResult
    func clearTimelinePhotos() -> Bool {
        commitDeletion()
        guard !moments.isEmpty else { return true }
        let cleared = moments
        cancelVoiceCaption()
        cleared.forEach { cancelPhotoSave(of: $0.id) }
        closeLockedMoments()
        guard store.clearVisualMoments() else {
            yapLog(.app, "camera.clear_failed", ["count": cleared.count])
            reload()
            return false
        }
        for moment in cleared {
            dropHold(moment.id)
            images.forget(filename: moment.imageFilename)
        }
        readingIDs.removeAll()
        reload()
        app?.chats.makima.forget(items: Set(cleared.map(\.id)))
        app?.refreshCatchUp()
        yapLog(.app, "camera.cleared", ["count": cleared.count])
        // What was still to be taken back is on the list by now.
        mediaSync.takeBackPending()
        return true
    }

    func moment(_ id: UUID?) -> YapVisualMoment? {
        guard let id else { return nil }
        return moments.first { $0.id == id }
    }

    /// The photos taken on the day `key` names, oldest first, counted in `calendar`.
    func moments(onDay key: String, calendar: Calendar) -> [YapVisualMoment] {
        moments
            .filter { YapVibesDates.dayKey(for: $0.capturedAt, calendar: calendar) == key }
            .reversed()
    }

    // MARK: - Voice Caption

    /// Whether a caption can be dictated now: not while another dictation has the microphone.
    var canRecordCaption: Bool {
        guard let app else { return false }
        return !app.isDictating && app.islandDictation == nil
    }

    /// Starts a short dictation whose text becomes the photo's caption, or finishes the one
    /// that is running. It uses Yap's own speech engine and never leaves this iPhone.
    func toggleVoiceCaption(for moment: YapVisualMoment) {
        if captioningID != nil {
            finishVoiceCaption()
            return
        }
        guard let app, canRecordCaption else { return }
        let id = moment.id
        captioningID = id
        captionPartial = ""
        captionLevel = 0.2
        YapHaptics.light()
        yapLog(.app, "camera.caption_start", ["kind": moment.kind.rawValue])

        app.speechService.startDictation(
            preferredEngine: app.effectiveSpeechEngine,
            autoStopAfterSilence: Self.captionSilence,
            giveUpIfSilentFor: 5,
            // A caption never leaves this iPhone, with Paired Mac Compute on as well: no
            // photo and nothing said about one is sent anywhere while Privacy Lock is on,
            // and a caption is a few words that this iPhone reads at once.
            usesPairedMac: false,
            onPartial: { [weak self] partial, level in
                guard let self, self.captioningID == id else { return }
                if !partial.isEmpty {
                    self.captionPartial = partial
                }
                self.captionLevel = level
            },
            onComplete: { [weak self] rawText, _, _ in
                self?.voiceCaptionEnded(id: id, rawText: rawText)
            },
            onError: { [weak self] _ in
                self?.voiceCaptionEnded(id: id, rawText: "")
            }
        )
        captionStop?.cancel()
        captionStop = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.captionLimit))
            guard !Task.isCancelled, let self, self.captioningID == id else { return }
            self.finishVoiceCaption()
        }
    }

    func finishVoiceCaption() {
        guard captioningID != nil else { return }
        app?.speechService.stopDictation()
    }

    func cancelVoiceCaption() {
        guard captioningID != nil else { return }
        captionStop?.cancel()
        captioningID = nil
        captionPartial = ""
        app?.speechService.cancelDictation()
    }

    private func voiceCaptionWasPreempted() {
        guard captioningID != nil else { return }
        captionStop?.cancel()
        captioningID = nil
        captionPartial = ""
        captionLevel = 0
    }

    private func voiceCaptionEnded(id: UUID, rawText: String) {
        guard captioningID == id else { return }
        captionStop?.cancel()
        captioningID = nil
        captionPartial = ""
        captionLevel = 0
        let formatted: String
        if let app {
            formatted = app.formatter.format(
                rawText,
                config: app.settings.formatting,
                vocabulary: app.settings.activeVocabulary,
                snippets: []
            )
        } else {
            formatted = rawText
        }
        let caption = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
        // The length of the note, never the note.
        yapLog(.app, "camera.caption_done", ["chars": caption.count])
        guard !caption.isEmpty else { return }
        setCaption(id, caption)
        YapHaptics.success()
    }
}

/// What became of "Save to Photos".
enum YapPhotosSaveOutcome: Equatable {
    case saved
    case refusedByPrivacyLock
    /// The user has said that Yap may not add to Photos.
    case noPermission
    case failed
}

// MARK: - Loading Photos

/// Decodes stored photos at the size they are drawn at, away from the main thread, and keeps
/// the decoded ones in memory so a timeline of thumbnails scrolls without reading the disk.
///
/// The small ones, the ones on the Ambient timeline and the pages of the viewer are kept apart: looking at a few photos does not
/// cost the grid behind them its thumbnails. Only so many are decoded at a time, and one nobody
/// waits for any more is not decoded at all.
///
/// It asks the saved settings about Privacy Lock itself, whoever asks for a photo: under the lock, or
/// when there is no telling, it hands out nothing, reads nothing and keeps nothing.
final class YapVisualImageLoader: @unchecked Sendable {
    static let shared = YapVisualImageLoader()

    /// The largest that is a thumbnail.
    private static let largestThumbnail = YapThumbnailBucket.sizes[YapThumbnailBucket.sizes.count - 1]

    private let thumbs = YapVisualImageLoader.cache(count: 400, megabytes: 48)
    private let pages = YapVisualImageLoader.cache(count: 4, megabytes: 48)
    /// As wide as the Ambient timeline. Among the pages, scrolling past a few would push out what the
    /// viewer has ready.
    private let journal = YapVisualImageLoader.cache(count: 12, megabytes: 72)
    private let thumbLane = YapVisualImageLoader.lane("thumbs", atOnce: 3)
    private let pageLane = YapVisualImageLoader.lane("pages", atOnce: 2)
    /// What a photo was decoded as, at each size and in each look, so all of it can be dropped with
    /// the photo.
    private let lock = NSLock()
    private var kept: [String: Set<String>] = [:]
    /// How often each photo was dropped, so one decoded across a `forget` is not kept.
    private var forgotten: [String: Int] = [:]
    /// How often everything was.
    private var purges = 0

    private init() {
        // The pages are read again as they are turned to.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [pages, journal] _ in
            pages.removeAllObjects()
            journal.removeAllObjects()
        }
    }

    private static func cache(count: Int, megabytes: Int) -> NSCache<NSString, UIImage> {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = count
        cache.totalCostLimit = megabytes * 1024 * 1024
        return cache
    }

    private static func lane(_ name: String, atOnce count: Int) -> OperationQueue {
        let lane = OperationQueue()
        lane.name = "yap.visual.\(name)"
        lane.maxConcurrentOperationCount = count
        lane.qualityOfService = .userInitiated
        return lane
    }

    private func isThumbnail(_ maxPixel: Int) -> Bool { maxPixel <= Self.largestThumbnail }

    private func cache(for maxPixel: Int) -> NSCache<NSString, UIImage> {
        if isThumbnail(maxPixel) { return thumbs }
        return YapThumbnailBucket.journalSizes.contains(maxPixel) ? journal : pages
    }

    private static func key(_ filename: String, _ maxPixel: Int, _ look: YapLookRecipe?) -> String {
        "\(filename)@\(maxPixel)" + (look.map { "|\($0.drawingKey)" } ?? "")
    }

    private func cached(_ filename: String, _ maxPixel: Int, _ look: YapLookRecipe?) -> UIImage? {
        cache(for: maxPixel).object(forKey: Self.key(filename, maxPixel, look) as NSString)
    }

    /// What was found in memory, unless Privacy Lock is on: then nothing of it stays there either. The
    /// settings are only read when there is something to hand out.
    private func allowed(_ found: UIImage?, _ store: YapSharedStore) -> UIImage? {
        guard let found else { return nil }
        guard store.isPrivacyLockConfirmedOff() else {
            forgetAll()
            return nil
        }
        return found
    }

    /// A photo that is already decoded, without waiting. `nil` under Privacy Lock.
    func memoryImage(
        filename: String, maxPixel: Int, look: YapLookRecipe? = nil, store: YapSharedStore = .shared
    ) -> UIImage? {
        allowed(cached(filename, maxPixel, look), store)
    }

    /// The largest there is of it already, at whatever size. `nil` under Privacy Lock.
    func anyMemoryImage(filename: String, look: YapLookRecipe? = nil, store: YapSharedStore = .shared) -> UIImage? {
        let sizes = [YapVisualImageProcessor.maxLongEdge] + YapThumbnailBucket.journalSizes.reversed() + YapThumbnailBucket.sizes.reversed()
        return allowed(sizes.lazy.compactMap { [self] in cached(filename, $0, look) }.first, store)
    }

    /// The photo, at most `maxPixel` on its long edge, drawn in `look` when there is one. `nil` when
    /// its file is gone, when nobody waits for it any more, and when Privacy Lock is on or came on
    /// meanwhile.
    func image(
        filename: String, maxPixel: Int, look: YapLookRecipe? = nil, store: YapSharedStore = .shared
    ) async -> UIImage? {
        if let ready = memoryImage(filename: filename, maxPixel: maxPixel, look: look, store: store) {
            return ready
        }
        let (generation, purge) = forgetCount(filename)
        let decoded = await decode(on: isThumbnail(maxPixel) ? thumbLane : pageLane) { isWanted in
            guard isWanted(), store.isPrivacyLockConfirmedOff(), let data = store.visualMomentImageData(filename: filename),
                  isWanted(), let image = YapVisualImageProcessor.decode(data, maxPixel: maxPixel),
                  isWanted() else { return nil }
            return UIImage(cgImage: YapLookRenderer.image(image, in: look))
        }
        // Asked again before it is shown or kept: the lock may have come on while it was being decoded.
        guard let decoded, store.isPrivacyLockConfirmedOff(), forgetCount(filename).purge == purge else { return nil }
        // Deleted while it was being decoded: shown this once, and not kept.
        guard forgetCount(filename) == (generation, purge) else { return decoded }
        let pixels = Int(decoded.size.width * decoded.scale) * Int(decoded.size.height * decoded.scale)
        let key = Self.key(filename, maxPixel, look)
        cache(for: maxPixel).setObject(decoded, forKey: key as NSString, cost: max(1, pixels * 4))
        remember(filename, key)
        // Either may have run between the check and the two lines above.
        let now = forgetCount(filename)
        if now != (generation, purge) { forget(filename: filename) }
        return now.purge == purge ? decoded : nil
    }

    /// Runs `work` when its turn comes. It is told when nobody waits for it any more.
    private func decode(
        on lane: OperationQueue, _ work: @escaping @Sendable (_ isWanted: () -> Bool) -> UIImage?
    ) async -> UIImage? {
        let job = YapDecodeJob()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lane.addOperation { continuation.resume(returning: work { job.isWanted }) }
            }
        } onCancel: {
            job.drop()
        }
    }

    /// Drops every decoded size of a photo that was deleted or pruned.
    func forget(filename: String) {
        lock.lock()
        let known = kept.removeValue(forKey: filename) ?? []
        forgotten[filename, default: 0] += 1
        lock.unlock()
        for key in known {
            thumbs.removeObject(forKey: key as NSString)
            pages.removeObject(forKey: key as NSString)
            journal.removeObject(forKey: key as NSString)
        }
    }

    /// Privacy Lock is on: no photo stays decoded, and none that is being decoded is kept or shown.
    func forgetAll() {
        lock.lock()
        kept.removeAll()
        purges += 1
        lock.unlock()
        thumbs.removeAllObjects()
        pages.removeAllObjects()
        journal.removeAllObjects()
    }

    private func forgetCount(_ filename: String) -> (generation: Int, purge: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (forgotten[filename] ?? 0, purges)
    }

    private func remember(_ filename: String, _ key: String) {
        lock.lock()
        kept[filename, default: []].insert(key)
        lock.unlock()
    }
}

private final class YapDecodeJob: @unchecked Sendable {
    private let lock = NSLock()
    private var wanted = true

    var isWanted: Bool { lock.withLock { wanted } }
    func drop() { lock.withLock { wanted = false } }
}
