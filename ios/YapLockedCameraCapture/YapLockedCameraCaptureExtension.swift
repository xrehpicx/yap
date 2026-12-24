import AVFoundation
import AVKit
import ExtensionKit
import LockedCameraCapture
import SwiftUI
import UIKit
import YapCore

// Yap's camera while the iPhone is locked.
//
// iOS runs this extension when Yap is the app chosen for the hardware capture button or a
// capture control and the phone has not been unlocked. It is a camera of its own, drawn as the
// user's: the theme they chose, by the same housings the app draws (`YapCameraDeck`), with the
// lenses of the back camera (0.5×, 1×, 2×, 3× or 5×, opening on 1×), Flip, flash, a grid,
// Natural and the shapes. A tap is a photo and a hold is a clip, as there (`YapShutterPress`),
// and a clip never has sound: there is no microphone here at all, so a meeting that is being
// recorded goes on undisturbed. Which theme, and whether Privacy Lock is on, is what Yap last
// said (`YapCameraCaptureContext`). It cannot reach the shared container or
// the network from here, so it does one thing with a photo: writes it into the folder the
// system lends it (`LockedCameraCaptureSession.sessionContentURL`), named so that the app
// knows what it is and which meeting it was taken in (`YapLockedCaptureFile`). Yap picks
// the photos up the next time it runs
// (`YapLockedCaptureImporter`), reads their text there, and files them like any other.
// Until then a photo is one file, so Undo right after the shutter is deleting that file.
//
// Nothing of Yap's is shown here but what was just taken: the photos and clips in that one folder
// (`YapLockedCaptureReview`). Under Privacy Lock the camera is off, as Yap's own is, and so it is
// while there is no telling. Which of those it is, is `YapLockedCameraGate`'s to say, and the screen
// is drawn from it: never only black for longer than a quarter of a second.
//
// This is the only one of Yap's extensions that links AVFoundation. The keyboard and the
// widget extension must not, and none of this file is compiled into either.

@main
struct YapLockedCameraCapture: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            YapLockedCaptureView(session: session)
        }
    }
}

// MARK: - Camera

/// The capture session, off the main thread, and the photos it writes.
final class YapLockedCamera: NSObject, ObservableObject, @unchecked Sendable {
    enum Status: Equatable {
        case starting
        case running
        case denied
        case unavailable
        /// Privacy Lock is on, or nobody has said that it is not.
        case held
    }

    @Published private(set) var status: Status = .starting
    /// Photos and clips written to the session folder so far.
    @Published private(set) var savedCount = 0
    /// A clip is being recorded, or is about to be, and when it began once it has.
    @Published private(set) var isRecording = false
    @Published private(set) var recordingStartedAt: Date?
    /// A photo is being taken or written.
    @Published private(set) var isCapturing = false
    /// The last save failed: the shutter says so once.
    @Published private(set) var lastSaveFailed = false
    /// The photo that was just written, while it can still be undone.
    @Published private(set) var lastSaved: Saved?
    /// Everything taken since the iPhone was locked, oldest first: what is in the session folder.
    @Published private(set) var captures: [YapLockedCaptureFile] = []
    /// The newest of them, small.
    @Published private(set) var latestThumbnail: UIImage?
    @Published private(set) var isBackCamera = true
    /// The camera in use has a flash.
    @Published private(set) var hasFlash = false
    @Published private(set) var activeDevice: AVCaptureDevice?
    /// How sharp a clip is.
    @Published private(set) var videoQuality = YapCameraReadout.VideoQuality.hd1080
    #if DEBUG && targetEnvironment(simulator)
    /// The Simulator has no camera. A drawn picture stands in for it.
    @Published private(set) var isSimulated = false
    #endif

    enum Flash: CaseIterable {
        case off, auto, on

        var mode: AVCaptureDevice.FlashMode {
            switch self {
            case .off: return .off
            case .auto: return .auto
            case .on: return .on
            }
        }
    }

    var flash = Flash.off
    /// How sharp the user's own clips are at most. Settled as the camera is first set up.
    var wantedQuality = YapCameraReadout.VideoQuality.hd1080
    /// The stops of the lens picker, and how far the camera zooms.
    @Published private(set) var zoomSetup: YapCameraZoomSetup = .none
    /// The camera's zoom right now, as the device counts it.
    @Published private(set) var currentRawZoom: CGFloat = 1.0

    /// A photo in the session folder, by the name it was written under.
    struct Saved: Equatable {
        var fileName: String
        var thumbnail: UIImage?
    }

    /// The picture only: no microphone is ever added, and the audio session is left as it is,
    /// so a meeting or Ambient being recorded by Yap goes on undisturbed.
    let session: AVCaptureSession = {
        let session = AVCaptureSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        return session
    }()

    private let queue = DispatchQueue(label: "app.yap.locked-camera.session")
    private let output = AVCapturePhotoOutput()
    /// The clips. In the session from the start, so that holding the shutter sets nothing up.
    private let movie = AVCaptureMovieFileOutput()
    /// The shutter was let go of before the camera had begun to record. Main thread.
    private var stopsOnceStarted = false
    /// What the clip being recorded is, and when it began. Only touched on the session queue.
    private var clipShot: Shot?
    private var clipStartedAt: Date?
    /// The angle that makes a clip upright, from the viewfinder. Main thread.
    var captureRotationAngle: () -> CGFloat? = { nil }
    /// The camera has taken a photo on and is about to expose. Main thread.
    var onAccepted: () -> Void = {}
    private let lifecycle = YapCameraLifecycle()
    private var isConfigured = false
    private let contentURL: URL
    /// The camera in use. Only touched on the session queue.
    private var device: AVCaptureDevice?
    private var position: AVCaptureDevice.Position = .back
    private var zoomObservation: NSKeyValueObservation?
    /// The zoom a tap on a stop is moving to: the picker says it until the camera is
    /// there. Main thread.
    private var rampTarget: (zoom: CGFloat, until: Date)?
    /// The name `save` last wrote a photo under. Read under `pendingLock`.
    private var lastWrittenFileName: String?
    /// What a photo was taken as: its kind, and the meeting being recorded at the time.
    private struct Shot {
        var kind: YapVisualMomentKind
        var meetingId: UUID?
        var setup = YapLockedCaptureSetup()
    }

    /// Each photo in flight, by the capture's unique ID. The photo comes back on a queue
    /// of the system's choosing, so it is read under a lock.
    private let pendingLock = NSLock()
    private var pendingShots: [Int64: Shot] = [:]
    /// Privacy Lock is on, or there is no telling. Read under `pendingLock`: nothing is started or shown.
    private var isShut = true
    /// It was open, and is shut only until Yap's word has been read again. What was being taken as Yap's
    /// camera was left is still written. Read under `pendingLock`.
    private var isPaused = false

    private func remember(_ shot: Shot, for id: Int64) {
        pendingLock.lock()
        pendingShots[id] = shot
        pendingLock.unlock()
    }

    private func takeShot(for id: Int64) -> Shot {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingShots.removeValue(forKey: id) ?? Shot(kind: .whiteboard, meetingId: nil)
    }

    /// How this launch went, for the log and for Yap.
    let trail: YapLockedCameraTrail

    init(contentURL: URL) {
        self.contentURL = contentURL
        // Read as the extension comes up, and only read: asking is `start`'s, which is not before
        // Yap has said that Privacy Lock is off.
        trail = YapLockedCameraTrail(folder: contentURL, access: Self.access)
        super.init()
    }

