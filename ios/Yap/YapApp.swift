import CoreSpotlight
import SwiftUI
import YapCore

@main
struct YapApp: App {
    @StateObject private var model = YapAppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Background task handlers have to be registered before launch finishes.
        YapBackgroundTaskManager.shared.registerHandlers()
        // The Action Button can launch Yap in the background, with no window: the model
        // has to exist before the intent's `perform()` asks it to start recording.
        YapIntentRouter.shared.attach(YapAppModel.shared)
        // So can a visit: iOS starts Yap for it, and hands it to whoever asked for visits by
        // the end of launch. Does nothing while Places is off.
        YapTraceService.shared.start(app: YapAppModel.shared)
        // Photos taken in the locked camera while Yap was not running are waiting in the
        // folders the system kept for it. They come in from the first moment Yap runs.
        if #available(iOS 18.0, *) {
            YapLockedCaptureImporter.shared.start()
        }
    }

    var body: some Scene {
        WindowGroup {
            YapRootView()
                // "Mic Ready", across the top, when Yap Keyboard sent the user here to
                // wake the microphone. Over every page, so no page has to know about it.
                .yapKeyboardWakeBanner()
                // A dictation the keyboard sent here to go on with, over every page too.
                .yapContinuedDraft()
                .environmentObject(model)
                .environmentObject(model.sync)
                .onOpenURL { url in
                    model.handleIncomingURL(url)
                }
                // Tapped in Spotlight.
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    // An entry that Spotlight has not let go of yet leads nowhere under Privacy
                    // Lock, a photo's no more than a meeting's, and is asked for back again.
                    guard !model.isPrivacyLockOnOrUnknown else {
                        return YapSpotlightService.shared.setPrivacyLocked(true)
                    }
                    if let url = YapSpotlightService.link(of: activity) { model.handleIncomingURL(url) }
                }
                .onContinueUserActivity(YapLockedCameraHandoff.activityType) { _ in
                    // "Open Yap" in the locked camera: carry on in Yap's own camera, with
                    // what was already taken brought in.
                    YapLockedCameraHandoff.continueInApp()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // Before anything else: ten seconds of the user's voice are recorded in front or not at all.
            model.people.sceneChanged(to: phase == .active ? .active : phase == .inactive ? .inactive : .background)
            if phase == .active {
                model.sceneDidBecomeActive()
                model.people.appOpened()
                YapTraceService.shared.becameActive()
                model.sync.resumeBrowsing()
                model.loadYapperOnce()
                model.chats.appBecameActive()
                model.spaces.settle()
                #if DEBUG && targetEnvironment(simulator)
                YapSpaceSamples.addIfAsked(to: model)
                YapYapperSamples.addIfAsked(to: model)
                #endif
                YapShareInboxCoordinator.shared.refresh()
                YapSpotlightService.shared.becameActive()
                // What could not come in while Privacy Lock was on, or could not be asked.
                YapLockedCameraHandoff.importPending()
            }
            if phase != .active {
                // What was typed in the last moment. Once the iPhone is locked, the notes'
                // file cannot be opened.
                model.notes.flush()
            }
            if phase == .background {
                model.sceneDidEnterBackground()
                YapSpotlightService.shared.enteredBackground()
                model.sync.pauseBrowsing()
                model.chats.appEnteredBackground(isRecording: model.isAmbientListening || model.activeMeeting != nil || model.isAtTable)
                model.spaces.suspend()
                // The last moment before the phone may be locked: tell the locked camera
                // what to open on, and which meeting its photos belong to.
                YapLockedCameraHandoff.publishContext(meetingId: model.activeMeeting?.id)
            }
        }
    }
}

/// The app's side of the locked camera, for a deployment target that predates it.
@MainActor
enum YapLockedCameraHandoff {
    /// The activity the locked camera hands over with. By its value, never by the
    /// framework's constant: see `YapLockedCameraHandoffActivity`.
    static var activityType: String {
        YapLockedCameraHandoffActivity.type
    }

    static func continueInApp() {
        YapVisualCaptureService.shared.openCamera(from: .lockedCamera)
        importPending()
    }

    static func importPending() {
        guard #available(iOS 18.0, *) else { return }
        Task {
            await YapLockedCaptureImporter.shared.importPending()
        }
    }

    static func publishContext(meetingId: UUID?) {
        guard #available(iOS 18.0, *) else { return }
        YapLockedCaptureImporter.shared.publishContext(meetingId: meetingId)
    }
}
