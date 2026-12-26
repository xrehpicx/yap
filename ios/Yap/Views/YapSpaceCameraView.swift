import ARKit
import AVFoundation
import CoreImage
import ImageIO
import RealityKit
import RoomPlan
import SwiftUI
import Vision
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
    /// As far as it may be zoomed in, as the user counts it.
    fileprivate var zoomLimit: Double { 5 }

    /// How far it zooms, and where it is. `.none` until there is a picture.
    @Published private(set) var zoomRange = YapSpaceZoomRange.none
    @Published private(set) var zoom = 1.0
    private var zoomDevice: AVCaptureDevice?
    /// Where ARKit had it before anybody zoomed.
    private var restingZoom: Double?
    fileprivate var isZoomed: Bool { abs(zoom - (restingZoom ?? zoom)) > 0.01 }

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

    fileprivate func goLive() {
        guard isRunning, phase == .starting else { return }
        phase = .live
        findZoom()
    }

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
        #if DEBUG && targetEnvironment(simulator)
        // The page goes on with a drawn room there.
        if trouble == .unsupported { findZoom() }
        #endif
    }

    /// The camera is off when this returns, and what it drew into is let go of.
    func close() {
        turn += 1
        pulse?.invalidate()
        pulse = nil
        (isRunning, isAllowed, hasSurface) = (false, false, false)
        leaveZoom()
        end()
        phase = .idle
    }

    // MARK: Zoom

    /// What the camera that ARKit looks through can do. It is there once the session runs.
    private func findZoom() {
        guard !isLocked() else { return }
        #if DEBUG && targetEnvironment(simulator)
        // There is no camera to ask. The stops are there to be looked at.
        (zoomRange, zoom) = (YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 16, limit: zoomLimit), 1)
        #else
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else { return }
        let hasUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let range = YapSpaceZoomRange(
            hasUltraWide: hasUltraWide,
            switchOverZoomFactors: device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
            minZoom: Double(device.minAvailableVideoZoomFactor), maxZoom: Double(device.maxAvailableVideoZoomFactor), limit: zoomLimit)
        zoomDevice = device
        zoomRange = range
        zoom = range.clamped(Double(device.videoZoomFactor) / range.unitFactor)
        #endif
        // Not again after a call: it can still be zoomed from before.
        if restingZoom == nil { restingZoom = zoom }
    }

    /// A stop is gone to smoothly, and a pinch is followed at once.
    func setZoom(_ wanted: Double, smoothly: Bool) {
        guard !isLocked() else {
            if isRunning { fail(.locked) }
            return
        }
        guard zoomRange.canZoom else { return }
        let next = zoomRange.clamped(wanted)
        if let zoomDevice, !Self.set(zoomDevice, to: zoomRange.factor(for: next), smoothly: smoothly) { return }
        if next != zoom { zoom = next }
    }

    fileprivate func pinchZoom(by scale: Double) {
        guard scale.isFinite, scale > 0 else { return }
        setZoom(zoom * scale, smoothly: false)
    }

    /// Part of putting the camera away, so the lock is not asked: whoever looks through it next finds it at 1×.
    private func leaveZoom() {
        if let zoomDevice { _ = Self.set(zoomDevice, to: zoomRange.unitFactor, smoothly: false) }
        (zoomDevice, restingZoom) = (nil, nil)
        if zoomRange != .none { zoomRange = .none }
        if zoom != 1 { zoom = 1 }
    }

    private static func set(_ device: AVCaptureDevice, to factor: Double, smoothly: Bool) -> Bool {
        // Asked again each time: past what the format allows, setting it throws an exception that ends Yap.
        let low = device.minAvailableVideoZoomFactor
        let high = max(low, device.maxAvailableVideoZoomFactor)
        let safe = min(max(CGFloat(factor), low), high)
        do { try device.lockForConfiguration() } catch { return false }
        defer { device.unlockForConfiguration() }
        if smoothly {
            device.ramp(toVideoZoomFactor: safe, withRate: 8)
        } else {
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            device.videoZoomFactor = safe
        }
        return true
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
        findZoom()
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
            .yapSpaceGlass(in: Capsule(), isMain: isMain)
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .contentShape(Capsule())
    }
}

/// The same glass round one symbol: nothing on it that a narrow screen could cut off.
struct YapSpaceRoundStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .yapSpaceGlass(in: Circle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .contentShape(Circle())
    }
}

private extension View {
    /// Dark enough for white on any picture. The main one is white.
    func yapSpaceGlass<S: InsettableShape>(in shape: S, isMain: Bool = false) -> some View {
        background {
            if isMain {
                shape.fill(.white)
            } else {
                shape.fill(.black.opacity(0.38))
                    .background(.ultraThinMaterial, in: shape)
                    .overlay { shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.75) }
                    .environment(\.colorScheme, .dark)
            }
        }
    }
}

/// The stops of the zoom, as in Camera. The one it is on says where the zoom is right now.
struct YapSpaceZoomBar: View {
    @ObservedObject var eye: YapSpaceEye

