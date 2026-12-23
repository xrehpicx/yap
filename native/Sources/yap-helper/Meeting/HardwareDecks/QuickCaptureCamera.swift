import AVFoundation
import AppKit
import CoreGraphics
import SwiftUI

// MARK: - The Mac's camera, for Quick Capture

/// One camera the Mac can see: built in, plugged in, or an iPhone through Continuity Camera.
struct QuickCaptureDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let isContinuity: Bool

    var symbol: String { isContinuity ? "iphone" : "desktopcomputer" }
}

/// What the camera asks of the system, so a test can stand in for the permission prompt and the
/// hardware.
struct QuickCaptureCameraSystem {
    /// Whether this build may ask for the camera at all. Asking without a usage description
    /// ends the process, so a build without one never asks.
    var isSupported: () -> Bool = { Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil }
    var authorization: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .video) }
    /// May answer long after it was asked, and on any thread.
    var requestAccess: (@escaping (Bool) -> Void) -> Void = { answer in
        AVCaptureDevice.requestAccess(for: .video) { answer($0) }
    }
    var discover: () -> [AVCaptureDevice] = {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
    }
}

/// Runs the camera for the Quick Capture panel: a live preview, a still, or a short silent clip.
/// The session lives only while the panel is open, and everything it captures is handed straight
/// to the attachment store. Session work happens on its own queue; what the view reads is
/// published on the main thread.
final class QuickCaptureCamera: NSObject, ObservableObject, @unchecked Sendable {
    enum Mode: String, CaseIterable, Identifiable {
        case photo = "Photo"
        case video = "Video"
        var id: String { rawValue }
    }

    enum Availability: Equatable {
        /// Nothing has been asked of the camera yet.
        case idle
        case starting
        case live
        /// The user has not been asked, and this build may ask.
        case needsPermission
        case denied
        case noCamera
        /// This build of Yap carries no camera usage description, so it must not ask.
        case unsupported
        case failed

        var message: String {
            switch self {
            case .idle, .starting: return "Starting the camera…"
            case .live: return ""
            case .needsPermission: return "Yap needs your permission to use the camera."
            case .denied: return "Camera access is off for Yap. Turn it on in System Settings › Privacy & Security › Camera."
            case .noCamera: return "No camera is connected."
            case .unsupported: return "This build of Yap can’t use the camera. Rebuild the app to add camera access."
            case .failed: return "The camera couldn’t be started."
            }
        }
    }

    /// The longest clip Quick Capture records.
    static let maxClipSeconds: Double = 60

    @Published private(set) var availability: Availability = .idle
    @Published private(set) var devices: [QuickCaptureDevice] = []
    @Published private(set) var selectedDeviceID: String?
    @Published var mode: Mode = .photo
    @Published private(set) var isRecording = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var isCapturing = false

    let session = AVCaptureSession()
    private let system: QuickCaptureCameraSystem
    /// Whether the panel wants the camera now. Main thread only, as is `generation`.
    private var isActive = false
    /// Counts every start and stop, so an answer to an earlier one is known to be stale.
    private var generation = 0
    private let queue = DispatchQueue(label: "yap.quick-capture.camera", qos: .userInitiated)
    /// Set for a camera that only reads what it sees: it takes no photos and records no clips.
    private let frames: CameraFrameTap?
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var input: AVCaptureDeviceInput?
    private var configured = false
    private var photoCompletion: ((Data?) -> Void)?
    private var movieCompletion: ((URL?) -> Void)?
    private var observers: [NSObjectProtocol] = []

    init(system: QuickCaptureCameraSystem = QuickCaptureCameraSystem(), frames: CameraFrameTap? = nil) {
        self.system = system
        self.frames = frames
        super.init()
    }

    static func describe(_ device: AVCaptureDevice) -> QuickCaptureDevice {
        QuickCaptureDevice(
            id: device.uniqueID, name: device.localizedName,
            isContinuity: device.deviceType == .continuityCamera || device.isContinuityCamera)
    }

