import ARKit
import AVFoundation
import Accelerate
import CoreML
import os
import UIKit
import Vision
import YapCore

// The two ways Yap reads a mouth, and the made-up one for where there is no camera.
//
// Yap app target only: a keyboard extension may neither use the camera nor link what does.
// A picture lives here for as long as it takes to measure it and show it, and is never
// written anywhere. What leaves this file is numbers (`YapLipObservation`).

// MARK: - What Comes Out

/// What one engine made of one picture.
struct YapLipObservation: Sendable {
    var engine: YapLipEngineKind
    /// `nil` when there was no face in it.
    var frame: YapLipFeatureFrame?
    /// The lips, to draw over the preview: from 0 to 1 across the picture as it is shown, with
    /// `y` pointing down.
    var contours: [[YapLipPoint]] = []
    /// Width over height of the picture as it is shown.
    var aspect: Double = 0.75
    /// Where the face looks, for Glance Repair. Only when that is on, and only ARKit can tell.
    var gaze: YapGlanceRay?
}

/// Where a source hands over what it has. Called on the source's own queues.
struct YapLipSourceEvents: Sendable {
    var observed: @Sendable (YapLipObservation) -> Void
    var dropped: @Sendable (YapLipEngineKind, Int) -> Void
    /// A sentence for the user.
    var failed: @Sendable (String) -> Void
}

protocol YapLipSource: AnyObject {
    /// Shows the camera's picture. `nil` where there is none.
    var preview: YapLipPreviewFeed? { get }
    func start()
    func stop()
}

/// ARKit and Vision date their pictures by the time since the device started.
private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

/// A picture on its way to another queue. Nobody writes to it.
private struct SharedPicture: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

// MARK: - Which Way Is Up

/// The front camera's pictures lie on their side, and are shown as in a mirror.
struct YapLipPictureOrientation: Equatable, Sendable {
    /// How the camera's picture has to be turned to be upright and mirrored.
    var image: CGImagePropertyOrientation

    static let portrait = YapLipPictureOrientation(image: .leftMirrored)

    init(image: CGImagePropertyOrientation) {
        self.image = image
    }

    init(_ interface: UIInterfaceOrientation) {
        switch interface {
        // Named for where the Home button is. The device is turned the other way.
        case .landscapeRight: image = .downMirrored
        case .landscapeLeft: image = .upMirrored
        case .portraitUpsideDown: image = .rightMirrored
        default: image = .leftMirrored
        }
    }

    var swapsSides: Bool { image == .leftMirrored || image == .rightMirrored }

    /// A place in the camera's picture as a place in the upright one, both from 0 to 1.
    func upright(x: Double, y: Double) -> YapLipPoint {
        switch image {
        case .upMirrored: return YapLipPoint(x: 1 - x, y: y)
        case .downMirrored: return YapLipPoint(x: x, y: 1 - y)
        case .rightMirrored: return YapLipPoint(x: 1 - y, y: 1 - x)
        default: return YapLipPoint(x: y, y: x)
        }
    }

    /// The same for the layer the picture is drawn in, about its middle.
    var transform: CGAffineTransform {
        switch image {
        case .upMirrored: return CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        case .downMirrored: return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
        case .rightMirrored: return CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0)
        default: return CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        }
    }

    func size(of buffer: CVPixelBuffer) -> CGSize {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        return swapsSides ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}

/// The camera's picture on screen. Both engines are shown by the same means, so that they are
/// seen to be looking at the same thing.
final class YapLipPreviewFeed: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let renderer: AVSampleBufferVideoRenderer
    private let heldOrientation = OSAllocatedUnfairLock(initialState: YapLipPictureOrientation.portrait)

    var orientation: YapLipPictureOrientation {
        get { heldOrientation.withLock { $0 } }
        set { heldOrientation.withLock { $0 = newValue } }
    }

    init() {
        layer.videoGravity = .resizeAspectFill
        renderer = layer.sampleBufferRenderer
    }

    /// Shown at once and not kept.
    func show(_ buffer: CVPixelBuffer) {
        if renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample
        )
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        renderer.enqueue(sample)
    }

    func clear() { renderer.flush(removingDisplayedImage: true) {} }
}

