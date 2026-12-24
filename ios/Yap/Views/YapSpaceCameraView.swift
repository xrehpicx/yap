import ARKit
import AVFoundation
import RealityKit
import RoomPlan
import SwiftUI
import YapCore
import YapSpaces

// Everything in Spaces that has the camera on: a Dimension over the picture of the room, and the scan that a room is
// made from. RoomPlan is imported here and nowhere else. Nothing of what the camera sees is kept, but for a snapshot
// that somebody takes: a scan leaves sizes and places, and the points ARKit finds the room by.

// MARK: - What both have in common

/// Why there is no picture. Whatever it is, it is said: nobody is left in front of a black screen.
enum YapSpaceTrouble: Equatable {
    case locked, denied, restricted, unsupported
    /// Nothing came for `YapSpaceEye.patience`.
    case stalled
    case failed(String)

    var title: String {
        switch self {
        case .locked: return "Privacy Lock Is On"
        case .denied: return "Yap Can’t Use the Camera"
        case .restricted: return "The Camera Is Restricted"
        case .unsupported: return "This Device Has No AR Camera"
        case .stalled: return "The Camera Didn’t Start"
        case .failed: return "The Camera Stopped"
        }
    }

    var text: String {
        switch self {
        case .locked: return "The camera is off. Turn Privacy Lock off to go on."
        case .denied: return "Allow the camera for Yap in Settings. What it sees stays on this iPhone."
        case .restricted: return "Screen Time or a profile on this iPhone keeps apps from using the camera."
        case .unsupported: return "Look around the room in 3D instead."
        case .stalled: return "Something else may be using it. Close other camera apps, then try again."
        case .failed(let why): return why
        }
    }

    var symbol: String {
        switch self {
        case .locked: return "lock.fill"
        case .unsupported: return "arkit"
        default: return "camera"
        }
    }

    var canRetry: Bool {
        switch self {
        // The lock is asked again before anything is.
        case .stalled, .failed, .locked: return true
        default: return false
        }
    }
}

/// Holds the view that a camera draws into, and says when it can: once it is in a window and has a size. A session
/// that is run before that has nothing to draw into, and on an iPhone it stays black.
final class YapSpaceEyeHost: UIView {
    private let onReady: () -> Void
    private var hasSaid = false

    init(_ content: UIView, onReady: @escaping () -> Void) {
        self.onReady = onReady
        super.init(frame: UIScreen.main.bounds)
        backgroundColor = .black
        content.frame = bounds
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(content)
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        sayIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        sayIfReady()
    }

    private func sayIfReady() {
        guard !hasSaid, window != nil, bounds.width > 1, bounds.height > 1 else { return }
        hasSaid = true
        // Not in the middle of a layout.
        DispatchQueue.main.async(execute: onReady)
    }
}

struct YapSpaceEyeSurface: UIViewRepresentable {
    let eye: YapSpaceEye
    func makeUIView(context: Context) -> YapSpaceEyeHost {
        let turn = eye.turn
        return YapSpaceEyeHost(eye.makeSurface()) { [weak eye] in eye?.surfaceIsReady(turn) }
    }
    func updateUIView(_ view: YapSpaceEyeHost, context: Context) {}
}

/// A camera that is on for as long as it is looked through. It begins when all of this is so, in whatever order it
/// comes: Privacy Lock is off, somebody allowed it, and there is a view of a real size to draw into. The lock is asked
/// again with every picture and four times a second, and with it on everything is gone in the same turn.
@MainActor
class YapSpaceEye: NSObject, ObservableObject {
    enum Phase: Equatable { case idle, starting, live, trouble(YapSpaceTrouble) }

    static let patience: TimeInterval = 4

    @Published private(set) var phase = Phase.idle
    fileprivate var isLocked: () -> Bool = { true }
    fileprivate private(set) var isRunning = false
    private(set) var turn = 0
    private var isAllowed = false
    private var hasSurface = false
    private var pulse: Timer?
    private var waited: TimeInterval = 0