    /// Whether Yap may use the camera, as iOS has it now.
    private static var access: YapLockedCameraBreadcrumb.Access {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorized: return .authorized
        @unknown default: return .other
        }
    }

    // MARK: Privacy Lock

    private var isHeld: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return isShut
    }

    /// Privacy Lock was found on: nothing more is written, not even what was being taken.
    private var refusesFiles: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return isShut && !isPaused
    }

    /// What Yap last said of Privacy Lock. With it on the camera stops, nothing more is written, and
    /// no picture of what was taken is left in memory. The files stay, for Yap. Main thread.
    func hold(_ held: Bool) {
        pendingLock.lock()
        isShut = held
        isPaused = false
        pendingLock.unlock()
        guard held else {
            // One that would not start is told to again, each time Yap has been asked.
            if status == .held || status == .unavailable { status = .starting }
            readSession()
            return
        }
        stop()
        forgetSession()
        status = .held
    }

    /// The camera was left. It stays off, with nothing of what was taken on screen or in memory, until
    /// `hold(false)`: Privacy Lock can be turned on meanwhile. A photo or a clip that was being taken is
    /// still finished, as the lock button is how many of them end. Main thread.
    func pause() {
        pendingLock.lock()
        let wasOpen = !isShut
        isShut = true
        if wasOpen { isPaused = true }
        pendingLock.unlock()
        stop()
        forgetSession()
        if wasOpen { status = .starting }
    }

    private func forgetSession() {
        lastSaved = nil
        latestThumbnail = nil
        captures = []
        savedCount = 0
        lastSaveFailed = false
    }

    // MARK: Lifecycle

    func start() {
        guard !isHeld else { return }
        let ticket = lifecycle.start()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run(ticket)
        case .notDetermined:
            // Locked, the system cannot ask: the answer is "no" until Yap has been opened
            // once and allowed. Unlocked, this asks.
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self, self.lifecycle.isCurrent(ticket) else { return }
                if granted {
                    self.run(ticket)
                } else {
                    self.publish(.denied)
                }
            }
        default:
            publish(.denied)
        }
    }

    func stop() {
        lifecycle.stop()
        queue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            // A clip that is still recording ends here, and is kept.
            self.session.stopRunning()
        }
    }

    private func run(_ ticket: Int) {
        queue.async { [weak self] in
            guard let self, self.lifecycle.isCurrent(ticket) else { return }
            if !self.isConfigured {
                guard self.configure() else {
                    #if DEBUG && targetEnvironment(simulator)
                    DispatchQueue.main.async { self.simulate() }
                    #else
                    self.publish(.unavailable)
                    #endif
                    return
                }
                self.isConfigured = true
            }
            if !self.session.isRunning {
                // Asked again here: setting up can have waited for the user's answer.
                guard !self.isHeld else { return }
                self.session.startRunning()
                // Still on 1×, should starting have put the zoom back to the widest lens.
                self.restoreZoomAfterStart()
            }
            // The viewfinder went away while the session was starting.
            guard self.lifecycle.isCurrent(ticket) else {
                self.session.stopRunning()
                return
            }
            self.publish(self.session.isRunning ? .running : .unavailable)
        }
    }

    /// The back camera with the most lenses, as one device: all three, the wide with the
    /// ultra-wide, the wide with a telephoto, or the wide alone.
    private static let backCameras: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera
    ]

    private static func camera(at position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        for type in position == .back ? backCameras : [.builtInWideAngleCamera] {
            if let device = AVCaptureDevice.default(type, for: .video, position: position) {
                return device
            }
        }
        return position == .back ? AVCaptureDevice.default(for: .video) : nil
    }

    private static func zoomSetup(for device: AVCaptureDevice) -> YapCameraZoomSetup {
        let hasUltraWide = device.isVirtualDevice
            && device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        return YapCameraZoomSetup(
            hasUltraWide: hasUltraWide,
            switchOverZoomFactors: device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
            minZoom: Double(device.minAvailableVideoZoomFactor),
            maxZoom: Double(device.maxAvailableVideoZoomFactor),
            showsLensPicker: device.position == .back
        )
    }

    private func configure() -> Bool {
        guard let device = Self.camera(at: position), connect(device) else { return false }
        self.device = device
        // The session has settled on a format by now. The camera opens on 1×, its main
        // lens: with an ultra-wide the zoom would otherwise start there, at 0.5×.
        let setup = Self.zoomSetup(for: device)
        let zoom = CGFloat(setup.defaultRawFactor)
        setZoom(zoom, on: device)
        settlePhotoSize(for: device)
        let hasFlash = output.supportedFlashModes.contains(.on)
        zoomObservation?.invalidate()
        zoomObservation = device.observe(\.videoZoomFactor, options: [.new]) { [weak self] device, _ in
            let zoom = device.videoZoomFactor
            DispatchQueue.main.async {
                self?.zoomChanged(to: zoom)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rampTarget = nil
            self.zoomSetup = setup
            self.currentRawZoom = zoom
            self.isBackCamera = device.position != .front
            self.hasFlash = hasFlash
            self.activeDevice = device
        }
        return true
    }

    /// The other camera, and back to this one when there is none or it will not start. Not in the
    /// middle of a clip: the camera would change under it.
    func flip() {
        guard status == .running, !isRecording, !isCapturing else { return }
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated { return simulateLenses(back: !isBackCamera) }
        #endif
        queue.async { [weak self] in
            guard let self, self.isConfigured, !self.movie.isRecording else { return }
            let before = self.position
            self.position = before == .back ? .front : .back
            guard !self.configure() else { return }
            self.position = before
            guard !self.configure() else { return }
            self.isConfigured = false
            self.publish(.unavailable)
        }
    }

    /// Photos larger than the frames of a clip, once the format is settled.
    private func settlePhotoSize(for device: AVCaptureDevice) {
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
        func pixels(_ size: CMVideoDimensions) -> Int { Int(size.width) * Int(size.height) }
        let fitting = sizes.filter { max($0.width, $0.height) <= 4_300 }
        if let best = fitting.max(by: { pixels($0) < pixels($1) }) ?? sizes.min(by: { pixels($0) < pixels($1) }) {
            output.maxPhotoDimensions = best
        }
    }

    /// One video input, the photo output and the movie output. Never an audio input.
    private func connect(_ device: AVCaptureDevice) -> Bool {
        guard let input = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        // Any camera takes this one. What it is really to be is set once it is in.
        session.sessionPreset = .high
        for other in session.inputs { session.removeInput(other) }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
        }
        // A format that films: the photo preset does not record, and photos are taken at the
        // sensor's size all the same.
        let quality: YapCameraReadout.VideoQuality
        if wantedQuality == .uhd4K, session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
            quality = .uhd4K
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
            quality = .hd1080
        } else {
            quality = .hd720
        }
        DispatchQueue.main.async { [weak self] in self?.videoQuality = quality }
        if !session.outputs.contains(movie), session.canAddOutput(movie) {
            session.addOutput(movie)
        }
        output.maxPhotoQualityPrioritization = .balanced
        // The hardware button's own zoom and exposure sliders, where the phone has them.
        if session.supportsControls {
            for control in session.controls { session.removeControl(control) }
            let controls: [AVCaptureControl] = [
                AVCaptureSystemZoomSlider(device: device),
                AVCaptureSystemExposureBiasSlider(device: device)
            ]
            for control in controls where session.canAddControl(control) {
                session.addControl(control)
            }
            session.setControlsDelegate(self, queue: queue)
        }
        return true
    }

    private func publish(_ status: Status) {
        DispatchQueue.main.async { [weak self] in
            // Said before it was shut, and heard after.
            guard let self, !self.isHeld, self.status != status else { return }
            self.status = status
        }
    }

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

    /// The session has just started: back to 1× if the zoom fell back to the widest lens.
    private func restoreZoomAfterStart() {
        guard let device else { return }
        let wanted = CGFloat(Self.zoomSetup(for: device).defaultRawFactor)
        guard wanted > device.minAvailableVideoZoomFactor,
              abs(device.videoZoomFactor - device.minAvailableVideoZoomFactor) < 0.01 else { return }
        setZoom(wanted, on: device)
    }

    /// The device says its zoom changed: a ramp on its way, a pinch, or the hardware
    /// button's own slider. Main thread.
    private func zoomChanged(to zoom: CGFloat) {
        if let target = rampTarget {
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
        guard status == .running, zoomSetup.options.contains(option) else { return }
        let target = CGFloat(zoomSetup.clamped(option.rawZoomFactor))
        rampTarget = (target, Date().addingTimeInterval(0.8))
        currentRawZoom = target
        queue.async { [weak self] in
            guard let self, let device = self.device,
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.isRampingVideoZoom {
                device.cancelVideoZoomRamp()
            }
            let clamped = min(max(target, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.ramp(toVideoZoomFactor: clamped, withRate: 12)
        }
    }

    /// A pinch on the viewfinder: between the widest lens and ten times the main one.
    func setPinchZoom(rawFactor: CGFloat) {
        guard status == .running, rawFactor.isFinite else { return }
        let clamped = CGFloat(zoomSetup.clamped(Double(rawFactor)))
        rampTarget = nil
        guard abs(clamped - currentRawZoom) > 0.001 else { return }
        currentRawZoom = clamped
        queue.async { [weak self] in
            guard let self, let device = self.device else { return }
            self.setZoom(clamped, on: device)
        }
    }

    // MARK: Shutter

    /// Takes one photo of `kind`, for the meeting being recorded if there is one. A press
    /// while another is being taken is dropped.
    func capture(kind: YapVisualMomentKind, meetingId: UUID?, setup: YapLockedCaptureSetup) {
        guard status == .running, !isCapturing, !isRecording, !isHeld else { return }
        isCapturing = true
        lastSaveFailed = false
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated { return simulatePhoto(Shot(kind: kind, meetingId: meetingId, setup: setup)) }
        #endif
        let angle = captureRotationAngle()
        let flash = flash
        queue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning, let connection = self.output.connection(with: .video) else {
                self.photoFailed()
                return
            }
            if let angle, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            // Natural: iOS does not merge several exposures into one. The rest of it is Yap's to do.
            settings.photoQualityPrioritization = setup.isNatural ? .speed : .balanced
            settings.maxPhotoDimensions = self.output.maxPhotoDimensions
            if self.output.supportedFlashModes.contains(flash.mode) {
                settings.flashMode = flash.mode
            }
            self.remember(Shot(kind: kind, meetingId: meetingId, setup: setup), for: settings.uniqueID)
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    private func photoFailed() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isCapturing = false
            // One that Privacy Lock was found on over did not fail.
            self.lastSaveFailed = !self.isHeld
        }
    }

    // MARK: Clips

    /// Begins a clip, without sound. It is written into the session folder under a name Yap does
    /// not know, and gets its own once it is whole.
    func startClip(kind: YapVisualMomentKind, meetingId: UUID?) -> Bool {
        guard status == .running, !isCapturing, !isRecording, !isHeld else { return false }
        isRecording = true
        stopsOnceStarted = false
        lastSaveFailed = false
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            recordingStartedAt = Date()
            return true
        }
        #endif
        let angle = captureRotationAngle()
        queue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning, !self.movie.isRecording, let connection = self.movie.connection(with: .video) else {
                self.clipFailed()
                return
            }
            if let angle, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            try? FileManager.default.createDirectory(at: self.contentURL, withIntermediateDirectories: true)
            self.clipShot = Shot(kind: kind, meetingId: meetingId)
            self.clipStartedAt = nil
            self.movie.maxRecordedDuration = CMTime(seconds: YapClipAudio.maximumSeconds, preferredTimescale: 600)
            self.movie.startRecording(
                to: self.contentURL.appendingPathComponent(YapLockedCaptureFile.unfinishedClipName()), recordingDelegate: self
            )
        }
        return true
    }

    func stopClip() {
        guard isRecording else { return }
        #if DEBUG && targetEnvironment(simulator)
        if isSimulated {
            isRecording = false
            recordingStartedAt = nil
            return
        }
        #endif
        stopsOnceStarted = true
        queue.async { [weak self] in
            guard let self, self.movie.isRecording else { return }
            self.movie.stopRecording()
        }
    }

    private func clipFailed() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isRecording = false
            self.recordingStartedAt = nil
            self.lastSaveFailed = !self.isHeld
        }
    }

    /// Writes one photo into the session folder under the name the app reads it by, which
    /// says what it is and which meeting it was taken in. Atomically: the app never finds
    /// half a file, or a photo without its meeting.
    private func save(_ data: Data, shot: Shot) -> Bool {
        // Privacy Lock was found on while the photo was being taken.
        guard !refusesFiles else { return false }
        let file = YapLockedCaptureFile(kind: shot.kind, meetingId: shot.meetingId, setup: shot.setup)
        do {
            try FileManager.default.createDirectory(at: contentURL, withIntermediateDirectories: true)
            try data.write(to: contentURL.appendingPathComponent(file.fileName), options: .atomic)
            pendingLock.lock()
            lastWrittenFileName = file.fileName
            pendingLock.unlock()
            return true
        } catch {
            return false
        }
    }

    private func takeLastWrittenFileName() -> String? {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        let name = lastWrittenFileName
        lastWrittenFileName = nil
        return name
    }

    /// The photo scaled down until its short side is `shortSide` pixels, upright and in
    /// its own proportions. The pill crops it to a square.
    private static func thumbnail(of data: Data, shortSide: CGFloat) -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        let short = min(image.size.width, image.size.height)
        guard short > 0 else { return nil }
        let scale = min(1, shortSide / short)
        return image.preparingThumbnail(
            of: CGSize(width: image.size.width * scale, height: image.size.height * scale)
        )
    }

    // MARK: What Was Just Taken

    /// Main thread. A photo or a clip is in the folder, whole.
    private func filed(_ saved: Saved) {
        guard !isHeld else { return }
        lastSaved = saved
        latestThumbnail = saved.thumbnail
        // The folder may have been read since it was written, and this one with it.
        if let file = YapLockedCaptureFile(fileName: saved.fileName), !captures.contains(file) { captures.append(file) }
        savedCount = captures.count
    }

    func url(of file: YapLockedCaptureFile) -> URL {
        contentURL.appendingPathComponent(file.fileName)
    }

    /// What this session's folder has in it. iOS lends a folder for as long as the iPhone stays locked,
    /// and can end this extension and start it again meanwhile.
    private func readSession() {
        let folder = contentURL
        queue.async { [weak self] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let files = YapLockedCaptureFile.photos(inDirectoryListing: names)
            DispatchQueue.main.async {
                guard let self, !self.isHeld, files != self.captures else { return }
                self.captures = files
                self.savedCount = files.count
                self.refreshLatest()
            }
        }
    }

    /// Deletes one of them for good. Main thread.
    func delete(_ file: YapLockedCaptureFile) {
        guard captures.contains(file) else { return }
        if lastSaved?.fileName == file.fileName { lastSaved = nil }
        captures.removeAll { $0 == file }
        savedCount = max(0, savedCount - 1)
        refreshLatest()
        let url = url(of: file)
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func refreshLatest() {
        guard let file = captures.last else {
            latestThumbnail = nil
            return
        }
        Task { @MainActor in
            let picture = await Self.picture(of: url(of: file), isClip: file.isClip, shortSide: 132)
            guard captures.last == file, !isHeld else { return }
            latestThumbnail = picture
        }
    }

    /// A photo, or a clip's first picture, no larger than it is shown.
    static func picture(of url: URL, isClip: Bool, shortSide: CGFloat) async -> UIImage? {
        if isClip { return await poster(of: url, longSide: shortSide * 2) }
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return thumbnail(of: data, shortSide: shortSide)
        }.value
    }

    // MARK: Undo

    /// Undo: the photo that was just taken is removed from the session folder, so Yap
    /// never brings it in. Returns whether there was one to undo. Main thread.
    @discardableResult
    func undoLastSave() -> Bool {
        guard let saved = lastSaved else { return false }
        lastSaved = nil
        savedCount = max(0, savedCount - 1)
        captures.removeAll { $0.fileName == saved.fileName }
        refreshLatest()
        let url = contentURL.appendingPathComponent(saved.fileName)
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
        return true
    }

    /// The pill for `fileName` has had its time. The photo stays.
    func forgetLastSaved(_ fileName: String) {
        guard lastSaved?.fileName == fileName else { return }
        lastSaved = nil
    }
}

