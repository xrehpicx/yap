import AVFoundation
import AVKit
import SwiftUI
import UIKit
import YapCore

// Yap's camera: a full-screen viewfinder for snapping a whiteboard, a slide, a moment or the
// day's Vibes cover.
//
// One click takes the photo: the on-screen shutter, either volume button, or the Camera
// Control (`AVCaptureEventInteraction`). The photo is saved the moment it is taken and the
// viewfinder stays clear for the next one: a small pill says "Saved" for a few seconds and
// offers Undo, and its thumbnail opens the photo, where a caption, the cover switch and
// Delete are. Under Privacy Lock the camera still takes photos and shows none that are
// stored: no thumbnail, and nothing to open.
//
// The back camera is all of its lenses at once. Its stops (0.5×, 1×, 2×, 3× or 5×) are on
// the deck, a pinch zooms between them, and the camera always opens on 1×
// (`YapCameraLensPlanner`).
//
// Photo | Video at the top says what the shutter takes. Set to Video, a click starts a clip
// and the next one ends it; the clip is saved as the photo is, with Undo.
//
// Everything under the viewfinder is the hardware deck, in the housing chosen in Settings
// (`YapCameraDeck`): the modes, the lens stops, the shutter, the last capture and Flip.

// MARK: - Modes

/// What the camera is pointed at. It decides the kind of moment a photo becomes.
enum YapCameraMode: String, CaseIterable, Identifiable {
    case whiteboard
    case slide
    case moment
    case cover

    var id: String { rawValue }

    /// Short enough for all four to sit side by side on the narrowest iPhone.
    var title: String {
        switch self {
        case .whiteboard: return "Whiteboard"
        case .slide: return "Slide"
        case .moment: return "Moment"
        case .cover: return "Cover"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .whiteboard: return "Whiteboard"
        case .slide: return "Slide"
        case .moment: return "Ambient Moment"
        case .cover: return "Vibes Cover"
        }
    }

    var kind: YapVisualMomentKind {
        switch self {
        case .whiteboard: return .whiteboard
        case .slide: return .slide
        case .moment: return .ambientPhoto
        case .cover: return .dayCover
        }
    }

    /// What a photo taken now turns into, for VoiceOver. With "Real-Photo Day Covers" off a
    /// cover is kept but not shown in Vibes, and this says that.
    func hint(useRealPhotoDayCovers: Bool) -> String {
        switch self {
        case .whiteboard: return "Text is read on this iPhone and added to Catch-Up"
        case .slide: return "Text is read on this iPhone and added to Catch-Up"
        case .moment: return "Saved to your Ambient timeline"
        case .cover: return YapPhotoCoverCopy.cameraHint(useRealPhotoDayCovers: useRealPhotoDayCovers)
        }
    }

    /// Where a photo went, under "Saved", when nothing is being recorded for it to go with.
    func savedPlace(useRealPhotoDayCovers: Bool) -> String {
        guard self == .cover else { return "Ambient timeline" }
        return useRealPhotoDayCovers ? "Today's Vibes cover" : "Not shown in Vibes"
    }

    init(kind: YapVisualMomentKind) {
        switch kind {
        case .whiteboard: self = .whiteboard
        case .slide: self = .slide
        case .ambientPhoto: self = .moment
        case .dayCover: self = .cover
        }
    }
}

// MARK: - Capture Session