// MARK: - Engine B: Vision

/// Finds the outline of the lips in a picture. One picture at a time: a new one that comes
/// while the last is still being read is let go, so that what is shown is never old.
final class YapLipVisionReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.lip-vision", qos: .userInteractive)
    private let isBusy = OSAllocatedUnfairLock(initialState: false)
    /// On `queue`.
    private var sequence = VNSequenceRequestHandler()

    /// - Returns: `false` when the picture was let go.
    func read(
        _ buffer: CVPixelBuffer, at timestamp: TimeInterval, orientation: YapLipPictureOrientation,
        completion: @escaping @Sendable (YapLipObservation) -> Void
    ) -> Bool {
        let isFree = isBusy.withLock { busy -> Bool in
            defer { busy = true }
            return !busy
        }
        guard isFree else { return false }
        let picture = SharedPicture(buffer: buffer)
        // From when Vision could have started to when its numbers are there.
        let handedOver = uptime()
        queue.async { [self] in
            defer { isBusy.withLock { $0 = false } }
            let size = orientation.size(of: picture.buffer)
            var observation = YapLipObservation(engine: .visionVisual, aspect: size.width / size.height)
            if let lips = lips(in: picture.buffer, size: size, orientation: orientation),
               let geometry = YapLipGeometry(lips) {
                observation.frame = YapLipFeatureFrame(
                    timestamp: timestamp, features: YapLipFeatureVector(geometry),
                    latencyMilliseconds: (uptime() - handedOver) * 1_000
                )
                observation.contours = [lips.outer, lips.inner].map { outline in
                    outline.map { YapLipPoint(x: $0.x / size.width, y: 1 - $0.y / size.height) }
                }
            }
            completion(observation)
        }
        return true
    }

    private func lips(in buffer: CVPixelBuffer, size: CGSize, orientation: YapLipPictureOrientation) -> YapLipContours? {
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        request.constellation = .constellation76Points
        try? sequence.perform([request], on: buffer, orientation: orientation.image)
        // Whoever is nearest is the one holding the phone.
        let face = request.results?.max { $0.boundingBox.width < $1.boundingBox.width }
        guard let marks = face?.landmarks, let outer = marks.outerLips, let inner = marks.innerLips,
              let left = middle(of: marks.leftEye, size), let right = middle(of: marks.rightEye, size) else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D) -> [YapLipPoint] {
            region.pointsInImage(imageSize: size).map { YapLipPoint(x: $0.x, y: $0.y) }
        }
        return YapLipContours(outer: points(outer), inner: points(inner), eyeDistance: hypot(left.x - right.x, left.y - right.y))
    }

    private func middle(of region: VNFaceLandmarkRegion2D?, _ size: CGSize) -> CGPoint? {
        guard let points = region?.pointsInImage(imageSize: size), !points.isEmpty else { return nil }
        return CGPoint(x: vDSP.mean(points.map { Double($0.x) }), y: vDSP.mean(points.map { Double($0.y) }))
    }
}

/// A line as Core ML takes it: one batch, a row per frame, and in each row the eighteen
/// movements and how fast each is changing.
enum YapLipFeatureTensor {
    static let width = YapLipFeature.count * 2

