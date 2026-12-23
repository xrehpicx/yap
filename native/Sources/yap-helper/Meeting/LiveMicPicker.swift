import CoreAudio
import SwiftUI

// The microphone on a live deck: which one is in use and how loud it is, and one click to move
// the recording to another. The recording goes on: the new microphone is opened into the same
// file, and the moment it takes is filled with silence.

/// A microphone as the picker lists it.
struct LiveMicInput: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    /// What the microphone is known by from one connection to the next. Never logged.
    let uid: String
    let name: String
    let kind: MicDevice.Kind

    var symbol: String {
        switch kind {
        case .builtIn: return "laptopcomputer"
        case .wired: return "cable.connector"
        case .bluetooth: return name.localizedCaseInsensitiveContains("airpods") ? "airpods" : "headphones"
        case .other: return "mic"
        }
    }

    var detail: String {
        switch kind {
        case .builtIn: return "Built-in"
        case .wired: return "Wired"
        case .bluetooth: return "Bluetooth"
        case .other: return "Other input"
        }
    }

    /// The inputs a person would call a microphone: not the devices that Yap and macOS build for
    /// themselves to record a call with, nor the Mac's own under a closed lid. The built-in one
    /// first, then the rest by name.
    static func list(
        _ snapshot: AmbientAudioRouter.HardwareSnapshot,
        uid: (AudioDeviceID) -> String? = LowLatencyAudioUnit.deviceUID(for:)
    ) -> [LiveMicInput] {
        snapshot.allInputs.compactMap { device -> LiveMicInput? in
            guard !device.name.hasPrefix("Yap Meeting Tap"), !device.name.hasPrefix("CADefaultDeviceAggregate"),
                  !(device.isBuiltIn && snapshot.isClamshellClosed),
                  let uid = uid(device.deviceID) else { return nil }
            let kind: MicDevice.Kind = device.isBluetooth ? .bluetooth
                : device.isBuiltIn ? .builtIn : device.isWiredExternal ? .wired : .other
            return LiveMicInput(id: device.deviceID, uid: uid, name: device.name, kind: kind)
        }
        .sorted { one, other in
            if (one.kind == .builtIn) != (other.kind == .builtIn) { return one.kind == .builtIn }
            return one.name.localizedStandardCompare(other.name) == .orderedAscending
        }
    }
}

/// What a recording's microphone is and which others there are, for the button on its deck. One
/// for the meeting being recorded, and one for Ambient.
final class LiveMicPickerModel: ObservableObject {
    struct State: Equatable, Sendable {
        var inputs: [LiveMicInput] = []
        /// The one in use, or the one that would be.
        var currentID: AudioDeviceID?
        /// The one the user picked; `nil` while Yap and the Mac's input setting decide.
        var pickedID: AudioDeviceID?

        var current: LiveMicInput? { inputs.first { $0.id == currentID } }
    }

    @Published private(set) var state = State()
    /// What the choice holds for, under the list.
    let note: String
    private let read: @Sendable () -> State
    private let select: (LiveMicInput?) -> Void
    private let queue = DispatchQueue(label: "yap.live-mic-picker", qos: .userInitiated)
    /// Touched on `queue` only. There while a deck is on screen: devices coming and going are
    /// heard of, and nothing is asked again and again.
    private var listeners: CallAudioListeners?
    private var watchers = 0

    /// - Parameters:
    ///   - read: asks CoreAudio, which can take its time. Not on the main thread.
    ///   - select: moves the recording. On the main thread; `nil` is Automatic.
    init(note: String, read: @escaping @Sendable () -> State, select: @escaping (LiveMicInput?) -> Void) {
        self.note = note
        self.read = read
        self.select = select
    }

    /// A deck is on screen. Balanced by `unwatch`. On the main thread, as is everything here.
    func watch() {
        watchers += 1
        guard watchers == 1 else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let listeners = CallAudioListeners(queue: self.queue) { [weak self] in self?.readNow() }
            listeners.follow(AmbientAudioRouter.watchedProperties(bluetoothInput: nil))
            self.listeners = listeners
            self.readNow()
        }
    }

    func unwatch() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        queue.async { [weak self] in
            self?.listeners?.follow([])
            self?.listeners = nil
        }
    }

    /// The recording has opened a microphone, or the user is looking.
    func refresh() {
        guard watchers > 0 else { return }
        queue.async { [weak self] in self?.readNow() }
    }

    func pick(_ input: LiveMicInput?) {
        guard input?.id != state.pickedID else { return }
        state.pickedID = input?.id
        select(input)
        refresh()
    }

    /// Fixed state for an off-screen render.
    func applyPreview(_ state: State) { self.state = state }

    private func readNow() {
        let next = read()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state != next else { return }
            self.state = next
        }
    }
}

// MARK: - The button

/// The microphone on a deck: its glyph, its name and its level. Opens the list.
struct DeckMicButton: View {
    enum Look: Equatable {
        /// Set into the chassis, with the name.
        case strip
        /// One of a deck's rows of what it hears, with the name.
        case row
        /// On black glass, or in a corner: the glyph and the level.
        case compact(ink: Color)
        /// A key of a folded deck.
        case rail
    }