extension YapLockedCamera: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        let started = Date()
        queue.async { [weak self] in self?.clipStartedAt = started }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recordingStartedAt = started
            // Let go of already: the clip is as short as it was held.
            if self.stopsOnceStarted { self.stopClip() }
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection], error: Error?
    ) {
        // Cut short by its longest, a call or the screen going off, a clip is whole all the same.
        let isWhole = YapCameraResiliencePolicy.keepsClip(
            hasError: error != nil,
            finishedSuccessfully: (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool
        )
        let length = output.recordedDuration.seconds
        queue.async { [weak self] in
            guard let self else { return }
            let shot = self.clipShot ?? Shot(kind: .ambientPhoto, meetingId: nil)
            self.clipShot = nil
            let file = YapLockedCaptureFile(
                kind: shot.kind, capturedAt: self.clipStartedAt ?? Date(), meetingId: shot.meetingId, isClip: true
            )
            // Nor is one kept that Privacy Lock was found on over.
            guard isWhole, !self.refusesFiles, length.isFinite, length >= YapClipAudio.minimumSeconds,
                  (try? FileManager.default.moveItem(
                      at: outputFileURL, to: self.contentURL.appendingPathComponent(file.fileName)
                  )) != nil else {
                try? FileManager.default.removeItem(at: outputFileURL)
                self.clipFailed()
                return
            }
            let clip = self.contentURL.appendingPathComponent(file.fileName)
            Task { @MainActor in
                let thumbnail = await Self.poster(of: clip)
                self.isRecording = false
                self.recordingStartedAt = nil
                self.filed(Saved(fileName: file.fileName, thumbnail: thumbnail))
            }
        }
    }

    /// The clip's first picture, for the pill.
    private static func poster(of url: URL, longSide: CGFloat = 240) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: longSide, height: longSide)
        guard let first = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: first.image)
    }
}