/// Owns the `AVCaptureSession`. Everything that touches the session happens on one serial
/// queue; what the views read is published on the main thread.
///
/// The session is told to leave the app's audio session alone and has no microphone input
/// of its own, so taking a photo cannot interrupt or reconfigure the `AVAudioEngine` that
/// Ambient Listening or a meeting is recording with.
///
/// Set to Video it records clips through `YapClipRecorder`, which has the movie output and
/// is the only thing that ever gives this session a microphone: for a clip's sound, and
/// only while nothing else in Yap is using the microphone.
///
/// Whether the session may start at all is `YapCameraLifecycle`'s to say: the viewfinder can
/// be dismissed while iOS is still asking for camera access.
///
/// iOS takes the camera away for a call, another app or the heat, and now and then it fails.
/// The session comes back by itself, on the lens and the zoom it had, and a camera that is
/// getting hot takes fewer frames first (`YapCameraResiliencePolicy`).
///
/// The preview layer is the controller's and not the view's, because the layer is part of the
/// session. Attaching it, detaching it, or only letting go of it while it is attached
/// reconfigures the session, on the thread that does it, and waits for whatever the session is
/// in the middle of: starting, or stopping as the viewfinder closes. On the main thread that
/// froze Yap for as long as it took. So it is attached here, before the session has anything to
/// do, and detached when the controller is gone and its session has stopped
/// (`YapCameraSessionShutdown`). Views come and go in between without touching the session.
final class YapCameraController: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    enum State: Equatable {
        case starting
        case running
        /// Camera access is off for Yap.
        case denied
        /// No camera here: the Simulator.
        case unavailable
        case failed
    }

    @Published private(set) var state: State = .starting
    @Published private(set) var isCapturing = false
    @Published private(set) var position: AVCaptureDevice.Position = .back
    /// The camera in use. The preview makes its rotation coordinator from it.
    @Published private(set) var device: AVCaptureDevice?
    /// The stops of the lens picker. Empty on the front camera, which has no picker.
    @Published private(set) var lensOptions: [YapCameraLensOption] = []
    /// The camera's zoom right now, as the device counts it (`videoZoomFactor`).
    @Published private(set) var currentRawZoom: CGFloat = 1.0
    /// The device zoom factor that is 1× to the user: 2.0 on a camera with an ultra-wide.
    @Published private(set) var wideRawZoom: CGFloat = 1.0
    /// As far as a pinch zooms in: ten times the main lens.
    @Published private(set) var maxPinchRawZoom: CGFloat = 1.0
    @Published private(set) var minRawZoom: CGFloat = 1.0
    /// The stops and limits of the camera in use, as one value.
    @Published private(set) var zoomSetup: YapCameraZoomSetup = .none
    /// What the shutter takes: a photo, or a clip.
    @Published private(set) var media: YapCaptureMedia = .photo
    /// Between Photo and Video: the session is being set up for the other.
    @Published private(set) var isSwitchingMedia = false
    /// A clip is being recorded, or is about to be.
    @Published private(set) var isRecording = false
    /// When the clip that is recording began. `nil` until the camera says it has.
    @Published private(set) var recordingStartedAt: Date?
    /// What a clip is recorded as: 4K where the camera does it.
    @Published private(set) var videoQuality: YapCameraReadout.VideoQuality = .hd1080
    /// Whether a clip taken now has sound, and why not when it has none.
    @Published private(set) var clipAudio: YapClipAudio.Track = .sound
    /// Why iOS has paused the camera. `nil` while it has not.
    @Published private(set) var interruption: YapCameraInterruption?
    /// The camera failed and is being started again.
    @Published private(set) var isRecovering = false
    /// No camera here, and a made-up one in its place: the Simulator, in a Debug build.
    @Published private(set) var isSimulated = false

    /// Records the clips, and decides whether one has sound.
    let clips = YapClipRecorder()

    /// The shutter, the lenses and Flip have something to work.
    var isOperable: Bool {
        lifecycle.isWanted && ((state == .running && interruption == nil && !isRecovering) || isSimulated)
    }

    /// What the chip says while the camera is away, and coming back without the user.
    var pauseText: String? {
        if let interruption { return interruption.statusText }
        return isRecovering ? "Restarting camera" : nil
    }

    /// Set up before anything else touches it: with this off, starting the session does
    /// not change the audio session's category, mode or route, and does not interrupt it.
    let session: AVCaptureSession = {
        let session = AVCaptureSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        return session
    }()

    /// The picture, for the viewfinder to show. Its `session` is nobody else's to set.
    let previewLayer: AVCaptureVideoPreviewLayer

    private let lifecycle = YapCameraLifecycle()
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.camera", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private var input: AVCaptureDeviceInput?
    /// What the session is set up to take. Only touched on the session queue.
    private var sessionMedia: YapCaptureMedia = .photo
    private var isConfigured = false
    private var completion: ((Data?) -> Void)?
    /// Set by the preview: the angle a photo taken now has to be turned by to be upright.
    var captureRotationAngle: () -> CGFloat? = { nil }
    /// Follows the device's zoom, so the picker is right when the Camera Control's own
    /// slider zooms as well. Only touched on the session queue.
    private var zoomObservation: NSKeyValueObservation?
    /// The zoom a tap on a stop is moving to. Until the camera gets there the picker says
    /// where it is going, not the zooms it passes on the way. Main thread.
    private var rampTarget: (zoom: CGFloat, until: Date)?
    /// The zoom to come back to while the camera is away. Main thread.
    private var heldZoom: CGFloat?

    // Coming back. Only touched on the session queue.
    /// The start the session is running for.
    private var activeTicket: Int?
    /// The side the user has the camera on, also while the session has no camera.
    private var wantedPosition: AVCaptureDevice.Position = .back
    private var retries = YapCameraRetryBudget()
    private var isRetryPending = false
    /// The latest way back. One that was waiting when another began is not taken.
    private var returnNumber = 0
    /// Starting the session is not enough: its camera has to be taken out and put back.
    private var needsRebuild = false
    private var pressureObservation: NSKeyValueObservation?
    /// The frame rate the format runs at by itself, and the one it is held to.
    private var baseFrameRate: Double = 0
    private var frameRate: Double = 0

    override init() {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspectFill
        super.init()
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(sessionWasInterrupted(_:)),
            name: AVCaptureSession.wasInterruptedNotification, object: session
        )
        center.addObserver(
            self, selector: #selector(sessionInterruptionEnded(_:)),
            name: AVCaptureSession.interruptionEndedNotification, object: session
        )
        center.addObserver(
            self, selector: #selector(sessionFailed(_:)),
            name: AVCaptureSession.runtimeErrorNotification, object: session
        )
    }

    /// On whichever thread let go last. Nothing is waited for here.
    deinit {
        YapCameraSessionShutdown(session: session, preview: previewLayer).run(
            on: queue,
            stop: { $0.stopRunning() },
            detach: { $0.session = nil }
        )
    }

    /// The back camera with the most lenses, as one device: all three, the wide with the
    /// ultra-wide, the wide with a telephoto, or the wide alone.
    private static let backCameras: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera
    ]

    private static func camera(at position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = position == .back ? backCameras : [.builtInWideAngleCamera]
        for type in types {
            if let device = AVCaptureDevice.default(type, for: .video, position: position) {
                return device
            }
        }
        return nil
    }

    /// The stops and limits of `device`. The front camera gets no picker.
    private static func zoomSetup(for device: AVCaptureDevice, position: AVCaptureDevice.Position) -> YapCameraZoomSetup {
        let hasUltraWide = device.isVirtualDevice
            && device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        return YapCameraZoomSetup(
            hasUltraWide: hasUltraWide,
            switchOverZoomFactors: device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
            minZoom: Double(device.minAvailableVideoZoomFactor),
            maxZoom: Double(device.maxAvailableVideoZoomFactor),
            showsLensPicker: position == .back
        )
    }

    /// The viewfinder is on screen. Called on the main thread.
    func start() {
        let ticket = lifecycle.start()
        state = .starting
        // Left over from before the viewfinder was closed.
        if interruption != nil { interruption = nil }
        if isRecovering { isRecovering = false }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun(ticket)
        case .notDetermined:
            // iOS answers whenever the user taps, on a queue of its own. By then the
            // viewfinder may be gone.
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                switch self.lifecycle.afterPermission(granted: granted, ticket: ticket) {
                case .run: self.configureAndRun(ticket)
                case .showDenied: self.publish(.denied, for: ticket)
                case .ignore: break
                }
            }
        default:
            publish(.denied, for: ticket)
        }
    }

    /// The viewfinder is gone. Called on the main thread. From this line on no start that
    /// is still under way may turn the camera on, and the shutter does nothing.
    ///
    /// Nothing is published: the screen is on its way out and has nothing left to draw.
    func stop() {
        lifecycle.stop()
        heldZoom = nil
        // Holds on to the controller, whose last reference SwiftUI may drop before this runs:
        // the microphone is still to be let go of.
        queue.async { [self] in
            // Also when it is not running: paused by a call, iOS would start it again
            // afterwards unless it has been told to stop. A clip that is still recording ends
            // here, and is handed over.
            session.stopRunning()
            // The microphone, if a clip had it, is let go of with the viewfinder.
            clips.releaseMicrophone(from: session)
            zoomObservation?.invalidate()
            zoomObservation = nil
            pressureObservation?.invalidate()
            pressureObservation = nil
        }
    }

    /// Publishes what became of the start `ticket` was for, unless it was stopped since.
    private func publish(_ state: State, for ticket: Int) {
        DispatchQueue.main.async {
            guard self.lifecycle.isCurrent(ticket) else { return }
            self.state = state
        }
    }

    private func configureAndRun(_ ticket: Int) {
        queue.async { [weak self] in
            guard let self, self.lifecycle.isCurrent(ticket) else { return }
            self.activeTicket = ticket
            // Opened, or "Try Again": all the tries there are.
            self.retries.reset()
            self.isRetryPending = false
            if !self.isConfigured || self.needsRebuild {
                if let problem = self.configure(position: self.wantedPosition) {
                    #if DEBUG && targetEnvironment(simulator)
                    if problem == .unavailable {
                        self.adoptSimulatedCamera(for: ticket)
                    }
                    #endif
                    self.publish(problem, for: ticket)
                    return
                }
                self.isConfigured = true
                self.needsRebuild = false
            } else if self.zoomObservation == nil, let device = self.input?.device {
                // Opened again: `stop()` had stopped listening to the camera.
                self.observeZoom(of: device)
                self.observePressure(of: device)
            }
            guard self.lifecycle.isCurrent(ticket) else { return }
            if !self.session.isRunning {
                self.session.startRunning()
                // Still on 1×, should starting have put the zoom back.
                self.restoreZoomAfterStart()
            }
            // `startRunning()` takes a while. Stopped meanwhile: `stop()` has queued its own
            // `stopRunning()` behind this block, and this makes sure of it.
            guard self.lifecycle.isCurrent(ticket) else {
                self.session.stopRunning()
                return
            }
            // Opened during a call, say: it starts when iOS gives the camera back.
            if !self.session.isRunning, self.session.isInterrupted {
                DispatchQueue.main.async {
                    guard self.lifecycle.isCurrent(ticket) else { return }
                    // First, so that the shutter is at no point one that works.
                    self.interruption = self.interruption ?? .other
                    self.state = .running
                }
                return
            }
            self.publish(self.session.isRunning ? .running : .failed, for: ticket)
            // "Try Again" after the camera gave up: back on the zoom it had.
            DispatchQueue.main.async {
                guard self.lifecycle.isCurrent(ticket), self.state == .running, let zoom = self.heldZoom else { return }
                self.heldZoom = nil
                self.setPinchZoom(rawFactor: zoom)
            }
        }
    }

    /// Points the session at the camera on `position`: one video input and the photo
    /// output, and the movie output while it is set to Video. On the session queue. Returns what went wrong, or
    /// `nil` when the session is ready.
    private func configure(position: AVCaptureDevice.Position) -> State? {
        guard let device = Self.camera(at: position) else {
            return .unavailable
        }
        if let problem = connect(device) {
            return problem
        }
        // The session has settled on a format by now, and with it on how far the camera
        // zooms. The back camera opens on 1×, its main lens: on a device with an
        // ultra-wide the zoom would otherwise start at the ultra-wide, 0.5×.
        let setup = Self.zoomSetup(for: device, position: position)
        let zoom = CGFloat(setup.defaultRawFactor)
        setZoom(zoom, on: device)
        observeZoom(of: device)
        observePressure(of: device)
        wantedPosition = position
        DispatchQueue.main.async {
            // The other camera counts its zoom its own way.
            if self.heldZoom != nil, self.device != device {
                self.heldZoom = zoom
            }
            self.position = position
            self.device = device
            self.rampTarget = nil
            self.zoomSetup = setup
            self.lensOptions = setup.options
            self.wideRawZoom = CGFloat(setup.wideRawFactor)
            self.minRawZoom = CGFloat(setup.minRawFactor)
            self.maxPinchRawZoom = CGFloat(setup.maxPinchRawFactor)
            self.currentRawZoom = zoom
        }
        return nil
    }

    /// Makes `device` the session's one input, beside the photo output. On the session
    /// queue. Returns what went wrong, or `nil`.
    private func connect(_ device: AVCaptureDevice) -> State? {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let input {
            session.removeInput(input)
            self.input = nil
        }
        // What this camera can be set to is only known once it is the session's input.
        if sessionMedia == .photo {
            session.sessionPreset = .photo
        }
        guard let newInput = try? AVCaptureDeviceInput(device: device), session.canAddInput(newInput) else {
            return .failed
        }
        session.addInput(newInput)
        input = newInput

        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else {
                return .failed
            }
            session.addOutput(output)
            output.maxPhotoQualityPrioritization = .balanced
        }
        // Set to Video, the camera flipped to keeps recording clips, at what it can do.
        let quality = sessionMedia == .video ? applyVideoPreset() : nil
        if let quality {
            DispatchQueue.main.async {
                self.videoQuality = quality
            }
        }
        if #available(iOS 18.0, *) {
            configureCameraControl(for: device)
        }
        return nil
    }

    // MARK: Photo and Video

    /// The sharpest a clip can be on the camera in use: 4K, then 1080p, then what there
    /// is. Inside a configuration, on the session queue.
    private func applyVideoPreset() -> YapCameraReadout.VideoQuality {
        if session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
            return .uhd4K
        }
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
            return .hd1080
        }
        session.sessionPreset = .high
        return .hd720
    }

    /// Photo | Video. Sets the session up for the other, which takes a moment.
    func setMedia(_ wanted: YapCaptureMedia) {
        guard wanted != media, !isRecording, !isSwitchingMedia, isOperable else { return }
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            media = wanted
            clipAudio = wanted == .video ? clips.plannedTrack() : .sound
            return
        }
        #endif
        isSwitchingMedia = true
        guard wanted == .video else {
            apply(.photo, track: .sound)
            return
        }
        // Whether the clip has sound is settled now, on the main thread: by whether Yap
        // is using the microphone, and whether it may.
        clips.resolveTrack { [weak self] track in
            self?.apply(.video, track: track)
        }
    }

    private func apply(_ wanted: YapCaptureMedia, track: YapClipAudio.Track) {
        let zoom = currentRawZoom
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured, self.session.isRunning else {
                DispatchQueue.main.async { self.isSwitchingMedia = false }
                return
            }
            var quality: YapCameraReadout.VideoQuality?
            var sounds: YapClipAudio.Track = .sound
            var isVideo = false
            self.session.beginConfiguration()
            if wanted == .video {
                quality = self.applyVideoPreset()
                if let attached = self.clips.attach(to: self.session, track: track) {
                    isVideo = true
                    sounds = attached
                }
            }
            if !isVideo {
                self.clips.detach(from: self.session)
                self.session.sessionPreset = .photo
            }
            self.sessionMedia = isVideo ? .video : .photo
            self.session.commitConfiguration()
            // Another format: the zoom the user had is put back, inside what it allows.
            var setup: YapCameraZoomSetup?
            if let device = self.input?.device {
                let fresh = Self.zoomSetup(for: device, position: device.position)
                self.setZoom(CGFloat(fresh.clamped(Double(zoom))), on: device)
                self.settleFrameRate(of: device)
                setup = fresh
            }
            DispatchQueue.main.async {
                self.media = isVideo ? .video : .photo
                if let quality, isVideo {
                    self.videoQuality = quality
                }
                self.clipAudio = sounds
                if let setup {
                    self.zoomSetup = setup
                    self.lensOptions = setup.options
                    self.wideRawZoom = CGFloat(setup.wideRawFactor)
                    self.minRawZoom = CGFloat(setup.minRawFactor)
                    self.maxPinchRawZoom = CGFloat(setup.maxPinchRawFactor)
                    self.currentRawZoom = CGFloat(setup.clamped(Double(zoom)))
                }
                self.isSwitchingMedia = false
            }
        }
    }

    // MARK: Recording a Clip

    /// Starts a clip. `completion` gets it on the main thread once it has been stopped,
    /// or `nil` when nothing was recorded.
    func startRecording(_ completion: @escaping (YapRecordedClip?) -> Void) {
        guard media == .video, isOperable, !isRecording, !isSwitchingMedia else { return }
        isRecording = true
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            recordingStartedAt = Date()
            simulatedClipCompletion = completion
            return
        }
        #endif
        let angle = captureRotationAngle()
        // Looked at again as the clip begins: a meeting may have been started, from the
        // Live Activity say, since the camera was set to Video. The microphone is its.
        let track = clips.plannedTrack()
        if track != .sound {
            clipAudio = track
        }
        queue.async { [weak self] in
            guard let self else { return }
            if track != .sound {
                self.clips.releaseMicrophone(from: self.session)
            }
            let started = self.session.isRunning && self.clips.start(
                rotationAngle: angle,
                onStart: { [weak self] in
                    DispatchQueue.main.async {
                        self?.recordingStartedAt = Date()
                    }
                },
                completion: { [weak self] clip in
                    // On the main thread.
                    self?.isRecording = false
                    self?.recordingStartedAt = nil
                    self?.queue.async { [weak self] in
                        // What the clip was held to may be let go of now.
                        self?.adaptFrameRate()
                    }
                    completion(clip)
                }
            )
            if !started {
                DispatchQueue.main.async {
                    self.isRecording = false
                    completion(nil)
                }
            }
        }
    }

    /// Ends the clip. Its `completion` is called once the file is whole.
    func stopRecording() {
        guard isRecording else { return }
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            finishSimulatedClip()
            return
        }
        #endif
        queue.async { [weak self] in
            self?.clips.stop()
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    // MARK: Simulator

    private var simulatedClipCompletion: ((YapRecordedClip?) -> Void)?

    /// The Simulator has no camera. In a Debug build the deck still has a camera's worth
    /// to work: the lens stops of an iPhone with three lenses, a shutter that takes a
    /// drawn whiteboard, and clips of it. Everything a photo or a clip goes through after
    /// the camera is the real thing.
    private func adoptSimulatedCamera(for ticket: Int) {
        DispatchQueue.main.async {
            guard self.lifecycle.isCurrent(ticket) else { return }
            self.isSimulated = true
            self.videoQuality = .uhd4K
            self.adoptSimulatedLenses(for: .back)
        }
    }

    private func adoptSimulatedLenses(for position: AVCaptureDevice.Position) {
        let setup = position == .back
            ? YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2, 10], minZoom: 1, maxZoom: 189)
            : YapCameraZoomSetup(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 4, showsLensPicker: false)
        self.position = position
        rampTarget = nil
        zoomSetup = setup
        lensOptions = setup.options
        wideRawZoom = CGFloat(setup.wideRawFactor)
        minRawZoom = CGFloat(setup.minRawFactor)
        maxPinchRawZoom = CGFloat(setup.maxPinchRawFactor)
        currentRawZoom = CGFloat(setup.defaultRawFactor)
    }

    private func finishSimulatedClip() {
        let startedAt = recordingStartedAt ?? Date()
        let completion = simulatedClipCompletion
        let hasSound = clipAudio == .sound
        simulatedClipCompletion = nil
        let seconds = min(max(Date().timeIntervalSince(startedAt), 1), 20)
        Task { @MainActor in
            let url = await YapCameraSample.clip(seconds: seconds)
            self.isRecording = false
            self.recordingStartedAt = nil
            completion?(url.map { YapRecordedClip(url: $0, startedAt: startedAt, hasAudio: hasSound) })
        }
    }
    #endif

    // MARK: Zoom

    /// Sets the zoom at once, inside what the device allows. On the session queue.
    private func setZoom(_ zoom: CGFloat, on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isRampingVideoZoom {
            device.cancelVideoZoomRamp()
        }
        device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
    }

    /// The session has just started. A zoom set before that is kept, and this makes sure
    /// of it: opening on the ultra-wide is the one thing the camera must not do.
    private func restoreZoomAfterStart() {
        guard let device = input?.device else { return }
        let setup = Self.zoomSetup(for: device, position: device.position)
        let wanted = CGFloat(setup.defaultRawFactor)
        // Only when the zoom fell back to the widest lens. Any other zoom is the user's.
        guard wanted > device.minAvailableVideoZoomFactor,
              abs(device.videoZoomFactor - device.minAvailableVideoZoomFactor) < 0.01 else { return }
        setZoom(wanted, on: device)
    }

    private func observeZoom(of device: AVCaptureDevice) {
        zoomObservation?.invalidate()
        zoomObservation = device.observe(\.videoZoomFactor, options: [.new]) { [weak self] device, _ in
            let zoom = device.videoZoomFactor
            DispatchQueue.main.async {
                self?.zoomChanged(to: zoom, on: device)
            }
        }
    }

    /// The device says its zoom changed: a ramp on its way, a pinch, or the Camera
    /// Control's slider. Main thread.
    private func zoomChanged(to zoom: CGFloat, on device: AVCaptureDevice) {
        // While the camera is away its zoom is not one the user chose.
        guard device == self.device, heldZoom == nil else { return }
        if let target = rampTarget {
            // On the way to a stop: say the stop until the camera is there.
            if abs(zoom - target.zoom) < 0.01 || Date() > target.until {
                rampTarget = nil
            } else {
                return
            }
        }
        if abs(zoom - currentRawZoom) > 0.001 {
            currentRawZoom = zoom
        }
    }

    /// A tap on a stop in the lens picker: the camera glides there.
    func selectLens(_ option: YapCameraLensOption) {
        guard isOperable, lensOptions.contains(option) else { return }
        let target = CGFloat(zoomSetup.clamped(option.rawZoomFactor))
        rampTarget = (target, Date().addingTimeInterval(0.8))
        currentRawZoom = target
        queue.async { [weak self] in
            guard let self, let device = self.input?.device,
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.isRampingVideoZoom {
                device.cancelVideoZoomRamp()
            }
            let clamped = min(max(target, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.ramp(toVideoZoomFactor: clamped, withRate: 12)
        }
    }

    /// A pinch on the viewfinder: the zoom follows the fingers, between the widest lens
    /// and ten times the main one.
    func setPinchZoom(rawFactor: CGFloat) {
        guard isOperable, rawFactor.isFinite else { return }
        let clamped = min(max(rawFactor, minRawZoom), max(minRawZoom, maxPinchRawZoom))
        rampTarget = nil
        guard abs(clamped - currentRawZoom) > 0.001 else { return }
        currentRawZoom = clamped
        queue.async { [weak self] in
            guard let self, let device = self.input?.device else { return }
            self.setZoom(clamped, on: device)
        }
    }

    // MARK: Coming Back

    /// iOS has taken the camera: a call, another app, the heat. On whatever thread.
    @objc private func sessionWasInterrupted(_ notification: Notification) {
        let code = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
        yapLog(.app, "camera.interrupted", ["reason": code])
        holdZoomNow()
        queue.async { [weak self] in
            guard let self, let ticket = self.activeTicket, self.lifecycle.isCurrent(ticket) else { return }
            // A clip that iOS has not ended itself ends here, and is saved.
            self.clips.stop()
            DispatchQueue.main.async {
                guard self.lifecycle.isCurrent(ticket) else { return }
                self.holdZoom()
                self.interruption = YapCameraInterruption(reasonCode: code)
            }
        }
    }

    @objc private func sessionInterruptionEnded(_ notification: Notification) {
        yapLog(.app, "camera.interruption_ended")
        queue.async { [weak self] in
            guard let self else { return }
            guard let ticket = self.activeTicket, self.lifecycle.isCurrent(ticket) else {
                // Nothing on screen: whatever iOS has just given back is not wanted.
                self.session.stopRunning()
                return
            }
            self.bringBack(ticket, after: 0)
        }
    }

    @objc private func sessionFailed(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
        let wasReset = error?.domain == AVFoundationErrorDomain
            && error?.code == AVError.Code.mediaServicesWereReset.rawValue
        yapLog(.app, "camera.runtime_error", ["code": error?.code, "reset": wasReset])
        holdZoomNow()
        queue.async { [weak self] in
            guard let self, let ticket = self.activeTicket, self.lifecycle.isCurrent(ticket) else { return }
            self.failPendingPhoto()
            self.retry(ticket, mediaServicesWereReset: wasReset)
        }
    }

    /// The next try, after its wait, or "Camera Unavailable" when there have been enough. On
    /// the session queue.
    private func retry(_ ticket: Int, mediaServicesWereReset: Bool) {
        if mediaServicesWereReset {
            needsRebuild = true
        }
        // One failure can be told more than once. It is one try.
        guard !isRetryPending else { return }
        guard let attempt = retries.next(
            now: ProcessInfo.processInfo.systemUptime, mediaServicesWereReset: mediaServicesWereReset
        ) else {
            yapLog(.app, "camera.gave_up", ["tries": retries.used])
            // "Try Again" sets the camera up from the start.
            isConfigured = false
            session.stopRunning()
            DispatchQueue.main.async {
                guard self.lifecycle.isCurrent(ticket) else { return }
                self.isRecovering = false
                self.interruption = nil
                self.state = .failed
            }
            return
        }
        isRetryPending = true
        if attempt.rebuilds {
            needsRebuild = true
        }
        DispatchQueue.main.async {
            guard self.lifecycle.isCurrent(ticket) else { return }
            self.holdZoom()
            self.isRecovering = true
            if self.state == .failed {
                self.state = .starting
            }
        }
        bringBack(ticket, after: attempt.delay)
    }

    /// Runs the session again as the user had it: the same camera, zoom, and Photo or Video.
    /// On the session queue.
    private func bringBack(_ ticket: Int, after delay: TimeInterval) {
        returnNumber += 1
        let number = returnNumber
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.returnNumber == number, self.lifecycle.isCurrent(ticket) else { return }
            self.prepareReturn(ticket, number: number)
        }
    }

    /// The camera is in the session again, and then the main thread is asked for the zoom and
    /// for who has the microphone: as late as can be, a meeting may have been started.
    private func prepareReturn(_ ticket: Int, number: Int) {
        isRetryPending = false
        failPendingPhoto()
        // Taken away (again) meanwhile: the end of that brings it back.
        guard !session.isInterrupted else {
            DispatchQueue.main.async {
                guard self.lifecycle.isCurrent(ticket) else { return }
                self.isRecovering = false
                if self.interruption == nil {
                    self.interruption = .other
                }
            }
            return
        }
        if needsRebuild || !isConfigured {
            guard configure(position: wantedPosition) == nil else {
                retry(ticket, mediaServicesWereReset: false)
                return
            }
            needsRebuild = false
            isConfigured = true
        }
        DispatchQueue.main.async {
            guard self.lifecycle.isCurrent(ticket) else { return }
            let zoom = self.heldZoom ?? self.currentRawZoom
            let track = self.clips.plannedTrack()
            self.queue.async {
                guard self.returnNumber == number, self.lifecycle.isCurrent(ticket) else { return }
                self.resume(ticket, zoom: zoom, track: track)
            }
        }
    }

    private func resume(_ ticket: Int, zoom: CGFloat, track: YapClipAudio.Track) {
        var sounds: YapClipAudio.Track?
        // A clip that is recording has the camera back already.
        if sessionMedia == .video, !clips.isRecording {
            session.beginConfiguration()
            sounds = clips.reattach(to: session, track: track)
            session.commitConfiguration()
        }
        if !session.isRunning {
            session.startRunning()
        }
        guard lifecycle.isCurrent(ticket) else {
            // Closed while it was starting, as in `configureAndRun`.
            session.stopRunning()
            return
        }
        guard session.isRunning else {
            if !session.isInterrupted {
                retry(ticket, mediaServicesWereReset: false)
            }
            return
        }
        var restored = zoom
        if let device = input?.device {
            let setup = Self.zoomSetup(for: device, position: device.position)
            restored = CGFloat(setup.clamped(Double(zoom)))
            setZoom(restored, on: device)
            adaptFrameRate()
        }
        DispatchQueue.main.async {
            guard self.lifecycle.isCurrent(ticket) else { return }
            self.heldZoom = nil
            self.rampTarget = nil
            self.currentRawZoom = restored
            if let sounds {
                self.clipAudio = sounds
            }
            self.interruption = nil
            self.isRecovering = false
            self.state = .running
            if track == .sound, let sounds, sounds != .sound {
                self.restoreSound(ticket, tries: 3)
            }
        }
    }

    /// The call that has just ended can keep the microphone for a moment longer than the
    /// camera. Asked for again, so that the clips after it are not all silent. Main thread.
    private func restoreSound(_ ticket: Int, tries: Int) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.lifecycle.isCurrent(ticket), self.media == .video, self.isOperable,
                  !self.isRecording, !self.isSwitchingMedia, self.clips.plannedTrack() == .sound else { return }
            self.queue.async { [weak self] in
                guard let self, self.lifecycle.isCurrent(ticket), self.session.isRunning,
                      self.sessionMedia == .video, !self.clips.isRecording else { return }
                self.session.beginConfiguration()
                let sounds = self.clips.reattach(to: self.session, track: .sound)
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    guard self.lifecycle.isCurrent(ticket) else { return }
                    if sounds == .sound {
                        self.clipAudio = .sound
                    } else {
                        self.restoreSound(ticket, tries: tries - 1)
                    }
                }
            }
        }
    }

    /// Ahead of what the camera itself says its zoom is once it has been taken away.
    private func holdZoomNow() {
        DispatchQueue.main.async {
            guard self.state == .running else { return }
            self.holdZoom()
        }
    }

    /// Main thread. The first one counts: what the camera says after that is not the user's.
    private func holdZoom() {
        if heldZoom == nil {
            heldZoom = currentRawZoom
        }
    }

    /// A photo the camera failed under will not come any more. On the session queue.
    private func failPendingPhoto() {
        guard let completion else { return }
        self.completion = nil
        DispatchQueue.main.async {
            self.isCapturing = false
            completion(nil)
        }
    }

    // MARK: Heat

    /// Fewer frames as the camera heats up, before iOS switches it off. On the session queue.
    private func observePressure(of device: AVCaptureDevice) {
        pressureObservation?.invalidate()
        settleFrameRate(of: device)
        pressureObservation = device.observe(\.systemPressureState) { [weak self] _, _ in
            self?.queue.async {
                self?.adaptFrameRate()
            }
        }
    }

    /// The camera or its format has changed: how fast it runs by itself is read again.
    private func settleFrameRate(of device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.activeVideoMinFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = .invalid
        let shortest = device.activeVideoMinFrameDuration.seconds
        device.unlockForConfiguration()
        baseFrameRate = shortest.isFinite && shortest > 0 ? 1 / shortest : 0
        frameRate = baseFrameRate
        adaptFrameRate()
    }

    private func adaptFrameRate() {
        guard let device = input?.device, baseFrameRate > 0 else { return }
        let pressure = Self.pressure(of: device)
        let wanted = YapCameraResiliencePolicy.frameRate(
            base: baseFrameRate, pressure: pressure, current: frameRate, isRecording: clips.isRecording
        )
        guard abs(wanted - frameRate) > 0.5 else { return }
        if wanted >= baseFrameRate {
            guard (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            device.activeVideoMinFrameDuration = .invalid
            device.activeVideoMaxFrameDuration = .invalid
            frameRate = baseFrameRate
        } else {
            guard let rate = YapCameraResiliencePolicy.supportedFrameRate(
                wanted,
                ranges: device.activeFormat.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate },
                limits: Self.effectLimits(of: device)
            ), rate < frameRate || !clips.isRecording, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
            // The longest first: the shortest may not be over it.
            if device.activeVideoMaxFrameDuration < duration {
                device.activeVideoMaxFrameDuration = duration
            }
            device.activeVideoMinFrameDuration = duration
            frameRate = rate
        }
        yapLog(.app, "camera.frame_rate", ["fps": Int(frameRate.rounded()), "pressure": pressure.rawValue])
    }

    private static func pressure(of device: AVCaptureDevice) -> YapCameraPressure {
        switch device.systemPressureState.level {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        case .shutdown: return .shutdown
        default: return .nominal
        }
    }

    /// The frame rates the video effects that are on in Control Center allow.
    private static func effectLimits(of device: AVCaptureDevice) -> [ClosedRange<Double>] {
        let format = device.activeFormat
        var limits: [AVFrameRateRange?] = []
        if device.isCenterStageActive { limits.append(format.videoFrameRateRangeForCenterStage) }
        if device.isPortraitEffectActive { limits.append(format.videoFrameRateRangeForPortraitEffect) }
        if device.isStudioLightActive { limits.append(format.videoFrameRateRangeForStudioLight) }
        if #available(iOS 18.0, *), device.isBackgroundReplacementActive {
            limits.append(format.videoFrameRateRangeForBackgroundReplacement)
        }
        return limits.compactMap { $0 }.map { $0.minFrameRate...$0.maxFrameRate }
    }

    /// The Camera Control's own zoom and exposure sliders, on iPhones that have it. A light
    /// press shows them; a full press is the shutter (`AVCaptureEventInteraction`).
    @available(iOS 18.0, *)
    private func configureCameraControl(for device: AVCaptureDevice) {
        guard session.supportsControls else { return }
        for control in session.controls {
            session.removeControl(control)
        }
        let controls: [AVCaptureControl] = [
            AVCaptureSystemZoomSlider(device: device),
            AVCaptureSystemExposureBiasSlider(device: device)
        ]
        for control in controls where session.canAddControl(control) {
            session.addControl(control)
        }
        session.setControlsDelegate(self, queue: queue)
    }

    func flip() {
        // Not in the middle of a clip: the camera would change under it.
        guard isOperable, !isRecording, !isSwitchingMedia else { return }
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            adoptSimulatedLenses(for: position == .back ? .front : .back)
            return
        }
        #endif
        queue.async { [weak self] in
            guard let self, self.isConfigured else { return }
            let current = self.input?.device.position ?? .back
            let next: AVCaptureDevice.Position = current == .back ? .front : .back
            guard self.configure(position: next) != nil else { return }
            // No such camera, or it would not start: go back to the one that works.
            if let problem = self.configure(position: current) {
                // "Try Again" sets it up from the start.
                self.isConfigured = false
                DispatchQueue.main.async {
                    // Only while the viewfinder is still up.
                    if self.state == .running {
                        self.state = problem
                    }
                }
            }
        }
    }

    /// Takes one photo. `completion` gets the camera's file (HEIC or JPEG) on the main
    /// thread, or `nil` when nothing was taken.
    func capturePhoto(_ completion: @escaping (Data?) -> Void) {
        guard isOperable, !isCapturing, !isRecording else { return }
        isCapturing = true
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                self.isCapturing = false
                completion(YapCameraSample.whiteboardPhoto())
            }
            return
        }
        #endif
        let angle = captureRotationAngle()
        queue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning, let connection = self.output.connection(with: .video) else {
                DispatchQueue.main.async {
                    self.isCapturing = false
                    completion(nil)
                }
                return
            }
            if let angle, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            self.completion = completion
            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .balanced
            settings.flashMode = .off
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        // `completion` is only ever touched on the session queue.
        queue.async {
            let completion = self.completion
            self.completion = nil
            DispatchQueue.main.async {
                self.isCapturing = false
                completion?(data)
            }
        }
    }
}