    // What a camera of its own kind does.
    fileprivate var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }
    fileprivate func makeSurface() -> UIView { UIView() }
    fileprivate func begin() {}
    /// Also called when nothing began: there may be a view already, and it has to go.
    fileprivate func end() {}
    /// Whether there is a picture that knows where it is. Asked while it starts.
    fileprivate var hasPicture: Bool { false }

    func open(isLocked: @escaping () -> Bool) async {
        close()
        self.isLocked = isLocked
        let turn = turn
        guard !isLocked() else { return fail(.locked) }
        guard isSupported else { return fail(.unsupported) }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            let isGranted = await AVCaptureDevice.requestAccess(for: .video)
            // The lock may have come on, or the page may be gone, while the question was up.
            guard self.turn == turn else { return }
            guard !isLocked() else { return fail(.locked) }
            guard isGranted else { return fail(.denied) }
        case .restricted: return fail(.restricted)
        default: return fail(.denied)
        }
        // The room was on the screen until now.
        while YapSpaceGap.left > 0 {
            try? await Task.sleep(for: .seconds(YapSpaceGap.left))
            guard self.turn == turn else { return }
            guard !isLocked() else { return fail(.locked) }
        }
        isAllowed = true
        // Only now is there a view: with none, nothing of the camera or of Metal is held while somebody is asked.
        phase = .starting
        beginIfReady()
    }

    /// - Parameter turn: when the view was made. One from before says nothing about the one there is now.
    fileprivate func surfaceIsReady(_ turn: Int) {
        guard self.turn == turn else { return }
        hasSurface = true
        beginIfReady()
    }

    private func beginIfReady() {
        guard phase == .starting, isAllowed, hasSurface, !isRunning else { return }
        guard !isLocked() else { return fail(.locked) }
        isRunning = true
        begin()
        beat()
    }

    private func beat() {
        waited = 0
        pulse?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        RunLoop.main.add(timer, forMode: .common)
        pulse = timer
    }

    private func look() {
        guard mayGoOn(), phase == .starting else { return }
        if hasPicture { return goLive() }
        // While Yap is behind something else there is no picture, and nothing is wrong.
        guard UIApplication.shared.applicationState == .active else { return waited = 0 }
        waited += 0.25
        if waited >= Self.patience { fail(.stalled) }
    }

    fileprivate func goLive() { if isRunning, phase == .starting { phase = .live } }

    /// Something else has the camera for now.
    fileprivate func wait() {
        guard mayGoOn() else { return }
        waited = 0
        phase = .starting
    }

    /// Asked before anything that comes from the camera is used.
    fileprivate func mayGoOn() -> Bool {
        guard isRunning else { return false }
        guard !isLocked() else {
            fail(.locked)
            return false
        }
        return true
    }

    fileprivate func fail(_ trouble: YapSpaceTrouble) {
        close()
        phase = .trouble(trouble)
    }

    /// The camera is off when this returns, and what it drew into is let go of.
    func close() {
        turn += 1
        pulse?.invalidate()
        pulse = nil
        (isRunning, isAllowed, hasSurface) = (false, false, false)
        end()
        phase = .idle
    }

    /// Put away, it is off. Whoever comes back finds it as it was opened, or was in Settings and may have allowed it.
    func follow(_ scene: ScenePhase, start: () -> Void) {
        switch scene {
        case .background: close()
        case .active where phase == .idle || phase == .trouble(.denied): start()
        default: break
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// There is no camera to begin.
    fileprivate func rehearse(isLocked: @escaping () -> Bool) {
        close()
        self.isLocked = isLocked
        guard !isLocked() else { return fail(.locked) }
        isRunning = true
        phase = .live
        beat()
    }
    #endif

    fileprivate static func makeARView() -> ARView {
        let view = ARView(frame: UIScreen.main.bounds, cameraMode: .ar, automaticallyConfigureSession: false)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.environment.background = .cameraFeed()
        return view
    }

    fileprivate static func trouble(of error: Error) -> YapSpaceTrouble {
        switch (error as? ARError)?.code {
        case .cameraUnauthorized: return .denied
        case .unsupportedConfiguration: return .unsupported
        case .sensorUnavailable, .sensorFailed: return .stalled
        default: return .failed("Try again. If it goes on like this, close Yap and open it once more.")
        }
    }

    fileprivate static func archive(_ map: ARWorldMap?) -> Data? {
        map.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
    }

    fileprivate static func scan(_ anchors: [ARPlaneAnchor]) -> YapSpaceScan {
        YapSpaceScan(flats: anchors.map { anchor in
            let sight: YapSpaceScan.Sight
            switch anchor.classification {
            case .floor: sight = .floor
            case .wall: sight = .wall
            case .door: sight = .door
            case .window: sight = .window
            case .table: sight = .table
            case .seat: sight = .seat
            case .ceiling: sight = .ceiling
            default: sight = .unknown
            }
            return (sight, place(of: anchor), [anchor.planeExtent.width, anchor.planeExtent.height])
        })
    }

    /// The middle of what was seen of it, turned the way it lies in its plane.
    fileprivate static func place(of anchor: ARPlaneAnchor) -> simd_float4x4 {
        var inner = simd_float4x4(simd_quatf(angle: anchor.planeExtent.rotationOnYAxis, axis: [0, 1, 0]))
        inner.columns.3 = SIMD4(anchor.center, 1)
        return anchor.transform * inner
    }
}

/// What lies over a camera: that it is starting, or why it is not there and what can be done about it.
struct YapSpaceEyeCover: View {
    let phase: YapSpaceEye.Phase
    var title: String?
    var text: String?
    let retry: () -> Void

    var body: some View {
        switch phase {
        case .live: EmptyView()
        case .idle, .starting:
            VStack(spacing: 12) {
                ProgressView().controlSize(.large).tint(.white)
                Text("Starting Camera…").font(.yap(15, .medium, relativeTo: .subheadline, limit: 2)).foregroundStyle(.white)
            }
            .padding(24)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("space_camera_starting")
        case .trouble(let trouble):
            ContentUnavailableView {
                Label(title ?? trouble.title, systemImage: trouble.symbol)
            } description: { Text(text ?? trouble.text) } actions: {
                if trouble == .denied {
                    Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                        .buttonStyle(YapSpaceCapsuleStyle(isMain: true)).accessibilityIdentifier("space_camera_settings")
                }
                if trouble.canRetry {
                    Button("Try Again", action: retry).buttonStyle(YapSpaceCapsuleStyle(isMain: true)).accessibilityIdentifier("space_camera_retry")
                }
            }
            .environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
        }
    }
}

/// Over a picture that can have any color.
struct YapSpaceCapsuleStyle: ButtonStyle {
    var isMain = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.yap(15, isMain ? .semibold : .medium, relativeTo: .subheadline, limit: 1.6)).lineLimit(1)
            .foregroundStyle(isMain ? .black : .white)
            .padding(.horizontal, 16).frame(minWidth: 44, minHeight: 44)
            .background(isMain ? AnyShapeStyle(.white) : AnyShapeStyle(.black.opacity(0.55)), in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .contentShape(Capsule())
    }
}