    /// The camera to open first: the one chosen last time if it is still there, else the Mac's
    /// own before an iPhone, else whatever there is. For reading a page the iPhone comes first.
    static func preferred(
        _ devices: [QuickCaptureDevice], remembered: String?, continuityFirst: Bool = false
    ) -> QuickCaptureDevice? {
        if let remembered, let match = devices.first(where: { $0.id == remembered }) { return match }
        return devices.first(where: { $0.isContinuity == continuityFirst }) ?? devices.first
    }

    private func preferred(remembered: String?) -> QuickCaptureDevice? {
        Self.preferred(devices, remembered: remembered, continuityFirst: frames != nil)
    }

    private var rememberedKey: String { frames == nil ? "yap.quickCapture.cameraID" : "yap.scanToCursor.cameraID" }

    // MARK: Lifecycle

    /// Opens the camera, asking for permission first when it has never been asked. Permission
    /// given after `stop()` opens nothing: the panel that wanted the camera is gone.
    func start() {
        generation += 1
        isActive = true
        frames?.renew()
        guard system.isSupported() else {
            availability = .unsupported
            return
        }
        switch system.authorization() {
        case .authorized:
            begin()
        case .notDetermined:
            availability = .needsPermission
            let asked = generation
            system.requestAccess { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.isActive, self.generation == asked else { return }
                    if granted { self.begin() } else { self.availability = .denied }
                }
            }
        case .denied, .restricted:
            availability = .denied
        @unknown default:
            availability = .denied
        }
    }

    private func begin() {
        availability = .starting
        watchDevices()
        refreshDevices()
        let wanted = preferred(remembered: UserDefaults.standard.string(forKey: rememberedKey))?.id
        let reading = frames?.renew()
        queue.async { [weak self] in
            guard let self else { return }
            self.configureIfNeeded()
            let opened = self.open(deviceID: wanted)
            if opened, !self.session.isRunning { self.session.startRunning() }
            let running = self.session.isRunning
            if opened, let reading { self.frames?.begin(reading) }
            DispatchQueue.main.async {
                self.selectedDeviceID = opened ? wanted : nil
                self.availability = opened && running ? .live : (self.devices.isEmpty ? .noCamera : .failed)
            }
        }
    }

    /// Closes the camera: the light goes out, and a clip being recorded is finished and kept.
    func stop() {
        generation += 1
        isActive = false
        frames?.renew()
        let stopped = generation
        if availability == .needsPermission { availability = .idle }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        queue.async { [weak self] in
            guard let self else { return }
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async {
                // Opened again since: that start says how the camera is now.
                guard self.generation == stopped else { return }
                if self.availability == .live || self.availability == .starting { self.availability = .idle }
            }
        }
    }

    private func watchDevices() {
        guard observers.isEmpty else { return }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.devicesChanged()
            })
        }
    }

    private func refreshDevices() {
        let found = system.discover().map(Self.describe)
        if found != devices { devices = found }
    }

    private func devicesChanged() {
        refreshDevices()
        // The camera in use was unplugged: move to another, or say there is none.
        if let selectedDeviceID, !devices.contains(where: { $0.id == selectedDeviceID }) {
            if let next = preferred(remembered: nil) {
                select(next.id)
            } else {
                frames?.renew()
                self.selectedDeviceID = nil
                availability = .noCamera
            }
        } else if selectedDeviceID == nil, availability == .noCamera, let next = preferred(remembered: nil) {
            select(next.id)
        }
    }

    /// Switches to another camera.
    func select(_ deviceID: String) {
        guard isActive, deviceID != selectedDeviceID, !isRecording else { return }
        UserDefaults.standard.set(deviceID, forKey: rememberedKey)
        let reading = frames?.renew()
        queue.async { [weak self] in
            guard let self else { return }
            self.configureIfNeeded()
            let opened = self.open(deviceID: deviceID)
            if opened, !self.session.isRunning { self.session.startRunning() }
            if opened, let reading { self.frames?.begin(reading) }
            DispatchQueue.main.async {
                if opened {
                    self.selectedDeviceID = deviceID
                    self.availability = .live
                } else {
                    self.availability = .failed
                }
            }
        }
    }

    // MARK: Session (on `queue`)

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        session.beginConfiguration()
        if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        if let frames {
            if session.canAddOutput(frames.output) { session.addOutput(frames.output) }
            session.commitConfiguration()
            return
        }
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        movieOutput.maxRecordedDuration = CMTime(seconds: Self.maxClipSeconds, preferredTimescale: 600)
        // A clip ends before it would be too large to attach, rather than being turned away.
        movieOutput.maxRecordedFileSize = Int64(AmbientLocalAttachmentStore.maxBytes - 4 * 1024 * 1024)
        session.commitConfiguration()
    }

    private func open(deviceID: String?) -> Bool {
        guard let deviceID, let device = system.discover().first(where: { $0.uniqueID == deviceID }),
              let next = try? AVCaptureDeviceInput(device: device)
        else { return false }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if let input { session.removeInput(input) }
        guard session.canAddInput(next) else {
            if let input, session.canAddInput(input) { session.addInput(input) }
            return false
        }
        session.addInput(next)
        input = next
        return true
    }

    // MARK: Capture

    /// Takes a still. `completion` hears its JPEG on the main thread, or nil.
    func snapPhoto(completion: @escaping (Data?) -> Void) {
        guard availability == .live, !isCapturing, !isRecording else {
            completion(nil)
            return
        }
        isCapturing = true
        queue.async { [weak self] in
            guard let self, self.session.isRunning, self.photoOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async {
                    self?.isCapturing = false
                    completion(nil)
                }
                return
            }
            self.photoCompletion = completion
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    /// Starts a clip, or finishes the one being recorded. `completion` hears the finished clip's
    /// temporary file on the main thread, or nil; the caller removes it.
    func toggleClip(completion: @escaping (URL?) -> Void) {
        guard availability == .live else {
            completion(nil)
            return
        }
        if isRecording {
            queue.async { [weak self] in
                if self?.movieOutput.isRecording == true { self?.movieOutput.stopRecording() }
            }
            return
        }
        guard let url = QuickCaptureScratch.url(extension: "mov") else {
            completion(nil)
            return
        }
        isRecording = true
        recordingStartedAt = Date()
        queue.async { [weak self] in
            guard let self, self.session.isRunning, self.movieOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async {
                    self?.isRecording = false
                    self?.recordingStartedAt = nil
                    completion(nil)
                }
                return
            }
            self.movieCompletion = completion
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }
    }
}