extension YapLockedCamera: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, willBeginCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async { [weak self] in self?.onAccepted() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let shot = takeShot(for: photo.resolvedSettings.uniqueID)
        var saved: Saved?
        if error == nil, let data = photo.fileDataRepresentation(), save(data, shot: shot),
           let fileName = takeLastWrittenFileName() {
            // A small picture of it for the pill, made here and not on the main thread.
            saved = Saved(fileName: fileName, thumbnail: Self.thumbnail(of: data, shortSide: 132))
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isCapturing = false
            if let saved {
                self.filed(saved)
            } else {
                self.lastSaveFailed = !self.isHeld
            }
        }
    }
}

extension YapLockedCamera: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}

#if DEBUG && targetEnvironment(simulator)
extension YapLockedCamera {
    /// Everything after the camera is the real thing: the file, its name, the review and Undo.
    private func simulate() {
        guard !isHeld else { return }
        isSimulated = true
        videoQuality = wantedQuality
        hasFlash = true
        simulateLenses(back: true)
        status = .running
    }

    private func simulateLenses(back: Bool) {
        let setup = back
            ? YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2, 10], minZoom: 1, maxZoom: 189)
            : YapCameraZoomSetup(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 4, showsLensPicker: false)
        isBackCamera = back
        zoomSetup = setup
        currentRawZoom = CGFloat(setup.defaultRawFactor)
    }

    private func simulatePhoto(_ shot: Shot) {
        onAccepted()
        queue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            let data = YapLockedCameraSample.photo()
            guard self.save(data, shot: shot), let name = self.takeLastWrittenFileName() else { return self.photoFailed() }
            let saved = Saved(fileName: name, thumbnail: Self.thumbnail(of: data, shortSide: 132))
            DispatchQueue.main.async {
                self.isCapturing = false
                self.filed(saved)
            }
        }
    }
}
#endif

// MARK: - Viewfinder

/// The live picture. Its layer is the preview layer, so it is never a frame behind.
final class YapLockedPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    /// The hardware capture button and both volume buttons, as a shutter. They are this view's for as
    /// long as it is on screen, whatever is drawn over it: iOS ends a locked camera that has no camera
    /// view taking them. What a press does, and whether it does anything, is the screen's to say.
    var onShutter: ((YapShutterEvent) -> Void)?
    private var rotation: AVCaptureDevice.RotationCoordinator?

    /// The angle that makes what is taken now upright, however the iPhone is held.
    var captureRotationAngle: CGFloat? {
        rotation?.videoRotationAngleForHorizonLevelCapture
    }

    /// Known by the time something is taken: each camera has a horizon of its own.
    func setDevice(_ device: AVCaptureDevice?) {
        if rotation?.device != device {
            rotation = device.map { AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: previewLayer) }
        }
        turnPreview()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        turnPreview()
    }

    private func turnPreview() {
        guard let rotation, let connection = previewLayer.connection else { return }
        let angle = rotation.videoRotationAngleForHorizonLevelPreview
        if connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
    /// The camera's zoom as a pinch begins, and where a pinch wants it.
    var currentZoom: () -> CGFloat = { 1 }
    var onPinchZoom: ((CGFloat) -> Void)?
    private var zoomAtPinchStart: CGFloat = 1
    private var pinch: UIPinchGestureRecognizer?
    private var captureInteraction: AVCaptureEventInteraction?

    var previewLayer: AVCaptureVideoPreviewLayer {
        // The layer class above is what makes this cast hold.
        layer as! AVCaptureVideoPreviewLayer
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            installCaptureInteraction()
            installPinch()
        } else if let captureInteraction {
            removeInteraction(captureInteraction)
            self.captureInteraction = nil
        }
    }

    private func installPinch() {
        guard pinch == nil else { return }
        let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        addGestureRecognizer(recognizer)
        pinch = recognizer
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

    /// A click is a photo, on release, and a hold is a clip, exactly as in the system camera.
    private func installCaptureInteraction() {
        guard captureInteraction == nil else { return }
        let interaction = AVCaptureEventInteraction { [weak self] event in
            guard let self, self.window != nil else { return }
            switch event.phase {
            case .began: self.onShutter?(.began)
            case .ended: self.onShutter?(.ended)
            case .cancelled: self.onShutter?(.cancelled)
            @unknown default: self.onShutter?(.cancelled)
            }
        }
        interaction.isEnabled = true
        addInteraction(interaction)
        captureInteraction = interaction
    }
}

