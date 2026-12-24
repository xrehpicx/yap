import ARKit
import AVFoundation
import RealityKit
import SwiftUI
import YapCore
import YapSpaces

/// A Dimension where it really is: over the picture of the camera. Nothing of that picture is kept, unless somebody
/// takes a snapshot.
struct YapSpaceCameraView: View {
    @ObservedObject var spaces: YapSpacesModel
    let room: YapSpaceRoom
    let dimension: UUID
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = YapSpaceCamera()

    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !isLocked {
                switch camera.state {
                case .unsupported: message("This Device Has No AR Camera", "Look around the room in 3D instead.", "arkit")
                case .denied: message("Yap Can’t Use the Camera", "Allow it in Settings to see pins in the room.", "camera")
                case .idle, .looking, .found: YapSpaceCameraContainer(camera: camera).ignoresSafeArea()
                }
            }
            VStack {
                HStack {
                    if let hint = camera.hint { capsule(Text(hint)).accessibilityIdentifier("space_camera_hint") }
                    Spacer()
                    Button { dismiss() } label: { capsule(Image(systemName: "xmark")) }.accessibilityLabel("Close").accessibilityIdentifier("space_camera_close")
                }
                Spacer()
                if camera.state == .looking || camera.state == .found {
                    HStack(spacing: 12) {
                        if room.isMine {
                            Button { camera.save(room.space, spaces) } label: { capsule(Label("Save Room", systemImage: "cube.transparent")) }
                                .disabled(!camera.canSave).opacity(camera.canSave ? 1 : 0.5)
                        }
                        Button { camera.snapshot { spaces.keepSnapshot($0) } } label: { capsule(Label("Snapshot", systemImage: "camera.viewfinder")) }
                    }
                }
            }
            .padding(16)
        }
        .statusBarHidden()
        .task { await camera.start(room.space, dimension, spaces, isLocked: { [lock = model.yapperLock] in lock.isLocked }) }
        .onChange(of: spaces.pins) { _, pins in camera.show(pins) }
        .onChange(of: isLocked) { _, isLocked in
            guard isLocked else { return }
            camera.stop()
            dismiss()
        }
        .onDisappear { camera.stop() }
    }

    private func capsule(_ content: some View) -> some View {
        content.font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.white)
            .padding(.horizontal, 16).frame(minWidth: 44, minHeight: 44).background(.black.opacity(0.55), in: Capsule())
    }

    private func message(_ title: String, _ text: String, _ symbol: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text)).environment(\.colorScheme, .dark)
    }
}

struct YapSpaceCameraContainer: UIViewRepresentable {
    let camera: YapSpaceCamera
    func makeUIView(context: Context) -> ARView { camera.view }
    func updateUIView(_ view: ARView, context: Context) {}
}

/// The camera, and where in the room it is. It runs only while this is on the screen and Privacy Lock is off, which
/// is asked before it starts and for as long as it runs.
@MainActor
final class YapSpaceCamera: NSObject, ObservableObject, @preconcurrency ARSessionDelegate {
    enum State { case idle, looking, found, denied, unsupported }

    @Published private(set) var state = State.idle
    @Published private(set) var hint: String?
    @Published private(set) var canSave = false

    private(set) lazy var view: ARView = {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.scene.addAnchor(anchor)
        return view
    }()
    private let anchor = AnchorEntity(world: .zero)
    private let scene = YapSpaceScene()
    private var isLocked: () -> Bool = { true }
    private var isRunning = false
    private weak var spaces: YapSpacesModel?
    private var dimension: UUID?
    private var grips: [UUID: EntityGestureRecognizer] = [:]
    private var hasMap = false
    private var turn = 0