@available(iOS 18.0, *)
extension YapCameraController: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}

// MARK: - Preview

/// The viewfinder. It also carries the interaction that makes the hardware buttons a shutter.
///
/// It shows the controller's preview layer and leaves the layer's session alone, also as it is
/// taken down: see `YapCameraController`.
private final class YapCameraPreviewUIView: UIView {
    private let previewLayer: AVCaptureVideoPreviewLayer

    var onShutter: (() -> Void)?
    /// The camera's zoom as a pinch begins, and where a pinch wants it.
    var currentZoom: () -> CGFloat = { 1 }
    var onPinchZoom: ((CGFloat) -> Void)?
    private var zoomAtPinchStart: CGFloat = 1
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var captureInteraction: UIInteraction?

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(previewLayer)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
    }

    /// Two fingers on the viewfinder zoom, from where the zoom was when they came down.
    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            zoomAtPinchStart = currentZoom()
        case .changed:
            onPinchZoom?(zoomAtPinchStart * pinch.scale)
        default:
            break
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// The interaction is on the view exactly as long as the view is in a window.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            removeCaptureInteraction()
        } else {
            installCaptureInteraction()
        }
    }

    /// The Camera Control and both volume buttons take the photo: one click, on release,
    /// exactly as in Camera.
    private func installCaptureInteraction() {
        guard captureInteraction == nil, #available(iOS 17.2, *) else { return }
        let interaction = AVCaptureEventInteraction { [weak self] event in
            // A press that arrives after the viewfinder went away takes nothing.
            guard let self, self.window != nil, event.phase == .ended else { return }
            self.onShutter?()
        }
        addInteraction(interaction)
        captureInteraction = interaction
    }

    private func removeCaptureInteraction() {
        guard let captureInteraction else { return }
        removeInteraction(captureInteraction)
        self.captureInteraction = nil
    }

    /// The viewfinder is being taken down: the hardware buttons stop being a shutter here
    /// and now. The session is stopping on its own queue meanwhile, and nothing here may wait
    /// for it.
    func tearDown() {
        removeCaptureInteraction()
        onShutter = nil
        onPinchZoom = nil
        currentZoom = { 1 }
        rotation = nil
    }

    func setDevice(_ device: AVCaptureDevice?) {
        guard rotation?.device != device else {
            // The same camera, put back into the session, comes with a connection of its own.
            applyPreviewRotation()
            return
        }
        rotation = device.map { AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: previewLayer) }
        applyPreviewRotation()
    }

    /// The angle that makes a photo taken now upright, however the iPhone is held.
    var captureRotationAngle: CGFloat? {
        rotation?.videoRotationAngleForHorizonLevelCapture
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layOutPreview()
        applyPreviewRotation()
    }

    /// The picture fills the view: at once, or along with the rotation that is resizing it.
    private func layOutPreview() {
        guard previewLayer.superlayer === layer, previewLayer.frame != bounds else { return }
        CATransaction.begin()
        let duration = UIView.inheritedAnimationDuration
        if duration > 0 {
            CATransaction.setAnimationDuration(duration)
        } else {
            CATransaction.setDisableActions(true)
        }
        previewLayer.frame = bounds
        CATransaction.commit()
    }

    private func applyPreviewRotation() {
        guard let rotation, let connection = previewLayer.connection else { return }
        let angle = rotation.videoRotationAngleForHorizonLevelPreview
        if connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}