// MARK: - A Dimension in the room

/// A Dimension where it really is: over the picture of the camera.
struct YapSpaceCameraView: View {
    @ObservedObject var spaces: YapSpacesModel
    let room: YapSpaceRoom
    let dimension: UUID
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = YapSpaceCamera()

    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }
    /// One that was scanned has its walls and its map from there.
    private var canBeSaved: Bool { room.isMine && room.space.map == nil && room.space.objects.isEmpty }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !isLocked {
                if camera.phase == .starting || camera.phase == .live { YapSpaceEyeSurface(eye: camera).id(camera.turn).ignoresSafeArea() }
                YapSpaceEyeCover(phase: camera.phase, retry: start)
            }
            VStack {
                HStack {
                    if camera.phase == .live, let hint = camera.hint {
                        Text(hint).font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.white)
                            .padding(.horizontal, 16).frame(minHeight: 44).background(.black.opacity(0.55), in: Capsule())
                            .accessibilityIdentifier("space_camera_hint")
                    }
                    Spacer()
                    Button(action: close) { Image(systemName: "xmark") }.buttonStyle(YapSpaceCapsuleStyle())
                        .accessibilityLabel("Close").accessibilityIdentifier("space_camera_close")
                }
                Spacer()
                if camera.phase == .live {
                    HStack(spacing: 12) {
                        if canBeSaved {
                            Button { camera.save(room.space, spaces) } label: { Label("Save Room", systemImage: "cube.transparent") }.disabled(!camera.canSave)
                        }
                        Button { camera.snapshot { spaces.keepSnapshot($0) } } label: { Label("Snapshot", systemImage: "camera.viewfinder") }
                    }
                    .buttonStyle(YapSpaceCapsuleStyle())
                }
            }
            .padding(16)
        }
        .statusBarHidden()
        .task { start() }
        .onChange(of: scenePhase) { _, phase in camera.follow(phase, start: start) }
        .onChange(of: spaces.pins) { _, pins in camera.show(pins) }
        // Also when it was on before this page came up.
        .onChange(of: isLocked, initial: true) { _, isLocked in if isLocked { close() } }
        .onDisappear { camera.close() }
    }

    /// The room behind it wants its view back, so the camera is off before that comes into sight.
    private func close() {
        camera.close()
        dismiss()
    }

    private func start() {
        guard !isLocked else { return }
        camera.prepare(room.space, dimension, spaces)
        Task { await camera.open(isLocked: { [lock = model.yapperLock] in lock.isLocked }) }
    }
}

/// The camera, and where in the room it is.
@MainActor
final class YapSpaceCamera: YapSpaceEye, @preconcurrency ARSessionDelegate {
    @Published private(set) var hint: String?
    @Published private(set) var canSave = false

    private var view: ARView?
    private let scene = YapSpaceScene()
    private weak var spaces: YapSpacesModel?
    private var space: YapSpace?
    private var dimension: UUID?
    private var grips: [UUID: EntityGestureRecognizer] = [:]
    private var hasMap = false
    private var isFound = false

    func prepare(_ space: YapSpace, _ dimension: UUID, _ spaces: YapSpacesModel) {
        (self.space, self.dimension, self.spaces) = (space, dimension, spaces)
    }

    override fileprivate func makeSurface() -> UIView {
        let view = Self.makeARView()
        self.view = view
        return view
    }

    override fileprivate var hasPicture: Bool {
        guard let frame = view?.session.currentFrame else { return false }
        if case .notAvailable = frame.camera.trackingState { return false }
        return true
    }