    func start(_ space: YapSpace, _ dimension: UUID, _ spaces: YapSpacesModel, isLocked: @escaping () -> Bool) async {
        self.isLocked = isLocked
        self.spaces = spaces
        self.dimension = dimension
        turn += 1
        let turn = turn
        guard !isLocked() else { return }
        guard ARWorldTrackingConfiguration.isSupported else { return state = .unsupported }
        guard await AVCaptureDevice.requestAccess(for: .video) else { return state = .denied }
        // The lock may have come on, or the page may be gone, while the question was up.
        guard !isLocked(), self.turn == turn else { return }
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.environmentTexturing = .automatic
        if let map = space.map.flatMap({ spaces.data(of: $0) }).flatMap({ try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: $0) }) {
            configuration.initialWorldMap = map
            hasMap = true
        }
        anchor.addChild(scene.root)
        scene.data = { [weak spaces] in spaces?.data(of: $0) }
        scene.makePlayer = { [weak spaces] in spaces?.players.make($0, loops: $1) }
        scene.willPlay = { [weak spaces] in spaces?.players.willPlay($0) == true }
        view.session.delegate = self
        view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        isRunning = true
        state = .looking
        hint = hasMap ? "Look around the room" : "Move slowly, then save the room"
        // Of a room that is known the pins wait until it was found, or they would hang anywhere.
        if !hasMap { show(spaces.pins) }
    }

    func stop() {
        turn += 1
        guard isRunning else { return }
        isRunning = false
        view.session.pause()
        view.session.delegate = nil
        scene.stop()
        grips = [:]
        state = .idle
        (hint, canSave, hasMap) = (nil, false, false)
    }

    func show(_ pins: [YapSpacePin]) {
        guard isRunning, !hasMap || state == .found else { return }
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
        guard gesture.state == .ended, !isLocked(), let grip = gesture as? EntityGestureRecognizer, let entity = grip.entity,
              let id = scene.pin(of: entity), let dimension else { return }
        let place = YapSpaceTransform(position: entity.position, rotation: entity.orientation, scale: entity.scale.x)
        spaces?.attempt { try $0.changePin(id, in: dimension) { $0.place = place } }
    }

    func snapshot(_ done: @escaping (UIImage) -> Void) {
        guard isRunning, !isLocked() else { return }
        view.yapSnapshot(of: scene) { [weak self] image in if let image, self?.isLocked() == false { done(image) } }
    }

    /// What the room is found by again, and where its walls and tables are.
    func save(_ space: YapSpace, _ spaces: YapSpacesModel) {
        guard isRunning, canSave, !isLocked() else { return }
        view.session.getCurrentWorldMap { [weak self, weak spaces] map, _ in
            DispatchQueue.main.async {
                guard let self, let spaces, let map, !self.isLocked() else { return }
                let planes = map.anchors.compactMap { $0 as? ARPlaneAnchor }.compactMap(Self.plane).sorted { $0.width * $0.height > $1.width * $1.height }
                guard let data = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true) else { return }
                spaces.attempt { engine in
                    let asset = try engine.keep(data, .map)
                    try engine.changeSpace(space.id, planes: planes.isEmpty ? nil : Array(planes.prefix(40)), map: asset)
                }
                self.hint = "Saved"
            }
        }
    }

    private static func plane(_ anchor: ARPlaneAnchor) -> YapSpacePlane? {
        let kind: YapSpacePlane.Kind
        switch anchor.classification {
        case .floor: kind = .floor
        case .wall, .door, .window: kind = .wall
        case .table, .seat: kind = .table
        default: kind = anchor.alignment == .vertical ? .wall : .table
        }
        // ARKit has y sticking out of a plane, and Yap has z.
        let turn = simd_quatf(anchor.transform) * simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
        let middle = anchor.transform * SIMD4(anchor.center, 1)
        return YapSpacePlane(
            kind, .init(position: [middle.x, middle.y, middle.z], rotation: turn), width: anchor.planeExtent.width, height: anchor.planeExtent.height)
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        guard isRunning else { return }
        guard !isLocked() else { return stop() }
        switch camera.trackingState {
        case .normal:
            if state != .found {
                state = .found
                show(spaces?.pins ?? [])
            }
            hint = nil
        case .limited(.relocalizing): hint = "Look where the room was scanned"
        case .limited(.excessiveMotion): hint = "Slower"
        case .limited(.insufficientFeatures): hint = "More light, or something with a pattern"
        case .limited, .notAvailable: break
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard isRunning else { return }
        // Saved by somebody who has not told this page.
        guard !isLocked() else { return stop() }
        let isMapped = frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending
        if canSave != isMapped { canSave = isMapped }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard isRunning else { return }
        stop()
        state = (error as? ARError)?.code == .cameraUnauthorized ? .denied : .unsupported
    }
}
