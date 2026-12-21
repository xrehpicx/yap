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
// Delete are.
//
// The back camera is all of its lenses at once. A row of stops (0.5×, 1×, 2×, 3× or 5×) sits
// above the modes, a pinch zooms between them, and the camera always opens on 1×
// (`YapCameraLensPlanner`).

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

    /// One line under the pills, so it is clear what a photo taken now turns into. With
    /// "Real-Photo Day Covers" off a cover is kept but not shown in Vibes, and the line
    /// says that.
    func hint(useRealPhotoDayCovers: Bool) -> String {
        switch self {
        case .whiteboard: return "Text is read on this iPhone and added to Catch-Up"
        case .slide: return "Text is read on this iPhone and added to Catch-Up"
        case .moment: return "Saved to your Ambient timeline"
        case .cover: return YapPhotoCoverCopy.cameraHint(useRealPhotoDayCovers: useRealPhotoDayCovers)
        }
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

/// The zoom as a pinch or a ramp moves it, once a frame. Apart from the controller, which
/// the whole camera screen observes, glass and all: only the lens picker follows this.
final class YapCameraZoomLevel: ObservableObject {
    /// As the device counts it (`videoZoomFactor`).
    @Published fileprivate(set) var raw: CGFloat = 1.0
}

/// Owns the `AVCaptureSession`. Everything that touches the session happens on one serial
/// queue; what the views read is published on the main thread.
///
/// The session is for photos and nothing else. It never gets a microphone input and is told
/// to leave the app's audio session alone, so taking a photo cannot interrupt or reconfigure
/// the `AVAudioEngine` that Ambient Listening or a meeting is recording with.
///
/// Whether the session may start at all is `YapCameraLifecycle`'s to say: the viewfinder can
/// be dismissed while iOS is still asking for camera access.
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
    /// The camera's zoom right now.
    let zoomLevel = YapCameraZoomLevel()
    private(set) var currentRawZoom: CGFloat {
        get { zoomLevel.raw }
        set { zoomLevel.raw = newValue }
    }
    /// The device zoom factor that is 1× to the user: 2.0 on a camera with an ultra-wide.
    @Published private(set) var wideRawZoom: CGFloat = 1.0
    /// As far as a pinch zooms in: ten times the main lens.
    @Published private(set) var maxPinchRawZoom: CGFloat = 1.0
    @Published private(set) var minRawZoom: CGFloat = 1.0
    /// The stops and limits of the camera in use, as one value.
    @Published private(set) var zoomSetup: YapCameraZoomSetup = .none

    /// Set up before anything else touches it: with this off, starting the session does
    /// not change the audio session's category, mode or route, and does not interrupt it.
    let session: AVCaptureSession = {
        let session = AVCaptureSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        return session
    }()

    private let lifecycle = YapCameraLifecycle()
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.camera", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private var input: AVCaptureDeviceInput?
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
    func stop() {
        lifecycle.stop()
        state = .starting
        queue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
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
            if !self.isConfigured {
                if let problem = self.configure(position: .back) {
                    self.publish(problem, for: ticket)
                    return
                }
                self.isConfigured = true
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
                if self.session.isRunning {
                    self.session.stopRunning()
                }
                return
            }
            self.publish(self.session.isRunning ? .running : .failed, for: ticket)
        }
    }

    /// Points the session at the camera on `position`: one video input and the photo
    /// output, never an audio input. On the session queue. Returns what went wrong, or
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
        DispatchQueue.main.async {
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
        session.sessionPreset = .photo

        if let input {
            session.removeInput(input)
            self.input = nil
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
        if #available(iOS 18.0, *) {
            configureCameraControl(for: device)
        }
        return nil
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
        guard device == self.device else { return }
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
        guard state == .running, lensOptions.contains(option) else { return }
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
        guard state == .running, rawFactor.isFinite else { return }
        let clamped = min(max(rawFactor, minRawZoom), max(minRawZoom, maxPinchRawZoom))
        rampTarget = nil
        guard abs(clamped - currentRawZoom) > 0.001 else { return }
        currentRawZoom = clamped
        queue.async { [weak self] in
            guard let self, let device = self.input?.device else { return }
            self.setZoom(clamped, on: device)
        }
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
        queue.async { [weak self] in
            guard let self, self.isConfigured else { return }
            let current = self.input?.device.position ?? .back
            let next: AVCaptureDevice.Position = current == .back ? .front : .back
            guard self.configure(position: next) != nil else { return }
            // No such camera, or it would not start: go back to the one that works.
            if let problem = self.configure(position: current) {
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
        guard state == .running, !isCapturing else { return }
        isCapturing = true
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
private final class YapCameraPreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        // Always this class: `layerClass` above names it.
        layer as! AVCaptureVideoPreviewLayer
    }

    var onShutter: (() -> Void)?
    /// The camera's zoom as a pinch begins, and where a pinch wants it.
    var currentZoom: () -> CGFloat = { 1 }
    var onPinchZoom: ((CGFloat) -> Void)?
    private var zoomAtPinchStart: CGFloat = 1
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var captureInteraction: UIInteraction?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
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
    /// and now, and the view lets go of the session.
    func tearDown() {
        removeCaptureInteraction()
        onShutter = nil
        onPinchZoom = nil
        currentZoom = { 1 }
        rotation = nil
        previewLayer.session = nil
    }

    func setDevice(_ device: AVCaptureDevice?) {
        guard rotation?.device != device else { return }
        rotation = device.map { AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: previewLayer) }
        applyPreviewRotation()
    }

    /// The angle that makes a photo taken now upright, however the iPhone is held.
    var captureRotationAngle: CGFloat? {
        rotation?.videoRotationAngleForHorizonLevelCapture
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyPreviewRotation()
    }

    private func applyPreviewRotation() {
        guard let rotation, let connection = previewLayer.connection else { return }
        let angle = rotation.videoRotationAngleForHorizonLevelPreview
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}

private struct YapCameraPreview: UIViewRepresentable {
    @ObservedObject var camera: YapCameraController
    let onShutter: () -> Void

    func makeUIView(context: Context) -> YapCameraPreviewUIView {
        let view = YapCameraPreviewUIView()
        view.previewLayer.session = camera.session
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
    @StateObject private var camera = YapCameraController()
    @Environment(\.dismiss) private var dismiss

    @State private var mode: YapCameraMode
    /// What the pill above the lens picker says: the photo just saved, or that it was undone.
    @State private var notice: YapCaptureNotice?
    /// Takes the pill away again after a few seconds. Cancelled by Undo and by the next photo.
    @State private var noticeDismissal: Task<Void, Never>?
    @State private var viewing: YapVisualMoment?
    @State private var shutterFlash = false
    @State private var isSaving = false
    @State private var failureMessage: String?

    init() {
        _mode = State(initialValue: YapCameraMode(kind: YapVisualCaptureService.shared.defaultKind))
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
        ZStack {
            Color.black.ignoresSafeArea()

            viewfinder
                .ignoresSafeArea()

            Color.white
                .opacity(shutterFlash ? 0.55 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 12)
                controls
            }
        }
        // A camera is dark whatever the rest of the app is set to.
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: notice)
        .onAppear {
            camera.start()
        }
        .onDisappear {
            camera.stop()
            noticeDismissal?.cancel()
            visual.cancelVoiceCaption()
            // What was just taken goes to the Mac now, with whatever was added to it.
            visual.mediaSync.uploadPendingSoon(after: 0.5, reason: .afterCapture)
        }
        .sheet(item: $viewing) { moment in
            YapVisualMomentDetailView(momentID: moment.id)
                .environmentObject(model)
        }
        .accessibilityIdentifier("camera_capture_view")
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
            unavailable(
                title: "No Camera",
                message: "This device has no camera Yap can use.",
                systemImage: "camera"
            ) {
                #if DEBUG && targetEnvironment(simulator)
                // The Simulator has no camera. A drawn whiteboard goes through everything a
                // photo does: storing, reading the text, Catch-Up, Vibes and the Mac.
                Button("Use Sample Whiteboard") {
                    save(YapCameraSample.whiteboardPhoto())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("camera_sample_whiteboard")
                #endif
            }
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
        .accessibilityIdentifier("camera_unavailable")
    }

    // MARK: Top Bar

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .yapCameraGlass(in: Circle())
            }
            .accessibilityLabel("Close Camera")
            .accessibilityIdentifier("camera_close_button")

            Spacer()

            recordingPill

            Spacer()

            Button {
                YapHaptics.light()
                camera.flip()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .yapCameraGlass(in: Circle())
            }
            .disabled(camera.state != .running)
            .opacity(camera.state == .running ? 1 : 0.4)
            .accessibilityLabel(camera.position == .back ? "Switch to Front Camera" : "Switch to Back Camera")
            .accessibilityIdentifier("camera_flip_button")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// Says what is being recorded, and so where a whiteboard taken now is filed: the
    /// meeting on this iPhone by its title, and a meeting or Ambient on the paired Mac
    /// beside it. One capsule for both.
    @ViewBuilder
    private var recordingPill: some View {
        let context = recordingContext
        if context.statusTitle != nil {
            let macMode = context.remoteMacMode
            let showsMac = macMode?.isActive == true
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

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 12) {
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
            } else {
                Text(mode.hint(useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers))
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("camera_mode_hint")
            }
            if camera.state == .running, camera.position == .back, camera.lensOptions.count >= 2 {
                lensPicker
                    .transition(.opacity)
            }
            modePills
            shutterRow
        }
        .padding(.bottom, 18)
        .animation(.easeOut(duration: 0.18), value: camera.lensOptions)
    }

    // MARK: Saved, Undo

    /// "Saved" with the photo's thumbnail and Undo, or "Undone". Small, and gone by itself.
    @ViewBuilder
    private var noticePill: some View {
        if let saved = savedNotice {
            YapCaptureUndoPill(
                moment: saved.moment,
                destination: saved.destination,
                onOpen: { viewing = saved.moment },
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

    /// Undo: the photo that was just saved is gone again, from this iPhone and, when it
    /// went there, from the Mac.
    private func undo(_ moment: YapVisualMoment) {
        noticeDismissal?.cancel()
        visual.undoCapture(moment)
        YapHaptics.medium()
        show(.undone, for: YapCaptureUndo.undoneDuration)
        AccessibilityNotification.Announcement("Photo undone").post()
    }

    // MARK: Lens Picker

    /// The stops of the back camera on one small strip of glass: `.5`, `1`, `2`, `3` or
    /// `5`. The one the camera is on is filled and says the zoom as it is right now, so
    /// `1×`, or `1.4×` after a pinch.
    private var lensPicker: some View {
        YapObserving(camera.zoomLevel) { level in
            lensStops(zoom: Double(level.raw))
        }
    }

    private func lensStops(zoom: Double) -> some View {
        let activeID = camera.zoomSetup.activeLensID(forRawZoom: zoom)
        return HStack(spacing: 4) {
            ForEach(camera.lensOptions) { option in
                let isActive = option.id == activeID
                Button {
                    YapHaptics.light()
                    camera.selectLens(option)
                } label: {
                    Text(camera.zoomSetup.title(for: option, rawZoom: zoom))
                        .font(.system(size: isActive ? 12.5 : 12, weight: isActive ? .bold : .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(isActive ? Color.black : Color.white)
                        .frame(width: 34, height: 34)
                        .background(isActive ? Color.white : Color.white.opacity(0.14), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(option.label) times zoom")
                .accessibilityValue(isActive ? camera.zoomSetup.title(for: option, rawZoom: zoom) : "")
                .accessibilityAddTraits(isActive ? [.isSelected] : [])
                .accessibilityIdentifier("camera_lens_\(option.label)")
            }
        }
        .padding(4)
        .yapCameraGlass(in: Capsule())
        .animation(.easeOut(duration: 0.15), value: activeID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_lens_picker")
    }

    /// Monochrome pills on one strip of glass: the selected one is filled. Centered when
    /// they fit, and scrolling when larger text makes them wider than the screen.
    private var modePills: some View {
        ViewThatFits(in: .horizontal) {
            pillStrip
            ScrollView(.horizontal, showsIndicators: false) {
                pillStrip
            }
        }
        .animation(.easeOut(duration: 0.18), value: mode)
    }

    private var pillStrip: some View {
        HStack(spacing: 4) {
            ForEach(YapCameraMode.allCases) { item in
                let isSelected = item == mode
                Button {
                    guard mode != item else { return }
                    YapHaptics.light()
                    mode = item
                } label: {
                    Text(item.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.black : Color.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 13)
                        .frame(height: 34)
                        .background(isSelected ? Color.white : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.accessibilityTitle)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityIdentifier("camera_mode_\(item.rawValue)")
            }
        }
        .padding(4)
        .yapCameraGlass(in: Capsule())
        .padding(.horizontal, 16)
    }

    private var shutterRow: some View {
        HStack {
            lastCaptureButton
                .frame(maxWidth: .infinity)

            Button(action: shoot) {
                ZStack {
                    Circle()
                        .strokeBorder(.white, lineWidth: 4)
                        .frame(width: 76, height: 76)
                    Circle()
                        .fill(.white)
                        .frame(width: 62, height: 62)
                        .scaleEffect(camera.isCapturing || isSaving ? 0.86 : 1)
                }
            }
            .buttonStyle(YapShutterButtonStyle())
            .disabled(camera.state != .running)
            .opacity(camera.state == .running ? 1 : 0.35)
            .accessibilityLabel("Take Photo")
            .accessibilityHint("Saves a \(mode.accessibilityTitle.lowercased()) photo")
            .accessibilityIdentifier("camera_shutter_button")

            Color.clear
                .frame(width: 52, height: 52)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 24)
        .animation(.easeOut(duration: 0.12), value: camera.isCapturing)
    }

    /// The last photo taken, as in Camera: tap it to see it at full size.
    @ViewBuilder
    private var lastCaptureButton: some View {
        if let last = visual.moments.first {
            Button {
                viewing = last
            } label: {
                YapVisualThumbnail(moment: last, side: 52, cornerRadius: 10)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.7), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Last Photo")
            .accessibilityIdentifier("camera_last_capture")
        } else {
            Color.clear.frame(width: 52, height: 52)
        }
    }

    // MARK: Shooting

    /// The on-screen shutter, a volume button or the Camera Control.
    private func shoot() {
        // A volume button pressed while a photo is open at full size is not a shutter.
        guard camera.state == .running, !camera.isCapturing, viewing == nil else { return }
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
}

private struct YapShutterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Saved, Undo

/// What the pill above the lens picker is saying.
private enum YapCaptureNotice: Equatable {
    /// The photo that was just saved, and where it went (`Meeting & Mac Ambient`).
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
    let onOpen: () -> Void
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            // The photo itself: a caption, the cover switch, its text and Delete are there.
            Button(action: onOpen) {
                YapVisualThumbnail(moment: moment, side: 38, cornerRadius: 9)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View Photo")
            .accessibilityHint("Add a caption, set it as the Vibes cover, or delete it")
            .accessibilityIdentifier("camera_undo_thumbnail")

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
            .accessibilityHint("Deletes the photo that was just taken")
            .accessibilityIdentifier("camera_undo_button")
        }
        .foregroundStyle(.white)
        .padding(.leading, 7)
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
        content.yapSuspendsMotion(visual.isCameraPresented).fullScreenCover(isPresented: $visual.isCameraPresented) {
            YapCameraCaptureView()
                .environmentObject(model)
                .environmentObject(model.sync)
        }
    }
}

// MARK: - Simulator Sample

#if DEBUG && targetEnvironment(simulator)
enum YapCameraSample {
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