    override fileprivate func begin() {
        guard let view, let space, let spaces else { return }
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.environmentTexturing = .automatic
        if let map = space.map.flatMap({ spaces.data(of: $0) }).flatMap({ try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: $0) }) {
            configuration.initialWorldMap = map
            hasMap = true
        }
        let anchor = AnchorEntity(world: .zero)
        anchor.addChild(scene.root)
        view.scene.addAnchor(anchor)
        scene.data = { [weak spaces] in spaces?.data(of: $0) }
        scene.makePlayer = { [weak spaces] in spaces?.players.make($0, loops: $1) }
        scene.willPlay = { [weak spaces] in spaces?.players.willPlay($0) == true }
        view.session.delegate = self
        view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        // Of a room that is known the pins wait until it was found, or they would hang anywhere.
        if !hasMap { show(spaces.pins) }
        hint = hasMap ? "Look around the room" : restingHint
    }

    /// Without a map nothing says where in the room this is.
    private var restingHint: String? {
        hasMap ? nil : space?.objects.isEmpty == false ? "Re-scan the room to keep pins in place" : "Move slowly, then save the room"
    }

    override fileprivate func end() {
        if view != nil { YapSpaceGap.begin() }
        view?.session.delegate = nil
        view?.session.pause()
        view?.removeFromSuperview()
        view = nil
        scene.stop()
        scene.root.removeFromParent()
        grips = [:]
        (hint, canSave, hasMap, isFound) = (nil, false, false, false)
    }

    func show(_ pins: [YapSpacePin]) {
        guard isRunning, let view, !hasMap || isFound else { return }
        scene.show(pins)
        let me = spaces?.engine.me
        for pin in pins where pin.author == me && grips[pin.id] == nil {
            guard let entity = scene.entity(pin.id) as? HasCollision else { continue }
            for grip in view.installGestures(.all, for: entity) {
                grip.addTarget(self, action: #selector(moved(_:)))
                grips[pin.id] = grip
            }
        }
    }

    /// One's own pins can be moved, turned and made larger with the fingers. It is kept when they are lifted.
    @objc private func moved(_ gesture: UIGestureRecognizer) {
        guard gesture.state == .ended, mayGoOn(), let grip = gesture as? EntityGestureRecognizer, let entity = grip.entity,
              let id = scene.pin(of: entity), let dimension else { return }
        let place = YapSpaceTransform(position: entity.position, rotation: entity.orientation, scale: entity.scale.x)
        spaces?.attempt { try $0.changePin(id, in: dimension) { $0.place = place } }
    }

    func snapshot(_ done: @escaping (UIImage) -> Void) {
        guard mayGoOn(), let view else { return }
        view.yapSnapshot(of: scene) { [weak self] image in if let image, self?.isLocked() == false { done(image) } }
    }

    /// For a room that was made without a scan: what it is found by again, and where its walls and tables are.
    func save(_ space: YapSpace, _ spaces: YapSpacesModel) {
        guard mayGoOn(), canSave, let view else { return }
        view.session.getCurrentWorldMap { [weak self, weak spaces] map, _ in
            DispatchQueue.main.async {
                guard let self, let spaces, let map, self.mayGoOn(), let data = Self.archive(map) else { return }
                let scan = Self.scan(map.anchors.compactMap { $0 as? ARPlaneAnchor })
                let done: Void? = spaces.attempt { engine in
                    let asset = try engine.keep(data, .map)
                    try engine.changeSpace(space.id, planes: scan.isEmpty ? nil : scan.planes, objects: scan.isEmpty ? nil : scan.objects, map: asset)
                }
                self.hint = done == nil ? "The room couldn’t be saved" : "Saved"
            }
        }
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        guard mayGoOn() else { return }
        switch camera.trackingState {
        case .normal:
            if !isFound {
                isFound = true
                show(spaces?.pins ?? [])
            }
            hint = restingHint
        case .limited(.relocalizing): hint = "Look where the room was scanned"
        case .limited(.excessiveMotion): hint = "Slower"
        case .limited(.insufficientFeatures): hint = "More light, or something with a pattern"
        case .limited, .notAvailable: break
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // Saved by somebody who has not told this page.
        guard mayGoOn() else { return }
        if phase == .starting, hasPicture { goLive() }
        let isMapped = frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending
        if canSave != isMapped { canSave = isMapped }
    }

    func sessionWasInterrupted(_ session: ARSession) { wait() }
    func sessionInterruptionEnded(_ session: ARSession) { wait() }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard mayGoOn() else { return }
        fail(Self.trouble(of: error))
    }
}

// MARK: - Scanning a room

/// What came out of a walk through a room.
struct YapSpaceFound: Equatable {
    var scan: YapSpaceScan
    var map: Data?
}

/// Walks through a room with the camera: RoomPlan where there is a LiDAR scanner, which measures the furniture too, and
/// ARKit's flat surfaces on any other iPhone.
@MainActor
final class YapSpaceRoomScanner: YapSpaceEye, @preconcurrency ARSessionDelegate {
    /// What there is of the room so far.
    @Published private(set) var scan = YapSpaceScan()
    @Published private(set) var hint = YapSpaceRoomScanner.coaching
    /// The walk is over, and the room is put together.
    @Published private(set) var isBuilding = false
    @Published private(set) var found: YapSpaceFound?

    static let coaching = "Walk around to scan walls and furniture"
    static var isMeasured: Bool { RoomCaptureSession.isSupported }

    private var capture: RoomCaptureView?
    private var listener: YapSpaceRoomListener?
    private var latest: CapturedRoom?
    private var view: ARView?
    private var flats: [UUID: ARPlaneAnchor] = [:]
    private var marks: [UUID: AnchorEntity] = [:]
    private var countedAt = Date.distantPast

    var canFinish: Bool { phase == .live && !scan.isEmpty && !isBuilding }

    override fileprivate var isSupported: Bool { Self.isMeasured || ARWorldTrackingConfiguration.isSupported }