    var body: some View {
        let range = eye.zoomRange
        if range.canZoom {
            let active = range.activeStop(at: eye.zoom)
            HStack(spacing: 2) {
                ForEach(range.stops, id: \.self) { stop in
                    key(stop, title: range.title(for: stop, at: eye.zoom), isActive: stop == active)
                }
            }
            .padding(.horizontal, 4)
            .yapSpaceGlass(in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Zoom")
            .accessibilityIdentifier("space_zoom")
        }
    }

    private func key(_ stop: Double, title: String, isActive: Bool) -> some View {
        Button {
            YapHaptics.selection()
            eye.setZoom(stop, smoothly: true)
        } label: {
            Text(title)
                .font(.system(size: isActive ? 13 : 12, weight: isActive ? .bold : .semibold)).monospacedDigit()
                .foregroundStyle(isActive ? Color.black : Color.white)
                .lineLimit(1).fixedSize()
                .frame(width: 36, height: 36)
                .background { if isActive { Circle().fill(.white) } }
                .frame(width: 42, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.16), value: isActive)
        .accessibilityLabel("Zoom \(title)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("space_zoom_\(stop)")
    }
}

// MARK: - A Dimension in the room

/// A Dimension where it really is: over the picture of the camera, with direct visual pin placement,
/// live Dimension switching, and a quick Space switcher.
struct YapSpaceCameraView: View {
    @ObservedObject var spaces: YapSpacesModel
    let room: YapSpaceRoom
    let dimension: UUID
    var onSwitchSpace: ((String) -> Void)? = nil
    var onShowAllSpaces: (() -> Void)? = nil
    var onRescan: (() -> Void)? = nil
    var onNewSpace: (() -> Void)? = nil
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = YapSpaceCamera()
    @State private var activeDimensionID: UUID
    @State private var isAddingPin = false
    @State private var isCreatingDimension = false
    @State private var editingPinID: UUID?

    init(
        spaces: YapSpacesModel,
        room: YapSpaceRoom,
        dimension: UUID,
        onSwitchSpace: ((String) -> Void)? = nil,
        onShowAllSpaces: (() -> Void)? = nil,
        onRescan: (() -> Void)? = nil,
        onNewSpace: (() -> Void)? = nil
    ) {
        self.spaces = spaces
        self.room = room
        self.dimension = dimension
        self.onSwitchSpace = onSwitchSpace
        self.onShowAllSpaces = onShowAllSpaces
        self.onRescan = onRescan
        self.onNewSpace = onNewSpace
        _activeDimensionID = State(initialValue: dimension)
    }

    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }
    private var liveRoom: YapSpaceRoom { spaces.room(room.id) ?? room }
    private var activeDimension: YapDimension? {
        liveRoom.dimensions.first { $0.id == activeDimensionID }
            ?? liveRoom.dimensions.first { $0.id == spaces.opened }
            ?? liveRoom.dimensions.first
    }
    private var mayAdd: Bool { activeDimension.map { $0.access != .public || $0.owner == spaces.engine.me } ?? false }
    private var selectedPin: YapSpacePin? { camera.selectedPinID.flatMap { id in spaces.pins.first { $0.id == id } } }
    /// One that was scanned has its walls and its map from there.
    private var canBeSaved: Bool { liveRoom.isMine && liveRoom.space.map == nil && liveRoom.space.objects.isEmpty }
    private var isInteractiveLive: Bool {
        if camera.phase == .live { return !camera.isCompactFinder }
        #if DEBUG && targetEnvironment(simulator)
        return camera.phase == .trouble(.unsupported)
        #else
        return false
        #endif
    }
    /// The pins are where somebody stood, and not yet where the room is.
    private var canUpdateAnchor: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if camera.phase == .trouble(.unsupported) { return liveRoom.isMine }
        #endif
        return liveRoom.isMine && camera.phase == .live && camera.relocalizationState == .anchoredHere
    }

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.075, blue: 0.09).ignoresSafeArea()
            if !isLocked {
                #if DEBUG && targetEnvironment(simulator)
                if camera.phase == .trouble(.unsupported) {
                    viewfinder(YapSpaceCameraSimulatorBackdrop(
                        room: liveRoom,
                        pins: spaces.pins,
                        selectedPinID: camera.selectedPinID,
                        placing: camera.placingDraft,
                        movingPinID: camera.movingPinID,
                        onTapPin: { camera.select($0) },
                        onTapSpot: { spot in
                            if let draft = camera.placingDraft {
                                camera.placeAtSpot(spot, draft: draft)
                            } else if let movingID = camera.movingPinID {
                                camera.movePin(movingID, toSpot: spot)
                            }
                        }
                    ))
                } else {
                    cameraSurfaceLayer
                    YapSpaceEyeCover(phase: camera.phase, retry: start)
                }
                #else
                cameraSurfaceLayer
                YapSpaceEyeCover(phase: camera.phase, retry: start)
                #endif
            }
            // Center reticle while aiming a new or moving pin in live AR.
            if camera.phase == .live, !camera.isCompactFinder, camera.placingDraft != nil || camera.movingPinID != nil {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.35), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 10) {
                topBar
                if camera.phase == .live, !camera.isCompactFinder, camera.justMatched {
                    Label("Room Matched", systemImage: "checkmark.circle.fill")
                        .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.5))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color(red: 0.16, green: 0.56, blue: 0.32).opacity(0.92), in: Capsule())
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                        .accessibilityIdentifier("space_camera_matched")
                } else if camera.phase == .live, !camera.isCompactFinder, camera.relocalizationState == .searching, camera.visualMatch == .inSpace {
                    HStack(spacing: 8) {
                        Label("In \(liveRoom.space.name) · Aligning pins", systemImage: "checkmark.circle.fill")
                            .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.5))
                            .foregroundStyle(.white)
                        if camera.relocalizeElapsed >= 3 {
                            Button("Anchor Here") {
                                YapHaptics.light()
                                camera.useLocalAnchorHere()
                            }
                            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.4))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.white, in: Capsule())
                            .accessibilityIdentifier("space_camera_quick_anchor")
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.62), in: Capsule())
                    .transition(.opacity)
                    .accessibilityIdentifier("space_camera_visual_match")
                } else if isInteractiveLive, let hint = camera.hint, camera.placingDraft == nil, camera.movingPinID == nil {
                    Text(hint).font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.55), in: Capsule())
                        .transition(.opacity)
                        .accessibilityIdentifier("space_camera_hint")
                }
                Spacer()
                if camera.isCompactFinder {
                    compactFinderControls
                } else if isInteractiveLive {
                    VStack(spacing: 14) {
                        YapSpaceZoomBar(eye: camera)
                        bottomBar
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
        }
        .animation(.spring(response: 0.44, dampingFraction: 0.86), value: camera.isCompactFinder)
        .animation(.easeInOut(duration: 0.25), value: camera.justMatched)
        .animation(.easeInOut(duration: 0.2), value: camera.hint)
        .statusBarHidden()
        .task { start() }
        .onChange(of: scenePhase) { _, phase in camera.follow(phase, start: start) }
        .onChange(of: spaces.pins) { _, pins in camera.show(pins) }
        .onChange(of: spaces.opened) { _, opened in
            guard let opened, liveRoom.dimensions.contains(where: { $0.id == opened }) else { return }
            if activeDimensionID != opened {
                activeDimensionID = opened
                camera.switchDimension(opened, pins: spaces.pins)
            }
        }
        // Also when it was on before this page came up.
        .onChange(of: isLocked, initial: true) { _, isLocked in
            if isLocked {
                (isAddingPin, isCreatingDimension, editingPinID) = (false, false, nil)
                close()
            }
        }
        .onDisappear { camera.close() }
        .sheet(isPresented: $isAddingPin) {
            YapSpaceAddPinSheet(
                spaces: spaces,
                planes: liveRoom.space.surfaces,
                objects: liveRoom.space.objects,
                onPickDraft: { draft in
                    camera.beginPlacing(draft)
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isCreatingDimension) {
            YapDimensionSheet(spaces: spaces, space: liveRoom.id, book: model.yapper.snapshot.book)
        }
        .sheet(item: Binding(
            get: { editingPinID.map { PinEditID(id: $0) } },
            set: { editingPinID = $0?.id }
        )) { item in
            YapSpacePinSheet(spaces: spaces, pin: item.id) { camera.toggleVideo(item.id) }
        }
    }

    /// Single persistent AR surface that stays compact inside a sleek rounded card while relocalizing,
    /// then smoothly morphs to full screen once the room is matched — never restarting ARKit.
    @ViewBuilder
    private var cameraSurfaceLayer: some View {
        if camera.phase == .starting || camera.phase == .live {
            viewfinder(YapSpaceEyeSurface(eye: camera).id(camera.turn).ignoresSafeArea())
        }
    }

    /// The card, or the whole screen from edge to edge. What is in it is the same view in both. The safe area is left
    /// out here, round the frame: inside it, the frame ends where the safe area does and cuts the picture off there.
    private func viewfinder<Picture: View>(_ picture: Picture) -> some View {
        let compact = camera.isCompactFinder
        return ZStack {
            if compact {
                RadialGradient(
                    colors: [Color(red: 0.14, green: 0.15, blue: 0.19), Color(red: 0.06, green: 0.065, blue: 0.08)],
                    center: .center, startRadius: 40, endRadius: 440
                )
            }
            picture
                .frame(
                    width: compact ? 272 : nil,
                    height: compact ? 204 : nil
                )
                .frame(
                    maxWidth: compact ? 272 : .infinity,
                    maxHeight: compact ? 204 : .infinity
                )
                .clipShape(RoundedRectangle(cornerRadius: compact ? 26 : 0, style: .continuous))
                .overlay {
                    if compact {
                        YapSpaceFinderReticle()
                            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                            .allowsHitTesting(false)
                    }
                }
                .shadow(color: compact ? .black.opacity(0.55) : .clear, radius: 24, y: 12)
                .offset(y: compact ? -50 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private var compactFinderControls: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                switch camera.visualMatch {
                case .inOtherSpace(_, let otherName):
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(YapEditorialPalette.accent)
                        Text("Looks like “\(otherName)”")
                            .font(.yap(17, .semibold, relativeTo: .headline, limit: 1.5))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Text("You opened \(liveRoom.space.name), but the camera sees \(otherName).")
                        .font(.yap(14, .regular, relativeTo: .subheadline, limit: 2.2))
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("space_camera_hint")
                case .notInSpace:
                    HStack(spacing: 8) {
                        Image(systemName: "location.slash")
                            .foregroundStyle(.white.opacity(0.8))
                        Text("Doesn’t look like “\(liveRoom.space.name)”")
                            .font(.yap(17, .semibold, relativeTo: .headline, limit: 1.5))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Text("Open 3D Plan to browse or pin from anywhere, or tap Use Here if the room changed.")
                        .font(.yap(14, .regular, relativeTo: .subheadline, limit: 2.2))
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("space_camera_hint")
                case .checking, .inSpace:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("Finding “\(liveRoom.space.name)”")
                            .font(.yap(17, .semibold, relativeTo: .headline, limit: 1.5))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Text(camera.relocalizeGuidance)
                        .font(.yap(14, .regular, relativeTo: .subheadline, limit: 2.2))
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("space_camera_hint")
                }
            }
            .padding(.horizontal, 12)

            HStack(spacing: 10) {
                if case .inOtherSpace(let otherID, let otherName) = camera.visualMatch, let onSwitchSpace {
                    Button {
                        YapHaptics.light()
                        camera.close()
                        onSwitchSpace(otherID)
                    } label: {
                        Label("Switch to \(otherName)", systemImage: "arrow.triangle.swap")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(YapSpaceCapsuleStyle(isMain: true))
                    .accessibilityIdentifier("space_finder_switch_detected")

                    Button(action: close) {
                        Label("3D Plan", systemImage: "cube")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(YapSpaceCapsuleStyle())
                    .accessibilityIdentifier("space_finder_plan")
                } else {
                    Button(action: close) {
                        Label("Open 3D Plan", systemImage: "cube")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(YapSpaceCapsuleStyle(isMain: true))
                    .accessibilityIdentifier("space_finder_plan")

                    Button {
                        YapHaptics.light()
                        camera.useLocalAnchorHere()
                    } label: {
                        Label("Use Here", systemImage: "scope")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(YapSpaceCapsuleStyle())
                    .accessibilityIdentifier("space_finder_use_here")
                }
            }

            if camera.visualMatch == .checking, camera.relocalizeElapsed >= 6 {
                Text("Not in this room? Open 3D Plan to browse or pin without the camera. If lighting changed, tap Use Here.")
                    .font(.yap(12, .regular, relativeTo: .caption1, limit: 2.2))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }
        }
        .padding(18)
        .frame(maxWidth: 380)
        .background(.ultraThinMaterial.opacity(0.85), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 0.75)
        }
        .padding(.bottom, 8)
    }

    private struct PinEditID: Identifiable { let id: UUID }

    /// One row: where this is, the way to the plan, and the way out.
    private var topBar: some View {
        HStack(spacing: 8) {
            // Yap's own switch is set for the pages of Spaces. In a menu it leaves every row grey and dead.
            Menu { places.toggleStyle(.automatic).tint(.white) } label: { placeLabel }
                .menuOrder(.fixed)
                .buttonStyle(YapSpaceCapsuleStyle())
                .accessibilityLabel("Space and Dimension")
                .accessibilityValue([liveRoom.space.name, activeDimension?.name].compactMap { $0 }.joined(separator: ", "))
                .accessibilityIdentifier("space_camera_switcher")

            Spacer(minLength: 0)

            Button(action: close) {
                Label("Plan", systemImage: "cube").labelStyle(YapSpaceTightLabel())
            }
            .buttonStyle(YapSpaceCapsuleStyle())
            .fixedSize()
            .accessibilityLabel("3D Plan")
            .accessibilityIdentifier("space_camera_plan")

            Button(action: close) { Image(systemName: "xmark") }.buttonStyle(YapSpaceRoundStyle())
                .accessibilityLabel("Close").accessibilityIdentifier("space_camera_close")
        }
        // The menu too: it opens over the camera.
        .environment(\.colorScheme, .dark)
    }

    /// Under each other, both names have room beside the plan.
    private var placeLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "cube.transparent")
            VStack(alignment: .leading, spacing: 0) {
                Text(liveRoom.space.name).font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.2))
                if let name = activeDimension?.name {
                    Text(name).font(.yap(12, .medium, relativeTo: .caption1, limit: 1.2)).foregroundStyle(.white.opacity(0.72))
                }
            }
            .lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).opacity(0.75)
        }
    }

    @ViewBuilder
    private var places: some View {
        Section("Dimensions") {
            ForEach(liveRoom.dimensions) { one in
                Toggle(isOn: Binding(get: { one.id == activeDimension?.id }, set: { _ in go(to: one.id) })) {
                    Label(one.name, systemImage: one.access.symbol)
                }
                .accessibilityIdentifier("space_camera_dimension_\(one.name)")
            }
            Button("New Dimension…", systemImage: "plus") { isCreatingDimension = true }
                .accessibilityIdentifier("space_camera_dimension_new")
        }
        Section("Spaces") {
            if spaces.contents.rooms.count > 1 {
                ForEach(spaces.contents.rooms) { candidate in
                    Toggle(candidate.space.name, isOn: Binding(get: { candidate.id == liveRoom.id }, set: { _ in go(toSpace: candidate.id) }))
                }
            }
            if liveRoom.isMine, let onRescan {
                Button("Re-scan Room…", systemImage: "viewfinder") {
                    close()
                    onRescan()
                }
            }
            if let onNewSpace {
                Button("New Space…", systemImage: "square.dashed") {
                    close()
                    onNewSpace()
                }
            }
            if let onShowAllSpaces {
                Button("All Spaces", systemImage: "square.grid.2x2") {
                    close()
                    onShowAllSpaces()
                }
            }
        }
    }

    /// The camera goes on: only the pins are others.
    private func go(to dimension: UUID) {
        guard activeDimensionID != dimension else { return }
        YapHaptics.light()
        activeDimensionID = dimension
        spaces.open(dimension)
        camera.switchDimension(dimension, pins: spaces.pins)
    }

    private func go(toSpace id: String) {
        guard id != liveRoom.id else { return }
        close()
        onSwitchSpace?(id)
    }

    @ViewBuilder
    private var bottomBar: some View {
        if camera.placingDraft != nil {
            VStack(spacing: 10) {
                Label(camera.aimSurface.label, systemImage: camera.aimSurface.symbol)
                    .labelStyle(YapSpaceTightLabel())
                    .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.4))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.black.opacity(0.6), in: Capsule())
                    .accessibilityIdentifier("space_camera_place_surface")
                Text(camera.phase == .live ? "Aim or tap anywhere · Pinch to resize" : "Tap any wall or table to place")
                    .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.4))
                    .foregroundStyle(.white.opacity(0.85))
                HStack(spacing: 12) {
                    Button("Cancel") { camera.cancelPlacing() }.buttonStyle(YapSpaceCapsuleStyle())
                        .accessibilityIdentifier("space_camera_place_cancel")
                    Button {
                        camera.commitPlacement()
                        YapHaptics.success()
                    } label: {
                        Label("Place Here", systemImage: "checkmark")
                    }
                    .buttonStyle(YapSpaceCapsuleStyle(isMain: true))
                    .accessibilityIdentifier("space_camera_place_confirm")
                }
            }
        } else if camera.movingPinID != nil {
            VStack(spacing: 10) {
                Label(camera.aimSurface.label, systemImage: camera.aimSurface.symbol)
                    .labelStyle(YapSpaceTightLabel())
                    .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.4))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.black.opacity(0.6), in: Capsule())
                Text(camera.phase == .live ? "Drag or aim anywhere · Pinch to resize" : "Tap any wall or table to move pin")
                    .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.4))
                    .foregroundStyle(.white.opacity(0.85))
                HStack(spacing: 12) {
                    Button("Cancel") { camera.cancelMoving() }.buttonStyle(YapSpaceCapsuleStyle())
                    Button {
                        camera.commitMoving()
                        YapHaptics.success()
                    } label: {
                        Label("Done", systemImage: "checkmark")
                    }
                    .buttonStyle(YapSpaceCapsuleStyle(isMain: true))
                    .accessibilityIdentifier("space_camera_move_done")
                }
            }
        } else if let pin = selectedPin {
            VStack(spacing: 8) {
                Text(pin.name)
                    .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
                HStack(spacing: 10) {
                    if pin.author == spaces.engine.me {
                        Button { camera.beginMoving(pin.id) } label: { Label("Move", systemImage: "move.3d") }
                            .buttonStyle(YapSpaceCapsuleStyle(isMain: true))
                            .accessibilityIdentifier("space_camera_pin_move")
                    }
                    if case .video(_, let loops) = pin.content, !loops {
                        Button { camera.toggleVideo(pin.id) } label: { Label("Play", systemImage: "play.fill") }
                            .buttonStyle(YapSpaceCapsuleStyle())
                    }
                    Button { editingPinID = pin.id } label: { Label("Edit", systemImage: "slider.horizontal.3") }
                        .buttonStyle(YapSpaceCapsuleStyle())
                        .accessibilityIdentifier("space_camera_pin_edit")
                    Button { camera.select(nil) } label: { Image(systemName: "xmark") }
                        .buttonStyle(YapSpaceRoundStyle())
                        .accessibilityLabel("Deselect")
                }
            }
        } else {
            restingBar
        }
    }

    /// What is done to the room on the left, what is taken from it on the right, and the one thing to do in the middle.
    /// Only that has a name written on it, so that nothing is cut off on a narrow screen.
    private var restingBar: some View {
        HStack(spacing: 12) {
            roomKey.frame(width: 44, height: 44)
            Spacer(minLength: 0)
            if mayAdd {
                Button { isAddingPin = true } label: { Label("Add Pin", systemImage: "plus") }
                    .buttonStyle(YapSpaceCapsuleStyle(isMain: true))
                    .fixedSize()
                    .accessibilityIdentifier("space_camera_add_pin")
            }
            Spacer(minLength: 0)
            Button(action: takeSnapshot) { Image(systemName: "camera.viewfinder") }
                .buttonStyle(YapSpaceRoundStyle())
                .accessibilityLabel("Snapshot")
                .accessibilityHint("Saves a photo of the room with its pins")
                .accessibilityIdentifier("space_camera_snapshot")
        }
    }

    @ViewBuilder
    private var roomKey: some View {
        if canBeSaved, camera.phase == .live {
            Button {
                YapHaptics.light()
                camera.save(liveRoom.space, spaces)
            } label: { Image(systemName: "square.and.arrow.down") }
                .buttonStyle(YapSpaceRoundStyle())
                .disabled(!camera.canSave)
                .accessibilityLabel("Save Room")
                .accessibilityHint("Keeps the pins where they are for the next time")
                .accessibilityIdentifier("space_camera_save_room")
        } else if canUpdateAnchor {
            Button {
                YapHaptics.light()
                camera.saveAnchor(liveRoom.space, spaces)
            } label: { Image(systemName: "scope") }
                .buttonStyle(YapSpaceRoundStyle())
                .disabled(camera.phase == .live && !camera.canSave)
                .accessibilityLabel("Update Map")
                .accessibilityHint("Finds this room again from how it looks now")
                .accessibilityIdentifier("space_camera_update_map")
        } else {
            Color.clear
        }
    }

    private func takeSnapshot() {
        YapHaptics.light()
        camera.snapshot { [weak camera] image in
            spaces.keepSnapshot(image) { isKept in camera?.say(isKept ? "Snapshot saved" : "Couldn’t save the snapshot") }
        }
    }

    /// The room behind it wants its view back, so the camera is off before that comes into sight.
    private func close() {
        camera.close()
        dismiss()
    }

    private func start() {
        guard !isLocked else { return }
        if spaces.opened != activeDimensionID { spaces.open(activeDimensionID) }
        camera.prepare(liveRoom.space, activeDimensionID, spaces)
        Task { await camera.open(isLocked: { [lock = model.yapperLock] in lock.isLocked }) }
    }
}