struct YapLockedPreview: UIViewRepresentable {
    let session: AVCaptureSession
    @ObservedObject var camera: YapLockedCamera
    let onShutter: (YapShutterEvent) -> Void

    func makeUIView(context: Context) -> YapLockedPreviewView {
        let view = YapLockedPreviewView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onShutter = onShutter
        camera.captureRotationAngle = { [weak view] in view?.captureRotationAngle }
        view.currentZoom = { [weak camera] in camera?.currentRawZoom ?? 1 }
        view.onPinchZoom = { [weak camera] zoom in camera?.setPinchZoom(rawFactor: zoom) }
        return view
    }

    func updateUIView(_ view: YapLockedPreviewView, context: Context) {
        view.onShutter = onShutter
        view.setDevice(camera.activeDevice)
    }
}

// MARK: - Screen

/// The locked camera as iOS opens it.
struct YapLockedCaptureView: View {
    let session: LockedCameraCaptureSession

    @StateObject private var camera: YapLockedCamera

    init(session: LockedCameraCaptureSession) {
        self.session = session
        _camera = StateObject(wrappedValue: YapLockedCamera(contentURL: session.sessionContentURL))
    }

    var body: some View {
        YapLockedCameraScreen(
            camera: camera,
            readContext: { try? await YapCaptureVisualNoteIntent.appContext },
            openApplication: { activity in try? await session.openApplication(for: activity) }
        )
    }
}

/// The viewfinder edge to edge, the user's own housing under it, and a way into Yap for anything more.
struct YapLockedCameraScreen: View {
    @ObservedObject var camera: YapLockedCamera
    /// What Yap last said. `nil` when it cannot be read, or when Yap has never said anything. It may
    /// take its time, or never come back: `YapLockedCameraGate.read` does not wait on it for good.
    let readContext: @Sendable () async -> YapCameraCaptureContext?
    let openApplication: (NSUserActivity) async -> Void

    /// Whether the camera may be on, and what is drawn until that is known. Nothing here starts the
    /// camera, asks for it or shows a picture unless this is `open`.
    @State private var gate = YapLockedCameraGate()
    /// What Yap said as the gate last opened.
    @State private var context: YapCameraCaptureContext?
    /// The camera has been set as the user's own is.
    @State private var hasAdopted = false
    /// What a photo is filed as, which is Yap's to say: a whiteboard during a meeting, a moment
    /// otherwise. A page in one is laid flat once Yap has it.
    @State private var kind: YapVisualMomentKind = .whiteboard
    @State private var mode = YapLockedCaptureSetup.Mode.snap
    @State private var isNatural = false
    @State private var ratio = YapCameraAspectRatio.native
    @State private var flashMode = YapLockedCamera.Flash.off
    @State private var showsGrid = false
    @State private var isOpticsOpen = false
    /// How many pages in a row.
    @State private var pageCount = 0
    @State private var press = YapShutterPress()
    /// Runs while the shutter is down, until that is long enough to be a hold.
    @State private var holdTimer: Task<Void, Never>?
    /// The meeting Yap was recording when it last said: every photo taken here is its.
    @State private var meetingId: UUID?
    @State private var flash = false
    @State private var isOpeningApp = false
    @State private var isReviewing = false
    @State private var screen = CGSize.zero
    /// One thing to be said, for a moment.
    @State private var hint: String?
    @State private var hintDismissal: Task<Void, Never>?
    /// "Undone", for a moment after Undo.
    @State private var showsUndone = false
    /// Takes the "Saved" or "Undone" pill away again. Cancelled by Undo and the next photo.
    @State private var pillDismissal: Task<Void, Never>?
    /// Yap's word being read. One at a time: an older answer must not open what a newer one shut.
    @State private var adoption: Task<Void, Never>?
    /// Told to start, the camera has not, for too long.
    @State private var hasStalled = false
    /// Counts the seconds the camera has to start in.
    @State private var watchdog: Task<Void, Never>?
    /// Somebody asked for another try: the wait is said at once, and not after a moment of black.
    @State private var wasAskedAgain = false
    @Environment(\.scenePhase) private var scenePhase

    /// What is on screen.
    private enum Shown {
        case waiting, camera, locked, unknown, denied, unavailable
    }

    /// From the gate alone, and from the camera only once the gate is open. So there is no way to a
    /// screen that is black and says nothing: waiting ends, and everything else has words on it.
    private var shown: Shown {
        switch gate.phase {
        case .checking: return .waiting
        case .locked: return .locked
        case .unknown: return .unknown
        case .open:
            if hasStalled { return .unavailable }
            switch camera.status {
            case .running, .starting: return .camera
            case .denied: return .denied
            case .unavailable: return .unavailable
            // Open with the camera shut is not a thing the screen leaves standing.
            case .held: return .unknown
            }
        }
    }