extension QuickCaptureCamera: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        let completion = photoCompletion
        photoCompletion = nil
        DispatchQueue.main.async { [weak self] in
            self?.isCapturing = false
            completion?(data)
        }
    }
}

extension QuickCaptureCamera: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(
        _ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection], error: Error?
    ) {
        // Reaching the longest clip length is how a clip is meant to end, not a failure.
        let finished = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool
        let ok = error == nil || finished == true
        let completion = movieCompletion
        movieCompletion = nil
        if !ok { QuickCaptureScratch.remove(outputFileURL) }
        DispatchQueue.main.async { [weak self] in
            self?.isRecording = false
            self?.recordingStartedAt = nil
            completion?(ok ? outputFileURL : nil)
        }
    }
}

/// Where a capture sits for the moment between being made and being kept: a folder of this
/// user's own, readable by no one else. A link or another user's folder in its place is refused:
/// nothing is written or removed through it.
enum QuickCaptureScratch {
    /// Inside the temporary folder macOS keeps for this user alone. It is asked of the system
    /// rather than of `TMPDIR`, which may name the `/tmp` everyone shares. Nil when the system
    /// does not name one: captures are then refused, never kept somewhere else.
    static let directory: URL? = {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        return folder(inTemporary: length > 0 && length <= buffer.count ? String(cString: buffer) : nil)
    }()

    /// The captures' folder inside the temporary folder the system named, if it named one.
    static func folder(inTemporary path: String?) -> URL? {
        guard let path, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("yap-quick-capture", isDirectory: true)
    }