    static func make(_ frames: [YapLipFeatureFrame]) throws -> MLMultiArray {
        let features = YapLipFeature.count
        let array = try MLMultiArray(shape: [1, NSNumber(value: frames.count), NSNumber(value: width)], dataType: .float32)
        let values = frames.map { vDSP.doubleToFloat($0.features.values) }
        var speeds = [[Float]](repeating: [Float](repeating: 0, count: features), count: frames.count)
        for index in frames.indices.dropFirst() {
            let seconds = Float(max(frames[index].timestamp - frames[index - 1].timestamp, 0.001))
            speeds[index] = vDSP.divide(vDSP.subtract(values[index], values[index - 1]), seconds)
        }
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { target, strides in
            for index in frames.indices {
                for feature in 0..<features {
                    target[index * strides[1] + feature * strides[2]] = values[index][feature]
                    target[index * strides[1] + (features + feature) * strides[2]] = speeds[index][feature]
                }
            }
        }
        return array
    }
}

/// The place for a trained model. Yap ships none: the visemes come from the shapes in
/// `YapLipVisemeClassifier`. A model named `YapLipVisual`, added to the Yap target, that takes
/// `features` (`YapLipFeatureTensor`) and gives `visemes` (1 × frames × 12 shares, in
/// `YapLipViseme`'s order) is used by Engine B in their place, with no other change.
final class YapLipVisualModel: @unchecked Sendable {
    static let shared = YapLipVisualModel()

    private let model: MLModel?

    private init() {
        let settings = MLModelConfiguration()
        settings.computeUnits = .all
        model = Bundle.main.url(forResource: "YapLipVisual", withExtension: "mlmodelc")
            .flatMap { try? MLModel(contentsOf: $0, configuration: settings) }
    }

    func visemes(of frames: [YapLipFeatureFrame]) -> [[Double]]? {
        guard let model, let tensor = try? YapLipFeatureTensor.make(frames),
              let input = try? MLDictionaryFeatureProvider(dictionary: ["features": tensor]),
              let output = try? model.prediction(from: input).featureValue(for: "visemes")?.multiArrayValue,
              output.shape == [1, NSNumber(value: frames.count), NSNumber(value: YapLipViseme.allCases.count)] else { return nil }
        return frames.indices.map { row in
            YapLipViseme.allCases.indices.map { output[[0, NSNumber(value: row), NSNumber(value: $0)]].doubleValue }
        }
    }
}

/// Engine B on its own, with the ordinary front camera.
final class YapLipCameraSource: NSObject, YapLipSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// `nil` in the Simulator, which has none that can see a face.
    static var camera: AVCaptureDevice? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        #endif
    }

    private let feed = YapLipPreviewFeed()
    var preview: YapLipPreviewFeed? { feed }

    private let events: YapLipSourceEvents
    private let session = AVCaptureSession()
    private let reader = YapLipVisionReader()
    /// Starting and stopping a camera takes a moment, and never on the main thread.
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.lip-camera", qos: .userInitiated)
    private let pictures = DispatchQueue(label: "com.yap-dictate.ios.lip-pictures", qos: .userInteractive)
    /// On `queue`. Off as soon as `stop` is called, whatever is still waiting there.
    private let capture: YapLipCaptureSwitch
    private var isSetUp = false
    private var observer: NSObjectProtocol?

    init(events: YapLipSourceEvents) {
        self.events = events
        capture = YapLipCaptureSwitch(queue: queue)
        super.init()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func start() {
        capture.start { [self] in
            guard isSetUp || setUp() else {
                events.failed("Yap couldn’t open the front camera.")
                return false
            }
            return true
        } run: { [self] in
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        capture.stop { [self] in
            if session.isRunning { session.stopRunning() }
            // After a picture that was let in just before.
            pictures.async { [feed] in feed.clear() }
        }
    }

    private func setUp() -> Bool {
        guard let camera = Self.camera, let input = try? AVCaptureDeviceInput(device: camera) else { return false }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        // No sound is taken, and whatever is playing or recording goes on.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.sessionPreset = .inputPriority
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: pictures)
        guard session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.addInput(input)
        session.addOutput(output)
        useFastestFormat(of: camera)
        observer = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [events] _ in
            events.failed("The camera stopped. Close and open lip-reading again.")
        }
        isSetUp = true
        return true
    }

    /// Sixty pictures a second where there are, and none larger than it takes to see the lips.
    private func useFastestFormat(of camera: AVCaptureDevice) {
        func rate(_ format: AVCaptureDevice.Format) -> Double {
            min(format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0, 60)
        }
        func pixels(_ format: AVCaptureDevice.Format) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(size.width) * Int(size.height)
        }
        let best = camera.formats
            .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange }
            .filter { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width >= 1_280 }
            .min { (-rate($0), pixels($0)) < (-rate($1), pixels($1)) }
        guard let best, (try? camera.lockForConfiguration()) != nil else { return }
        camera.activeFormat = best
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(rate(best), 1)))
        camera.activeVideoMinFrameDuration = duration
        camera.activeVideoMaxFrameDuration = duration
        camera.unlockForConfiguration()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard capture.isLive, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        feed.show(buffer)
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        // Reading it takes a moment, in which the camera may have been stopped.
        let isRead = reader.read(buffer, at: time, orientation: feed.orientation) { [capture, events] observation in
            if capture.isLive { events.observed(observation) }
        }
        if !isRead {
            events.dropped(.visionVisual, 1)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard capture.isLive else { return }
        events.dropped(.visionVisual, 1)
    }
}

