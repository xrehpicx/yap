import Observation
import SwiftUI
import UIKit
import YapCore

// The camera's bottom deck, in each of the three housings. All three are wired to the same
// camera: the same two surfaces, the same lens stops from `YapCameraLensPlanner`, the same
// shutter with its ring, Flip and last capture. Only how they are drawn differs. On Scan there is
// no shutter and no lens, and the deck is one row (`YapCameraScanDeck`).
//
// A swipe over the deck goes from one surface to the other, as the two pills on it do.
//
//   Monolith Disc   surface pills, a machined lens dial round the white shutter, the last
//                   capture on its left and Flip on its right
//   TE Composer     a strip of black glass, three pads, a block of lens keys, the
//                   orange shutter, the last capture in a pocket, Flip
//   Alabaster       the lenses on a frosted strip over the picture, surface pills, a
//                   dot-matrix readout, the halo shutter, the last capture, Flip
//
// Those three are the Classic theme, which follows the hardware deck. The other themes
// (`YapCameraThemeID`) have a file each: `YapCameraPlateDeck`, `YapCameraLightMeterDeck`,
// `YapCameraGridDeck`, `YapCameraGlassDeck` and `YapCameraDataBackDeck`. All of them are given the
// state and the actions below and nothing else, and put their faces on the controls in here and
// in `YapCameraThemeKit`, so a tap does the same in every one.
//
// Nothing on them says that the camera is ready: that is what a camera is.
//
// A deck is drawn again when what it shows has changed, and not each time the screen round it is
// (`YapCameraDeckView`). What moves many times a second is not in the state but behind it, the zoom
// (`YapCameraZoomLevel`) and the microphone's level: whatever shows one of those is in a
// `YapCameraZoomed` or a `YapCameraLevels`, and that alone is drawn again.

// MARK: - State

/// The camera's zoom right now, as the device counts it. Apart from the camera: a pinch moves it with
/// every frame of the screen, and only what shows it is drawn again.
@Observable
final class YapCameraZoomLevel: Equatable {
    var raw: CGFloat

    init(_ raw: CGFloat = 1) {
        self.raw = raw
    }

    static func == (one: YapCameraZoomLevel, other: YapCameraZoomLevel) -> Bool { one === other }
}

/// Whatever goes by the zoom: `YapCameraDeckState.rawZoom` and what is worked out from it.
struct YapCameraZoomed<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}

/// The microphone's level, five times a second while Yap is listening. Nothing otherwise.
struct YapCameraLevels<Content: View>: View {
    @ObservedObject private var meter = YapDeckMeter.shared
    @ViewBuilder var content: ([Double]) -> Content

    var body: some View { content(meter.history.levels) }
}

/// Everything a camera deck shows. Made by the camera screen from the camera itself.
struct YapCameraDeckState: Equatable {
    var theme: YapCameraThemeID = .classic
    /// The colours of the theme's housing: the hardware deck itself for Classic.
    var deck: YapDeck
    var surface: YapCameraSurface
    /// Whether the next clip has sound, and whether that is the user's to say.
    var sound: YapClipSound
    /// A clip is being recorded, and when it began, once the camera says it has.
    var isRecording: Bool
    /// It runs without a finger on the shutter.
    var isHandsFree: Bool
    var recordingStartedAt: Date?
    /// A photo is being taken or saved: the shutter is down.
    var isBusy: Bool
    /// There is a camera to work: the shutter, the lenses and Flip do something.
    var isOperable: Bool
    var isBackCamera: Bool
    var lenses: [YapCameraLensOption]
    var zoomSetup: YapCameraZoomSetup
    /// Read inside a `YapCameraZoomed`, or the whole deck goes by it.
    var zoom: YapCameraZoomLevel
    /// The newest photo or clip there is. `nil` under Privacy Lock.
    var last: YapVisualMoment?
    /// Stands in for it on the stage of the theme picker in Settings. Nobody's photo.
    var sampleLast: UIImage?
    /// Where its page grows out of its thumbnail.
    /// The set of thumbnails the last photo's is in, for its page to grow out of.
    var zoomGroup = "last"
    /// One of the decks in the theme picker. Several are there at a time and move, over a picture that
    /// never stands still: whatever would blur that picture for each of them is drawn plain.
    var isOnStage = false
    /// The system's own scanner for several pages can be used here.
    var canScanPages: Bool
    /// Yap is listening: the strip of the sampler shows the microphone's level (`YapCameraLevels`).
    var isListening: Bool
    /// What a clip is recorded as.
    var videoQuality = YapCameraReadout.VideoQuality.hd1080
    /// The looks, for a housing that has them. `nil` without any, and under Privacy Lock.
    var look: YapCameraLookState?
    /// Photos from the library can be brought in now.
    var canImport = true
    var isPrivacyLocked = false
    /// Natural, the shape and the recipe, for a housing that has them. No name under Privacy Lock.
    var craft: YapCameraCraftState?
    /// The deck's width, and the room under it the home indicator needs.
    var width: CGFloat
    var bottomInset: CGFloat

    var rawZoom: Double { Double(zoom.raw) }

    /// `4K`, `HD`.
    var quality: String { videoQuality.rawValue }

    /// `24 mm`, `120 mm`: the lens the zoom is on, and how sharp a clip is while one runs.
    var readout: String {
        // The back camera before it is running, or with one lens and no stops, is on 1×.
        var factor: Double? = isBackCamera ? 1 : nil
        if isBackCamera, !lenses.isEmpty {
            let raw = rawZoom
            // On a stop it is that lens's own focal length; between two it follows the zoom.
            let onStop = lenses.first { abs(raw - $0.rawZoomFactor) <= $0.rawZoomFactor * 0.01 }
            factor = onStop?.displayFactor
                ?? YapCameraLensPlanner.displayFactor(forRawZoom: raw, wideRawFactor: zoomSetup.wideRawFactor)
        }
        return YapCameraReadout.line(displayFactor: factor, isVideo: isRecording, videoQuality: videoQuality)
    }