/// Clean corner reticle overlay for the compact relocalization viewfinder card.
private struct YapSpaceFinderReticle: View {
    @State private var pulse = false

    var body: some View {
        GeometryReader { geo in
            let inset: CGFloat = 16
            let arm: CGFloat = 20
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                Path { p in
                    // Top-left
                    p.move(to: CGPoint(x: inset, y: inset + arm))
                    p.addLine(to: CGPoint(x: inset, y: inset))
                    p.addLine(to: CGPoint(x: inset + arm, y: inset))
                    // Top-right
                    p.move(to: CGPoint(x: w - inset - arm, y: inset))
                    p.addLine(to: CGPoint(x: w - inset, y: inset))
                    p.addLine(to: CGPoint(x: w - inset, y: inset + arm))
                    // Bottom-left
                    p.move(to: CGPoint(x: inset, y: h - inset - arm))
                    p.addLine(to: CGPoint(x: inset, y: h - inset))
                    p.addLine(to: CGPoint(x: inset + arm, y: h - inset))
                    // Bottom-right
                    p.move(to: CGPoint(x: w - inset - arm, y: h - inset))
                    p.addLine(to: CGPoint(x: w - inset, y: h - inset))
                    p.addLine(to: CGPoint(x: w - inset, y: h - inset - arm))
                }
                .stroke(.white.opacity(pulse ? 0.92 : 0.45), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .strokeBorder(.white.opacity(pulse ? 0.28 : 0.14), lineWidth: 1)
            }
            .onAppear {
                withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
    }
}

/// The camera, and where in the room it is — supporting live visual placement and direct raycast movement
/// across walls, tables, floors, and open air.
@MainActor
final class YapSpaceCamera: YapSpaceEye, @preconcurrency ARSessionDelegate {
    enum RelocalizationState: Equatable {
        case notNeeded
        case searching
        case found
        case anchoredHere
    }

    enum VisualMatchState: Equatable {
        case checking
        case inSpace
        case inOtherSpace(id: String, name: String)
        case notInSpace
    }

    @Published private(set) var hint: String?
    @Published private(set) var canSave = false
    @Published private(set) var selectedPinID: UUID?
    @Published private(set) var placingDraft: YapSpacePinDraft?
    @Published private(set) var movingPinID: UUID?
    @Published private(set) var aimSurface: YapSpaceSurface = .table
    @Published private(set) var relocalizationState: RelocalizationState = .notNeeded
    @Published private(set) var visualMatch: VisualMatchState = .checking
    @Published private(set) var relocalizeGuidance = "Point at walls, corners, or table edges"
    @Published private(set) var relocalizeElapsed: TimeInterval = 0
    @Published private(set) var justMatched = false

    /// Compact rounded finder card while searching for a saved room map; dismissed immediately on Frame-1 visual match.
    var isCompactFinder: Bool { phase == .live && relocalizationState == .searching && visualMatch != .inSpace }

    private var view: ARView?
    private let scene = YapSpaceScene()
    private weak var spaces: YapSpacesModel?
    private var space: YapSpace?
    private var dimension: UUID?
    private var hasMap = false
    private var isFound = false
    private var preferLocalAnchor = false
    private var relocalizeStartedAt: Date?
    private var lastElapsedTickAt = Date.distantPast
    private var sawRelocalizing = false
    private var cachedSignatures: [String: YapSpaceSignature] = [:]
    private var spaceNamesByID: [String: String] = [:]
    private var isEvaluatingVisual = false
    private var lastVisualCheckAt = Date.distantPast
    private var consecutiveMismatchFrames = 0
    private var consecutiveOtherSpaceFrames = 0
    private var pendingOtherSpaceID: String?
    private var didLearnSignatureThisTurn = false
    /// What the hint says when there is nothing else to say.
    private var restingLine: String?

    // Live visual placement / move state.
    private var ghost: Entity?
    private var ghostPlace = YapSpaceTransform()
    private var ghostScale: Float = 1
    private var ghostYawOffset: Float = 0
    private var draggingPinID: UUID?
    private var originalMovePlace: (place: YapSpaceTransform, surface: YapSpaceSurface)?
    private var lockedScreenPoint: CGPoint?

    func prepare(_ space: YapSpace, _ dimension: UUID, _ spaces: YapSpacesModel) {
        (self.space, self.dimension, self.spaces) = (space, dimension, spaces)
        preferLocalAnchor = false
    }

    /// Switches the displayed Dimension live without tearing down the AR session.
    func switchDimension(_ next: UUID, pins: [YapSpacePin]) {
        dimension = next
        cancelPlacing()
        cancelMoving()
        select(nil)
        show(pins)
    }

    override fileprivate func makeSurface() -> UIView {
        let view = Self.makeARView()
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        let rotate = UIRotationGestureRecognizer(target: self, action: #selector(handleRotate(_:)))
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(rotate)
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
        configuration.isAutoFocusEnabled = true

        let worldMap = preferLocalAnchor ? nil : space.map
            .flatMap { spaces.data(of: $0) }
            .flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: $0) }

        if let worldMap {
            configuration.initialWorldMap = worldMap
            hasMap = true
            // IMPORTANT: Do NOT enable `.mesh` sceneReconstruction alongside `initialWorldMap` —
            // RoomPlan world maps were captured without `.mesh`, and combining them causes ARKit
            // to stall indefinitely in `.limited(.relocalizing)`.
        } else {
            hasMap = false
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                configuration.sceneReconstruction = .mesh
            }
        }

        relocalizationState = hasMap ? .searching : (preferLocalAnchor ? .anchoredHere : .notNeeded)
        visualMatch = .checking
        relocalizeStartedAt = hasMap ? Date() : nil
        lastElapsedTickAt = .distantPast
        relocalizeElapsed = 0
        sawRelocalizing = false
        justMatched = false
        relocalizeGuidance = "Point at walls, corners, or table edges"
        cachedSignatures = spaces.allSignatures()
        spaceNamesByID = Dictionary(uniqueKeysWithValues: spaces.contents.rooms.map { ($0.id, $0.space.name) })
        isEvaluatingVisual = false
        lastVisualCheckAt = .distantPast
        consecutiveMismatchFrames = 0
        consecutiveOtherSpaceFrames = 0
        pendingOtherSpaceID = nil
        didLearnSignatureThisTurn = false
        backfillSignatureFromScanBundleIfNeeded(for: space.id, spaces: spaces)

        let anchor = AnchorEntity(world: .zero)
        anchor.addChild(scene.root)
        view.scene.addAnchor(anchor)
        scene.data = { [weak spaces] in spaces?.data(of: $0) }
        scene.makePlayer = { [weak spaces] in spaces?.players.make($0, loops: $1) }
        scene.willPlay = { [weak spaces] in spaces?.players.willPlay($0) == true }
        view.session.delegate = self
        view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        // Of a room that is known the pins wait until it was found, or they would hang anywhere.
        if !hasMap {
            isFound = true
            show(spaces.pins)
        }
        restingLine = (hasMap || preferLocalAnchor) ? nil : restingHint
        hint = restingLine
    }