private struct YapCameraPreview: UIViewRepresentable {
    @ObservedObject var camera: YapCameraController
    let onShutter: () -> Void

    func makeUIView(context: Context) -> YapCameraPreviewUIView {
        let view = YapCameraPreviewUIView(previewLayer: camera.previewLayer)
        view.onShutter = onShutter
        view.currentZoom = { [weak camera] in camera?.currentRawZoom ?? 1 }
        view.onPinchZoom = { [weak camera] zoom in camera?.setPinchZoom(rawFactor: zoom) }
        camera.captureRotationAngle = { [weak view] in view?.captureRotationAngle }
        return view
    }

    func updateUIView(_ view: YapCameraPreviewUIView, context: Context) {
        view.onShutter = onShutter
        view.setDevice(camera.device)
    }

    static func dismantleUIView(_ view: YapCameraPreviewUIView, coordinator: ()) {
        view.tearDown()
    }
}

// MARK: - Frosted Glass

private extension View {
    /// Liquid Glass where there is any, the thin material before that. Always monochrome.
    @ViewBuilder
    func yapCameraGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
}

// MARK: - Camera Screen

struct YapCameraCaptureView: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    /// The microphone's level while Yap is listening: the sampler's strip shows it.
    @ObservedObject private var meter = YapDeckMeter.shared
    @StateObject private var camera = YapCameraController()
    @Environment(\.dismiss) private var dismiss

    @State private var mode: YapCameraMode
    /// What the pill above the deck says: the photo just saved, or that it was undone.
    @State private var notice: YapCaptureNotice?
    /// Takes the pill away again after a few seconds. Cancelled by Undo and by the next photo.
    @State private var noticeDismissal: Task<Void, Never>?
    @State private var viewing: YapVisualMoment?
    @State private var shutterFlash = false
    @State private var isSaving = false
    @State private var failureMessage: String?
    /// Close was pressed in the middle of a clip: the camera goes once the clip is saved.
    @State private var closesAfterClip = false
    /// The camera was opened for a clip and has been set to Video for it. Once: after a call
    /// it stays on what the user has set it to since.
    @State private var hasSetRequestedMedia = false

    init() {
        _mode = State(initialValue: YapCameraMode(kind: YapVisualCaptureService.shared.defaultKind))
    }

    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled
    }

    /// The photo "Saved · Undo" is about, while it is still there to undo.
    private var savedNotice: (moment: YapVisualMoment, destination: String?)? {
        guard case .saved(let id, let destination) = notice, let moment = visual.moment(id) else { return nil }
        return (moment, destination)
    }

    /// The pill is up: either "Saved" for a photo that still exists, or "Undone".
    private var isShowingNotice: Bool {
        notice == .undone || savedNotice != nil
    }

    /// What is being recorded, here and on the Mac a photo goes to. The same value the
    /// line under "Saved" and the mode the camera opens on are made from, so the pill
    /// never names a Mac that Privacy Lock, the photo sync switch, another primary Mac or
    /// a poll that failed has taken out of it.
    private var recordingContext: YapCaptureDestination {
        visual.captureDestination
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // The picture fills the screen and never sizes it: whatever is wider than
                // the screen is cut off, and the deck keeps the screen's width.
                Color.black
                    .overlay { viewfinder }
                    .clipped()
                    .ignoresSafeArea()

                Color.white
                    .opacity(shutterFlash ? 0.55 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 12)
                    message
                        .padding(.bottom, 10)
                    YapCameraDeck(
                        state: deckState(width: geo.size.width, bottomInset: geo.safeAreaInsets.bottom),
                        actions: deckActions
                    )
                }
                // The deck goes down to the edge of the screen, under the home indicator.
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        // A camera is dark whatever the rest of the app is set to.
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: notice)
        .animation(.easeOut(duration: 0.18), value: camera.lensOptions)
        .animation(.easeOut(duration: 0.18), value: camera.media)
        .onAppear {
            // A clip only ever takes the microphone when nothing else in Yap has it.
            camera.clips.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
            camera.clips.activateAudioSession = { [speech = model.speechService] in try speech.activateClipAudioSession($0, switchOn: $1) }
            camera.clips.deactivateAudioSession = { [speech = model.speechService] in speech.releaseClipAudioSession($0) }
            meter.watch()
            camera.start()
        }
        .onDisappear {
            meter.unwatch()
            camera.stop()
            noticeDismissal?.cancel()
            visual.cancelVoiceCaption()
            // What was just taken goes to the Mac now, with whatever was added to it.
            visual.mediaSync.uploadPendingSoon(after: 0.5, reason: .afterCapture)
        }
        // Opened to record a clip: set to Video as soon as there is a camera to set.
        .onChange(of: camera.isOperable, initial: true) { _, isOperable in
            if isOperable, !hasSetRequestedMedia, visual.requestedMedia == .video {
                camera.setMedia(.video)
            }
        }
        .onChange(of: camera.media) { _, media in
            if media == .video { hasSetRequestedMedia = true }
        }
        .sheet(item: $viewing) { moment in
            // Shows nothing of it under Privacy Lock, should the lock come on while it is up.
            YapVisualMomentDetailView(momentID: moment.id)
                .environmentObject(model)
        }
        .onChange(of: isPrivacyLocked, initial: true) { _, locked in
            if locked { viewing = nil }
        }
        .yapScreenAwake(.init(
            isRecording: camera.isRecording || (model.activeMeeting != nil && !model.isMeetingPaused),
            isCamera: true,
            isFilming: camera.isRecording
        ))
        .accessibilityIdentifier("camera_capture_view")
    }

    // MARK: Deck

    /// `24 mm`, `120 mm · 4K`: the lens the zoom is on, and how sharp a clip is.
    private var readout: String {
        // The back camera before it is running, or with one lens and no stops, is on 1×.
        var factor: Double? = camera.position == .back ? 1 : nil
        if camera.position == .back, !camera.lensOptions.isEmpty {
            let raw = Double(camera.currentRawZoom)
            // On a stop it is that lens's own focal length; between two it follows the zoom.
            let onStop = camera.lensOptions.first { abs(raw - $0.rawZoomFactor) <= $0.rawZoomFactor * 0.01 }
            factor = onStop?.displayFactor
                ?? YapCameraLensPlanner.displayFactor(forRawZoom: raw, wideRawFactor: Double(camera.wideRawZoom))
        }
        return YapCameraReadout.line(
            displayFactor: factor,
            isVideo: camera.media == .video,
            videoQuality: camera.videoQuality
        )
    }

    private func deckState(width: CGFloat, bottomInset: CGFloat) -> YapCameraDeckState {
        YapCameraDeckState(
            deck: model.deck,
            mode: mode,
            media: camera.media,
            useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers,
            isRecording: camera.isRecording,
            recordingStartedAt: camera.recordingStartedAt,
            isBusy: camera.isCapturing || isSaving,
            isOperable: camera.isOperable && !camera.isSwitchingMedia,
            isBackCamera: camera.position == .back,
            lenses: camera.position == .back ? camera.lensOptions : [],
            zoomSetup: camera.zoomSetup,
            rawZoom: Double(camera.currentRawZoom),
            readout: readout,
            last: YapPrivacyLock.storedMedia(visual.moments.first, isLocked: isPrivacyLocked),
            levels: visual.isMicrophoneInUse ? meter.history.levels : [],
            width: width,
            bottomInset: bottomInset
        )
    }

    private var deckActions: YapCameraDeckActions {
        YapCameraDeckActions(
            shutter: shoot,
            setMode: { item in
                guard mode != item, !camera.isRecording else { return }
                YapHaptics.light()
                mode = item
            },
            selectLens: { camera.selectLens($0) },
            zoom: { camera.setPinchZoom(rawFactor: CGFloat($0)) },
            flip: {
                YapHaptics.light()
                camera.flip()
            },
            openLast: {
                guard !camera.isRecording, let last = visual.moments.first else { return }
                open(last)
            }
        )
    }

    /// Opens a stored photo or clip over the viewfinder. None is under Privacy Lock.
    private func open(_ moment: YapVisualMoment) {
        viewing = YapPrivacyLock.storedMedia(moment, isLocked: isPrivacyLocked)
    }

    // MARK: Viewfinder

    @ViewBuilder
    private var viewfinder: some View {
        switch camera.state {
        case .starting, .running:
            YapCameraPreview(camera: camera, onShutter: shoot)
        case .denied:
            unavailable(
                title: "Camera Access Is Off",
                message: "Allow the camera for Yap in Settings to snap whiteboards, slides and moments.",
                systemImage: "camera.badge.ellipsis"
            ) {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("camera_open_settings")
            }
        case .unavailable:
            #if DEBUG && targetEnvironment(simulator)
            // The Simulator has no camera. A drawn whiteboard stands where the picture
            // would be, and the shutter takes it: a photo of it, or a clip, goes through
            // everything a real one does. Storing, reading the text, Catch-Up, Vibes, the Mac.
            YapCameraSampleScene()
                .accessibilityIdentifier("camera_sample_scene")
            #else
            unavailable(
                title: "No Camera",
                message: "This device has no camera Yap can use.",
                systemImage: "camera"
            ) {}
            #endif
        case .failed:
            unavailable(
                title: "Camera Unavailable",
                message: "The camera couldn't be started. Close other apps using it and try again.",
                systemImage: "exclamationmark.triangle"
            ) {
                Button("Try Again") {
                    camera.start()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func unavailable<Actions: View>(
        title: String,
        message: String,
        systemImage: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(message)
        } actions: {
            actions()
        }
        .padding(.horizontal, 24)
        // Clear of the deck, which takes the lower third of the screen.
        .padding(.bottom, 260)
        .accessibilityIdentifier("camera_unavailable")
    }

    // MARK: Top Bar

    /// Close, Photo | Video, and the clip's clock while one is recording. Under them, what
    /// is being recorded and so where a photo taken now is filed.
    private var topBar: some View {
        VStack(spacing: 10) {
            ZStack {
                mediaSwitch
                HStack(spacing: 0) {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .yapCameraGlass(in: Circle())
                    }
                    .accessibilityLabel("Close Camera")
                    .accessibilityIdentifier("camera_close_button")
                    Spacer(minLength: 0)
                    // The sampler and the white housing have the clip's clock on the deck.
                    if camera.isRecording, model.deck.style == .monolith {
                        clipClock
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
            }
            recordingPill
            pauseChip
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .animation(.easeOut(duration: 0.18), value: camera.isRecording)
        .animation(.easeOut(duration: 0.18), value: camera.pauseText)
    }

    /// Why the picture stands still, for as long as it does. It goes by itself: there is
    /// nothing for the user to do.
    @ViewBuilder
    private var pauseChip: some View {
        if let text = camera.pauseText {
            Label(text, systemImage: "pause.fill")
                .font(.footnote.weight(.medium))
                .imageScale(.small)
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(Color.black.opacity(0.62), in: Capsule())
                .transition(.opacity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(text)
                .accessibilityIdentifier("camera_pause_chip")
        }
    }

    /// Photo | Video: what the shutter takes. Not to be changed in the middle of a clip.
    private var mediaSwitch: some View {
        HStack(spacing: 2) {
            ForEach(YapCaptureMedia.allCases) { item in
                let isSelected = item == camera.media
                Button {
                    guard camera.media != item else { return }
                    YapHaptics.light()
                    camera.setMedia(item)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: item == .photo ? "camera.fill" : "video.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(item.title)
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.85))
                    .padding(.horizontal, 13)
                    .frame(height: 34)
                    .background {
                        if isSelected { Capsule().fill(Color.white) }
                    }
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -5)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityIdentifier("camera_media_\(item.rawValue)")
            }
        }
        .padding(3)
        .yapCameraGlass(in: Capsule())
        .disabled(camera.isRecording || camera.isSwitchingMedia || !camera.isOperable)
        .opacity(camera.isRecording || !camera.isOperable ? 0.5 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_media_switch")
    }

    /// `● 0:14` beside the switch while a clip is recording.
    private var clipClock: some View {
        HStack(spacing: 6) {
            Circle().fill(YapDeckInk.red).frame(width: 8, height: 8)
                .shadow(color: YapDeckInk.red.opacity(0.9), radius: 3)
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                Text(YapCameraReadout.clock(camera.recordingStartedAt.map { context.date.timeIntervalSince($0) } ?? 0))
                    .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 34)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording")
        .accessibilityIdentifier("camera_clip_clock")
    }

    /// Close. In the middle of a clip the clip is ended and saved first.
    private func close() {
        guard camera.isRecording else {
            dismiss()
            return
        }
        closesAfterClip = true
        camera.stopRecording()
    }

    /// Says what is being recorded, and so where a whiteboard taken now is filed: the
    /// meeting on this iPhone by its title, and a meeting or Ambient on the paired Mac
    /// beside it. One capsule for both.
    @ViewBuilder
    private var recordingPill: some View {
        let context = recordingContext
        if context.statusTitle != nil {
            let macMode = context.remoteMacMode
            // A clip stays on this iPhone, so the Mac is not where it goes.
            let showsMac = macMode?.isActive == true && camera.media == .photo
            if model.activeMeeting != nil || showsMac {
                HStack(spacing: 8) {
                    if let meeting = model.activeMeeting {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(YapTheme.recording)
                                .frame(width: 7, height: 7)
                            Text(meeting.title.isEmpty ? "Meeting" : meeting.title)
                                .lineLimit(1)
                        }
                        if showsMac {
                            Capsule()
                                .fill(.white.opacity(0.3))
                                .frame(width: 1, height: 14)
                        }
                    }
                    if showsMac, let macMode {
                        HStack(spacing: 5) {
                            Image(systemName: "desktopcomputer")
                                .imageScale(.small)
                            Text(macMode == .meeting ? "Mac Meeting" : "Mac Ambient")
                                .lineLimit(1)
                        }
                        // The meeting's title gives way, not what the Mac is doing.
                        .fixedSize()
                        .layoutPriority(1)
                    }
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 32)
                .yapCameraGlass(in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(context.statusAccessibilityLabel ?? "Recording")
                .accessibilityIdentifier("camera_recording_pill")
            }
        }
    }

    // MARK: Message

    /// Above the deck, and only when there is something to say: what went wrong, "Saved" with
    /// Undo for a few seconds, or that a clip has no sound.
    @ViewBuilder
    private var message: some View {
        if let failureMessage {
            Text(failureMessage)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .yapCameraGlass(in: Capsule())
                .accessibilityIdentifier("camera_failure_message")
        } else if isShowingNotice {
            noticePill
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if camera.media == .video, let silent = YapClipAudio.notice(for: camera.clipAudio) {
            Label(silent, systemImage: "mic.slash.fill")
                .font(.footnote.weight(.medium))
                .imageScale(.small)
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                // Dark of its own: what is behind it is, often as not, a whiteboard.
                .background(Color.black.opacity(0.62), in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(YapClipAudio.explanation(for: camera.clipAudio) ?? silent)
                .accessibilityIdentifier("camera_silent_badge")
        }
    }

    // MARK: Saved, Undo

    /// "Saved" with the photo's thumbnail and Undo, or "Undone". Small, and gone by itself.
    @ViewBuilder
    private var noticePill: some View {
        if let saved = savedNotice {
            YapCaptureUndoPill(
                moment: saved.moment,
                destination: saved.destination,
                isLocked: isPrivacyLocked,
                onOpen: { open(saved.moment) },
                onUndo: { undo(saved.moment) }
            )
        } else if notice == .undone {
            Label("Undone", systemImage: "arrow.uturn.backward")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .yapCameraGlass(in: Capsule())
                .accessibilityIdentifier("camera_undone_pill")
        }
    }

    /// Shows `notice` and takes it away again after `seconds`, unless Undo or the next
    /// photo gets there first.
    private func show(_ notice: YapCaptureNotice, for seconds: TimeInterval) {
        noticeDismissal?.cancel()
        self.notice = notice
        noticeDismissal = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled, self.notice == notice else { return }
            self.notice = nil
        }
    }

    /// Undo: the photo or the clip that was just saved is gone again, from this iPhone
    /// and, when it went there, from the Mac.
    private func undo(_ moment: YapVisualMoment) {
        noticeDismissal?.cancel()
        visual.undoCapture(moment)
        YapHaptics.medium()
        show(.undone, for: YapCaptureUndo.undoneDuration)
        AccessibilityNotification.Announcement(moment.isVideo ? "Clip undone" : "Photo undone").post()
    }

    // MARK: Shooting

    /// The on-screen shutter, a volume button or the Camera Control. Set to Video it
    /// starts a clip, and the next press ends it.
    private func shoot() {
        // A volume button pressed while a photo is open at full size is not a shutter.
        guard camera.isOperable, viewing == nil else { return }
        guard camera.media == .photo else {
            toggleRecording()
            return
        }
        guard !camera.isCapturing else { return }
        // A caption still being dictated belongs to the photo before this one.
        visual.finishVoiceCaption()
        failureMessage = nil
        withAnimation(.easeOut(duration: 0.06)) {
            shutterFlash = true
        }
        withAnimation(.easeIn(duration: 0.22).delay(0.06)) {
            shutterFlash = false
        }
        camera.capturePhoto { data in
            guard let data else {
                failureMessage = "That photo didn't come out. Try again."
                YapHaptics.warning()
                return
            }
            save(data)
        }
    }

    private func save(_ photoData: Data) {
        let kind = mode.kind
        // Where it goes is what is being recorded as the shutter is pressed.
        let destination = visual.captureDestinationLabel(for: kind)
            ?? mode.savedPlace(useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers)
        isSaving = true
        Task { @MainActor in
            let moment = await visual.capture(photoData: photoData, kind: kind)
            isSaving = false
            if let moment {
                // Saved already. The pill takes the place of the one for the photo before.
                show(
                    .saved(id: moment.id, destination: destination),
                    for: YapCaptureUndo.savedDuration(voiceOverRunning: UIAccessibility.isVoiceOverRunning)
                )
                YapHaptics.light()
                AccessibilityNotification.Announcement("Photo saved").post()
            } else {
                failureMessage = "That photo couldn't be saved."
                YapHaptics.warning()
            }
        }
    }

    // MARK: Recording a Clip

    private func toggleRecording() {
        if camera.isRecording {
            YapHaptics.medium()
            camera.stopRecording()
            return
        }
        guard !camera.isSwitchingMedia, !isSaving else { return }
        visual.finishVoiceCaption()
        failureMessage = nil
        // The pill for the photo before would sit over a clip it has nothing to do with.
        noticeDismissal?.cancel()
        notice = nil
        let kind = YapVisualCaptureService.clipKind(for: mode.kind)
        // Where it is kept is what is being recorded as the clip begins.
        let destination = visual.clipDestinationLabel(for: kind) ?? YapCameraMode.moment.savedPlace(useRealPhotoDayCovers: false)
        let meetingId = model.activeMeeting?.id
        YapHaptics.medium()
        AccessibilityNotification.Announcement("Recording").post()
        camera.startRecording { clip in
            guard let clip else {
                failureMessage = "That clip didn't come out. Try again."
                YapHaptics.warning()
                finishClosing()
                return
            }
            save(clip, kind: kind, meetingId: meetingId, destination: destination)
        }
    }

    private func save(_ clip: YapRecordedClip, kind: YapVisualMomentKind, meetingId: UUID?, destination: String?) {
        isSaving = true
        // The lock button ends a clip as well, and Yap is on its way to the background then.
        let hold = YapBackgroundHold(name: "YapClipSave")
        Task { @MainActor in
            defer { hold.end() }
            let moment = await visual.capture(clip: clip, kind: kind, meetingId: meetingId)
            isSaving = false
            if let moment {
                show(
                    .saved(id: moment.id, destination: destination),
                    for: YapCaptureUndo.savedDuration(voiceOverRunning: UIAccessibility.isVoiceOverRunning)
                )
                YapHaptics.light()
                AccessibilityNotification.Announcement("Clip saved").post()
            } else {
                failureMessage = "That clip couldn't be saved."
                YapHaptics.warning()
            }
            finishClosing()
        }
    }

    /// Close was pressed while a clip was recording: it is saved now, and the camera goes.
    private func finishClosing() {
        guard closesAfterClip else { return }
        closesAfterClip = false
        dismiss()
    }
}

// MARK: - Saved, Undo

/// What the pill above the deck is saying.
private enum YapCaptureNotice: Equatable {
    /// The photo or clip that was just saved, and where it went (`Meeting & Mac Ambient`).
    case saved(id: UUID, destination: String?)
    case undone
}

/// The pill that comes up after the shutter. The photo is already saved, and the
/// viewfinder stays clear: a thumbnail that opens the photo, "Saved" with where it went,
/// and Undo.
private struct YapCaptureUndoPill: View {
    let moment: YapVisualMoment
    /// `Meeting`, `Ambient & Mac Meeting`. `nil` when nothing is being recorded.
    let destination: String?
    /// Privacy Lock is on: the photo is not shown, and Undo is still offered.
    let isLocked: Bool
    let onOpen: () -> Void
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if !isLocked {
                // The photo itself: a caption, the cover switch, its text and Delete are there.
                Button(action: onOpen) {
                    YapVisualThumbnail(moment: moment, side: 38, cornerRadius: 9)
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottomTrailing) {
                    if moment.isVideo {
                        Image(systemName: "video.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Color.black.opacity(0.7), in: Circle())
                            .offset(x: 3, y: 3)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel(moment.isVideo ? "View Clip" : "View Photo")
                .accessibilityHint("Add a caption, set it as the Vibes cover, or delete it")
                .accessibilityIdentifier("camera_undo_thumbnail")
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("Saved")
                    .font(.subheadline.weight(.semibold))
                if let destination {
                    Text(destination)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                        .accessibilityIdentifier("camera_undo_destination")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(destination.map { "Saved to \($0)" } ?? "Saved")

            Button(action: onUndo) {
                Text("Undo")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Color.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
            .accessibilityHint(moment.isVideo ? "Deletes the clip that was just taken" : "Deletes the photo that was just taken")
            .accessibilityIdentifier("camera_undo_button")
        }
        .foregroundStyle(.white)
        .padding(.leading, isLocked ? 14 : 7)
        .padding(.trailing, 9)
        .padding(.vertical, 7)
        .yapCameraGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_undo_pill")
    }
}

// MARK: - Presenting the Camera

/// Puts the camera over the whole app whenever something asks for it: the Ambient tab's
/// camera button, the capture intent, or `yap://camera`.
struct YapCameraCaptureHost: ViewModifier {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $visual.isCameraPresented) {
            YapCameraCaptureView()
                .environmentObject(model)
                .environmentObject(model.sync)
        }
    }
}

// MARK: - Simulator Sample

#if DEBUG && targetEnvironment(simulator)
/// What the Simulator's camera looks at: the drawn whiteboard the shutter takes.
private struct YapCameraSampleScene: View {
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(white: 0.1)
            if let image {
                // All of it, in the part of the screen the deck leaves free.
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(.bottom, 170)
            }
            // The light falls off towards the edges, as it does through a lens.
            RadialGradient(colors: [.clear, .black.opacity(0.45)], center: .center, startRadius: 160, endRadius: 520)
        }
        .clipped()
        .task {
            image = UIImage(data: YapCameraSample.whiteboardPhoto())
        }
        .accessibilityLabel("Sample whiteboard")
    }
}

enum YapCameraSample {
    /// A few seconds of that whiteboard as a movie, as the camera would leave a clip: in
    /// the temporary directory. `nil` when it could not be written.
    static func clip(seconds: Double) async -> URL? {
        let width = 960
        let height = 720
        let framesPerSecond: Int32 = 5
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-clip-\(UUID().uuidString).mov")
        guard let source = UIImage(data: whiteboardPhoto())?.cgImage,
              let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ] as CFDictionary, &made)
        guard let frame = made else { return nil }
        CVPixelBufferLockBaseAddress(frame, [])
        if let context = CGContext(
            data: CVPixelBufferGetBaseAddress(frame), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(frame), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) {
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        CVPixelBufferUnlockBaseAddress(frame, [])

        let frames = max(2, Int(seconds * Double(framesPerSecond)))
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: framesPerSecond)) else {
                break
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: framesPerSecond))
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }

    /// A whiteboard drawn in code, as the JPEG a camera would hand over.
    static func whiteboardPhoto() -> Data {
        let size = CGSize(width: 2_000, height: 1_500)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.96, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let lines: [(String, UIColor, CGFloat)] = [
                ("LAUNCH PLAN", UIColor(red: 0.05, green: 0.15, blue: 0.6, alpha: 1), 150),
                ("Ship beta Friday", .darkGray, 110),
                ("QA sign-off Thursday", .darkGray, 110),
                ("Budget 42K approved", UIColor(red: 0.75, green: 0.1, blue: 0.1, alpha: 1), 110)
            ]
            var y: CGFloat = 170
            for (text, color, pointSize) in lines {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: pointSize, weight: .bold),
                    .foregroundColor: color
                ]
                (text as NSString).draw(at: CGPoint(x: 150, y: y), withAttributes: attributes)
                y += pointSize * 2.1
            }
        }
        return image.jpegData(compressionQuality: 0.92) ?? Data()
    }
}
#endif