    var activeLensID: String? {
        zoomSetup.activeLensID(forRawZoom: rawZoom)
    }

    var dial: YapLensDial {
        YapLensDial(options: lenses)
    }

    /// `1×`, `1.4×`: the zoom as it is right now.
    var zoomLabel: String {
        guard isBackCamera else { return "Front" }
        guard !lenses.isEmpty else { return "1×" }
        let factor = YapCameraLensPlanner.displayFactor(forRawZoom: rawZoom, wideRawFactor: zoomSetup.wideRawFactor)
        return YapCameraLensPlanner.formattedZoom(factor, isSelected: true)
    }
}

struct YapCameraDeckActions {
    var shutter: (YapShutterEvent) -> Void
    /// Begins a clip that needs no finger, for VoiceOver.
    var recordHandsFree: () -> Void
    var toggleSound: () -> Void
    var setSurface: (YapCameraSurface) -> Void
    var selectLens: (YapCameraLensOption) -> Void
    /// The lens dial was turned to this zoom, as the device counts it.
    var zoom: (Double) -> Void
    var flip: () -> Void
    var openLast: () -> Void
    /// Several pages of paper, with the system's own scanner.
    var scanPages: () -> Void
    /// The look on or off, the strip of looks, and one look by its day (`nil` is Original).
    var toggleLook: () -> Void = {}
    var chooseLook: () -> Void = {}
    var pickLook: (String?) -> Void = { _ in }
    var importPhotos: () -> Void = {}
    var craft: YapCameraCraftActions?
}

/// A deck that is left as it is while its state is the same.
///
/// It then has the actions of an earlier drawing of the screen. Those find what the screen keeps and
/// observes as it is by now, but what its environment said then: whatever of that they go by is here too.
struct YapCameraDeckView: View, Equatable {
    // A value nobody changes, compared on whichever thread SwiftUI does.
    nonisolated(unsafe) let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    /// Nothing is taken unless Yap is in front.
    nonisolated let scenePhase: ScenePhase

    init(state: YapCameraDeckState, actions: YapCameraDeckActions, scenePhase: ScenePhase = .active) {
        self.state = state
        self.actions = actions
        self.scenePhase = scenePhase
    }

    nonisolated static func == (one: YapCameraDeckView, other: YapCameraDeckView) -> Bool {
        one.state == other.state && one.scenePhase == other.scenePhase
    }

    var body: some View { YapCameraDeck(state: state, actions: actions) }
}

/// The camera's bottom deck in the chosen housing.
struct YapCameraDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    var body: some View {
        Group {
            if state.surface == .scan {
                YapCameraScanDeck(state: state, actions: actions)
            } else {
                switch state.theme {
                case .classic: classic
                case .plate: YapCameraPlateDeck(state: state, actions: actions)
                case .slipstream: YapCameraSlipstreamDeck(state: state, actions: actions)
                case .lightMeter: YapCameraLightMeterDeck(state: state, actions: actions)
                case .limeGrid: YapCameraGridDeck(state: state, actions: actions)
                case .glass: YapCameraGlassDeck(state: state, actions: actions)
                case .dataBack: YapCameraDataBackDeck(state: state, actions: actions)
                }
            }
        }
        .contentShape(Rectangle())
        // The dial, the shutter and the keys have their own touches first.
        .gesture(
            DragGesture(minimumDistance: 24).onEnded { value in
                guard !state.isRecording, abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                let next = state.surface.after(swipe: Double(value.translation.width))
                if next != state.surface { actions.setSurface(next) }
            }
        )
        .yapDeckSurface(state.deck)
        .animation(.easeOut(duration: 0.16), value: state.isRecording)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_deck")
    }

    @ViewBuilder
    private var classic: some View {
        switch state.deck.style {
        case .monolith: YapCameraMonolithDeck(state: state, actions: actions)
        case .teComposer: YapCameraTEDeck(state: state, actions: actions)
        case .alabaster: YapCameraAlabasterDeck(state: state, actions: actions)
        }
    }
}

// MARK: - Shared Pieces

/// How long the clip has been recording, counted from when it began.
struct YapCameraClipClock<Content: View>: View {
    let since: Date?
    @ViewBuilder var content: (String) -> Content

    var body: some View {
        TimelineView(.periodic(from: since ?? .now, by: 0.5)) { context in
            content(YapCameraReadout.clock(since.map { context.date.timeIntervalSince($0) } ?? 0))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording")
        .accessibilityIdentifier("camera_clip_clock")
    }
}

/// The shutter, whatever it looks like: a tap, a hold, and a slide up while it holds. Round it
/// is the ring that fills as a clip runs, and on the ring, before one does, whether it will have
/// sound.
struct YapCameraShutter<Label: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    /// The ring's width across, from the middle of its line.
    let ring: CGFloat
    /// Off on a housing that has the switch for a clip's sound somewhere else.
    var showsSound = true
    @ViewBuilder var label: Label

    /// The finger is down. iOS sets it back however the touch ends, also when it is taken away
    /// and `onEnded` never comes.
    @GestureState private var isDown = false
    /// The camera has been told so, and not yet that it is over.
    @State private var hasBegun = false