    /// Lets the user start pinning right where they are if lighting or furniture changed since the scan.
    /// Goes through `open(isLocked:)` so every AR session start still enforces the Privacy Lock gate.
    func useLocalAnchorHere() {
        guard mayGoOn() else { return }
        preferLocalAnchor = true
        let lockedCheck = isLocked
        Task { await open(isLocked: lockedCheck) }
    }

    /// Updates only the relocalization map for this Space without replacing its scanned walls/furniture.
    func saveAnchor(_ space: YapSpace, _ spaces: YapSpacesModel) {
        #if DEBUG && targetEnvironment(simulator)
        if phase == .trouble(.unsupported) { return say("Room map updated") }
        #endif
        guard mayGoOn(), canSave, let view else { return }
        let currentTurn = turn
        hint = "Updating room map…"
        view.session.getCurrentWorldMap { [weak self, weak spaces] map, _ in
            DispatchQueue.main.async {
                guard let self, let spaces, self.turn == currentTurn, self.mayGoOn() else { return }
                guard let data = Self.archive(map) else { return self.say("Couldn’t update room map") }
                let done: Void? = spaces.attempt { engine in
                    let asset = try engine.keep(data, .map)
                    try engine.changeSpace(space.id, map: .some(asset))
                }
                guard done != nil else { return self.say("Couldn’t update room map") }
                self.hasMap = true
                self.relocalizationState = .found
                self.visualMatch = .inSpace
                self.learnCurrentFrameSignature(spaceID: space.id, spaces: spaces)
                self.say("Room map updated")
                YapHaptics.success()
            }
        }
    }

