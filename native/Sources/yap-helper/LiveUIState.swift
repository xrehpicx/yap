import AppKit
import Combine
import SwiftUI

// MARK: - State that changes while the window is open

/// The running meeting's clock (1 Hz). Kept off `AppStore`, whose observers are every mounted tab.
final class MeetingClockModel: ObservableObject {
    @Published fileprivate(set) var elapsedSeconds: Double = 0
}

/// The running meeting's preview transcript, which grows every second or two.
final class LiveTranscriptModel: ObservableObject {
    @Published fileprivate(set) var segments: [MeetingSegment] = []
}

/// The notes of the running meeting, or of the saved one that is open: one change per keystroke.
final class LiveNotesModel: ObservableObject {
    @Published fileprivate(set) var text = ""
}

/// What Ambient is doing. Changes every time someone near the Mac starts or stops talking.
final class AmbientStatusModel: ObservableObject {
    @Published fileprivate(set) var snapshot = AmbientRecordingController.Snapshot()
}

/// The five-second voice check, whose level meter moves twelve times a second.
final class QuickVoiceCheckModel: ObservableObject {
    @Published fileprivate(set) var state: NearbyAmbientQuickVoiceCheckState = .choose
}

/// Whether the main window can be seen and has focus. Changes on every app switch.
final class WindowPresenceModel: ObservableObject {
    @Published fileprivate(set) var isOnScreen = true
    /// Not published: no view draws from it (`controlActiveState` is what views read).
    fileprivate(set) var isKey = true
}

/// Bumped when the model files on disk may have changed. Only Settings reads it.
final class ModelCacheModel: ObservableObject {
    @Published fileprivate(set) var stamp = 0
}

/// The parts of the app's state that change while nobody touches the window. Each is its own
/// observable, so a change redraws the views that show it and nothing else. `AppStore` keeps
/// plain accessors under the old names: reading one of those does not subscribe a view, so a
/// view that shows the value must observe the model itself (see `ObservedLeaf`).
final class LiveUIState {
    let meetingClock = MeetingClockModel()
    let transcript = LiveTranscriptModel()
    let notes = LiveNotesModel()
    let savedNotes = LiveNotesModel()
    let ambient = AmbientStatusModel()
    let voiceCheck = QuickVoiceCheckModel()
    let window = WindowPresenceModel()
    let modelCache = ModelCacheModel()
}

extension AppStore {
    var meetingElapsedSeconds: Double {
        get { live.meetingClock.elapsedSeconds }
        set { if live.meetingClock.elapsedSeconds != newValue { live.meetingClock.elapsedSeconds = newValue } }
    }

    var meetingLiveSegments: [MeetingSegment] {
        get { live.transcript.segments }
        set { if live.transcript.segments != newValue { live.transcript.segments = newValue } }
    }

    var activeMeetingNotes: String {
        get { live.notes.text }
        set { if live.notes.text != newValue { live.notes.text = newValue } }
    }

    var selectedMeetingNotes: String {
        get { live.savedNotes.text }
        set {
            guard live.savedNotes.text != newValue else { return }
            live.savedNotes.text = newValue
            // The rail's layout depends on whether there are notes, not on what they say.
            let hasNotes = newValue.contains { !$0.isWhitespace }
            if selectedMeetingHasNotes != hasNotes { selectedMeetingHasNotes = hasNotes }
        }
    }

    var ambientSnapshot: AmbientRecordingController.Snapshot {
        get { live.ambient.snapshot }
        set { if live.ambient.snapshot != newValue { live.ambient.snapshot = newValue } }
    }

    /// Live phase of the 5-second voice check inside `NearbyAmbientVoiceCheckSheet`.
    var nearbyAmbientQuickVoiceCheckState: NearbyAmbientQuickVoiceCheckState {
        get { live.voiceCheck.state }
        set { if live.voiceCheck.state != newValue { live.voiceCheck.state = newValue } }
    }

    /// Live AppKit window visibility/occlusion tracking (defaults to `true` for off-screen preview tests).
    var isMainWindowVisibleOnScreen: Bool {
        get { live.window.isOnScreen }
        set { if live.window.isOnScreen != newValue { live.window.isOnScreen = newValue } }
    }

    var isMainWindowKey: Bool {
        get { live.window.isKey }
        set { live.window.isKey = newValue }
    }

    /// True only while the main Yap window is visible on screen, unoccluded, and key.
    var isWindowAnimating: Bool { isMainWindowVisibleOnScreen && isMainWindowKey }

    var modelCacheStamp: Int {
        get { live.modelCache.stamp }
        set { live.modelCache.stamp = newValue }
    }
}

// MARK: - Leaf observers