    var body: some View {
        label
            .scaleEffect(isDown ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: isDown)
            .overlay { YapCameraClipRing(state: state, diameter: ring) }
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDown) { _, isDown, _ in isDown = true }
                    .onChanged { value in
                        if !hasBegun {
                            hasBegun = true
                            actions.shutter(.began)
                        }
                        actions.shutter(.moved(up: -Double(value.translation.height)))
                    }
                    .onEnded { _ in
                        guard hasBegun else { return }
                        hasBegun = false
                        actions.shutter(.ended)
                    }
            )
            .onChange(of: isDown) { _, isDown in
                guard !isDown else { return }
                // Lifted, `onEnded` has been or is about to be called. Taken away, it never is.
                Task { @MainActor in
                    guard hasBegun else { return }
                    hasBegun = false
                    actions.shutter(.cancelled)
                }
            }
            .allowsHitTesting(state.isOperable)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(state.isRecording ? "Stop Recording" : "Take Photo")
            .accessibilityHint(state.isRecording ? "" : "Touch and hold for a clip")
            .accessibilityAction {
                actions.shutter(.began)
                actions.shutter(.ended)
            }
            .accessibilityAction(named: "Record Clip") {
                if !state.isRecording { actions.recordHandsFree() }
            }
            .accessibilityRemoveTraits(state.isOperable ? [] : .isButton)
            .accessibilityIdentifier("camera_shutter_button")
            .overlay {
                // On the ring, low on the right: over it are the lenses of the dial, and the way
                // the finger goes to lock a clip.
                if showsSound {
                    YapCameraSoundKey(state: state, action: actions.toggleSound)
                        .offset(x: ring / 2 * 0.74, y: ring / 2 * 0.74)
                }
            }
    }
}

/// The ring round the shutter. It fills over the longest a clip runs, and is not there otherwise.
private struct YapCameraClipRing: View {
    let state: YapCameraDeckState
    let diameter: CGFloat