// MARK: - Engine A: ARKit

/// Engine A, and Engine B beside it when both are compared. ARKit holds the front camera, so
/// Vision is given the very picture ARKit has just read: neither waits for the camera, and
/// both have seen the same face at the same moment.
final class YapLipTrueDepthSource: NSObject, YapLipSource, ARSessionDelegate, @unchecked Sendable {
    static var isSupported: Bool {
        ARFaceTrackingConfiguration.isSupported
            && AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
    }

    private let feed = YapLipPreviewFeed()
    var preview: YapLipPreviewFeed? { feed }

    private let events: YapLipSourceEvents
    private let session = ARSession()
    private let reader: YapLipVisionReader?
    private let followsGaze: Bool
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.lip-arkit", qos: .userInteractive)
    /// ARKit starts and stops at once, but its pictures wait on `queue`: those are turned away by this.
    private let capture: YapLipCaptureSwitch
    // On `queue`.
    private var mouthLoop: [Int]?
    private var lastTimestamp: TimeInterval?
    private var framesPerSecond = 60.0
    private var showsNext = true

    private static let shapes: [(ARFaceAnchor.BlendShapeLocation, YapLipFeature)] = [
        (.jawOpen, .jawOpen), (.jawForward, .jawForward), (.mouthClose, .mouthClose), (.mouthFunnel, .mouthFunnel),
        (.mouthPucker, .mouthPucker), (.mouthSmileLeft, .mouthSmileLeft), (.mouthSmileRight, .mouthSmileRight),
        (.mouthFrownLeft, .mouthFrownLeft), (.mouthFrownRight, .mouthFrownRight),
        (.mouthStretchLeft, .mouthStretchLeft), (.mouthStretchRight, .mouthStretchRight),
        (.mouthPressLeft, .mouthPressLeft), (.mouthPressRight, .mouthPressRight),
        (.mouthRollLower, .mouthRollLower), (.mouthRollUpper, .mouthRollUpper),
        (.mouthShrugLower, .mouthShrugLower), (.mouthShrugUpper, .mouthShrugUpper), (.tongueOut, .tongueOut)
    ]