    /// A new name to capture to, or nil when the folder cannot be trusted.
    static func url(extension ext: String, in directory: URL? = directory) -> URL? {
        guard let directory, PrivateDirectory.secure(directory, create: true) else { return nil }
        return directory.appendingPathComponent("\(UUID().uuidString).\(ext)", isDirectory: false)
    }

    /// Whether `url` is one of these temporary files.
    static func holds(_ url: URL, in directory: URL? = directory) -> Bool {
        guard let directory else { return false }
        return url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
    }

    /// Removes one temporary file. Anything that is not one is left alone.
    static func remove(_ url: URL, in directory: URL? = directory) {
        guard let directory, holds(url, in: directory),
              let descriptor = PrivateDirectory.openDescriptor(directory, create: false)
        else { return }
        defer { close(descriptor) }
        removeRegularFile(url.lastPathComponent, at: descriptor)
    }

    /// Removes whatever an interrupted capture left behind. Returns how many files went.
    @discardableResult
    static func sweep(in directory: URL? = directory) -> Int {
        guard let directory, let descriptor = PrivateDirectory.openDescriptor(directory, create: false)
        else { return 0 }
        // `closedir` closes the descriptor with the stream.
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            return 0
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            names.append(withUnsafePointer(to: &entry.pointee.d_name) { name in
                name.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            })
        }
        return names.filter { removeRegularFile($0, at: descriptor) }.count
    }

    /// Unlinks `name` in the open folder, and only when it is a regular file: never a link.
    @discardableResult
    private static func removeRegularFile(_ name: String, at descriptor: Int32) -> Bool {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG
        else { return false }
        return unlinkat(descriptor, name, 0) == 0
    }
}

/// Reads the text in a frame from the camera now and then, on a queue of its own. Frames that arrive
/// while one is being read are dropped, and none is kept. What was read is delivered on the main
/// thread, and only while the camera is still open as it was when the frame was taken.
final class CameraFrameTap: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let output = AVCaptureVideoDataOutput()
    let queue = DispatchQueue(label: "yap.camera.frames", qos: .userInitiated)
    private let interval: CFTimeInterval
    private let read: (CVPixelBuffer) -> [String]?
    private let deliver: ([String]) -> Void
    /// The camera was opened, closed, changed or lost: nothing read so far counts any more.
    private let onRenew: () -> Void
    /// Counts up at every opening, closing and change of the camera, and never back. Main thread only.
    private var generation: UInt64 = 0
    /// The opening whose frames are being read, or nil while there is none. On `queue`.
    private var reading: UInt64?
    private var last: CFTimeInterval = 0

    init(
        every interval: CFTimeInterval, read: @escaping (CVPixelBuffer) -> [String]?,
        deliver: @escaping ([String]) -> Void, onRenew: @escaping () -> Void
    ) {
        self.interval = interval
        self.read = read
        self.deliver = deliver
        self.onRenew = onRenew
        super.init()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
    }

    /// Main thread. Drops everything read or being read. No frame is read again until `begin` is
    /// told the number this returns, once the camera is open.
    @discardableResult
    func renew() -> UInt64 {
        generation += 1
        onRenew()
        return generation
    }

    /// Any thread, once the earlier camera was closed: its last frames are ahead of this in the queue.
    func begin(_ generation: UInt64) {
        queue.async {
            self.reading = generation
            self.last = 0
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        if let frame = CMSampleBufferGetImageBuffer(sampleBuffer) { receive(frame) }
    }

    /// On `queue`.
    func receive(_ frame: CVPixelBuffer) {
        guard let reading, CACurrentMediaTime() - last >= interval else { return }
        let texts = read(frame)
        last = CACurrentMediaTime()
        guard let texts else { return }
        DispatchQueue.main.async { if reading == self.generation { self.deliver(texts) } }
    }
}

/// The live picture from the camera.
struct QuickCapturePreviewView: NSViewRepresentable {
    let session: AVCaptureSession
    /// The Mac shows its own camera as a mirror does, which turns writing around.
    var readsText = false

    func makeNSView(context: Context) -> PreviewHost {
        let view = PreviewHost()
        view.readsText = readsText
        view.previewLayer.session = session
        return view
    }