    var body: some View {
        ZStack {
            if state.isRecording {
                Circle().stroke(Color.white.opacity(state.deck.dark ? 0.2 : 0.55), lineWidth: 4)
                TimelineView(.animation(minimumInterval: 1 / 20)) { context in
                    let seconds = state.recordingStartedAt.map { context.date.timeIntervalSince($0) } ?? 0
                    Circle()
                        .trim(from: 0, to: min(1, max(0.004, seconds / YapClipAudio.maximumSeconds)))
                        .stroke(YapDeckInk.red, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
        }
        .frame(width: diameter, height: diameter)
        .transition(.opacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Sound or Silent, said before a clip begins and not found out afterwards. A tap changes it.
/// While a meeting or Ambient has the microphone it is Silent, and a tap says why.
private struct YapCameraSoundKey: View {
    let state: YapCameraDeckState
    let action: () -> Void

    var body: some View {
        YapCameraSoundSwitch(state: state, action: action) {
            Image(systemName: state.sound.symbolName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(state.sound.hasSound ? Color.black : Color.white)
                .frame(width: 26, height: 26)
                .background(state.sound.hasSound ? Color.white : Color.black.opacity(0.86), in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                .padding(9)
                .contentShape(Circle())
        }
    }
}

/// The switch for a clip's sound, whatever it looks like.
struct YapCameraSoundSwitch<Face: View>: View {
    let state: YapCameraDeckState
    let action: () -> Void
    @ViewBuilder var face: Face

    var body: some View {
        Button(action: action) { face }
        .buttonStyle(YapDeckPressStyle())
        .disabled(!state.isOperable)
        // Settled once a clip runs, and still said.
        .allowsHitTesting(!state.isRecording)
        .accessibilityLabel("Clip Sound")
        .accessibilityValue(state.sound.title)
        .accessibilityHint(state.sound.label ?? "Switches sound for clips")
        .accessibilityIdentifier("camera_clip_sound")
    }
}

/// Capture, Scan and the system's page scanner, as the housings put them side by side.
struct YapCameraSurfaceKeys<Key: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    var spacing: CGFloat = 6
    /// A key's face: its title, its symbol, and whether it is the surface shown.
    @ViewBuilder var key: (String, String, Bool) -> Key

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(YapCameraSurface.allCases) { surface in
                YapCameraSurfaceKey(state: state, actions: actions, surface: surface) { isSelected in
                    key(surface.title, surface.symbolName, isSelected)
                }
            }
            if state.canScanPages {
                YapCameraPagesKey(state: state, actions: actions) {
                    key("Pages", "doc.viewfinder", false)
                }
            }
        }
    }
}

/// Snap or Scan.
struct YapCameraSurfaceKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let surface: YapCameraSurface
    @ViewBuilder var face: (Bool) -> Face

    var body: some View {
        let isSelected = surface == state.surface
        Button {
            actions.setSurface(surface)
        } label: {
            face(isSelected)
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(state.isRecording)
        .accessibilityLabel(surface.title)
        .accessibilityHint(surface == .capture ? "Takes photos and clips" : "Reads text and codes, and keeps nothing")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("camera_surface_\(surface.rawValue)")
    }
}

/// The system's page scanner. For where it can be used: `canScanPages`.
struct YapCameraPagesKey<Face: View>: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    @ViewBuilder var face: Face

    var body: some View {
        Button(action: actions.scanPages) { face }
            .buttonStyle(YapDeckPressStyle())
            .disabled(state.isRecording)
            .accessibilityLabel("Scan Pages")
            .accessibilityHint("Scans several pages of paper")
            .accessibilityIdentifier("camera_scan_pages")
    }
}

/// The last photo or clip taken, as a button that opens it. Empty until there is one.
struct YapCameraLastCapture<Shape: InsettableShape>: View {
    let state: YapCameraDeckState
    let action: () -> Void
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat
    let shape: Shape
    /// How far past the picture a touch still counts, for one smaller than 44 points. It takes no
    /// room, and the photo's page still grows out of the picture alone.
    var touchOutset = EdgeInsets()

    var body: some View {
        if let last = state.last {
            Button(action: action) {
                ZStack {
                    if last.isLocked {
                        // Never the thumbnail, which would still have the photo it was decoded for.
                        YapLockedMomentFace(moment: last, glyph: 13)
                            .frame(width: width, height: height)
                            .transition(.identity)
                    } else {
                        YapDeckVisualThumb(moment: last, width: width, height: height, radius: radius, showsDuration: false)
                            // Another photo, or this one with blocks, is another thumbnail.
                            .id(last.imageFilename)
                            .transition(.identity)
                    }
                }
                .clipShape(shape)
                .modifier(YapCameraZoomSource(id: last.id, group: state.zoomGroup, radius: radius, isOnStage: state.isOnStage))
                .contentShape(shape)
                .padding(touchOutset)
                .contentShape(touchOutset == EdgeInsets() ? AnyShape(shape) : AnyShape(Rectangle()))
            }
            .buttonStyle(YapDeckPressStyle())
            .padding(EdgeInsets(
                top: -touchOutset.top, leading: -touchOutset.leading, bottom: -touchOutset.bottom, trailing: -touchOutset.trailing))
            .transition(.identity)
            .accessibilityLabel(last.isVideo ? "Last Clip" : "Last Photo")
            .accessibilityHint("Shows it, with its words, Redact, Lock and Delete")
            .accessibilityIdentifier("camera_last_capture")
        } else if let sample = state.sampleLast {
            Image(uiImage: sample)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipShape(shape)
                .accessibilityHidden(true)
        } else {
            shape
                .fill(state.deck.dark ? Color.white.opacity(0.05) : Color.black.opacity(0.06))
                .frame(width: width, height: height)
                .overlay(
                    Image(systemName: "photo")
                        .font(.system(size: min(width, height) * 0.3, weight: .medium))
                        .foregroundStyle(state.deck.engrave.opacity(0.7))
                )
                .accessibilityHidden(true)
        }
    }
}

/// Where the page of the last capture grows out of. On the stage nothing opens, and a UIKit view cannot
/// be a part of the one picture a housing is there.
private struct YapCameraZoomSource: ViewModifier {
    let id: UUID
    let group: String
    let radius: CGFloat
    let isOnStage: Bool

    func body(content: Content) -> some View {
        if isOnStage {
            content
        } else {
            content.yapMediaZoomSource(id, group: group, cornerRadius: radius)
        }
    }
}

extension View {
    func yapCameraLens(_ option: YapCameraLensOption, isActive: Bool, value: String) -> some View {
        accessibilityLabel("\(option.label) times zoom")
            .accessibilityValue(isActive ? value : "")
            .accessibilityAddTraits(isActive ? [.isSelected] : [])
            .accessibilityIdentifier("camera_lens_\(option.label)")
    }
}

// MARK: - Scan

/// The deck on Scan, in any housing: the surfaces, and the last capture. What was tapped has a
/// tray of its own over it (`YapScanSurfaceView`).
private struct YapCameraScanDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private var d: YapDeck { state.deck }

    var body: some View {
        HStack(spacing: 14) {
            YapCameraSurfaceKeys(state: state, actions: actions) { title, _, isSelected in
                YapCameraPill(deck: d, title: title, isSelected: isSelected)
            }
            YapCameraLastCapture(state: state, action: actions.openLast, width: 40, height: 40, radius: 20, shape: Circle())
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, state.bottomInset + 8)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .fill(d.chassis)
                .shadow(color: .black.opacity(0.45), radius: 14, y: -4)
                .ignoresSafeArea(.container, edges: .bottom)
        )
    }
}

/// A recessed pill, the one in use with its lamp lit.
private struct YapCameraPill: View {
    let deck: YapDeck
    let title: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 5) {
            if isSelected {
                YapDeckLED(deck: deck, size: 4.5)
            }
            YapDeckLegend(title, size: 12, color: isSelected ? deck.ink : deck.engrave, fitted: true)
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity)
        .frame(height: 32)
        .background(
            Capsule().fill(
                LinearGradient(colors: [deck.keyTop, deck.keyBottom], startPoint: .top, endPoint: .bottom))
                .padding(2)
                .background(Capsule().fill(deck.well))
        )
        .overlay(
            Capsule().strokeBorder(
                LinearGradient(colors: [Color.black.opacity(0.7), Color.white.opacity(0.1)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
        )
        // Tall enough for a finger, drawn as slim as the pill is.
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .padding(.vertical, -7)
    }
}

// MARK: - C · Monolith Disc

private struct YapCameraMonolithDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private var d: YapDeck { state.deck }

    var body: some View {
        // The dial gives way before the columns beside it do, on a narrower iPhone.
        let column: CGFloat = 84
        let dialSize = min(176, max(132, state.width - 28 - column * 2 - 8))
        VStack(spacing: 0) {
            surfacePills
            ZStack {
                HStack(alignment: .center) {
                    ZStack {
                        Circle().fill(d.well).frame(width: 62, height: 62)
                            .overlay(
                                Circle().strokeBorder(
                                    LinearGradient(colors: [Color.black.opacity(0.7), Color.white.opacity(0.1)], startPoint: .top, endPoint: .bottom),
                                    lineWidth: 1)
                            )
                        YapCameraLastCapture(
                            state: state, action: actions.openLast, width: 52, height: 52, radius: 26, shape: Circle()
                        )
                    }
                    .frame(width: column)
                    Spacer(minLength: 0)
                    YapDeckRoundKey(
                        deck: d,
                        key: YapDeckKey(
                            id: "camera_flip_button", label: "", symbol: "arrow.triangle.2.circlepath",
                            tint: state.isBackCamera ? nil : YapDeckInk.orange,
                            isEnabled: state.isOperable && !state.isRecording,
                            accessibilityLabel: state.isBackCamera ? "Switch to Front Camera" : "Switch to Back Camera",
                            action: actions.flip
                        ),
                        size: 52
                    )
                    .frame(width: column)
                }
                YapCameraLensDial(state: state, actions: actions, size: dialSize)
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, state.bottomInset + 6)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .fill(d.chassis)
                .overlay(
                    UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.16), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.2)),
                            lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.55), radius: 14, y: -4)
                .ignoresSafeArea(.container, edges: .bottom)
        )
    }

    private var surfacePills: some View {
        YapCameraSurfaceKeys(state: state, actions: actions) { title, _, isSelected in
            YapCameraPill(deck: d, title: title, isSelected: isSelected)
        }
    }
}