/// Redraws only what is inside it when `model` changes.
struct ObservedLeaf<Model: ObservableObject, Content: View>: View {
    @ObservedObject var model: Model
    @ViewBuilder let content: (Model) -> Content

    init(_ model: Model, @ViewBuilder content: @escaping (Model) -> Content) {
        self.model = model
        self.content = content
    }

    var body: some View { content(model) }
}

/// The meeting clock as text, redrawn once a second on its own.
struct MeetingClockText: View {
    @ObservedObject var clock: MeetingClockModel
    var prefix = ""

    var body: some View { Text(prefix + MeetingFormatting.clock(clock.elapsedSeconds)) }
}

/// Passes on whether the window is on screen without the window's root view observing it.
struct WindowOnScreenEnvironment: ViewModifier {
    @ObservedObject var window: WindowPresenceModel

    func body(content: Content) -> some View { content.environment(\.yapWindowOnScreen, window.isOnScreen) }
}

/// Follows something that changes often but redraws its content only when what `select` makes of
/// it changes: which turn is being spoken rather than the 30 Hz playhead, whether Ambient is on
/// rather than every start and stop of speech.
struct ValueLeaf<Source, Value: Equatable, Content: View>: View {
    /// What was last drawn. Not observed: writing it must not redraw anything.
    private final class Drawn {
        private(set) var value: Value?
        func record(_ value: Value) { self.value = value }
    }

    let changes: Published<Source>.Publisher
    let current: () -> Source
    let select: (Source) -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var drawn = Drawn()
    @State private var redraw = 0

    var body: some View {
        let _ = redraw
        let value = select(current())
        let _ = drawn.record(value)
        content(value)
            .onReceive(changes) { next in
                // Sent just before the source changes; the redraw this asks for comes after.
                if select(next) != drawn.value { redraw &+= 1 }
            }
    }
}

extension ValueLeaf where Source == Double {
    init(
        playhead clock: MeetingAudioPlayer.PlayheadClock, select: @escaping (Double) -> Value,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.init(changes: clock.$currentTime, current: { clock.currentTime }, select: select, content: content)
    }
}

extension ValueLeaf where Source == AmbientRecordingController.Snapshot {
    init(
        ambient status: AmbientStatusModel, select: @escaping (AmbientRecordingController.Snapshot) -> Value,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.init(changes: status.$snapshot, current: { status.snapshot }, select: select, content: content)
    }
}

// MARK: - List hover

/// Which row of a list the pointer is over. Rows subscribe for themselves, so scrolling a list
/// under the pointer redraws the row entered and the row left, never the list.
final class ListHover {
    fileprivate let current = CurrentValueSubject<String?, Never>(nil)

    var hoveredID: String? { current.value }

    func set(_ id: String, _ inside: Bool) {
        if inside {
            if current.value != id { current.send(id) }
        } else if current.value == id {
            current.send(nil)
        }
    }
}

/// One row that knows whether it, or the row above it, is under the pointer.
struct HoverRow<Content: View>: View {
    private struct Flags: Equatable {
        var hovered = false
        var previousHovered = false
    }

    let hover: ListHover
    let id: String
    var previousID: String? = nil
    @ViewBuilder let content: (_ hovered: Bool, _ previousHovered: Bool) -> Content
    @State private var flags = Flags()

    var body: some View {
        content(flags.hovered, flags.previousHovered)
            .onReceive(hover.current) { current in
                let next = Flags(hovered: current == id, previousHovered: current != nil && current == previousID)
                if next != flags { flags = next }
            }
            .onDisappear { hover.set(id, false) }
    }
}

// MARK: - Daemon state file

/// Writes `state.json` off the main thread, in order. Writes asked for while one is under way
/// become a single write of the newest state.
final class DaemonStateWriter: @unchecked Sendable {
    static let shared = DaemonStateWriter(url: Paths.state)

    private let url: URL
    private let queue = DispatchQueue(label: "yap.daemon-state", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: DaemonState?
    private var closed = false

    init(url: URL) { self.url = url }

    func write(_ state: DaemonState) {
        let schedule: Bool = lock.withLock {
            guard !closed else { return false }
            defer { pending = state }
            return pending == nil
        }
        guard schedule else { return }
        queue.async { [self] in
            guard let next = lock.withLock({ () -> DaemonState? in
                defer { pending = nil }
                return closed ? nil : pending
            }) else { return }
            next.write(to: url)
        }
    }

    /// Yap is quitting: nothing more is written, and the file is gone when this returns.
    func removeForQuit() {
        lock.withLock {
            closed = true
            pending = nil
        }
        queue.sync { try? FileManager.default.removeItem(at: url) }
    }

    /// Waits for what was asked for so far. For tests.
    func flush() { queue.sync {} }
}