    /// The camera was seen to go to the background and has not been seen back. From what was seen
    /// happen, and never from what the scene is said to be now.
    private var isAway: Bool { gate.isAway }
    private var hasCamera: Bool { shown == .camera }
    private var isOperable: Bool { hasCamera && camera.status == .running && !isOpeningApp && !isReviewing }

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let size = CGSize(
                width: geo.size.width + insets.leading + insets.trailing, height: geo.size.height + insets.top + insets.bottom)
            ZStack {
                Color.black
                    .overlay { viewfinder }
                    .overlay { cover }
                    .clipped()
                    .ignoresSafeArea()
                    .onChange(of: size, initial: true) { _, size in screen = size }

                // The shutter's blink.
                Color.white
                    .opacity(flash ? 0.55 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                VStack(spacing: 0) {
                    // Whatever else is on screen says what to do by itself.
                    if hasCamera { topBar }
                    Spacer(minLength: 12)
                    if hasCamera { message.padding(.bottom, 10) }
                    if hasCamera, context != nil {
                        YapCameraDeck(state: deckState(width: geo.size.width, bottomInset: insets.bottom), actions: deckActions)
                    }
                }
                .ignoresSafeArea(.container, edges: .bottom)
                .accessibilityHidden(isReviewing)

                if isReviewing, hasCamera {
                    YapLockedCaptureReview(camera: camera) { isReviewing = false }
                        .transition(.opacity)
                }
            }
        }
        // A camera is dark whatever the iPhone is set to.
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .tint(.white)
        .task {
            // Not before Yap's word on Privacy Lock has been read.
            readAgain()
        }
        .onAppear {
            camera.onAccepted = blink
        }
        .onDisappear {
            holdTimer?.cancel()
            adoption?.cancel()
            gate.cancel()
            stopWatching()
            camera.stop()
            pillDismissal?.cancel()
            hintDismissal?.cancel()
        }
        // The clip reached its longest, or iOS took the camera.
        .onChange(of: camera.isRecording) { _, isRecording in
            if !isRecording { press.clipEnded() }
        }
        .onChange(of: camera.lastSaved?.fileName) { _, fileName in
            // A photo was just written: "Saved · Undo" for a few seconds, in place of the
            // pill for the photo before.
            guard let fileName else { return }
            pillDismissal?.cancel()
            showsUndone = false
            if YapLockedCaptureFile(fileName: fileName)?.setup.mode == .page { pageCount += 1 }
            AccessibilityNotification.Announcement("Saved").post()
            let seconds = YapCaptureUndo.savedDuration(voiceOverRunning: UIAccessibility.isVoiceOverRunning)
            pillDismissal = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                guard !Task.isCancelled else { return }
                camera.forgetLastSaved(fileName)
            }
        }
        .onChange(of: camera.captures.isEmpty) { _, isEmpty in
            if isEmpty { isReviewing = false }
        }
        .onChange(of: isOperable) { _, isOperable in
            if !isOperable { shutter(.cancelled) }
        }
        .onChange(of: camera.status) { _, status in
            // It runs, or has said why it does not: there is nothing left to wait for.
            guard status != .starting else { return }
            stopWatching()
            wasAskedAgain = false
            camera.trail.camera(Self.word(for: status))
        }
        .animation(.snappy(duration: 0.25), value: camera.lastSaved?.fileName)
        .animation(.snappy(duration: 0.25), value: showsUndone)
        .animation(.easeOut(duration: 0.18), value: isOpticsOpen)
        .animation(.easeOut(duration: 0.18), value: hint)
        .animation(.easeOut(duration: 0.18), value: camera.isRecording)
        .animation(.easeOut(duration: 0.2), value: isReviewing)
        .animation(.easeOut(duration: 0.18), value: shown)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                // Back from somewhere a meeting can be started or ended, and Privacy Lock turned on.
                gate.comeBack()
                camera.trail.scene(.active, gate)
                readAgain()
            case .background:
                // Off, and with nothing to see, until that has been read again.
                adoption?.cancel()
                gate.leave()
                stopWatching()
                wasAskedAgain = false
                shutter(.cancelled)
                clearScreen()
                camera.pause()
                camera.trail.scene(.background, gate)
            default:
                shutter(.cancelled)
                // On its way back from the background. Asked now: it may never be said to be active.
                let wasAway = gate.comeBack()
                camera.trail.scene(.inactive, gate)
                if wasAway { readAgain() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("locked_camera")
    }

    // MARK: Viewfinder

    /// The viewfinder is there whatever is drawn over it, with the hardware buttons its own: iOS ends
    /// a locked camera that has no camera view taking them. It has a picture only once the gate is open.
    private var viewfinder: some View {
        picture
            .overlay { if hasCamera, showsGrid, !camera.isRecording { YapLockedCameraGrid(ratio: shownRatio, viewport: viewport) } }
            .overlay { if hasCamera, !camera.isRecording { YapFramelineMatte(ratio: shownRatio, viewport: viewport) } }
    }

    @ViewBuilder
    private var picture: some View {
        let preview = YapLockedPreview(session: camera.session, camera: camera, onShutter: { pressed($0) })
        #if DEBUG && targetEnvironment(simulator)
        preview.overlay { if camera.isSimulated { YapLockedCameraSample.Scene().allowsHitTesting(false) } }
        #else
        preview
        #endif
    }

    /// What is over the viewfinder when there is no picture to see, or none yet. Black all through
    /// unless the gate is open: a camera that has stopped can leave its last picture behind.
    private var cover: some View {
        ZStack {
            if !hasCamera { Color.black }
            if shown == .waiting || hasCamera && camera.status == .starting {
                // One wait, from Yap's word to the first picture. A camera takes a moment to start
                // every time, so only one that takes longer than that says so by itself.
                YapLockedCameraWaiting(delay: wasAskedAgain ? .zero : shown == .waiting ? YapLockedCameraGate.spinnerDelay : .seconds(1))
            } else {
                notice
            }
        }
    }

    @ViewBuilder
    private var notice: some View {
        let open = YapCameraNotice.Action(title: "Open Yap", identifier: "locked_camera_notice_open_app", isDisabled: isOpeningApp, perform: openYap)
        let again = YapCameraNotice.Action(title: "Try Again", identifier: "locked_camera_try_again", perform: tryAgain)
        switch shown {
        case .waiting, .camera:
            EmptyView()
        case .locked:
            YapCameraNotice(
                symbol: "lock.fill", title: "Camera Is Off",
                detail: "Privacy Lock is on. Turn it off in Yap to take photos and clips.",
                primary: open, identifier: "locked_camera_notice")
        case .unknown:
            YapCameraNotice(
                symbol: "lock.fill", title: "Open Yap First",
                detail: "Yap couldn’t confirm that Privacy Lock is off. Unlock and open Yap once.",
                primary: open, secondary: again, identifier: "locked_camera_notice")
        case .denied:
            YapCameraNotice(
                symbol: "camera.fill", title: "Camera Access Is Off",
                detail: "Open Yap and allow the camera, then try again.",
                primary: open, identifier: "locked_camera_notice")
        case .unavailable:
            YapCameraNotice(
                symbol: "exclamationmark.triangle.fill", title: "Camera Unavailable",
                detail: "Yap couldn’t start the camera.",
                primary: again, secondary: open, identifier: "locked_camera_notice")
        }
    }

    private var viewport: YapFramelineViewport {
        YapFramelineViewport(width: Double(screen.width), height: Double(screen.height), isLandscape: screen.width > screen.height)
    }

    /// A page is kept whole.
    private var shownRatio: YapCameraAspectRatio { mode == .snap ? ratio : .native }

    // MARK: Deck

    private var theme: YapCameraThemeID { context?.selectedThemeID ?? .default }
    private var hardware: YapHardwareDeckStyle { context?.deckStyle ?? .default }
    private var themeSpec: YapCameraThemeSpec { .spec(for: theme, deck: hardware) }
    private var themeFeel: YapCameraThemeFeel { .feel(for: theme) }
    /// The housing has Natural and the shape on it, and the row at the top does not.
    private var isOpticsInHousing: Bool { themeSpec.optics == .housing }

    /// No recipe: this camera knows nothing of them.
    private var craftState: YapCameraCraftState {
        YapCameraCraftState(isNatural: isNatural, ratio: ratio, hasRecipe: false)
    }

    private var craftActions: YapCameraCraftActions {
        YapCameraCraftActions(
            toggleNatural: {
                guard mode == .snap, isOperable, !camera.isRecording else { return }
                feel(themeFeel.key)
                isNatural.toggle()
            },
            setRatio: {
                guard mode == .snap, isOperable, !camera.isRecording else { return }
                feel(themeFeel.key)
                ratio = $0
            },
            openRecipes: {})
    }

    private func deckState(width: CGFloat, bottomInset: CGFloat) -> YapCameraDeckState {
        return YapCameraDeckState(
            theme: theme,
            deck: YapDeck(camera: theme, base: YapDeck(hardware)),
            surface: mode == .snap ? .capture : .scan,
            sound: .lockedCamera(isMeetingActive: meetingId != nil),
            isRecording: camera.isRecording,
            isHandsFree: press.isLocked,
            recordingStartedAt: camera.recordingStartedAt,
            isBusy: camera.isCapturing || press.isPressed,
            isOperable: isOperable,
            isBackCamera: camera.isBackCamera,
            lenses: camera.isBackCamera ? camera.zoomSetup.options : [],
            zoomSetup: camera.zoomSetup,
            zoom: YapCameraZoomLevel(camera.currentRawZoom),
            // Never a moment of Yap's: there is no way to one from here.
            last: nil,
            sampleLast: camera.latestThumbnail,
            canScanPages: true,
            isListening: false,
            videoQuality: camera.videoQuality,
            canImport: false,
            // A page is kept whole, and as it is.
            craft: mode == .snap ? craftState : nil,
            hasRecipes: false,
            shootsOnEverySurface: true,
            isOnPages: mode == .page,
            hasLibrary: false,
            hapticsEnabled: context?.hapticsEnabled ?? true,
            width: width,
            bottomInset: bottomInset
        )
    }

    private var deckActions: YapCameraDeckActions {
        YapCameraDeckActions(
            shutter: { shutter($0) },
            // A page is a photo, for VoiceOver too.
            recordHandsFree: { if mode == .snap, isOperable, !camera.isRecording { perform(press.startLocked()) } },
            toggleSound: {
                feel(themeFeel.key)
                show(hint: YapClipSound.lockedCamera(isMeetingActive: meetingId != nil).label)
            },
            setSurface: { set($0 == .capture ? .snap : .scan) },
            selectLens: { camera.selectLens($0) },
            zoom: { camera.setPinchZoom(rawFactor: CGFloat($0)) },
            flip: {
                feel(themeFeel.key)
                camera.flip()
            },
            openLast: {
                guard isOperable, !camera.isRecording, !camera.captures.isEmpty else { return }
                feel(.light)
                isOpticsOpen = false
                isReviewing = true
            },
            scanPages: { set(.page) },
            craft: craftActions
        )
    }

    private func set(_ next: YapLockedCaptureSetup.Mode) {
        guard next != mode, !camera.isRecording else { return }
        feel(themeFeel.key)
        shutter(.cancelled)
        mode = next
        pageCount = 0
        isOpticsOpen = false
        switch next {
        case .snap: show(hint: nil)
        case .scan: show(hint: "Yap reads it after unlock")
        case .page: show(hint: "Snap each page")
        }
    }

    // MARK: Top Bar

    private var topBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                if !camera.isRecording, camera.status == .running {
                    if camera.hasFlash { flashButton }
                    gridButton
                    if !isOpticsInHousing { opticsButton }
                }
                Spacer(minLength: 0)
                if !camera.isRecording {
                    if hasCamera, camera.savedCount > 0 { savedCount }
                    openButton
                }
            }
            .frame(height: YapCameraIsland.height)
            // A housing with a display has the clip's clock on it.
            .overlay {
                if camera.isRecording, themeSpec.clipClock == .island {
                    YapCameraIslandHUD(state: deckState(width: screen.width, bottomInset: 0), actions: deckActions)
                        .transition(.opacity)
                }
            }
            if isOpticsOpen, !isOpticsInHousing, mode == .snap, !camera.isRecording, camera.status == .running {
                YapCameraCraftStrip(state: craftState, actions: craftActions, hasRecipes: false)
                    .fixedSize(horizontal: true, vertical: false)
                    .yapCameraGlass(in: Capsule())
                    .transition(.opacity)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func roundKey(_ symbol: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            feel(.light)
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44)
                .overlay(alignment: .topTrailing) {
                    if isOn { Circle().fill(YapDeckInk.orange).frame(width: 7, height: 7).padding(8) }
                }
                .yapCameraGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(YapDeckPressStyle())
    }

    private var flashButton: some View {
        let symbol = flashMode == .off ? "bolt.slash" : flashMode == .auto ? "bolt.badge.automatic" : "bolt.fill"
        return roundKey(symbol, isOn: flashMode == .on) {
            let all = YapLockedCamera.Flash.allCases
            flashMode = all[((all.firstIndex(of: flashMode) ?? 0) + 1) % all.count]
            camera.flash = flashMode
        }
        .accessibilityLabel("Flash")
        .accessibilityValue(flashMode == .off ? "Off" : flashMode == .auto ? "Automatic" : "On")
        .accessibilityIdentifier("locked_camera_flash")
    }

    private var gridButton: some View {
        roundKey("grid", isOn: showsGrid) { showsGrid.toggle() }
            .accessibilityLabel("Grid")
            .accessibilityValue(showsGrid ? "On" : "Off")
            .accessibilityIdentifier("locked_camera_grid")
    }

    private var opticsButton: some View {
        roundKey("camera.aperture", isOn: isNatural || ratio != .native) { isOpticsOpen.toggle() }
            .disabled(mode != .snap)
            .accessibilityLabel("Optics")
            .accessibilityValue(isNatural || ratio != .native ? "On" : "Off")
            .accessibilityHint("Natural and frame shape")
            .accessibilityIdentifier("locked_camera_optics")
    }

    private var savedCount: some View {
        Label("\(camera.savedCount)", systemImage: "checkmark.circle.fill")
            .font(.footnote.weight(.semibold).monospacedDigit())
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(camera.savedCount) saved since your iPhone was locked")
            .accessibilityIdentifier("locked_camera_saved_count")
    }

    private var openButton: some View {
        Button(action: openYap) {
            HStack(spacing: 5) {
                Text("Open Yap")
                Image(systemName: "arrow.up.forward")
                    .font(.caption.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .fixedSize()
            .padding(.horizontal, 14)
            .frame(height: 44)
            .yapCameraGlass(in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(isOpeningApp)
        .accessibilityIdentifier("locked_camera_open_app")
    }

    // MARK: Message

    /// One thing at a time, over the housing.
    @ViewBuilder
    private var message: some View {
        if camera.isRecording {
            VStack(spacing: 6) {
                word(meetingId == nil ? "Silent" : YapClipSound.meetingLabel, symbol: "mic.slash.fill")
                word(press.isLocked ? "Tap to stop" : "Slide up to lock", symbol: press.isLocked ? "lock.fill" : "chevron.up")
                    .accessibilityIdentifier("locked_camera_hold_hint")
            }
        } else if camera.lastSaved != nil || showsUndone {
            savedPill
        } else if camera.lastSaveFailed, hasCamera {
            word("Couldn’t save that one", symbol: "exclamationmark.circle.fill")
        } else if let hint, hasCamera {
            word(hint, symbol: nil)
                .transition(.opacity)
        } else if mode == .page, pageCount > 0, hasCamera {
            word(pageCount == 1 ? "1 page" : "\(pageCount) pages", symbol: "doc.on.doc")
        }
    }

    private func word(_ text: String, symbol: String?) -> some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(text)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.62), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    /// "Saved" with the photo's thumbnail and Undo, or "Undone". The photo is in the
    /// session folder already; Undo takes that one file out again.
    @ViewBuilder
    private var savedPill: some View {
        if let saved = camera.lastSaved {
            HStack(spacing: 10) {
                Group {
                    if let thumbnail = saved.thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.white.opacity(0.18)
                    }
                }
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)

                // It is in a folder iOS keeps for Yap, and in Ambient once Yap has been opened.
                Text("Saved · opens after unlock")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)

                Button {
                    undo()
                } label: {
                    Text("Undo")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Color.white, in: Capsule())
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                        .padding(.vertical, -6)
                }
                .buttonStyle(.plain)
                .padding(.leading, 4)
                .accessibilityHint("Deletes what was just taken")
                .accessibilityIdentifier("locked_camera_undo_button")
            }
            .padding(.leading, 7)
            .padding(.trailing, 9)
            .padding(.vertical, 7)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("locked_camera_undo_pill")
        } else if showsUndone {
            word("Undone", symbol: "arrow.uturn.backward")
                .transition(.opacity)
                .accessibilityIdentifier("locked_camera_undone_pill")
        }
    }

    // MARK: Actions

    /// A volume button or the capture button. They are the camera's in every phase, and take
    /// something only when the gate is open.
    private func pressed(_ event: YapShutterEvent) {
        if case .began = event {
            // A press is somebody at the camera, whatever the scene last said.
            if isAway { return tryAgain() }
            guard gate.phase == .open else { return }
        }
        shutter(event)
    }

    /// The on-screen shutter, a volume button or the capture button.
    private func shutter(_ event: YapShutterEvent) {
        switch event {
        case .began:
            guard isOperable else { return }
            press.began(at: ProcessInfo.processInfo.systemUptime)
            holdTimer?.cancel()
            // A page is a photo, however long the shutter is down.
            guard mode == .snap || press.isLocked else { return }
            holdTimer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(YapShutterPress.holdDelay))
                guard !Task.isCancelled else { return }
                perform(press.held(at: ProcessInfo.processInfo.systemUptime))
            }
        case .moved(let up):
            perform(press.moved(up: up))
        case .ended:
            holdTimer?.cancel()
            perform(press.ended())
        case .cancelled:
            holdTimer?.cancel()
            perform(press.cancelled())
        }
    }

    private func perform(_ action: YapShutterPress.Action?) {
        switch action {
        case .takePhoto:
            isOpticsOpen = false
            show(hint: nil)
            let setup = YapLockedCaptureSetup(
                mode: mode, isNatural: isNatural, ratio: ratio,
                viewWidth: Int(screen.width.rounded()), viewHeight: Int(screen.height.rounded()))
            camera.capture(kind: kind, meetingId: meetingId, setup: setup)
        case .startClip:
            guard camera.startClip(kind: kind, meetingId: meetingId) else {
                press.clipEnded()
                return
            }
            isOpticsOpen = false
            feel(themeFeel.transport)
        case .lockClip:
            feel(themeFeel.transport)
        case .stopClip:
            feel(themeFeel.transport)
            camera.stopClip()
        case nil:
            break
        }
    }

    private func feel(_ tap: YapCameraThemeFeel.Tap) {
        guard context?.hapticsEnabled != false else { return }
        YapHaptics.camera(tap)
    }

    private func feel(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard context?.hapticsEnabled != false else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private func show(hint text: String?) {
        hintDismissal?.cancel()
        hint = text
        guard text != nil else { return }
        hintDismissal = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            hint = nil
        }
    }

    /// The camera has taken the photo on. Not before: a blink is a photo.
    private func blink() {
        feel(themeFeel.shutter)
        withAnimation(.easeOut(duration: 0.06)) { flash = true }
        withAnimation(.easeIn(duration: 0.18).delay(0.06)) { flash = false }
    }

    /// Undo: the photo just taken is out of the session folder again, and "Undone" says
    /// so for a moment.
    private func undo() {
        pillDismissal?.cancel()
        let wasPage = camera.lastSaved.flatMap { YapLockedCaptureFile(fileName: $0.fileName) }?.setup.mode == .page
        guard camera.undoLastSave() else { return }
        if wasPage { pageCount = max(0, pageCount - 1) }
        feel(.medium)
        showsUndone = true
        pillDismissal = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(YapCaptureUndo.undoneDuration * 1000)))
            guard !Task.isCancelled else { return }
            showsUndone = false
        }
    }

    /// What Yap last said: whether the camera may be on at all, how it is drawn, what it opens on (a
    /// whiteboard while a meeting is being recorded, for one), and which meeting that is, for the
    /// photos' names. Read as the camera opens and each time it comes back to the front. What the user
    /// has set here since is theirs.
    private func adoptAppContext() async {
        // The read `readAgain` began, by its number.
        let ticket = gate.ticket
        // Two seconds, and once more: an answer that does not come is no answer, and the gate says so.
        let reading = await YapLockedCameraGate.read { [readContext] in await readContext() }
        // The camera was left meanwhile, or Yap is being asked again. Whichever it was took the gate
        // in the turn it cancelled this, so nothing is left `checking` by going now.
        guard !Task.isCancelled else { return }
        // A late answer, to a read that is no longer waited for, changes nothing.
        guard gate.settle(ticket, reading) else { return }
        camera.trail.settled(gate, reading)
        // Only Yap's own word that Privacy Lock is off, read with the camera in front, opens it.
        let said = gate.phase == .open ? reading.context : nil
        guard let context = said, !context.isPrivacyLocked else {
            // Privacy Lock is on, or there is no telling.
            stopWatching()
            wasAskedAgain = false
            clearScreen()
            camera.hold(true)
            return
        }
        if !hasAdopted {
            hasAdopted = true
            isNatural = context.opticsNatural
            ratio = context.aspectRatio
            camera.wantedQuality = context.clipQuality
        }
        self.context = context
        kind = context.lockedKind
        meetingId = context.meetingId
        // Yap may have been left again while that was read: it stays off.
        guard !isAway else { return }
        camera.hold(false)
        camera.start()
        watchStart()
    }

    private func readAgain() {
        adoption?.cancel()
        gate.begin()
        camera.trail.reading(gate)
        adoption = Task { await adoptAppContext() }
    }

    /// Try Again, or a press that says the camera is in front after all.
    private func tryAgain() {
        gate.comeBack()
        stopWatching()
        wasAskedAgain = true
        readAgain()
    }

    /// Told to start, the camera says that it runs, or why it does not, within a few seconds. One that
    /// says nothing is not waited for in the dark. Should it say so later after all, that is taken.
    private func watchStart() {
        stopWatching()
        guard camera.status == .starting else { return }
        camera.trail.camera(.starting)
        watchdog = Task { @MainActor in
            try? await Task.sleep(for: YapLockedCameraGate.startTimeout)
            guard !Task.isCancelled, gate.phase == .open, !isAway, camera.status == .starting else { return }
            hasStalled = true
            camera.trail.camera(.stalled)
        }
    }

    private func stopWatching() {
        watchdog?.cancel()
        watchdog = nil
        hasStalled = false
    }

    private static func word(for status: YapLockedCamera.Status) -> YapLockedCameraBreadcrumb.Camera {
        switch status {
        case .starting: return .starting
        case .running: return .running
        case .denied: return .denied
        case .unavailable: return .unavailable
        case .held: return .held
        }
    }

    /// Nothing is left on screen of what was being done here.
    private func clearScreen() {
        isReviewing = false
        isOpticsOpen = false
        pillDismissal?.cancel()
        showsUndone = false
        pageCount = 0
        show(hint: nil)
    }

    /// Hands over to Yap's own camera. iOS asks for the passcode or a glance first; the
    /// photos taken here are already in the session folder and are picked up there.
    private func openYap() {
        guard !isOpeningApp else { return }
        isOpeningApp = true
        let activity = NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)
        activity.userInfo = [YapLockedCaptureFile.prefix: kind.rawValue]
        Task {
            await openApplication(activity)
            isOpeningApp = false
        }
    }
}