    override fileprivate func makeSurface() -> UIView {
        if Self.isMeasured {
            let capture = RoomCaptureView(frame: UIScreen.main.bounds)
            self.capture = capture
            return capture
        }
        let view = Self.makeARView()
        self.view = view
        return view
    }

    override fileprivate var hasPicture: Bool {
        let session = Self.isMeasured ? capture?.captureSession?.arSession : view?.session
        guard let frame = session?.currentFrame else { return false }
        if case .notAvailable = frame.camera.trackingState { return false }
        return true
    }

    override fileprivate func begin() {
        (scan, hint, isBuilding, found) = (YapSpaceScan(), Self.coaching, false, nil)
        if let capture {
            let listener = YapSpaceRoomListener(self, turn: turn)
            self.listener = listener
            capture.captureSession.delegate = listener
            capture.delegate = listener
            // It says the same as `hint`, and would lie under it.
            var configuration = RoomCaptureSession.Configuration()
            configuration.isCoachingEnabled = false
            capture.captureSession.run(configuration: configuration)
        } else if let view {
            let configuration = ARWorldTrackingConfiguration()
            configuration.planeDetection = [.horizontal, .vertical]
            configuration.environmentTexturing = .none
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                configuration.sceneReconstruction = .meshWithClassification
                view.debugOptions.insert(.showSceneUnderstanding)
            }
            view.session.delegate = self
            view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        }
    }

    override fileprivate func end() {
        listener?.isOver = true
        if capture != nil || view != nil { YapSpaceGap.begin() }
        if let capture {
            capture.captureSession.delegate = nil
            capture.delegate = nil
            capture.captureSession.stop()
            capture.captureSession.arSession.pause()
            capture.removeFromSuperview()
        }
        view?.session.delegate = nil
        view?.session.pause()
        view?.removeFromSuperview()
        (capture, listener, latest, view) = (nil, nil, nil, nil)
        (flats, marks) = ([:], [:])
        #if DEBUG && targetEnvironment(simulator)
        sample = nil
        #endif
        (scan, isBuilding) = (YapSpaceScan(), false)
    }

    /// From the start once more.
    func forget() { found = nil }

    // MARK: Done

    func finish() {
        guard mayGoOn(), canFinish else { return }
        isBuilding = true
        #if DEBUG && targetEnvironment(simulator)
        if let sample { return keep(.init(scan: sample, map: nil)) }
        #endif
        let turn = turn
        guard let session = capture?.captureSession?.arSession ?? view?.session else { return fail(.failed("The room couldn’t be put together. Try again.")) }
        // Before it stops: a session that was stopped has no map. Without one the room is as good to look at.
        var isAnswered = false
        let go: (Data?) -> Void = { [weak self] map in
            guard !isAnswered else { return }
            isAnswered = true
            guard let self, self.turn == turn, self.mayGoOn() else { return }
            if let capture = self.capture {
                self.listener?.map = map
                // Goes on in `ended`. What was seen on the way is there if that takes for ever.
                capture.captureSession.stop()
                DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.turn == turn, self.isBuilding else { return }
                        self.keep(.init(scan: self.scan, map: map))
                    }
                }
            } else { self.keep(.init(scan: self.scan, map: map)) }
        }
        session.getCurrentWorldMap { map, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { if !isAnswered { go(Self.archive(map)) } } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { go(nil) } }
    }

    private func keep(_ found: YapSpaceFound) {
        guard mayGoOn() else { return }
        guard !found.scan.isEmpty else { return fail(.failed("There was too little to see. Walk along the walls once more.")) }
        // The camera is off before anything else is shown.
        close()
        self.found = found
    }

    // MARK: RoomPlan

    fileprivate func saw(_ room: CapturedRoom, _ turn: Int) {
        guard self.turn == turn, mayGoOn(), !isBuilding else { return }
        goLive()
        latest = room
        let next = Self.scan(room)
        if next != scan { scan = next }
    }

    fileprivate func heard(_ instruction: RoomCaptureSession.Instruction, _ turn: Int) {
        guard self.turn == turn, mayGoOn() else { return }
        let next: String
        switch instruction {
        case .moveCloseToWall: next = "Move closer to the wall"
        case .moveAwayFromWall: next = "Step back from the wall"
        case .slowDown: next = "Slower"
        case .turnOnLight: next = "Turn on more light"
        case .lowTexture: next = "Point at something with a pattern"
        case .normal: next = Self.coaching
        @unknown default: next = Self.coaching
        }
        if next != hint { hint = next }
    }

    fileprivate func ended(_ data: CapturedRoomData, _ error: Error?, map: Data?, _ turn: Int) {
        guard self.turn == turn, mayGoOn() else { return }
        // It gave up by itself, too hot or lost. What it has seen until then is still a room.
        if let error, latest == nil || scan.isEmpty { return fail(.failed(error.localizedDescription)) }
        isBuilding = true
        Task { [weak self] in
            let built = try? await RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
            guard let self, self.turn == turn, self.mayGoOn() else { return }
            let room = built.map(Self.scan).flatMap { $0.isEmpty ? nil : $0 } ?? self.latest.map(Self.scan) ?? YapSpaceScan()
            self.keep(.init(scan: room, map: map))
        }
    }

    private static func scan(_ room: CapturedRoom) -> YapSpaceScan {
        func pieces(_ surfaces: [CapturedRoom.Surface], _ kind: YapSpacePlane.Kind, _ part: YapSpacePlane.Part? = nil) -> [YapSpaceScan.Piece] {
            surfaces.map { .init(kind, $0.transform, size: $0.dimensions, part: part) }
        }
        return YapSpaceScan(
            pieces(room.walls, .wall) + pieces(room.floors, .floor) + pieces(room.doors, .wall, .door) + pieces(room.windows, .wall, .window),
            objects: room.objects.map {
                .init(kind(of: $0.category), .init($0.transform), width: $0.dimensions.x, height: $0.dimensions.y, depth: $0.dimensions.z)
            })
    }

    private static func kind(of category: CapturedRoom.Object.Category) -> YapSpaceObject.Kind {
        switch category {
        case .table: return .table
        case .chair: return .chair
        case .sofa: return .sofa
        case .bed: return .bed
        case .storage: return .storage
        case .television: return .television
        case .fireplace: return .fireplace
        case .bathtub: return .bathtub
        case .toilet: return .toilet
        case .sink: return .sink
        case .refrigerator: return .refrigerator
        case .stove: return .stove
        case .dishwasher: return .dishwasher
        case .washerDryer: return .washerDryer
        case .oven: return .oven
        case .stairs: return .stairs
        @unknown default: return .other
        }
    }

    // MARK: ARSessionDelegate, without LiDAR

    func session(_ session: ARSession, didUpdate frame: ARFrame) { if mayGoOn(), phase == .starting, hasPicture { goLive() } }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { take(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { take(anchors) }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        guard mayGoOn() else { return }
        for anchor in anchors {
            flats[anchor.identifier] = nil
            marks.removeValue(forKey: anchor.identifier)?.removeFromParent()
        }
        count(isLate: true)
    }

    private func take(_ anchors: [ARAnchor]) {
        guard mayGoOn(), !isBuilding else { return }
        for case let anchor as ARPlaneAnchor in anchors {
            let isNew = flats[anchor.identifier] == nil
            flats[anchor.identifier] = anchor
            mark(anchor)
            if isNew { countedAt = .distantPast }
        }
        count(isLate: false)
    }

    private func count(isLate: Bool) {
        guard isLate || Date().timeIntervalSince(countedAt) > 0.3 else { return }
        countedAt = Date()
        let next = Self.scan(Array(flats.values))
        if next != scan { scan = next }
    }

    /// The edges of what was found, right on it.
    private func mark(_ anchor: ARPlaneAnchor) {
        guard let view else { return }
        let mark = marks[anchor.identifier] ?? AnchorEntity(world: .zero)
        if marks[anchor.identifier] == nil {
            marks[anchor.identifier] = mark
            view.scene.addAnchor(mark)
        }
        mark.children.removeAll()
        let extent = anchor.planeExtent
        guard extent.width * extent.height > 0.1, anchor.classification != .ceiling else { return }
        let frame = YapSpaceScene.outline([extent.width, extent.height], rgb: 0xFFFFFF, width: 0.012)
        frame.transform.matrix = Self.place(of: anchor) * simd_float4x4(simd_quatf(angle: -.pi / 2, axis: [1, 0, 0]))
        mark.addChild(frame)
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        guard mayGoOn() else { return }
        switch camera.trackingState {
        case .limited(.excessiveMotion): hint = "Slower"
        case .limited(.insufficientFeatures): hint = "More light, or something with a pattern"
        default: hint = Self.coaching
        }
    }

    func sessionWasInterrupted(_ session: ARSession) { wait() }
    func sessionInterruptionEnded(_ session: ARSession) { wait() }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard mayGoOn() else { return }
        fail(Self.trouble(of: error))
    }

    #if DEBUG && targetEnvironment(simulator)
    // MARK: A made-up room, for whoever asks for one

    private(set) var sample: YapSpaceScan?

    func rehearse(_ whole: YapSpaceScan, isLocked: @escaping () -> Bool) {
        rehearse(isLocked: isLocked)
        guard isRunning else { return }
        (sample, found, hint) = (whole, nil, Self.coaching)
        let turn = turn, walls = whole.planes, things = whole.objects
        for step in 1...(walls.count + things.count) {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * 0.35) { [weak self] in
                guard let self, self.turn == turn, self.mayGoOn(), !self.isBuilding else { return }
                self.scan = YapSpaceScan(planes: Array(walls.prefix(step)), objects: Array(things.prefix(max(0, step - walls.count))))
            }
        }
    }
    #endif
}