    /// A word about what was just done, for as long as it takes to read it.
    func say(_ word: String) {
        guard phase != .idle else { return }
        hint = word
        let said = turn
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.turn == said, self.hint == word else { return }
            self.hint = self.restingLine
        }
    }

    /// Without a map nothing says where in the room this is.
    private var restingHint: String? {
        hasMap ? nil : space?.objects.isEmpty == false ? "Re-scan the room to keep pins in place" : "Move slowly, then save the room"
    }

    override fileprivate func end() {
        if view != nil { YapSpaceGap.begin() }
        clearGhost()
        view?.session.delegate = nil
        view?.session.pause()
        view?.removeFromSuperview()
        view = nil
        scene.stop()
        scene.root.removeFromParent()
        (selectedPinID, placingDraft, movingPinID, draggingPinID, originalMovePlace, lockedScreenPoint) = (nil, nil, nil, nil, nil, nil)
        (hint, restingLine, canSave, hasMap, isFound) = (nil, nil, false, false, false)
        (relocalizationState, visualMatch, relocalizeStartedAt, relocalizeElapsed, sawRelocalizing, justMatched) = (.notNeeded, .checking, nil, 0, false, false)
        (cachedSignatures, spaceNamesByID, isEvaluatingVisual, lastVisualCheckAt) = ([:], [:], false, .distantPast)
        (consecutiveMismatchFrames, consecutiveOtherSpaceFrames, pendingOtherSpaceID, didLearnSignatureThisTurn) = (0, 0, nil, false)
    }

    func show(_ pins: [YapSpacePin]) {
        guard isRunning, !hasMap || isFound else { return }
        scene.show(pins)
        if let selectedPinID, !pins.contains(where: { $0.id == selectedPinID }) {
            self.selectedPinID = nil
            scene.select(nil)
        }
    }

    func select(_ id: UUID?) {
        selectedPinID = id
        scene.select(id)
    }

    func toggleVideo(_ id: UUID) { scene.toggleVideo(id) }

    // MARK: Visual Placement & Direct Movement

    func beginPlacing(_ draft: YapSpacePinDraft) {
        cancelMoving()
        select(nil)
        placingDraft = draft
        ghostScale = draft.scale
        ghostYawOffset = 0
        lockedScreenPoint = nil
        buildGhost(for: draft)
        updateGhost(at: nil)
    }

    func cancelPlacing() {
        placingDraft = nil
        lockedScreenPoint = nil
        clearGhost()
    }

    func commitPlacement() {
        guard let draft = placingDraft, let dimension, let spaces else { return }
        let place: YapSpaceTransform
        let surface: YapSpaceSurface
        if phase == .live, ghost != nil {
            place = ghostPlace
            surface = aimSurface
        } else {
            surface = aimSurface
            place = YapSpacePlacement.next(
                draft.content, on: surface, in: space?.surfaces ?? [],
                beside: spaces.pins.filter { $0.surface == surface }.count, around: space?.objects ?? []
            ).scaled(to: draft.scale)
        }
        cancelPlacing()
        spaces.attempt {
            try $0.addPin(draft.content, title: draft.title, surface: surface, place: place, in: dimension) { pin in
                pin.style = draft.style.isDefault ? nil : draft.style
                pin.keepsInGroup = draft.keepsInGroup
                pin.isViewOnly = draft.isViewOnly
                pin.hidesFromSnapshots = draft.hidesFromSnapshots
            }
        }
    }

    func placeAtSpot(_ spot: YapSpaceSpot, draft: YapSpacePinDraft) {
        guard let dimension, let spaces else { return }
        let place = spot.place(for: draft.content).scaled(to: draft.scale)
        cancelPlacing()
        spaces.attempt {
            try $0.addPin(draft.content, title: draft.title, surface: spot.surface, place: place, in: dimension) { pin in
                pin.style = draft.style.isDefault ? nil : draft.style
                pin.keepsInGroup = draft.keepsInGroup
                pin.isViewOnly = draft.isViewOnly
                pin.hidesFromSnapshots = draft.hidesFromSnapshots
            }
        }
    }

    func beginMoving(_ id: UUID) {
        guard let pin = spaces?.pins.first(where: { $0.id == id }), pin.author == spaces?.engine.me else { return }
        cancelPlacing()
        movingPinID = id
        originalMovePlace = (pin.place, pin.surface)
        ghostPlace = pin.place
        ghostScale = pin.place.scale
        ghostYawOffset = 0
        aimSurface = pin.surface
        lockedScreenPoint = nil
        select(id)
    }

    func cancelMoving() {
        if let movingPinID, let original = originalMovePlace, let entity = scene.entity(movingPinID) {
            entity.transform.matrix = original.place.matrix
        }
        movingPinID = nil
        originalMovePlace = nil
        lockedScreenPoint = nil
    }

    func commitMoving() {
        guard let movingPinID, let dimension, let spaces else { return }
        let place = ghostPlace
        let surface = aimSurface
        self.movingPinID = nil
        originalMovePlace = nil
        lockedScreenPoint = nil
        spaces.attempt {
            try $0.changePin(movingPinID, in: dimension) {
                $0.place = place
                $0.surface = surface
            }
        }
    }

    func movePin(_ id: UUID, toSpot spot: YapSpaceSpot) {
        guard let dimension, let spaces, let pin = spaces.pins.first(where: { $0.id == id }) else { return }
        let place = spot.place(for: pin.content).scaled(to: pin.place.scale)
        movingPinID = nil
        originalMovePlace = nil
        spaces.attempt {
            try $0.changePin(id, in: dimension) {
                $0.place = place
                $0.surface = spot.surface
            }
        }
    }

    private func clearGhost() {
        ghost?.removeFromParent()
        ghost = nil
    }

    private func buildGhost(for draft: YapSpacePinDraft) {
        clearGhost()
        guard phase == .live else { return }
        let holder = Entity()
        let style = draft.style
        let size = YapSpacePin.displaySize(for: draft.content, style: style)
        switch draft.content {
        case .preset(let preset):
            holder.addChild(YapSpacePresets.entity(preset, style: style))
        case .note(let text):
            if let image = YapSpacePaper.note(text, title: draft.title, style: style),
               let texture = try? TextureResource.generate(from: image, options: .init(semantic: .color)) {
                var material = UnlitMaterial()
                material.color = .init(tint: .white, texture: .init(texture))
                if style.paper == .glass { material.blending = .transparent(opacity: .init(scale: 0.94)) }
                holder.addChild(ModelEntity(mesh: .generatePlane(width: size.x, height: size.y, cornerRadius: 0.016), materials: [material]))
            }
        case .image(let asset):
            if let data = spaces?.data(of: asset), let cg = UIImage(data: data)?.cgImage,
               let texture = try? TextureResource.generate(from: cg, options: .init(semantic: .color)) {
                var material = UnlitMaterial()
                material.color = .init(tint: .white, texture: .init(texture))
                let ratio = Float(cg.width) / Float(max(cg.height, 1))
                let w = max(0.18, min(0.56, 0.36 * ratio))
                holder.addChild(ModelEntity(mesh: .generatePlane(width: w, height: 0.36, cornerRadius: 0.012), materials: [material]))
            }
        case .sticker(let asset):
            if let data = spaces?.data(of: asset), let raw = UIImage(data: data)?.cgImage {
                let finalCG = style.stickerBorder ? (YapSpacePaper.outlinedSticker(raw) ?? raw) : raw
                if let texture = try? TextureResource.generate(from: finalCG, options: .init(semantic: .color)) {
                    var material = UnlitMaterial()
                    material.color = .init(tint: .white, texture: .init(texture))
                    material.blending = .transparent(opacity: .init(scale: 1))
                    holder.addChild(ModelEntity(mesh: .generatePlane(width: size.x, height: size.y), materials: [material]))
                }
            }
        default:
            break
        }
        holder.addChild(YapSpaceScene.outline(size + 0.03, rgb: 0xFF5A1F, width: 0.008))
        scene.root.addChild(holder)
        ghost = holder
    }

    private func updateGhost(at screenPoint: CGPoint?) {
        guard phase == .live, let view else { return }
        let target: (content: YapSpacePin.Content, style: YapSpacePinStyle?)?
        if let placingDraft {
            target = (placingDraft.content, placingDraft.style)
        } else if let movingPinID, let pin = spaces?.pins.first(where: { $0.id == movingPinID }) {
            target = (pin.content, pin.style)
        } else {
            return
        }
        guard let target else { return }
        let point = screenPoint ?? lockedScreenPoint ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        guard let hit = raycastPlace(at: point, content: target.content, style: target.style, scale: ghostScale, yawOffset: ghostYawOffset) else { return }
        ghostPlace = hit.place
        aimSurface = hit.surface
        if let ghost {
            ghost.transform.matrix = hit.place.matrix
        } else if let movingPinID, let entity = scene.entity(movingPinID) {
            entity.transform.matrix = hit.place.matrix
        }
    }

    /// Raycasts into the live room across tables, walls, floors, and open air.
    private func raycastPlace(
        at screenPoint: CGPoint, content: YapSpacePin.Content, style: YapSpacePinStyle?, scale: Float, yawOffset: Float
    ) -> (place: YapSpaceTransform, surface: YapSpaceSurface)? {
        guard let view, let frame = view.session.currentFrame else { return nil }
        let camTransform = frame.camera.transform
        let camPos = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
        let camForward = -SIMD3<Float>(camTransform.columns.2.x, camTransform.columns.2.y, camTransform.columns.2.z)
        let facingYaw = atan2(camPos.x - (camPos.x + camForward.x), camPos.z - (camPos.z + camForward.z))

        let hitResult = view.raycast(from: screenPoint, allowing: .estimatedPlane, alignment: .any).first
            ?? view.raycast(from: screenPoint, allowing: .existingPlaneGeometry, alignment: .any).first

        let extraTurn = simd_quatf(angle: yawOffset, axis: [0, 1, 0])
        let size = YapSpacePin.displaySize(for: content, style: style)

        if let hit = hitResult {
            let m = hit.worldTransform
            let hitPos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
            let normal = simd_normalize(SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z))
            if abs(normal.y) > 0.65 {
                // Horizontal surface (table, desk, counter, floor): stand upright facing the viewer.
                let toCam = camPos - hitPos
                let yaw = hypot(toCam.x, toCam.z) > 0.01 ? atan2(toCam.x, toCam.z) : facingYaw
                let baseRot = extraTurn * simd_quatf(angle: yaw, axis: [0, 1, 0]) * simd_quatf(angle: -0.10, axis: [1, 0, 0])
                let lift = size.y * scale * 0.5
                return (YapSpaceTransform(position: hitPos + [0, lift, 0], rotation: baseRot, scale: scale), .table)
            } else {
                // Vertical surface (wall): flush against the wall facing into the room.
                var out = SIMD3<Float>(normal.x, 0, normal.z)
                if simd_length(out) < 0.01 { out = -camForward }
                out = simd_normalize(out)
                if simd_dot(out, camPos - hitPos) < 0 { out = -out }
                let up = SIMD3<Float>(0, 1, 0)
                let right = simd_normalize(simd_cross(up, out))
                let wallRot = extraTurn * simd_quatf(simd_float3x3(right, up, out))
                return (YapSpaceTransform(position: hitPos + out * 0.018, rotation: wallRot, scale: scale), .wall)
            }
        }

        // Open air fallback: project ray 1.15m ahead of the camera.
        let ray = view.ray(through: screenPoint)
        let origin = ray?.origin ?? camPos
        let direction = ray.map { simd_normalize($0.direction) } ?? simd_normalize(camForward)
        let airPos = origin + direction * 1.15
        let toCam = camPos - airPos
        let yaw = hypot(toCam.x, toCam.z) > 0.01 ? atan2(toCam.x, toCam.z) : facingYaw
        let rot = extraTurn * simd_quatf(angle: yaw, axis: [0, 1, 0])
        return (YapSpaceTransform(position: airPos, rotation: rot, scale: scale), .floating)
    }

    // MARK: Gestures

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard mayGoOn(), !isCompactFinder, let view else { return }
        let pt = gesture.location(in: view)
        if placingDraft != nil || movingPinID != nil {
            lockedScreenPoint = pt
            updateGhost(at: pt)
            YapHaptics.light()
            return
        }
        let hit = view.hitTest(pt, query: .nearest, mask: .all).first
        let tapped = scene.pin(of: hit?.entity)
        select(tapped)
        if tapped != nil { YapHaptics.light() }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard mayGoOn(), !isCompactFinder, let view else { return }
        let pt = gesture.location(in: view)

        if placingDraft != nil || movingPinID != nil {
            lockedScreenPoint = pt
            updateGhost(at: pt)
            return
        }

        // Direct drag-anywhere on any owned pin across tables, walls, and open air.
        switch gesture.state {
        case .began:
            let hit = view.hitTest(pt, query: .nearest, mask: .all).first
            guard let id = scene.pin(of: hit?.entity),
                  let pin = spaces?.pins.first(where: { $0.id == id }),
                  pin.author == spaces?.engine.me else { return }
            draggingPinID = id
            ghostScale = pin.place.scale
            ghostYawOffset = 0
            select(id)
            YapHaptics.light()
        case .changed:
            guard let id = draggingPinID,
                  let pin = spaces?.pins.first(where: { $0.id == id }),
                  let entity = scene.entity(id),
                  let hit = raycastPlace(at: pt, content: pin.content, style: pin.style, scale: ghostScale, yawOffset: ghostYawOffset) else { return }
            ghostPlace = hit.place
            aimSurface = hit.surface
            entity.transform.matrix = hit.place.matrix
        case .ended, .cancelled:
            guard let id = draggingPinID, let dimension, let spaces else {
                draggingPinID = nil
                return
            }
            let place = ghostPlace
            let surface = aimSurface
            draggingPinID = nil
            spaces.attempt {
                try $0.changePin(id, in: dimension) {
                    $0.place = place
                    $0.surface = surface
                }
            }
        default: break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard mayGoOn(), !isCompactFinder, gesture.scale.isFinite, gesture.scale > 0 else { return }
        let factor = gesture.scale
        gesture.scale = 1

        // A pin is made larger while it is put somewhere. At any other time it is the camera that comes closer.
        guard placingDraft != nil || movingPinID != nil else { return pinchZoom(by: Double(factor)) }
        ghostScale = min(max(ghostScale * Float(factor), 0.25), 4.0)
        updateGhost(at: lockedScreenPoint)
    }

    @objc private func handleRotate(_ gesture: UIRotationGestureRecognizer) {
        guard mayGoOn(), !isCompactFinder, gesture.rotation.isFinite else { return }
        let delta = Float(-gesture.rotation)
        gesture.rotation = 0

        if placingDraft != nil || movingPinID != nil {
            ghostYawOffset += delta
            updateGhost(at: lockedScreenPoint)
            return
        }

        guard let id = selectedPinID,
              let pin = spaces?.pins.first(where: { $0.id == id }),
              pin.author == spaces?.engine.me,
              let entity = scene.entity(id),
              let dimension else { return }
        entity.orientation = simd_quatf(angle: delta, axis: [0, 1, 0]) * entity.orientation
        if gesture.state == .ended {
            let place = YapSpaceTransform(position: entity.position, rotation: entity.orientation, scale: entity.scale.x)
            spaces?.attempt { try $0.changePin(id, in: dimension) { $0.place = place } }
        }
    }

    func snapshot(_ done: @escaping (UIImage) -> Void) {
        #if DEBUG && targetEnvironment(simulator)
        // There is no picture to keep, only the word to look at.
        if phase == .trouble(.unsupported) { return say("Snapshot saved") }
        #endif
        guard mayGoOn(), !isCompactFinder, let view else { return }
        view.yapSnapshot(of: scene) { [weak self] image in if let image, self?.isLocked() == false { done(image) } }
    }

    /// For a room that was made without a scan: what it is found by again, and where its walls and tables are.
    func save(_ space: YapSpace, _ spaces: YapSpacesModel) {
        guard mayGoOn(), canSave, let view else { return }
        view.session.getCurrentWorldMap { [weak self, weak spaces] map, _ in
            DispatchQueue.main.async {
                guard let self, let spaces, self.mayGoOn() else { return }
                guard let map, let data = Self.archive(map) else { return self.say("The room couldn’t be saved") }
                let scan = Self.scan(map.anchors.compactMap { $0 as? ARPlaneAnchor })
                let done: Void? = spaces.attempt { engine in
                    let asset = try engine.keep(data, .map)
                    try engine.changeSpace(space.id, planes: scan.isEmpty ? nil : scan.planes, objects: scan.isEmpty ? nil : scan.objects, map: asset)
                }
                if done != nil { self.restingLine = nil }
                self.say(done == nil ? "The room couldn’t be saved" : "Room saved")
            }
        }
    }

    // MARK: ARSessionDelegate

    private func evaluateTracking(_ state: ARCamera.TrackingState) {
        if case .limited(.relocalizing) = state { sawRelocalizing = true }

        if hasMap, !isFound {
            let elapsed = relocalizeStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            switch state {
            case .normal:
                // Confirm match once ARKit exits relocalizing (or after a short settle window for fast matches).
                if sawRelocalizing || elapsed >= 0.6 {
                    isFound = true
                    relocalizationState = .found
                    visualMatch = .inSpace
                    justMatched = true
                    hint = nil
                    YapHaptics.success()
                    show(spaces?.pins ?? [])
                    if let space, let spaces {
                        learnCurrentFrameSignature(spaceID: space.id, spaces: spaces)
                    }
                    let currentTurn = turn
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                        guard let self, self.turn == currentTurn else { return }
                        self.justMatched = false
                    }
                }
            case .limited(.excessiveMotion):
                relocalizeGuidance = "Move a little slower"
            case .limited(.insufficientFeatures):
                relocalizeGuidance = "Tilt up from blank surfaces or add light"
            case .limited(.relocalizing):
                relocalizeGuidance = elapsed < 4
                    ? "Point at walls, corners, or table edges"
                    : "Pan slowly across walls or furniture"
            case .limited(.initializing):
                relocalizeGuidance = "Hold steady for a moment"
            case .limited, .notAvailable:
                break
            }
            return
        }

        switch state {
        case .normal:
            if !isFound {
                isFound = true
                show(spaces?.pins ?? [])
            }
            if hint == "Move a little slower" || hint == "More light, or something with a pattern" {
                hint = restingLine
            }
        case .limited(.excessiveMotion): hint = "Move a little slower"
        case .limited(.insufficientFeatures): hint = "More light, or something with a pattern"
        case .limited, .notAvailable: break
        }
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        guard mayGoOn() else { return }
        evaluateTracking(camera.trackingState)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // Saved by somebody who has not told this page.
        guard mayGoOn() else { return }
        if phase == .starting, hasPicture { goLive() }

        if hasMap, !isFound, let started = relocalizeStartedAt {
            let now = Date()
            if now.timeIntervalSince(lastElapsedTickAt) >= 0.5 {
                lastElapsedTickAt = now
                relocalizeElapsed = now.timeIntervalSince(started)
            }
            maybeEvaluateVisualFrame(frame, now: now)
        }
        evaluateTracking(frame.camera.trackingState)

        let isMapped = frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending
        if canSave != isMapped { canSave = isMapped }
        if !isCompactFinder, (placingDraft != nil || movingPinID != nil), lockedScreenPoint == nil {
            updateGhost(at: nil)
        }
    }

    // MARK: Instant Frame-1 Vision Recognition

    private func maybeEvaluateVisualFrame(_ frame: ARFrame, now: Date) {
        guard relocalizationState == .searching, visualMatch != .inSpace,
              !isEvaluatingVisual, let space,
              now.timeIntervalSince(lastVisualCheckAt) >= 0.35 else { return }
        if case .limited(.excessiveMotion) = frame.camera.trackingState { return }
        let signatures = cachedSignatures
        guard signatures.values.contains(where: { !$0.visualPrints.isEmpty }) else { return }
        isEvaluatingVisual = true
        lastVisualCheckAt = now
        let currentTurn = turn
        let targetID = space.id
        let pixelBuffer = frame.capturedImage
        YapSpaceVisionMatcher.extractFeaturePrint(from: pixelBuffer) { [weak self] vec in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.turn == currentTurn, self.mayGoOn() else { return }
                    self.isEvaluatingVisual = false
                    guard self.relocalizationState == .searching, self.visualMatch != .inSpace, let vec else { return }
                    switch YapSpaceSignature.matchVisual(vec, targetSpaceID: targetID, signatures: signatures) {
                    case .inSpace:
                        self.consecutiveMismatchFrames = 0
                        self.consecutiveOtherSpaceFrames = 0
                        self.pendingOtherSpaceID = nil
                        self.visualMatch = .inSpace
                        YapHaptics.light()
                    case .inOtherSpace(let otherID, let dist):
                        self.consecutiveMismatchFrames = 0
                        if self.pendingOtherSpaceID == otherID {
                            self.consecutiveOtherSpaceFrames += 1
                        } else {
                            self.pendingOtherSpaceID = otherID
                            self.consecutiveOtherSpaceFrames = 1
                        }
                        if dist <= 0.14 || self.consecutiveOtherSpaceFrames >= 2 {
                            let name = self.spaceNamesByID[otherID] ?? "another Space"
                            self.visualMatch = .inOtherSpace(id: otherID, name: name)
                        }
                    case .notInSpace:
                        self.consecutiveOtherSpaceFrames = 0
                        self.pendingOtherSpaceID = nil
                        self.consecutiveMismatchFrames += 1
                        if self.consecutiveMismatchFrames >= 3, self.visualMatch == .checking {
                            self.visualMatch = .notInSpace
                        }
                    case .uncertain:
                        self.consecutiveMismatchFrames = 0
                        self.consecutiveOtherSpaceFrames = 0
                        self.pendingOtherSpaceID = nil
                    }
                }
            }
        }
    }

    private func learnCurrentFrameSignature(spaceID: String, spaces: YapSpacesModel) {
        guard !didLearnSignatureThisTurn, mayGoOn() else { return }
        didLearnSignatureThisTurn = true
        spaces.recordCurrentPlaceIfAuthorized(for: spaceID)
        guard let pixelBuffer = view?.session.currentFrame?.capturedImage else { return }
        let currentTurn = turn
        YapSpaceVisionMatcher.extractFeaturePrint(from: pixelBuffer) { [weak self, weak spaces] vec in
            guard let vec, let packed = YapSpaceSignature.pack(vec) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let spaces, self.turn == currentTurn, self.mayGoOn() else { return }
                    spaces.mergeSignature(visualPrints: [packed], for: spaceID)
                    if let updated = spaces.signature(for: spaceID) {
                        self.cachedSignatures[spaceID] = updated
                    }
                }
            }
        }
    }

    /// Backfills visual prints for rooms scanned before instant recognition if a local `.yapscan` bundle exists.
    private func backfillSignatureFromScanBundleIfNeeded(for spaceID: String, spaces: YapSpacesModel) {
        guard cachedSignatures[spaceID]?.visualPrints.isEmpty ?? true,
              let bundleAsset = spaces.scanBundle(for: spaceID),
              let bundleData = spaces.data(of: bundleAsset) else { return }
        let currentTurn = turn
        YapSpaceVisionMatcher.backfillVisualPrints(fromScanBundle: bundleData) { [weak self, weak spaces] prints in
            guard !prints.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let spaces, self.turn == currentTurn, self.mayGoOn() else { return }
                    spaces.mergeSignature(visualPrints: prints, for: spaceID)
                    if let updated = spaces.signature(for: spaceID) {
                        self.cachedSignatures[spaceID] = updated
                    }
                }
            }
        }
    }

    func sessionWasInterrupted(_ session: ARSession) { wait() }
    func sessionInterruptionEnded(_ session: ARSession) { wait() }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard mayGoOn() else { return }
        fail(Self.trouble(of: error))
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Interactive 3D backdrop used in the Simulator where ARKit camera tracking is unavailable,
/// letting the full camera-first Space & visual pin placement HUD be tested end-to-end.
private struct YapSpaceCameraSimulatorBackdrop: View {
    let room: YapSpaceRoom
    let pins: [YapSpacePin]
    let selectedPinID: UUID?
    let placing: YapSpacePinDraft?
    let movingPinID: UUID?
    let onTapPin: (UUID?) -> Void
    let onTapSpot: (YapSpaceSpot) -> Void
    @StateObject private var stage = YapSpaceStage()