    let deck: DeckTheme
    @ObservedObject var picker: LiveMicPickerModel
    /// Not observed here: ten readings a second redraw the bars, and not the deck.
    let feed: DeckLevelFeed
    var live = true
    var muted = false
    var look = Look.strip

    @State private var isOpen = false

    private var name: String { picker.state.current?.name ?? "Microphone" }
    private var symbol: String { muted ? "mic.slash.fill" : (picker.state.current?.symbol ?? "mic") }

    var body: some View {
        button
            .popover(isPresented: $isOpen, arrowEdge: .bottom) {
                LiveMicList(picker: picker, feed: feed, live: live, muted: muted)
            }
            .help("Microphone: \(name)\(muted ? ", muted" : ""). Click to use another.")
            .accessibilityLabel("Microphone")
            .accessibilityValue(muted ? "\(name), muted" : name)
            .onAppear { picker.watch() }
            .onDisappear { picker.unwatch() }
    }

    @ViewBuilder private var button: some View {
        switch look {
        case .rail:
            DeckRailKey(deck: deck, key: DeckKey(
                label: "Mic", spoken: "Microphone", symbol: muted ? "mic.slash.fill" : "mic",
                help: "Choose the microphone", lit: muted, action: open))
        case .strip, .row:
            Button(action: open) {
                HStack(spacing: 8) {
                    glyph(deck.engrave)
                    Text(name)
                        .font(.deckUI(11.5, .medium))
                        .foregroundStyle(deck.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    DeckMicLevel(feed: feed, live: live && !muted, ink: deck.ink)
                    chevron(deck.engrave)
                }
                .padding(.horizontal, look == .row ? 0 : 10)
                .frame(height: look == .row ? 16 : 28)
                .background { if look != .row { DeckInset(deck: deck, radius: 9) } }
                .contentShape(Rectangle())
            }
            .buttonStyle(DeckGlyphButtonStyle())
        case .compact(let ink):
            Button(action: open) {
                HStack(spacing: 6) {
                    glyph(ink)
                    DeckMicLevel(feed: feed, live: live && !muted, ink: ink)
                    chevron(ink)
                }
                .frame(height: 22)
                .contentShape(Rectangle().inset(by: -4))
            }
            .buttonStyle(DeckGlyphButtonStyle())
        }
    }

    private func open() {
        picker.refresh()
        isOpen.toggle()
    }

    private func glyph(_ ink: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(muted ? DeckLamp.amber : ink)
            .frame(width: 16)
    }

    private func chevron(_ ink: Color) -> some View {
        Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(ink.opacity(0.8))
    }
}

/// A few lamps of the level right now.
private struct DeckMicLevel: View {
    @ObservedObject var feed: DeckLevelFeed
    let live: Bool
    let ink: Color

    var body: some View {
        let lit = DeckLevelMath.litSegments(live ? feed.level : 0, of: 6)
        HStack(spacing: 2) {
            ForEach(0..<6, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(ink.opacity(i < lit ? 0.9 : 0.18))
                    .frame(width: 3, height: 9)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - The list

/// The microphones this Mac has, the one in use with its level, and Automatic.
struct LiveMicList: View {
    @ObservedObject var picker: LiveMicPickerModel
    @ObservedObject var feed: DeckLevelFeed
    var live = true
    var muted = false

    private var state: LiveMicPickerModel.State { picker.state }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text(state.current?.name ?? "No microphone")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if muted {
                    Label("Muted. Nothing you say is recorded.", systemImage: "mic.slash.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                } else {
                    level
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 13)
            .padding(.bottom, 11)
            Divider()
            VStack(spacing: 1) {
                row("Automatic", "Yap chooses, from the Mac’s input", "wand.and.stars", picked: state.pickedID == nil) {
                    picker.pick(nil)
                }
                ForEach(state.inputs) { input in
                    row(
                        input.name, input.id == state.currentID ? "\(input.detail) · In use" : input.detail, input.symbol,
                        picked: input.id == state.pickedID
                    ) { picker.pick(input) }
                }
            }
            .padding(6)
            Divider()
            Text(note)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .frame(width: 290)
    }

    /// AirPods play in call quality for as long as their microphone is open.
    private var note: String {
        let isHeadset = state.inputs.first { $0.id == state.pickedID }?.kind == .bluetooth
        return isHeadset
            ? "\(picker.note) While this microphone is on, its headphones play in call quality."
            : picker.note
    }

    private var level: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(Palette.accent)
                    .frame(width: live ? max(4, geo.size.width * CGFloat(min(1, max(0, feed.level)))) : 0)
            }
        }
        .frame(height: 5)
        .animation(.linear(duration: 0.1), value: feed.level)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Input level")
        .accessibilityValue(live ? "\(Int(feed.level * 100)) percent" : "Paused")
    }

    private func row(
        _ title: String, _ detail: String, _ symbol: String, picked: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5)).lineLimit(1)
                    Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if picked {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuietButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}