    init(comparesWithVision: Bool, followsGaze: Bool, events: YapLipSourceEvents) {
        self.events = events
        self.followsGaze = followsGaze
        reader = comparesWithVision ? YapLipVisionReader() : nil
        capture = YapLipCaptureSwitch(queue: queue)
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    func start() {
        guard Self.isSupported else {
            events.failed(YapLipEnginePlan.trueDepthNotice)
            return
        }
        let configuration = ARFaceTrackingConfiguration()
        configuration.isLightEstimationEnabled = false
        configuration.maximumNumberOfTrackedFaces = 1
        let formats = ARFaceTrackingConfiguration.supportedVideoFormats
        if let fastest = formats.min(by: {
            (-$0.framesPerSecond, $0.imageResolution.width) < (-$1.framesPerSecond, $1.imageResolution.width)
        }) {
            configuration.videoFormat = fastest
        }
        let rate = Double(configuration.videoFormat.framesPerSecond)
        queue.async { [self] in
            framesPerSecond = rate
            lastTimestamp = nil
        }
        capture.startAtOnce()
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        // Cleared after a picture that was let in just before.
        capture.stop { [feed] in feed.clear() }
        session.pause()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let token = capture.token else { return }
        let timestamp = frame.timestamp
        if let lastTimestamp {
            let missed = Int(((timestamp - lastTimestamp) * framesPerSecond).rounded()) - 1
            // A long gap is a pause, not dropped frames.
            if missed > 0, missed < 60 { events.dropped(.arkitTrueDepth, missed) }
        }
        lastTimestamp = timestamp

        let orientation = feed.orientation
        let buffer = frame.capturedImage
        let size = orientation.size(of: buffer)
        var observation = YapLipObservation(engine: .arkitTrueDepth, aspect: size.width / size.height)
        if let face = frame.anchors.lazy.compactMap({ $0 as? ARFaceAnchor }).first, face.isTracked {
            var features: [YapLipFeature: Double] = [:]
            for (location, feature) in Self.shapes { features[feature] = face.blendShapes[location]?.doubleValue }
            // ARKit does not say how long it took over a face. This is from the moment the
            // picture was taken to the moment its movements are here.
            observation.frame = YapLipFeatureFrame(
                timestamp: timestamp, features: YapLipFeatureVector(features),
                latencyMilliseconds: max(uptime() - timestamp, 0) * 1_000
            )
            observation.contours = [mouth(of: face, in: frame.camera, orientation)]
            if followsGaze, orientation == .portrait { observation.gaze = gaze(of: face, seenBy: frame.camera) }
        }
        // All of that takes a moment, in which the camera may have been stopped.
        guard capture.isLive(token) else { return }
        events.observed(observation)

        if let reader {
            // So does this.
            let isRead = reader.read(buffer, at: timestamp, orientation: orientation) { [capture, events] observation in
                if capture.isLive(token) { events.observed(observation) }
            }
            if !isRead { events.dropped(.visionVisual, 1) }
        }
        // Every other one is plenty to look at.
        if showsNext, capture.isLive(token) { feed.show(buffer) }
        showsNext.toggle()
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        events.failed("Face tracking stopped. Close and open lip-reading again.")
    }

    /// In the camera's own axes, which `YapGlanceProjection` knows.
    private func gaze(of face: ARFaceAnchor, seenBy camera: ARCamera) -> YapGlanceRay {
        let place = camera.transform.inverse * face.transform
        func seen(_ point: simd_float4) -> SIMD3<Double> {
            let point = place * point
            return SIMD3(Double(point.x), Double(point.y), Double(point.z))
        }
        let eyes = (face.leftEyeTransform.columns.3 + face.rightEyeTransform.columns.3) / 2
        return YapGlanceRay(eyes: seen(eyes), target: seen(simd_float4(face.lookAtPoint, 1)))
    }

    private func mouth(of face: ARFaceAnchor, in camera: ARCamera, _ orientation: YapLipPictureOrientation) -> [YapLipPoint] {
        let vertices = face.geometry.vertices
        if mouthLoop == nil {
            mouthLoop = YapLipMesh.mouthLoop(
                vertices: vertices.map { YapLipPoint(x: Double($0.x), y: Double($0.y)) },
                triangles: face.geometry.triangleIndices.map(Int.init)
            )
        }
        let picture = camera.imageResolution
        return (mouthLoop ?? []).filter(vertices.indices.contains).map { index in
            let place = face.transform * simd_float4(vertices[index], 1)
            let point = camera.projectPoint(
                simd_float3(place.x, place.y, place.z), orientation: .landscapeRight, viewportSize: picture
            )
            return orientation.upright(x: point.x / picture.width, y: point.y / picture.height)
        }
    }
}

// MARK: - No Camera

/// A made-up mouth, for the Simulator and for looking at lip-reading without giving it the
/// camera. It says one phrase after another, to both engines, as `YapLipSynthesizer` has it.
final class YapLipDemoSource: YapLipSource, @unchecked Sendable {
    let preview: YapLipPreviewFeed? = nil