    var body: some View {
        YapSpaceStageView(stage: stage)
            .onAppear(perform: sync)
            .onChange(of: room.space) { _, _ in sync() }
            .onChange(of: pins) { _, next in stage.scene.show(next) }
            .onChange(of: selectedPinID) { _, next in stage.scene.select(next) }
            .onDisappear { stage.leave() }
    }

    private func sync() {
        stage.covered = (130, 110)
        stage.show(planes: room.space.planes, objects: room.space.objects, isDark: true)
        stage.scene.show(pins)
        stage.scene.select(selectedPinID)
        stage.onTap = onTapPin
        stage.onSpot = onTapSpot
    }
}
#endif

// MARK: - Scanning a room

/// What came out of a walk through a room.
struct YapSpaceFound: Equatable {
    var scan: YapSpaceScan
    var map: Data?
    var splat: Data? = nil
    var scanBundle: Data? = nil
    var signature: YapSpaceSignature? = nil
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
    static let tableCoaching = "Tilt down across tables and desks"
    static var isMeasured: Bool { RoomCaptureSession.isSupported }

    private var capture: RoomCaptureView?
    private var sharedSession: ARSession?
    private var listener: YapSpaceRoomListener?
    private var latest: CapturedRoom?
    private var view: ARView?
    private var flats: [UUID: ARPlaneAnchor] = [:]
    private var marks: [UUID: AnchorEntity] = [:]
    private var countedAt = Date.distantPast
    private var depthAccumulator = YapSpaceTableFusion.Accumulator()
    private var splatBuilder = YapSplatBuilder()
    private var scanRecorder = YapScanCapture.Recorder()
    private var signatureBuilder = YapSpaceSignature()
    private var depthTimer: Timer?
    private var lastDepthSampleAt = Date.distantPast
    private var lastSplatSampleAt = Date.distantPast
    private var lastBundleSampleAt = Date.distantPast
    private var lastSignatureSampleAt = Date.distantPast
    private var isSamplingSignature = false
    private var bestWorldMap: ARWorldMap?
    private var bestWorldMapPoints = 0
    private var lastMapSnapshotAt = Date.distantPast
    private var isCapturingMap = false

    var canFinish: Bool { phase == .live && !scan.isEmpty && !isBuilding }

    /// Closer than this there is too little of the room in the picture for it to be measured.
    override fileprivate var zoomLimit: Double { 3 }