/// Hears RoomPlan, which speaks on threads of its own, and says it again on the main one.
@objc(YapSpaceRoomListener)
private final class YapSpaceRoomListener: NSObject, NSCoding, RoomCaptureSessionDelegate, RoomCaptureViewDelegate, @unchecked Sendable {
    private weak var scanner: YapSpaceRoomScanner?
    private let turn: Int
    // Both on the main thread only.
    var map: Data?
    var isOver = false

    init(_ scanner: YapSpaceRoomScanner, turn: Int) {
        self.scanner = scanner
        self.turn = turn
    }

    // RoomPlan wants it of a delegate. Nobody ever writes one down.
    init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {}

    private func tell(_ body: @escaping @MainActor (YapSpaceRoomScanner, Int) -> Void) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { if !isOver, let scanner { body(scanner, turn) } }
        }
    }

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) { tell { $0.saw(room, $1) } }
    func captureSession(_ session: RoomCaptureSession, didProvide instruction: RoomCaptureSession.Instruction) { tell { $0.heard(instruction, $1) } }
    func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: (any Error)?) {
        tell { [self] in $0.ended(data, error, map: map, $1) }
    }

    /// The room is put together by the scanner, and shown on a page of Yap's own.
    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: (any Error)?) -> Bool { false }
}