/// The shutter dial: every lens engraved round its upper half, an orange index that says
/// where the zoom is, and the white hub in its middle that is the shutter.
///
/// A touch on a lens goes to it. A finger going round the dial turns the index with it,
/// zooming between the lenses, with a click as it passes each one; let go near a lens and
/// the index settles on it.
private struct YapCameraLensDial: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let size: CGFloat

    /// Where the index has been turned to, while a finger is turning it.
    @State private var turnedTo: Double?
    @State private var drag: YapRotaryDrag?
    @State private var indexAtStart: Double = 0
    @State private var touchAngle: Double = 0
    @State private var hasTurned = false
    @State private var isIgnoring = false
    @State private var click = UIImpactFeedbackGenerator(style: .light)

    private var d: YapDeck { state.deck }

    /// A finger has to turn this far before it is a turn and not a touch.
    private static let turnThreshold = 3.0

    var body: some View {
        disc
            .overlay { YapCameraZoomed { face } }
            .overlay { shutter }
            .opacity(state.isOperable ? 1 : 0.55)
            .onChange(of: state.lenses) { _, _ in
                turnedTo = nil
            }
    }

    /// What stands still under the engraving.
    private var disc: some View {
        let r = size / 2
        return ZStack {
            Circle().fill(Color.black)
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(colors: [Color.black, Color.white.opacity(0.16)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1.25)
                )
            Circle()
                .fill(LinearGradient(colors: [Color(hex: 0x2B2B2C), Color(hex: 0x1A1A1B)], startPoint: .top, endPoint: .bottom))
                .padding(4)
                .overlay(
                    Circle()
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.18), Color.white.opacity(0.02)], startPoint: .top, endPoint: .bottom),
                            lineWidth: 1)
                        .padding(4)
                )
            Canvas { ctx, canvas in
                let face = YapDeckDial(ctx: ctx, centre: CGPoint(x: canvas.width / 2, y: canvas.height / 2))
                // The knurled edge: fine cuts all the way round.
                for i in 0..<180 {
                    face.tick(Double(i) * 2, from: r - 5.5, to: r - 2.5, Color.white.opacity(i % 2 == 0 ? 0.13 : 0.05), width: 0.8)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var face: some View {
        let dial = state.dial
        let r = size / 2
        let index = turnedTo ?? dial.angle(forRawZoom: state.rawZoom)
        let activeID = state.activeLensID
        return ZStack {
            Canvas { ctx, canvas in
                let face = YapDeckDial(ctx: ctx, centre: CGPoint(x: canvas.width / 2, y: canvas.height / 2))
                for i in 0..<90 {
                    let a = Double(i) * 4 - 178
                    let near = dial.stops.contains { abs($0.angle - a) < 2.1 }
                    // The lens under the index has the orange index instead of a white stop.
                    if abs(index - a) < 2.1 { continue }
                    face.tick(a, from: r - (near ? 15 : 11), to: r - 7, Color.white.opacity(near ? 0.85 : 0.2), width: near ? 1.4 : 1)
                }
                if !dial.isEmpty {
                    face.tick(index, from: r - 19, to: r - 5, YapDeckInk.orange, width: 2.2)
                }
            }
            ForEach(dial.stops) { stop in
                let a = (stop.angle - 90) * .pi / 180
                Text(stop.label)
                    .font(.deckMono(9.5, .semibold))
                    .foregroundStyle(stop.id == activeID ? YapDeckInk.orange : d.engrave)
                    .fixedSize()
                    .offset(x: (r - 28) * CGFloat(cos(a)), y: (r - 28) * CGFloat(sin(a)))
                    .accessibilityHidden(true)
            }
            YapDeckLegend(state.readout, size: 11, color: d.engrave)
                .offset(y: r - 26)
                .accessibilityHidden(true)
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(turning(dial))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Lens")
        .accessibilityValue("\(state.zoomLabel), \(state.readout)")
        .accessibilityAdjustableAction { direction in
            step(direction == .increment ? 1 : -1)
        }
        .accessibilityIdentifier("camera_lens_dial")
        .overlay { lensTargets(dial, radius: r) }
    }

    private var shutter: some View {
        let well = size * 80 / 170
        let hub = size * 66 / 170
        return ZStack {
            Circle().fill(Color.black).frame(width: well, height: well)
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(colors: [Color.black, Color.white.opacity(0.18)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
                )
            YapCameraShutter(state: state, actions: actions, ring: well - 3) {
                ZStack {
                    Circle()
                        .fill(RadialGradient(colors: [Color.white, Color(hex: 0xE6E6E2)], center: .center, startRadius: 6, endRadius: hub * 0.55))
                        .frame(width: hub, height: hub)
                        .shadow(color: Color.white.opacity(0.36), radius: 12)
                        .scaleEffect(state.isBusy ? 0.9 : 1)
                    if state.isRecording {
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .fill(LinearGradient(colors: [Color(red: 1, green: 0.3, blue: 0.27), YapDeckInk.red], startPoint: .top, endPoint: .bottom))
                            .frame(width: hub * 0.35, height: hub * 0.35)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .frame(width: well, height: well)
                .contentShape(Circle())
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: state.isRecording)
        .animation(.easeOut(duration: 0.12), value: state.isBusy)
    }

    /// Each lens as something VoiceOver and a test can find and press. A touch there is
    /// the dial's own: these take none, so a finger can still start a turn on a lens.
    private func lensTargets(_ dial: YapLensDial, radius r: CGFloat) -> some View {
        ZStack {
            ForEach(Array(zip(dial.stops, state.lenses)), id: \.0.id) { stop, option in
                let a = (stop.angle - 90) * .pi / 180
                Color.clear
                    .frame(width: 30, height: 30)
                    .offset(x: (r - 24) * CGFloat(cos(a)), y: (r - 24) * CGFloat(sin(a)))
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction {
                        select(option)
                    }
                    .yapCameraLens(option, isActive: option.id == state.activeLensID, value: state.zoomLabel)
            }
        }
    }

    private func turning(_ dial: YapLensDial) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard state.isOperable, !dial.isEmpty, !isIgnoring else { return }
                let centre = Double(size) / 2
                let x = Double(value.location.x)
                let y = Double(value.location.y)
                let angle = YapRotary.angle(x: x, y: y, centreX: centre, centreY: centre)
                guard var current = drag else {
                    // The middle is the shutter's.
                    let reach = YapRotary.distance(x: x, y: y, centreX: centre, centreY: centre)
                    guard reach > centre * 0.5, reach <= centre + 10 else {
                        isIgnoring = true
                        return
                    }
                    drag = YapRotaryDrag(startAngle: angle)
                    touchAngle = angle
                    indexAtStart = dial.angle(forRawZoom: state.rawZoom)
                    hasTurned = false
                    click.prepare()
                    return
                }
                current.move(to: angle)
                drag = current
                guard hasTurned || abs(current.turned) > Self.turnThreshold else { return }
                hasTurned = true
                let previous = turnedTo ?? indexAtStart
                let next = dial.clamped(indexAtStart + current.turned)
                guard next != previous else { return }
                if dial.detent(from: previous, to: next) != nil {
                    // A lens went under the index.
                    click.impactOccurred()
                    click.prepare()
                }
                turnedTo = next
                actions.zoom(dial.rawZoom(forAngle: next))
            }
            .onEnded { _ in
                defer {
                    drag = nil
                    isIgnoring = false
                    hasTurned = false
                    turnedTo = nil
                }
                guard state.isOperable, !dial.isEmpty, !isIgnoring, drag != nil else { return }
                if hasTurned {
                    // Let go close to a lens: the index settles on it.
                    if let angle = turnedTo, let stop = dial.stop(near: angle, tolerance: YapLensDial.snapTolerance),
                       let option = state.lenses.first(where: { $0.id == stop.id }) {
                        actions.selectLens(option)
                    }
                } else if let stop = dial.stop(near: YapRotary.signed(touchAngle), tolerance: YapLensDial.standardSpacing / 2),
                          let option = state.lenses.first(where: { $0.id == stop.id }) {
                    // A touch on a lens goes to it.
                    select(option)
                }
            }
    }

    private func select(_ option: YapCameraLensOption) {
        guard state.isOperable else { return }
        click.impactOccurred()
        actions.selectLens(option)
    }

    /// One lens on or back, for VoiceOver's swipe up and down.
    private func step(_ by: Int) {
        guard let index = state.lenses.firstIndex(where: { $0.id == state.activeLensID }) else { return }
        let next = index + by
        guard state.lenses.indices.contains(next) else { return }
        select(state.lenses[next])
    }
}

// MARK: - A · TE Composer

private struct YapCameraTEDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private var d: YapDeck { state.deck }

    var body: some View {
        VStack(spacing: 0) {
            YapDeckOLED(radius: 9) {
                HStack(spacing: 8) {
                    if state.isRecording {
                        YapCameraClipClock(since: state.recordingStartedAt) { clock in
                            HStack(spacing: 7) {
                                YapDeckLED(deck: d, color: YapDeckInk.red)
                                YapDeckLegend(clock, size: 13, color: YapDeckInk.glass)
                            }
                        }
                    } else {
                        YapCameraZoomed { YapDeckLegend(state.zoomLabel, size: 13, color: YapDeckInk.glass) }
                            .accessibilityHidden(true)
                    }
                    if state.isListening {
                        YapCameraLevels { levels in
                            YapDeckLevelBars(levels: levels, color: YapDeckInk.glass, barWidth: 1.5, gap: 1.5)
                        }
                        .frame(height: 14)
                    } else {
                        Spacer(minLength: 0)
                    }
                    YapCameraZoomed {
                        YapDeckLegend(state.readout, size: 13, color: YapDeckInk.glass.opacity(0.6), weight: .regular)
                            .accessibilityIdentifier("camera_readout")
                    }
                }
                .padding(.horizontal, 13)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 36)
            YapCameraSurfaceKeys(state: state, actions: actions) { title, symbol, isSelected in
                VStack(spacing: 4) {
                    smallKey(on: isSelected) {
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected ? YapDeckInk.keyInkDark : d.keyInk)
                    }
                    .frame(height: 40)
                    YapDeckLegend(title, size: 11.5, color: isSelected ? d.ink : d.engrave, fitted: true)
                }
                .contentShape(Rectangle())
            }
            .padding(.top, 10)
            ZStack {
                HStack(alignment: .center) {
                    YapCameraZoomed { lensKeys }
                    Spacer(minLength: 0)
                    VStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(d.well)
                            YapCameraLastCapture(
                                state: state, action: actions.openLast, width: 84, height: 38, radius: 3,
                                shape: RoundedRectangle(cornerRadius: 3, style: .continuous)
                            )
                        }
                        .frame(width: 92, height: 46)
                        Button(action: actions.flip) {
                            smallKey(on: !state.isBackCamera) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(state.isBackCamera ? d.keyInk : YapDeckInk.keyInkDark)
                            }
                            .frame(width: 92, height: 38)
                        }
                        .buttonStyle(YapDeckPressStyle())
                        .disabled(!state.isOperable || state.isRecording)
                        .accessibilityLabel(state.isBackCamera ? "Switch to Front Camera" : "Switch to Back Camera")
                        .accessibilityIdentifier("camera_flip_button")
                    }
                }
                shutter
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, state.bottomInset + 8)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20, style: .continuous)
                .fill(d.chassis)
                .overlay(alignment: .top) {
                    UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20, style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.2), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.2)),
                            lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.5), radius: 14, y: -4)
                .ignoresSafeArea(.container, edges: .bottom)
        )
    }

    /// The lenses as a block of small keys, the one in use in ivory. The front camera has
    /// none, and the block says so.
    @ViewBuilder
    private var lensKeys: some View {
        let activeID = state.activeLensID
        let perRow = state.lenses.count > 4 ? 3 : 2
        let keyWidth: CGFloat = perRow == 3 ? 34 : 42
        if state.lenses.isEmpty {
            smallKey(on: false) {
                YapDeckLegend(state.zoomLabel, size: 12, color: d.engrave)
            }
            .frame(width: 92, height: 40)
            .accessibilityHidden(true)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(stride(from: 0, to: state.lenses.count, by: perRow)), id: \.self) { start in
                    HStack(spacing: perRow == 3 ? 5 : 8) {
                        ForEach(state.lenses[start..<min(start + perRow, state.lenses.count)]) { option in
                            let isActive = option.id == activeID
                            Button {
                                YapHaptics.light()
                                actions.selectLens(option)
                            } label: {
                                smallKey(on: isActive) {
                                    Text(isActive ? state.zoomLabel : option.label + "×")
                                        .font(.deckMono(perRow == 3 ? 10 : 11.5, .semibold))
                                        .minimumScaleFactor(0.7)
                                        .lineLimit(1)
                                        .foregroundStyle(isActive ? YapDeckInk.keyInkDark : d.keyInk)
                                        .padding(.horizontal, 4)
                                }
                                .frame(width: keyWidth, height: 40)
                            }
                            .buttonStyle(YapDeckPressStyle())
                            .disabled(!state.isOperable)
                            .yapCameraLens(option, isActive: isActive, value: state.zoomLabel)
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("camera_lens_picker")
        }
    }

    private func smallKey<Content: View>(on: Bool, @ViewBuilder _ content: () -> Content) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(d.well)
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: on ? [Color(hex: 0xF3F0E8), Color(hex: 0xDEDAD0)] : [d.keyTop, d.keyBottom],
                        startPoint: .top, endPoint: .bottom)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(on ? 0.9 : 0.2), Color.white.opacity(0)], startPoint: .top, endPoint: .center),
                            lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.6), radius: 1.2, y: 1.6)
                .padding(3)
            content()
        }
    }

    /// The one orange control: round, like the sampler's orange knob. A white square
    /// while a clip is recording.
    private var shutter: some View {
        Group {
            YapCameraShutter(state: state, actions: actions, ring: 85) {
                ZStack {
                    Circle().fill(d.well).frame(width: 90, height: 90)
                        .overlay(
                            Circle().strokeBorder(
                                LinearGradient(colors: [Color.black.opacity(0.8), Color.white.opacity(0.14)], startPoint: .top, endPoint: .bottom),
                                lineWidth: 1)
                        )
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 1, green: 0.47, blue: 0.24), Color(red: 0.9, green: 0.28, blue: 0.07)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 80, height: 80)
                        .overlay(
                            Circle().strokeBorder(
                                LinearGradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0)], startPoint: .top, endPoint: .center),
                                lineWidth: 1.25)
                        )
                        .shadow(color: .black.opacity(0.6), radius: 3, y: 3)
                        .scaleEffect(state.isBusy ? 0.93 : 1)
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 0.93, green: 0.32, blue: 0.1), Color(red: 1, green: 0.45, blue: 0.22)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 52, height: 52)
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                    if state.isRecording {
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(Color.white)
                            .frame(width: 20, height: 20)
                            .shadow(color: .black.opacity(0.25), radius: 1, y: 1)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .contentShape(Circle())
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.8), value: state.isRecording)
            .animation(.easeOut(duration: 0.12), value: state.isBusy)
        }
    }
}