    override fileprivate var isSupported: Bool { Self.isMeasured || ARWorldTrackingConfiguration.isSupported }

    override fileprivate func makeSurface() -> UIView {
        if Self.isMeasured {
            let arSession = ARSession()
            let capture = RoomCaptureView(frame: UIScreen.main.bounds, arSession: arSession)
            capture.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
            self.sharedSession = arSession
            self.capture = capture
            return capture
        }
        let view = Self.makeARView()
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
        self.view = view
        return view
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard mayGoOn(), phase == .live, !isBuilding else { return }
        let factor = gesture.scale
        gesture.scale = 1
        pinchZoom(by: Double(factor))
    }

    override fileprivate var hasPicture: Bool {
        let session = Self.isMeasured ? (sharedSession ?? capture?.captureSession?.arSession) : view?.session
        guard let frame = session?.currentFrame else { return false }
        if case .notAvailable = frame.camera.trackingState { return false }
        return true
    }

    override fileprivate func begin() {
        (scan, hint, isBuilding, found) = (YapSpaceScan(), Self.coaching, false, nil)
        depthAccumulator = YapSpaceTableFusion.Accumulator()
        splatBuilder = YapSplatBuilder()
        scanRecorder = YapScanCapture.Recorder()
        signatureBuilder = YapSpaceSignature()
        lastDepthSampleAt = .distantPast
        lastSplatSampleAt = .distantPast
        lastBundleSampleAt = .distantPast
        lastSignatureSampleAt = .distantPast
        isSamplingSignature = false
        (bestWorldMap, bestWorldMapPoints, lastMapSnapshotAt, isCapturingMap) = (nil, 0, .distantPast, false)
        if let capture {
            let listener = YapSpaceRoomListener(self, turn: turn)
            self.listener = listener
            capture.captureSession.delegate = listener
            capture.delegate = listener
            // It says the same as `hint`, and would lie under it.
            var configuration = RoomCaptureSession.Configuration()
            configuration.isCoachingEnabled = false
            capture.captureSession.run(configuration: configuration)
            let timer = Timer(timeInterval: 0.22, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sampleLiveDepth() }
            }
            RunLoop.main.add(timer, forMode: .common)
            depthTimer = timer
        } else if let view {
            let configuration = ARWorldTrackingConfiguration()
            configuration.planeDetection = [.horizontal, .vertical]
            configuration.environmentTexturing = .none
            view.session.delegate = self
            view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        }
    }

    override fileprivate func end() {
        listener?.isOver = true
        depthTimer?.invalidate()
        depthTimer = nil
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
        (capture, sharedSession, listener, latest, view) = (nil, nil, nil, nil, nil)
        (flats, marks) = ([:], [:])
        depthAccumulator = YapSpaceTableFusion.Accumulator()
        splatBuilder = YapSplatBuilder()
        scanRecorder = YapScanCapture.Recorder()
        signatureBuilder = YapSpaceSignature()
        lastSplatSampleAt = .distantPast
        lastBundleSampleAt = .distantPast
        lastSignatureSampleAt = .distantPast
        isSamplingSignature = false
        (bestWorldMap, bestWorldMapPoints, lastMapSnapshotAt, isCapturingMap) = (nil, 0, .distantPast, false)
        #if DEBUG && targetEnvironment(simulator)
        sample = nil
        #endif
        (scan, isBuilding) = (YapSpaceScan(), false)
    }

    /// Samples LiDAR sceneDepth (or ARMeshAnchor fallback) at ~4.5 Hz during RoomPlan scanning to capture
    /// cluttered desks, tables, and counters in the exact same ARKit world coordinate space without interfering
    /// with RoomPlan's ARSession configuration.
    private func sampleLiveDepth() {
        guard mayGoOn(), !isBuilding, let session = sharedSession ?? capture?.captureSession?.arSession,
              let frame = session.currentFrame else { return }
        if case .normal = frame.camera.trackingState { } else { return }
        let now = Date()
        // Periodically snapshot the richest ARWorldMap while well-mapped so relocalization has plenty of features
        // even if the user finishes the scan while pointing at a blank wall or floor.
        if !isCapturingMap,
           now.timeIntervalSince(lastMapSnapshotAt) >= 3.5,
           frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending {
            isCapturingMap = true
            lastMapSnapshotAt = now
            let currentTurn = turn
            session.getCurrentWorldMap { [weak self] map, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.turn == currentTurn else { return }
                        self.isCapturingMap = false
                        if let map {
                            let count = map.rawFeaturePoints.points.count
                            if self.bestWorldMap == nil || count >= self.bestWorldMapPoints {
                                self.bestWorldMap = map
                                self.bestWorldMapPoints = count
                            }
                        }
                    }
                }
            }
        }
        // Sample diverse Vision feature prints (~1 Hz) for instant Frame-1 room recognition without retaining ARFrame.
        if !isSamplingSignature,
           signatureBuilder.visualPrints.count < YapSpaceSignature.maxVisualPrints,
           now.timeIntervalSince(lastSignatureSampleAt) >= 0.95 {
            isSamplingSignature = true
            lastSignatureSampleAt = now
            let currentTurn = turn
            YapSpaceVisionMatcher.extractFeaturePrint(from: frame.capturedImage) { [weak self] vec in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.turn == currentTurn else { return }
                        self.isSamplingSignature = false
                        if let vec {
                            self.signatureBuilder.mergeVisualPrint(vec)
                        }
                    }
                }
            }
        }
        // The LiDAR scanner does not zoom with the camera, and points laid over the wrong part of the picture would put
        // tables where there are none. RoomPlan goes on by itself.
        guard !isZoomed, now.timeIntervalSince(lastDepthSampleAt) >= 0.18 else { return }
        lastDepthSampleAt = now

        // Rebuild the active plane table from the frame's current anchors so merged/removed planes are dropped.
        var liveFlats: [UUID: ARPlaneAnchor] = [:]
        var meshAnchors: [ARMeshAnchor] = []
        for anchor in frame.anchors {
            if let plane = anchor as? ARPlaneAnchor {
                liveFlats[plane.identifier] = plane
            } else if let mesh = anchor as? ARMeshAnchor {
                meshAnchors.append(mesh)
            }
        }
        flats = liveFlats

        if let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth {
            let depthMap = depthData.depthMap
            let confidenceMap = depthData.confidenceMap

            CVPixelBufferLockBaseAddress(depthMap, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
            if let confidenceMap { CVPixelBufferLockBaseAddress(confidenceMap, .readOnly) }
            defer { if let confidenceMap { CVPixelBufferUnlockBaseAddress(confidenceMap, .readOnly) } }

            guard let depthBase = CVPixelBufferGetBaseAddress(depthMap) else { return }
            let width = CVPixelBufferGetWidth(depthMap)
            let height = CVPixelBufferGetHeight(depthMap)
            let depthRowStride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.stride
            let depthPtr = depthBase.assumingMemoryBound(to: Float32.self)

            let confBase = confidenceMap.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) }
            let confRowStride = confidenceMap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

            let imgRes = frame.camera.imageResolution
            guard imgRes.width > 0, imgRes.height > 0, width > 0, height > 0 else { return }
            let sx = Float(width) / Float(imgRes.width)
            let sy = Float(height) / Float(imgRes.height)
            let K = frame.camera.intrinsics
            let fx = K.columns.0.x * sx
            let fy = K.columns.1.y * sy
            let cx = K.columns.2.x * sx
            let cy = K.columns.2.y * sy
            guard fx > 1, fy > 1 else { return }

            depthAccumulator.ingestDepth(
                width: width,
                height: height,
                depthRowStride: depthRowStride,
                depth: depthPtr,
                confidenceRowStride: confRowStride,
                confidence: confBase,
                fx: fx,
                fy: fy,
                cx: cx,
                cy: cy,
                cameraToWorld: frame.camera.transform
            )

            // Capture colored, surface-oriented 3D splat surfels alongside LiDAR depth at ~3 Hz.
            if now.timeIntervalSince(lastSplatSampleAt) >= 0.32 {
                lastSplatSampleAt = now
                let imageBuffer = frame.capturedImage
                if CVPixelBufferGetPlaneCount(imageBuffer) >= 2 {
                    CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }
                    if let lumaBase = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
                       let chromaBase = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 1)?.assumingMemoryBound(to: UInt8.self) {
                        let imgW = CVPixelBufferGetWidthOfPlane(imageBuffer, 0)
                        let imgH = CVPixelBufferGetHeightOfPlane(imageBuffer, 0)
                        let yStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0)
                        let cStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1)
                        let samples = YapSplatBuilder.extractSamples(
                            depthWidth: width,
                            depthHeight: height,
                            depthRowStride: depthRowStride,
                            depth: depthPtr,
                            confidenceRowStride: confRowStride,
                            confidence: confBase,
                            imageWidth: imgW,
                            imageHeight: imgH,
                            lumaRowStride: yStride,
                            luma: lumaBase,
                            chromaRowStride: cStride,
                            chroma: chromaBase,
                            fx: fx,
                            fy: fy,
                            cx: cx,
                            cy: cy,
                            cameraToWorld: frame.camera.transform
                        )
                        splatBuilder.ingest(samples)

                        // Also record raw RGB-D + ARKit pose keyframes (~2 Hz) for optional local .yapscan export.
                        if !scanRecorder.isFull, now.timeIntervalSince(lastBundleSampleAt) >= 0.48 {
                            lastBundleSampleAt = now
                            if let jpeg = YapScanCapture.encodeYCbCrToJPEG(
                                imageWidth: imgW,
                                imageHeight: imgH,
                                lumaRowStride: yStride,
                                luma: lumaBase,
                                chromaRowStride: cStride,
                                chroma: chromaBase,
                                strideStep: 2,
                                quality: 0.82
                            ) {
                                let depthMM = YapScanCapture.packDepthMillimeters(
                                    width: width, height: height, rowStride: depthRowStride, depth: depthPtr
                                )
                                let confBytes = confBase.map {
                                    YapScanCapture.packConfidence(width: width, height: height, rowStride: confRowStride, confidence: $0)
                                }
                                scanRecorder.append(
                                    timestamp: frame.timestamp,
                                    cameraToWorld: frame.camera.transform,
                                    intrinsics: frame.camera.intrinsics,
                                    sourceWidth: Int(imgRes.width),
                                    sourceHeight: Int(imgRes.height),
                                    rgbWidth: jpeg.width,
                                    rgbHeight: jpeg.height,
                                    rgbJPEG: jpeg.data,
                                    depthWidth: width,
                                    depthHeight: height,
                                    depthMillimeters: depthMM,
                                    confidence: confBytes,
                                    isSmoothedDepth: frame.smoothedSceneDepth != nil,
                                    trackingState: "normal",
                                    exposureDuration: frame.camera.exposureDuration,
                                    exposureOffset: frame.camera.exposureOffset
                                )
                            }
                        }
                    }
                }
            }
            return
        }

        // Fallback when RoomCaptureSession provides LiDAR scene mesh without attaching sceneDepth.
        guard !meshAnchors.isEmpty else { return }
        var points: [SIMD3<Float>] = []
        for mesh in meshAnchors {
            let verts = mesh.geometry.vertices
            guard verts.format == .float3, verts.count > 0 else { continue }
            let step = max(1, verts.count / 240)
            let base = verts.buffer.contents()
            let t = mesh.transform
            for i in stride(from: 0, to: verts.count, by: step) {
                let ptr = base.advanced(by: verts.offset + i * verts.stride).assumingMemoryBound(to: SIMD3<Float>.self)
                let v = ptr.pointee
                let w = t * SIMD4<Float>(v.x, v.y, v.z, 1)
                points.append(SIMD3<Float>(w.x, w.y, w.z))
            }
        }
        if !points.isEmpty { depthAccumulator.ingest(points) }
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
                        let splat = self.splatBuilder.encodePLY()
                        let bundle = self.scanRecorder.encode(
                            planes: self.scan.planes,
                            objects: self.scan.objects,
                            voxelSize: self.splatBuilder.voxelSize,
                            splatCount: self.splatBuilder.count
                        )
                        let sig = self.finalizedSignature()
                        self.keep(.init(scan: self.scan, map: map, splat: splat, scanBundle: bundle, signature: sig))
                    }
                }
            } else { self.keep(.init(scan: self.scan, map: map, signature: self.finalizedSignature())) }
        }
        let cachedBestMap = bestWorldMap
        let cachedBestPoints = bestWorldMapPoints
        session.getCurrentWorldMap { map, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !isAnswered {
                        let chosen: ARWorldMap?
                        if let map {
                            let finalPoints = map.rawFeaturePoints.points.count
                            chosen = (cachedBestMap != nil && cachedBestPoints > finalPoints) ? cachedBestMap : map
                        } else {
                            chosen = cachedBestMap
                        }
                        go(Self.archive(chosen))
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            MainActor.assumeIsolated { go(Self.archive(cachedBestMap)) }
        }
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
        if hint == Self.coaching, next.wallCount >= 2, next.tableCount == 0 {
            hint = Self.tableCoaching
        } else if hint == Self.tableCoaching, next.tableCount > 0 {
            hint = Self.coaching
        }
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
        case .normal: next = (scan.wallCount >= 2 && scan.tableCount == 0) ? Self.tableCoaching : Self.coaching
        @unknown default: next = Self.coaching
        }
        if next != hint { hint = next }
    }

    fileprivate func ended(_ data: CapturedRoomData, _ error: Error?, map: Data?, _ turn: Int) {
        guard self.turn == turn, mayGoOn() else { return }
        // It gave up by itself, too hot or lost. What it has seen until then is still a room.
        if let error, latest == nil || scan.isEmpty { return fail(.failed(error.localizedDescription)) }
        isBuilding = true
        depthTimer?.invalidate()
        depthTimer = nil
        let accumulator = depthAccumulator
        let capturedSplat = splatBuilder
        let capturedRecorder = scanRecorder
        let capturedFlats = Array(flats.values)
        let liveSnapshot = latest.map(Self.scan)
        Task { [weak self] in
            async let beautifiedRoom = try? RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
            async let rawRoom = try? RoomBuilder(options: []).capturedRoom(from: data)
            async let builtSplat: Data? = Task.detached(priority: .userInitiated) {
                capturedSplat.encodePLY()
            }.value
            let (built, raw, splatData) = await (beautifiedRoom, rawRoom, builtSplat)
            guard let self, self.turn == turn, self.mayGoOn() else { return }
            let beautifiedScan = built.map(Self.scan) ?? YapSpaceScan()
            let rawScan = raw.map(Self.scan)
            let basePlanes = !beautifiedScan.planes.isEmpty ? beautifiedScan.planes : (rawScan?.planes ?? liveSnapshot?.planes ?? [])
            let floors = basePlanes.filter { $0.kind == .floor }
            let walls = basePlanes.filter { $0.kind == .wall && $0.part == nil }
            let depthTables = await Task.detached(priority: .userInitiated) {
                accumulator.extractTables(floors: floors, walls: walls)
            }.value
            guard self.turn == turn, self.mayGoOn() else { return }
            let flatTables = Self.scan(capturedFlats).objects.filter { $0.kind == .table }
            let fused = YapSpaceTableFusion.fuse(
                beautified: beautifiedScan,
                raw: rawScan,
                live: liveSnapshot,
                depthTables: depthTables,
                flatTables: flatTables
            )
            let finalScan = fused.isEmpty ? (liveSnapshot ?? YapSpaceScan()) : fused
            let bundleData: Data? = await Task.detached(priority: .userInitiated) {
                capturedRecorder.encode(
                    planes: finalScan.planes,
                    objects: finalScan.objects,
                    voxelSize: capturedSplat.voxelSize,
                    splatCount: capturedSplat.count
                )
            }.value
            guard self.turn == turn, self.mayGoOn() else { return }
            self.keep(.init(scan: finalScan, map: map, splat: splatData, scanBundle: bundleData, signature: self.finalizedSignature()))
        }
    }

    private func finalizedSignature() -> YapSpaceSignature? {
        var sig = signatureBuilder
        if let tokens = YapTraceService.shared.currentPlaceTokens, !tokens.isEmpty {
            sig.mergePlaceTokens(tokens)
        }
        return sig.isEmpty ? nil : sig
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

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard mayGoOn() else { return }
        if phase == .starting, hasPicture { goLive() }
        let now = Date()
        if case .normal = frame.camera.trackingState,
           !isBuilding, !isSamplingSignature,
           signatureBuilder.visualPrints.count < YapSpaceSignature.maxVisualPrints,
           now.timeIntervalSince(lastSignatureSampleAt) >= 0.95 {
            isSamplingSignature = true
            lastSignatureSampleAt = now
            let currentTurn = turn
            YapSpaceVisionMatcher.extractFeaturePrint(from: frame.capturedImage) { [weak self] vec in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.turn == currentTurn else { return }
                        self.isSamplingSignature = false
                        if let vec {
                            self.signatureBuilder.mergeVisualPrint(vec)
                        }
                    }
                }
            }
        }
    }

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
            guard spaces.replace(room.id, with: found.scan, map: found.map, splat: found.splat, scanBundle: found.scanBundle, signature: found.signature) else { return }
            id = room.id
        } else {
            guard let made = spaces.add(found.scan, name: name, map: found.map, splat: found.splat, scanBundle: found.scanBundle, signature: found.signature) else { return }
            id = made.id
        }
        spaces.recordCurrentPlaceIfAuthorized(for: id)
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
                if scanner.phase == .live, !scanner.isBuilding { YapSpaceZoomBar(eye: scanner) }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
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
    @State private var showsSplat = true
    @FocusState private var isNaming: Bool

    private var hasSplat: Bool { found.splat != nil && YapSpaceScene.supportsSplats }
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
                if hasSplat {
                    Button(showsSplat ? "Plan" : "3D Scan") { showsSplat.toggle() }
                        .accessibilityIdentifier("space_found_splat_toggle")
                }
                Button("Scan Again") { leave(again) }.accessibilityIdentifier("space_scan_again")
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .padding(.horizontal, YapEditorialPalette.margin).padding(.top, 8)
        }
        .safeAreaInset(edge: .bottom) { card.padding(.horizontal, 12).padding(.bottom, 8) }
        .onAppear(perform: draw)
        .onChange(of: scheme) { _, _ in draw() }
        .onChange(of: showsSplat) { _, _ in draw() }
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
        stage.setDark(scheme == .dark)
        if showsSplat, let data = found.splat, let cloud = try? YapSplatCloud(ply: data), stage.show(splat: cloud) {
            return
        }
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