    func updateNSView(_ nsView: PreviewHost, context: Context) {
        if nsView.previewLayer.session !== session { nsView.previewLayer.session = session }
        nsView.unmirror()
    }

    final class PreviewHost: NSView {
        let previewLayer = AVCaptureVideoPreviewLayer()
        var readsText = false

        /// A new camera brings a new connection, mirrored again.
        func unmirror() {
            guard readsText, let connection = previewLayer.connection, connection.isVideoMirroringSupported else { return }
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }

        override func layout() {
            super.layout()
            unmirror()
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            previewLayer.videoGravity = .resizeAspectFill
            previewLayer.backgroundColor = NSColor.black.cgColor
            layer = previewLayer
        }

        required init?(coder: NSCoder) { nil }
    }
}

// MARK: - A region of the screen

/// Grabs a region of the screen with the system's own picker (`screencapture -i`), into a
/// temporary file that is handed on and then removed. Cancelling leaves nothing behind.
enum ScreenRegionGrabber {
    enum Outcome: Equatable {
        case captured(URL)
        case cancelled
        /// Screen Recording is not allowed for Yap. The system has been asked to show its prompt.
        case permissionDenied
        case failed
    }

    static let tool = URL(fileURLWithPath: "/usr/sbin/screencapture")

    /// What the tool is asked to do: pick a region interactively, no sound, PNG, to `url`.
    static func arguments(output url: URL) -> [String] {
        ["-i", "-x", "-t", "png", url.path]
    }

    /// What a finished run means: a real picture was written, or the user pressed Escape.
    static func outcome(exitStatus: Int32, output url: URL) -> Outcome {
        guard let stamp = PhoneSyncFileStamp.of(url), stamp.size > 0 else {
            QuickCaptureScratch.remove(url)
            return exitStatus == 0 || exitStatus == 1 ? .cancelled : .failed
        }
        return .captured(url)
    }

    /// Whether Yap may record the screen. Asks the system to show its prompt when it may not.
    static func hasPermission(requestIfNeeded: Bool = true) -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if requestIfNeeded { CGRequestScreenCaptureAccess() }
        return false
    }

    /// Lets the user drag over part of the screen. `completion` hears the outcome on the main
    /// thread; a captured file is the caller's to remove.
    static func grab(completion: @escaping (Outcome) -> Void) {
        guard hasPermission() else {
            completion(.permissionDenied)
            return
        }
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            completion(.failed)
            return
        }
        guard let output = QuickCaptureScratch.url(extension: "png") else {
            completion(.failed)
            return
        }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments(output: output)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { finished in
            let result = outcome(exitStatus: finished.terminationStatus, output: output)
            DispatchQueue.main.async { completion(result) }
        }
        do {
            try process.run()
        } catch {
            completion(.failed)
        }
    }
}

extension AppStore {
    /// Grabs a region of the screen and attaches it to whatever is live. `willGrab` is called
    /// just before the picker opens and `didGrab` when it has closed, so a panel can step out
    /// of the picture.
    func grabScreenRegion(willGrab: (() -> Void)? = nil, didGrab: (() -> Void)? = nil) {
        let target = liveAttachmentTarget
        let taken = Date()
        willGrab?()
        // A beat for a panel that stepped aside to be off the screen before the picker opens.
        DispatchQueue.main.asyncAfter(deadline: .now() + (willGrab == nil ? 0 : 0.18)) { [weak self] in
            ScreenRegionGrabber.grab { [weak self] outcome in
                didGrab?()
                guard let self else { return }
                switch outcome {
                case .captured(let url):
                    self.attachments.attach(
                        urls: [url], as: .screenGrab, target: target, capturedAt: taken,
                        displayName: "Screen grab")
                case .cancelled:
                    break
                case .permissionDenied:
                    self.attachments.say("Allow Yap to record the screen in System Settings › Privacy & Security › Screen & System Audio Recording, then try again.", isError: true)
                case .failed:
                    self.attachments.say("Yap couldn’t grab the screen.", isError: true)
                }
            }
        }
    }
}