// MARK: - B · Alabaster

private struct YapCameraAlabasterDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private var d: YapDeck { state.deck }

    var body: some View {
        VStack(spacing: 10) {
            if !state.lenses.isEmpty {
                YapCameraZoomed { lensCapsule }
            }
            VStack(spacing: 0) {
                surfacePills
                ZStack {
                    HStack(alignment: .center) {
                        Group {
                            if state.isRecording {
                                YapCameraClipClock(since: state.recordingStartedAt) { clock in
                                    YapDeckRecessedPill(text: clock, lamp: YapDeckInk.red)
                                }
                            } else {
                                // One thing: how sharp a clip will be, or the lens a photo is
                                // taken with.
                                YapCameraZoomed {
                                    YapDeckRecessedPill(text: state.readout.components(separatedBy: " · ").last ?? state.readout)
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel(state.readout)
                                        .accessibilityIdentifier("camera_readout")
                                }
                            }
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 10) {
                            YapCameraLastCapture(
                                state: state, action: actions.openLast, width: 48, height: 48, radius: 24, shape: Circle()
                            )
                            .overlay(Circle().strokeBorder(Color.white, lineWidth: 2).allowsHitTesting(false))
                            .shadow(color: .black.opacity(0.2), radius: 2, y: 2)
                            Button(action: actions.flip) {
                                Circle()
                                    .fill(LinearGradient(colors: [Color.white, Color(hex: 0xE9E9E7)], startPoint: .top, endPoint: .bottom))
                                    .frame(width: 48, height: 48)
                                    .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75))
                                    .shadow(color: .black.opacity(0.2), radius: 2.5, y: 2)
                                    .overlay(
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundStyle(state.isBackCamera ? d.ink : YapDeckInk.orangeDeep)
                                    )
                            }
                            .buttonStyle(YapDeckPressStyle())
                            .disabled(!state.isOperable || state.isRecording)
                            .accessibilityLabel(state.isBackCamera ? "Switch to Front Camera" : "Switch to Back Camera")
                            .accessibilityIdentifier("camera_flip_button")
                        }
                    }
                    shutter
                }
                .padding(.top, 14)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, state.bottomInset + 8)
            .yapCameraFlat(isOn: state.isOnStage)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30, style: .continuous)
                    .fill(state.isOnStage ? AnyShapeStyle(Color(hex: 0xE4E4E2)) : AnyShapeStyle(.regularMaterial))
                    .overlay(
                        UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30, style: .continuous)
                            .fill(LinearGradient(colors: [Color.white.opacity(0.78), Color(hex: 0xEDEDEB).opacity(0.86)], startPoint: .top, endPoint: .bottom))
                    )
                    .overlay(
                        UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.9), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 16, y: -4)
                    .ignoresSafeArea(.container, edges: .bottom)
            )
        }
    }

    private var surfacePills: some View {
        YapCameraSurfaceKeys(state: state, actions: actions) { title, _, isSelected in
            Text(title)
                .font(.deckUI(13, .semibold))
                .foregroundStyle(isSelected ? Color.white : d.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(
                    Capsule().fill(
                        isSelected
                            ? LinearGradient(colors: [Color(hex: 0x2C2C2C), Color(hex: 0x111111)], startPoint: .top, endPoint: .bottom)
                            : LinearGradient(colors: [Color.white, Color(hex: 0xEDEDEB)], startPoint: .top, endPoint: .bottom))
                )
                .overlay(Capsule().strokeBorder(Color.black.opacity(0.1), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.1), radius: 1.5, y: 1)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .padding(.vertical, -6)
        }
    }

    /// The lenses on a frosted strip over the picture, the one in use on black.
    private var lensCapsule: some View {
        let activeID = state.activeLensID
        return HStack(spacing: 4) {
            ForEach(state.lenses) { option in
                let isActive = option.id == activeID
                Button {
                    YapHaptics.light()
                    actions.selectLens(option)
                } label: {
                    Text(isActive ? state.zoomLabel : option.label + "×")
                        .font(.deckMono(isActive ? 12.5 : 11.5, .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(isActive ? Color.white : d.ink)
                        .frame(width: 42, height: 34)
                        .background {
                            if isActive { Capsule().fill(Color(hex: 0x151515)) }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(YapDeckPressStyle())
                .disabled(!state.isOperable)
                .padding(.vertical, -5)
                .yapCameraLens(option, isActive: isActive, value: state.zoomLabel)
            }
        }
        .padding(4)
        .background(state.isOnStage ? AnyShapeStyle(Color(hex: 0xE4E4E2).opacity(0.9)) : AnyShapeStyle(.regularMaterial), in: Capsule())
        .background(Color.white.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.8), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_lens_picker")
    }

    /// A white ring lit from its rim, and the red square that means it is recording.
    private var shutter: some View {
        YapCameraShutter(state: state, actions: actions, ring: 84) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color(hex: 0xC9CAC8), Color(hex: 0xE9E9E7)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 88, height: 88)
                    .shadow(color: .black.opacity(0.22), radius: 6, y: 5)
                Circle()
                    .fill(LinearGradient(colors: [Color.white, Color(hex: 0xF3F3F1)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 80, height: 80)
                    .overlay(Circle().strokeBorder(Color.white, lineWidth: 2.5).shadow(color: .white, radius: 4))
                    .scaleEffect(state.isBusy ? 0.93 : 1)
                Circle()
                    .strokeBorder(Color.black.opacity(0.1), lineWidth: 0.75)
                    .frame(width: 58, height: 58)
                if state.isRecording {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 1, green: 0.3, blue: 0.27), YapDeckInk.red], startPoint: .top, endPoint: .bottom))
                        .frame(width: 28, height: 28)
                        .shadow(color: YapDeckInk.red.opacity(0.55), radius: 5)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .contentShape(Circle())
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: state.isRecording)
        .animation(.easeOut(duration: 0.12), value: state.isBusy)
    }
}