/// Fast, off-main-thread Apple Vision feature-print extractor for single-frame Space recognition.
/// Downscales the `CVPixelBuffer` immediately into a compact `CGImage` before returning so ARKit's
/// finite pixel-buffer pool is never retained across async hops.
private enum YapSpaceVisionMatcher {
    private static let queue = DispatchQueue(label: "com.yap.spaces.vision", qos: .userInitiated)
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func extractFeaturePrint(from pixelBuffer: CVPixelBuffer, completion: @escaping @Sendable ([Float]?) -> Void) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return completion(nil) }
        let targetMax: CGFloat = 384
        let scale = min(1.0, targetMax / CGFloat(max(width, height)))
        let ci = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return completion(nil) }
        queue.async {
            completion(computeFeaturePrint(cgImage: cg))
        }
    }

    static func backfillVisualPrints(fromScanBundle data: Data, completion: @escaping @Sendable ([Data]) -> Void) {
        queue.async {
            guard let (manifest, payloadOffset) = try? YapScanCapture.decode(data),
                  !manifest.frames.isEmpty else { return completion([]) }
            let frames = manifest.frames
            let strideStep = max(1, frames.count / 10)
            var sig = YapSpaceSignature()
            for index in stride(from: 0, to: frames.count, by: strideStep) {
                let frame = frames[index]
                let start = payloadOffset + frame.rgbOffset
                let end = start + frame.rgbLength
                guard start >= payloadOffset, end <= data.count else { continue }
                let jpeg = data[start..<end]
                guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                      let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      let vec = computeFeaturePrint(cgImage: cg) else { continue }
                sig.mergeVisualPrint(vec)
                if sig.visualPrints.count >= 8 { break }
            }
            completion(sig.visualPrints)
        }
    }

    private static func computeFeaturePrint(cgImage: CGImage) -> [Float]? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let obs = request.results?.first, obs.elementType == .float, obs.elementCount > 0 else { return nil }
            let raw: [Float] = obs.data.withUnsafeBytes { buf in
                Array(buf.bindMemory(to: Float.self).prefix(obs.elementCount))
            }
            return YapSpaceSignature.unitNormalize(raw)
        } catch {
            return nil
        }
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
                Text("Sample room, no camera").font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.white.opacity(0.6)).padding(.bottom, 108)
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