/// Scan, look at it, and give it a name. No Space is made without the first of these.
struct YapSpaceRoomScannerView: View {
    @ObservedObject var spaces: YapSpacesModel
    /// The Space that is scanned once more, or nil for a new one.
    var room: YapSpaceRoom?
    var onMade: (String) -> Void = { _ in }
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var scanner = YapSpaceRoomScanner()

    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !isLocked {
                if let found = scanner.found {
                    YapSpaceFoundView(spaces: spaces, found: found, room: room, again: again, cancel: close, keep: { keep(found, $0, leave: $1) })
                } else { scanning }
            }
        }
        .statusBarHidden(scanner.found == nil)
        .task { start() }
        // A room that was found stays, and needs no camera.
        .onChange(of: scenePhase) { _, phase in scanner.follow(phase) { if scanner.found == nil { start() } } }
        // Also when it was on before this page came up.
        .onChange(of: isLocked, initial: true) { _, isLocked in
            guard isLocked else { return }
            close()
            scanner.forget()
            YapSpaceFurniture.forget()
        }
        .onDisappear { scanner.close() }
        // Nobody touches the screen while walking around.
        .yapScreenAwake(.init(isRecording: scanner.phase == .live, isCamera: true, isFilming: true))
        .interactiveDismissDisabled()
    }

    private var isSaved: () -> Bool { { [lock = model.yapperLock] in lock.isLocked } }

    private func start() {
        guard !isLocked else { return }
        Task { await scanner.open(isLocked: isSaved) }
    }

    /// The camera is off before the room behind it comes into sight.
    private func close() {
        scanner.close()
        dismiss()
    }

    private func again() {
        scanner.forget()
        #if DEBUG && targetEnvironment(simulator)
        return scanner.rehearse(YapSpaceSamples.livingRoom(), isLocked: isSaved)
        #else
        start()
        #endif
    }

    /// When it could not be written down the page says why, and stays with the room on it.
    ///
    /// - Parameter leave: gives the 3D view back. Before the page of the Space is there, which has one of its own.
    private func keep(_ found: YapSpaceFound, _ name: String, leave: () -> Void) {
        guard !isSaved() else { return spaces.setLocked(true) }
        let id: String
        if let room {
            guard spaces.replace(room.id, with: found.scan, map: found.map) else { return }
            id = room.id
        } else {
            guard let made = spaces.add(found.scan, name: name, map: found.map) else { return }
            id = made.id
        }
        leave()
        onMade(id)
        YapHaptics.success()
        dismiss()
    }

    // MARK: Walking around

    private var isSample: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return scanner.sample != nil
        #else
        return false
        #endif
    }

    private var scanning: some View {
        ZStack {
            if !isSample, scanner.phase == .starting || scanner.phase == .live {
                YapSpaceEyeSurface(eye: scanner).id(scanner.turn).ignoresSafeArea()
            }
            #if DEBUG && targetEnvironment(simulator)
            if isSample { YapSpaceScanSample(scan: scanner.scan).ignoresSafeArea() }
            #endif
            YapSpaceEyeCover(
                phase: scanner.phase, title: scanner.phase == .trouble(.unsupported) ? "Room Scanning Needs an iPhone Camera" : nil,
                text: scanner.phase == .trouble(.unsupported) ? "A Space is made from a room you walk through with an iPhone." : nil,
                retry: start)
            #if DEBUG && targetEnvironment(simulator)
            if scanner.phase == .trouble(.unsupported) {
                VStack {
                    Spacer()
                    Button("Use a Sample Room") { scanner.rehearse(YapSpaceSamples.livingRoom(), isLocked: isSaved) }
                        .buttonStyle(YapSpaceCapsuleStyle(isMain: true)).accessibilityIdentifier("space_scan_sample")
                }
                .padding(.bottom, 40)
            }
            #endif
            if scanner.isBuilding {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Putting the Room Together…").font(.yap(15, .medium, relativeTo: .subheadline, limit: 2)).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.6))
                .ignoresSafeArea()
                .accessibilityIdentifier("space_scan_building")
            }
            VStack(spacing: 10) {
                HStack {
                    Button("Cancel", action: close).buttonStyle(YapSpaceCapsuleStyle()).accessibilityIdentifier("space_scan_cancel")
                    Spacer()
                    if scanner.phase == .live, !scanner.isBuilding {
                        Button("Done") { scanner.finish() }.buttonStyle(YapSpaceCapsuleStyle(isMain: true)).disabled(!scanner.canFinish)
                            .accessibilityHint(scanner.canFinish ? "" : "Once there is a wall or a piece of furniture")
                            .accessibilityIdentifier("space_scan_done")
                    }
                }
                if scanner.phase == .live, !scanner.isBuilding { progress }
                Spacer()
            }
            .padding(16)
        }
    }

    private var progress: some View {
        VStack(spacing: 3) {
            Text(scanner.scan.isEmpty ? "Looking for walls…" : scanner.scan.summary)
                .font(.yap(19, .semibold, relativeTo: .title3, limit: 1.7)).monospacedDigit().contentTransition(.numericText())
                .accessibilityIdentifier("space_scan_counts")
            Text(scanner.hint).font(.yap(14, relativeTo: .subheadline, limit: 1.8)).foregroundStyle(.white.opacity(0.8))
                .accessibilityIdentifier("space_scan_hint")
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(.snappy, value: scanner.scan.summary)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// The room that was just scanned, and its name.
struct YapSpaceFoundView: View {
    @ObservedObject var spaces: YapSpacesModel
    let found: YapSpaceFound
    let room: YapSpaceRoom?
    let again: () -> Void
    let cancel: () -> Void
    /// With what to call once it is kept, before anything else is shown.
    let keep: (String, _ leave: () -> Void) -> Void
    @Environment(\.colorScheme) private var scheme
    @StateObject private var stage = YapSpaceStage()
    @State private var name = ""
    @FocusState private var isNaming: Bool

    private var isNamed: Bool { room != nil || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        ZStack {
            YapEditorialPalette.canvas.ignoresSafeArea()
            YapSpaceStageView(stage: stage).ignoresSafeArea().ignoresSafeArea(.keyboard)
                .accessibilityElement().accessibilityLabel("The scanned room in 3D: \(found.scan.summary)")
        }
        .safeAreaInset(edge: .top) {
            HStack {
                Button("Cancel") { leave(cancel) }.accessibilityIdentifier("space_name_cancel")
                Spacer()
                Button("Scan Again") { leave(again) }.accessibilityIdentifier("space_scan_again")
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .padding(.horizontal, YapEditorialPalette.margin).padding(.top, 8)
        }
        .safeAreaInset(edge: .bottom) { card.padding(.horizontal, 12).padding(.bottom, 8) }
        .onAppear(perform: draw)
        .onChange(of: scheme) { _, _ in draw() }
        .onDisappear { stage.leave() }
    }

    /// A camera or the page of the Space comes next, and either needs what Metal holds for this one.
    private func leave(_ next: () -> Void) {
        stage.leave()
        next()
    }

    private func make() {
        guard isNamed else { return }
        keep(name) { stage.leave() }
    }

    private func draw() {
        stage.covered = (110, 270)
        stage.show(planes: found.scan.planes, objects: found.scan.objects, isDark: scheme == .dark)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(room.map { "Use This Scan for “\($0.space.name)”?" } ?? "Name This Space").font(.yap(20, .bold, relativeTo: .title3, limit: 2))
                Text(found.scan.summary).font(.yap(14, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                    .accessibilityIdentifier("space_name_summary")
            }
            if let problem = spaces.problem { YapPeopleProblem(text: problem) }
            if room == nil {
                TextField("Living Room", text: $name).font(.yap(17, .medium, relativeTo: .body, limit: 2)).focused($isNaming)
                    .textInputAutocapitalization(.words).submitLabel(.done).onSubmit(make)
                    .padding(.horizontal, 14).frame(minHeight: 50)
                    .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("Name").accessibilityIdentifier("space_name")
            }
            Button(action: make) { Text(room == nil ? "Make Space" : "Use This Scan").frame(maxWidth: .infinity) }
                .buttonStyle(YapSpaceMainStyle()).disabled(!isNamed).accessibilityIdentifier("space_make")
            Text(room == nil
                ? "People nearby see the name and the shape of the room only while you share your Spaces."
                : "The walls and furniture are replaced. Your pins are put up again on the new ones.")
                .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: 520)
        .yapChatGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

/// The one thing to do next: ink on paper, and paper on charcoal.
struct YapSpaceMainStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.labelStyle(YapSpaceTightLabel())
            .font(.yap(16, .semibold, relativeTo: .body, limit: 1.5)).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(YapEditorialPalette.canvas)
            .padding(.horizontal, 16).frame(minHeight: 50)
            .background(YapEditorialPalette.ink, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.35)
            .contentShape(Rectangle())
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Where the picture of the camera would be. Said to be a sample, so that nobody takes it for one.
private struct YapSpaceScanSample: View {
    let scan: YapSpaceScan
    @StateObject private var stage = YapSpaceStage()

    var body: some View {
        YapSpaceStageView(stage: stage)
            .overlay(alignment: .bottom) {
                Text("Sample room, no camera").font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.white.opacity(0.6)).padding(.bottom, 44)
            }
            .onAppear(perform: draw)
            .onChange(of: scan) { _, _ in draw() }
            .onDisappear { stage.leave() }
    }

    private func draw() {
        stage.covered = (180, 60)
        stage.show(planes: scan.planes, objects: scan.objects, isDark: true)
    }
}
#endif
