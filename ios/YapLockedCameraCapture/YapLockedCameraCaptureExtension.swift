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
// capture control and the phone has not been unlocked. It is a small camera of its own: a
// viewfinder, a shutter and the lenses of the back camera (0.5×, 1×, 2×, 3× or 5×, opening on
// 1×, as Yap's own camera does). A tap is a photo and a hold is a clip, as there
// (`YapShutterPress`), and a clip never has sound: there is no microphone here at all, so a
// meeting that is being recorded goes on undisturbed. It cannot reach the shared container or
// the network from here, so it does one thing with a photo: writes it into the folder the
// system lends it (`LockedCameraCaptureSession.sessionContentURL`), named so that the app
// knows what it is and which meeting it was taken in (`YapLockedCaptureFile`). Yap picks
// the photos up the next time it runs
// (`YapLockedCaptureImporter`), reads their text there, and files them like any other.
// Until then a photo is one file, so Undo right after the shutter is deleting that file.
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
    }

    /// Each photo in flight, by the capture's unique ID. The photo comes back on a queue
    /// of the system's choosing, so it is read under a lock.
    private let pendingLock = NSLock()
    private var pendingShots: [Int64: Shot] = [:]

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

    init(contentURL: URL) {
        self.contentURL = contentURL
        super.init()
    }

    // MARK: Lifecycle

    func start() {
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
                    self.publish(.unavailable)
                    return
                }
                self.isConfigured = true
            }
            if !self.session.isRunning {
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

    private static func backCamera() -> AVCaptureDevice? {
        for type in backCameras {
            if let device = AVCaptureDevice.default(type, for: .video, position: .back) {
                return device
            }
        }
        return AVCaptureDevice.default(for: .video)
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
        guard let device = Self.backCamera(), connect(device) else { return false }
        self.device = device
        // The session has settled on a format by now. The camera opens on 1×, its main
        // lens: with an ultra-wide the zoom would otherwise start there, at 0.5×.
        let setup = Self.zoomSetup(for: device)
        let zoom = CGFloat(setup.defaultRawFactor)
        setZoom(zoom, on: device)
        settlePhotoSize(for: device)
        zoomObservation = device.observe(\.videoZoomFactor, options: [.new]) { [weak self] device, _ in
            let zoom = device.videoZoomFactor
            DispatchQueue.main.async {
                self?.zoomChanged(to: zoom)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.zoomSetup = setup
            self.currentRawZoom = zoom
        }
        return true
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
        guard session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.addInput(input)
        session.addOutput(output)
        // A format that films: the photo preset does not record, and photos are taken at the
        // sensor's size all the same.
        session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
        if session.canAddOutput(movie) {
            session.addOutput(movie)
        }
        output.maxPhotoQualityPrioritization = .balanced
        // The hardware button's own zoom and exposure sliders, where the phone has them.
        if session.supportsControls {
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
            guard let self, self.status != status else { return }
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
    func capture(kind: YapVisualMomentKind, meetingId: UUID?) {
        guard status == .running, !isCapturing, !isRecording else { return }
        isCapturing = true
        lastSaveFailed = false
        queue.async { [weak self] in
            guard let self else { return }
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            settings.photoQualityPrioritization = .balanced
            settings.maxPhotoDimensions = self.output.maxPhotoDimensions
            self.remember(Shot(kind: kind, meetingId: meetingId), for: settings.uniqueID)
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    // MARK: Clips

    /// Begins a clip, without sound. It is written into the session folder under a name Yap does
    /// not know, and gets its own once it is whole.
    func startClip(kind: YapVisualMomentKind, meetingId: UUID?) -> Bool {
        guard status == .running, !isCapturing, !isRecording else { return false }
        isRecording = true
        stopsOnceStarted = false
        lastSaveFailed = false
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
            self.lastSaveFailed = true
        }
    }

    /// Writes one photo into the session folder under the name the app reads it by, which
    /// says what it is and which meeting it was taken in. Atomically: the app never finds
    /// half a file, or a photo without its meeting.
    private func save(_ data: Data, shot: Shot) -> Bool {
        let file = YapLockedCaptureFile(kind: shot.kind, meetingId: shot.meetingId)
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

    // MARK: Undo

    /// Undo: the photo that was just taken is removed from the session folder, so Yap
    /// never brings it in. Returns whether there was one to undo. Main thread.
    @discardableResult
    func undoLastSave() -> Bool {
        guard let saved = lastSaved else { return false }
        lastSaved = nil
        savedCount = max(0, savedCount - 1)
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
            guard isWhole, length.isFinite, length >= YapClipAudio.minimumSeconds,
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
                self.savedCount += 1
                self.lastSaved = Saved(fileName: file.fileName, thumbnail: thumbnail)
            }
        }
    }

    /// The clip's first picture, for the pill.
    private static func poster(of url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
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
                self.savedCount += 1
                self.lastSaved = saved
            } else {
                self.lastSaveFailed = true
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

// MARK: - Viewfinder

/// The live picture. Its layer is the preview layer, so it is never a frame behind.
final class YapLockedPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    /// The hardware capture button and both volume buttons, as a shutter.
    var onShutter: ((YapLockedShutterEvent) -> Void)?
    /// They are the shutter's only while the viewfinder is in front.
    var isShutterEnabled = true {
        didSet { captureInteraction?.isEnabled = isShutterEnabled }
    }
    private var rotation: AVCaptureDevice.RotationCoordinator?

    /// The angle that makes a clip taken now upright, however the iPhone is held.
    var captureRotationAngle: CGFloat? {
        if rotation == nil, let device = (previewLayer.session?.inputs.first as? AVCaptureDeviceInput)?.device {
            rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        }
        return rotation?.videoRotationAngleForHorizonLevelCapture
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
        interaction.isEnabled = isShutterEnabled
        addInteraction(interaction)
        captureInteraction = interaction
    }
}

struct YapLockedPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let camera: YapLockedCamera
    let isShutterEnabled: Bool
    let onShutter: (YapLockedShutterEvent) -> Void

    func makeUIView(context: Context) -> YapLockedPreviewView {
        let view = YapLockedPreviewView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onShutter = onShutter
        view.isShutterEnabled = isShutterEnabled
        camera.captureRotationAngle = { [weak view] in view?.captureRotationAngle }
        view.currentZoom = { [weak camera] in camera?.currentRawZoom ?? 1 }
        view.onPinchZoom = { [weak camera] zoom in camera?.setPinchZoom(rawFactor: zoom) }
        return view
    }

    func updateUIView(_ view: YapLockedPreviewView, context: Context) {
        view.onShutter = onShutter
        view.isShutterEnabled = isShutterEnabled
        // Looked at once the camera runs, so that it is known by the time a clip begins.
        if camera.status == .running { _ = view.captureRotationAngle }
    }
}

/// What a shutter's button says, whichever button it is.
enum YapLockedShutterEvent: Equatable {
    case began
    case moved(up: Double)
    case ended
    case cancelled
}

// MARK: - Screen

/// The locked camera: viewfinder edge to edge, a shutter, and a way into Yap for anything more.
struct YapLockedCaptureView: View {
    let session: LockedCameraCaptureSession

    @StateObject private var camera: YapLockedCamera
    /// What a photo is filed as, which is Yap's to say: a whiteboard during a meeting, a moment
    /// otherwise. A page in one is laid flat once Yap has it.
    @State private var kind: YapVisualMomentKind = .whiteboard
    @State private var press = YapShutterPress()
    /// Runs while the shutter is down, until that is long enough to be a hold.
    @State private var holdTimer: Task<Void, Never>?
    @GestureState private var isShutterDown = false
    @State private var hasBegunPress = false
    /// The meeting Yap was recording when it last said: every photo taken here is its.
    @State private var meetingId: UUID?
    @State private var flash = false
    @State private var isOpeningApp = false
    /// "Undone", for a moment after Undo.
    @State private var showsUndone = false
    /// Takes the "Saved" or "Undone" pill away again. Cancelled by Undo and the next photo.
    @State private var pillDismissal: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase

    init(session: LockedCameraCaptureSession) {
        self.session = session
        _camera = StateObject(wrappedValue: YapLockedCamera(contentURL: session.sessionContentURL))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch camera.status {
            case .running, .starting:
                YapLockedPreview(
                    session: camera.session, camera: camera,
                    isShutterEnabled: scenePhase == .active && !isOpeningApp, onShutter: { shutter($0) }
                )
                    .ignoresSafeArea()
                    .overlay {
                        // The shutter's blink.
                        Color.white
                            .opacity(flash ? 0.55 : 0)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
            case .denied:
                message(
                    symbol: "camera.fill",
                    title: "Camera Access Is Off",
                    detail: "Open Yap and allow the camera, then try again."
                )
            case .unavailable:
                message(
                    symbol: "exclamationmark.triangle.fill",
                    title: "Camera Unavailable",
                    detail: "Yap couldn’t start the camera."
                )
            }

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if camera.status == .running || camera.status == .starting {
                    bottomBar
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await adoptAppContext()
        }
        .onAppear {
            camera.onAccepted = blink
            camera.start()
        }
        .onDisappear {
            holdTimer?.cancel()
            camera.stop()
            pillDismissal?.cancel()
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
            let seconds = YapCaptureUndo.savedDuration(voiceOverRunning: UIAccessibility.isVoiceOverRunning)
            pillDismissal = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                guard !Task.isCancelled else { return }
                camera.forgetLastSaved(fileName)
            }
        }
        .animation(.snappy(duration: 0.25), value: camera.lastSaved?.fileName)
        .animation(.snappy(duration: 0.25), value: showsUndone)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                camera.start()
                // Back from somewhere a meeting can be started or ended.
                Task { await adoptMeeting() }
            case .background:
                shutter(.cancelled)
                camera.stop()
            default:
                shutter(.cancelled)
            }
        }
    }

    // MARK: Chrome

    private var topBar: some View {
        HStack {
            if camera.savedCount > 0 {
                Label(
                    camera.savedCount == 1 ? "1 saved" : "\(camera.savedCount) saved",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(.black.opacity(0.45), in: Capsule())
                .accessibilityIdentifier("locked_camera_saved_count")
            } else if camera.lastSaveFailed {
                Label("Couldn’t save that one", systemImage: "exclamationmark.circle.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(.black.opacity(0.45), in: Capsule())
            }
            Spacer()
            Button {
                openYap()
            } label: {
                HStack(spacing: 5) {
                    Text("Open Yap")
                    Image(systemName: "arrow.up.forward")
                        .font(.caption.weight(.bold))
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(.black.opacity(0.45), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isOpeningApp)
            .accessibilityIdentifier("locked_camera_open_app")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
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
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.leading, 4)
                .accessibilityHint("Deletes what was just taken")
                .accessibilityIdentifier("locked_camera_undo_button")
            }
            .padding(.leading, 7)
            .padding(.trailing, 9)
            .padding(.vertical, 7)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityIdentifier("locked_camera_undo_pill")
        } else if showsUndone {
            Label("Undone", systemImage: "arrow.uturn.backward")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(.black.opacity(0.55), in: Capsule())
                .transition(.opacity)
                .accessibilityIdentifier("locked_camera_undone_pill")
        }
    }

    /// The stops of the back camera: `.5`, `1`, `2`, `3` or `5`. The one the camera is on
    /// is filled and says the zoom as it is right now.
    @ViewBuilder
    private var lensPicker: some View {
        let setup = camera.zoomSetup
        if camera.status == .running, setup.options.count >= 2 {
            let zoom = Double(camera.currentRawZoom)
            let activeID = setup.activeLensID(forRawZoom: zoom)
            HStack(spacing: 4) {
                ForEach(setup.options) { option in
                    let isActive = option.id == activeID
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        camera.selectLens(option)
                    } label: {
                        Text(setup.title(for: option, rawZoom: zoom))
                            .font(.system(size: isActive ? 12.5 : 12, weight: isActive ? .bold : .semibold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(isActive ? .black : .white)
                            .frame(width: 34, height: 34)
                            .background(isActive ? Color.white : Color.white.opacity(0.14), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(option.label) times zoom")
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                    .accessibilityIdentifier("locked_camera_lens_\(option.label)")
                }
            }
            .padding(4)
            .background(.black.opacity(0.45), in: Capsule())
            .animation(.easeOut(duration: 0.15), value: activeID)
            .accessibilityIdentifier("locked_camera_lens_picker")
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 14) {
            savedPill
            lensPicker
            if camera.isRecording {
                Label(press.isLocked ? "Tap to stop" : "Slide up to lock", systemImage: press.isLocked ? "lock.fill" : "chevron.up")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(.black.opacity(0.55), in: Capsule())
                    .accessibilityIdentifier("locked_camera_hold_hint")
            }
            shutterButton

            Text(meetingId == nil ? "Hold for a silent clip" : YapClipSound.meetingLabel)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 22)
        .padding(.top, 18)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
    }

    /// A tap is a photo, a hold a clip, and a slide up while it holds leaves the clip running.
    /// The glyph on its ring says that clips are silent here, always.
    private var shutterButton: some View {
        ZStack {
            Circle()
                .strokeBorder(.white, lineWidth: 4)
                .frame(width: 76, height: 76)
            if camera.isRecording {
                TimelineView(.animation(minimumInterval: 1 / 20)) { context in
                    let seconds = camera.recordingStartedAt.map { context.date.timeIntervalSince($0) } ?? 0
                    ZStack {
                        Circle()
                            .trim(from: 0, to: min(1, max(0.004, seconds / YapClipAudio.maximumSeconds)))
                            .stroke(.red, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 72, height: 72)
                        Text(YapCameraReadout.clock(seconds))
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .offset(y: -56)
                    }
                }
            }
            RoundedRectangle(cornerRadius: camera.isRecording ? 7 : 31, style: .continuous)
                .fill(camera.isRecording ? Color.red : Color.white)
                .frame(width: camera.isRecording ? 28 : 62, height: camera.isRecording ? 28 : 62)
                .scaleEffect(camera.isCapturing || isShutterDown ? 0.88 : 1)
                .animation(.snappy(duration: 0.14), value: camera.isCapturing || isShutterDown)
                .animation(.snappy(duration: 0.2), value: camera.isRecording)
        }
        .overlay {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(.black.opacity(0.86), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.75))
                .offset(x: 30, y: -30)
                .allowsHitTesting(false)
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($isShutterDown) { _, isDown, _ in isDown = true }
                .onChanged { value in
                    if !hasBegunPress {
                        hasBegunPress = true
                        shutter(.began)
                    }
                    shutter(.moved(up: -Double(value.translation.height)))
                }
                .onEnded { _ in
                    guard hasBegunPress else { return }
                    hasBegunPress = false
                    shutter(.ended)
                }
        )
        .onChange(of: isShutterDown) { _, isDown in
            guard !isDown else { return }
            // Lifted, `onEnded` has been or is about to be called. Taken away, it never is.
            Task { @MainActor in
                guard hasBegunPress else { return }
                hasBegunPress = false
                shutter(.cancelled)
            }
        }
        .allowsHitTesting(camera.status == .running)
        .opacity(camera.status == .running ? 1 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(camera.isRecording ? "Stop Recording" : "Take Photo")
        .accessibilityHint(camera.isRecording ? "" : "Touch and hold for a silent clip")
        .accessibilityAction {
            shutter(.began)
            shutter(.ended)
        }
        .accessibilityAction(named: "Record Silent Clip") {
            if !camera.isRecording { perform(press.startLocked()) }
        }
        .accessibilityIdentifier("locked_camera_shutter")
    }

    private func message(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.8))
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 32)
    }

    // MARK: Actions

    /// The on-screen shutter, a volume button or the capture button.
    private func shutter(_ event: YapLockedShutterEvent) {
        switch event {
        case .began:
            guard camera.status == .running, !isOpeningApp else { return }
            press.began(at: ProcessInfo.processInfo.systemUptime)
            holdTimer?.cancel()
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
            camera.capture(kind: kind, meetingId: meetingId)
        case .startClip:
            guard camera.startClip(kind: kind, meetingId: meetingId) else {
                press.clipEnded()
                return
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .lockClip:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .stopClip:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            camera.stopClip()
        case nil:
            break
        }
    }

    /// The camera has taken the photo on. Not before: a blink is a photo.
    private func blink() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeOut(duration: 0.06)) { flash = true }
        withAnimation(.easeIn(duration: 0.18).delay(0.06)) { flash = false }
    }

    /// Undo: the photo just taken is out of the session folder again, and "Undone" says
    /// so for a moment.
    private func undo() {
        pillDismissal?.cancel()
        guard camera.undoLastSave() else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showsUndone = true
        pillDismissal = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(YapCaptureUndo.undoneDuration * 1000)))
            guard !Task.isCancelled else { return }
            showsUndone = false
        }
    }

    /// What Yap last said the camera should open on: a whiteboard while a meeting is
    /// being recorded, for one. And which meeting that is, for the photos' names.
    private func adoptAppContext() async {
        guard let context = try? await YapCaptureVisualNoteIntent.appContext else { return }
        kind = context.lockedKind
        meetingId = context.meetingId
    }

    /// The meeting alone, when the camera comes back to the front: the kind is the user's
    /// by then.
    private func adoptMeeting() async {
        guard let context = try? await YapCaptureVisualNoteIntent.appContext else { return }
        meetingId = context.meetingId
    }

    /// Hands over to Yap's own camera. iOS asks for the passcode or a glance first; the
    /// photos taken here are already in the session folder and are picked up there.
    private func openYap() {
        guard !isOpeningApp else { return }
        isOpeningApp = true
        let activity = NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)
        activity.userInfo = [YapLockedCaptureFile.prefix: kind.rawValue]
        Task {
            try? await session.openApplication(for: activity)
            isOpeningApp = false
        }
    }
}