    private let engines: [YapLipEngineKind]
    private let events: YapLipSourceEvents
    private let nextPhrase: @Sendable () -> String?
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.lip-demo", qos: .userInitiated)
    // On `queue`.
    private var timer: DispatchSourceTimer?
    private var waiting: [(engine: YapLipEngineKind, frame: YapLipFeatureFrame)] = []
    private var madeUntil: TimeInterval = 0
    private var seed: UInt64 = 1

    /// - Parameter nextPhrase: what to say next, or `nil` to keep still for a moment.
    init(engines: [YapLipEngineKind], events: YapLipSourceEvents, nextPhrase: @escaping @Sendable () -> String?) {
        self.engines = engines
        self.events = events
        self.nextPhrase = nextPhrase
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            madeUntil = uptime()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            waiting = []
        }
    }

    private func tick() {
        let now = uptime()
        if waiting.isEmpty { makeMore(now) }
        while let next = waiting.first, next.frame.timestamp <= now {
            waiting.removeFirst()
            events.observed(YapLipObservation(
                engine: next.engine, frame: next.frame, contours: Self.lips(next.frame.features), aspect: 0.8
            ))
        }
    }

    private func makeMore(_ now: TimeInterval) {
        let phrase = nextPhrase() ?? ""
        seed += 1
        // Never into the past, should the timer have been held up.
        let start = max(madeUntil, now)
        for engine in engines {
            let isVision = engine == .visionVisual
            let mouth = YapLipSynthesizer(
                engine: engine, face: .init(seed: 7, strangeness: 0.25), speed: 0.9, noise: isVision ? 0.02 : 0.006,
                framesPerSecond: isVision ? 30 : 60, pause: phrase.isEmpty ? 0.1 : 0.9
            )
            waiting += mouth.frames(saying: phrase, startingAt: start, seed: seed).map { frame in
                var frame = frame
                // Nothing was measured, so nothing is said to have taken any time.
                frame.latencyMilliseconds = .nan
                return (engine, frame)
            }
        }
        waiting.sort { $0.frame.timestamp < $1.frame.timestamp }
        madeUntil = (waiting.last?.frame.timestamp ?? start) + 1.0 / 60
    }

    /// A drawn mouth that makes these movements.
    private static func lips(_ features: YapLipFeatureVector) -> [[YapLipPoint]] {
        let width = 0.17 + 0.05 * features[.mouthStretchLeft] + 0.04 * features[.mouthSmileLeft]
            - 0.08 * features[.mouthPucker] - 0.05 * features[.mouthFunnel]
        let gap = 0.004 + 0.11 * features[.jawOpen] + 0.02 * features[.mouthFunnel]
        let lip = 0.034 * (1 - 0.6 * features[.mouthRollLower]) + 0.012 * features[.mouthPucker]
        func ring(_ halfWidth: Double, _ halfHeight: Double) -> [YapLipPoint] {
            (0..<32).map { index in
                let angle = Double(index) / 32 * 2 * .pi
                // Pointed at the corners, as a mouth is.
                let height = halfHeight * sin(angle) * pow(abs(sin(angle)), 0.35)
                let dip = index > 16 ? 0.012 * exp(-pow(cos(angle) * 5, 2)) : 0
                return YapLipPoint(x: 0.5 + halfWidth * cos(angle), y: 0.52 + height + dip)
            }
        }
        return [ring(width, gap / 2 + lip), ring(width * 0.82, gap / 2)]
    }
}
