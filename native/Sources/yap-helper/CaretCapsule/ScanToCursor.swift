import AppKit
import SwiftUI

// MARK: - Scan to Cursor: text from the camera, into the field that had the keyboard

final class ScanToCursorModel: ObservableObject {
    enum Destination: Equatable {
        case field(String)
        /// Ambient, or the meeting being recorded: a text file at this moment.
        case live(String)
        case clipboard

        var label: String {
            switch self {
            case .field(let label), .live(let label): return label
            case .clipboard: return "Clipboard"
            }
        }

        var symbol: String {
            switch self {
            case .field: return "character.cursor.ibeam"
            case .live: return "waveform"
            case .clipboard: return "doc.on.clipboard"
            }
        }

        var verb: String {
            switch self {
            case .field: return "Insert"
            case .live: return "Attach"
            case .clipboard: return "Copy"
            }
        }
    }

    enum Mark: Equatable {
        case inserted, attached, copied

        var symbol: String { self == .copied ? "doc.on.clipboard.fill" : "checkmark" }
        var label: String {
            switch self {
            case .inserted: return "Inserted"
            case .attached: return "Attached"
            case .copied: return "Copied"
            }
        }
    }

    struct Line: Identifiable, Equatable {
        /// The text and which of its repeats this is, so a line keeps its place between frames.
        let id: String
        let text: String
    }

    @Published var destination = Destination.clipboard
    @Published private(set) var lines: [Line] = []
    /// What happened to a line just now, by its id.
    @Published var marks: [String: Mark] = [:]
    /// Why the last line was not inserted.
    @Published var notice: String?
    /// The pointer is over the lines: they hold still, so a click lands on the one it was meant for.
    var isPointing = false
    private var emptyFrames = 0

    /// Takes what one frame says. A blurred frame or two does not clear what was read before.
    func read(_ texts: [String]) {
        guard !isPointing else { return }
        guard !texts.isEmpty else {
            emptyFrames += 1
            if emptyFrames >= 3, !lines.isEmpty { lines = [] }
            return
        }
        emptyFrames = 0
        var seen: [String: Int] = [:]
        let next = texts.map { text -> Line in
            seen[text, default: 0] += 1
            return Line(id: "\(seen[text]!)·\(text)", text: text)
        }
        if next != lines { lines = next }
    }

    /// The camera that read the lines is closed or gone.
    func clearLines() {
        lines = []
        // The lines the pointer was over are not there to say that it left.
        isPointing = false
        emptyFrames = 0
    }

    func reset() {
        clearLines()
        marks = [:]
        notice = nil
    }
}

/// Never takes the keyboard, so the cursor stays where the text is to go.
final class ScanToCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns the scan panel. Its camera runs only while the panel is open, and no frame is kept.
final class ScanToCursorController {
    static let panelSize = NSSize(width: 400, height: 560)

    let model = ScanToCursorModel()
    /// Made when the panel is first opened.
    private(set) lazy var camera: QuickCaptureCamera = QuickCaptureCamera(
        system: cameraSystem,
        frames: CameraFrameTap(
            every: 0.5, read: { try? ScanText.recognize($0) },
            deliver: { [weak model] in model?.read($0) }, onRenew: { [weak model] in model?.clearLines() }))
    private let cameraSystem: QuickCaptureCameraSystem
    private let paster: CaretPaster
    /// What follows an inserted line: a space, for those who have one after dictation.
    private let trailing: () -> String
    private let copy: (String) -> Void
    private var target: RetainedCaretTarget?
    private var attach: ((String) -> Void)?
    private var panel: ScanToCursorPanel?
    /// Counts openings and closings, so an answer about an earlier one is dropped.
    private var turn: UInt64 = 0
    /// The field is being remembered, and the panel opens next.
    private var isOpening = false
    private var isPasting = false

    init(
        paster: CaretPaster = CaretPaster(),
        cameraSystem: QuickCaptureCameraSystem = QuickCaptureCameraSystem(),
        trailing: @escaping () -> String = { "" },
        copy: @escaping (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    ) {
        self.paster = paster
        self.trailing = trailing
        self.copy = copy
        self.cameraSystem = cameraSystem
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    /// Open, or about to be.
    var isActive: Bool { isVisible || isOpening }

    /// The field that has the keyboard now.
    func currentTarget(done: @escaping (RetainedCaretTarget?) -> Void) {
        paster.capture { done(try? $0.get()) }
    }

    /// Remembers the field that has the keyboard, or `fallback` when none has, and then opens the
    /// panel. `live` is where a line goes when there is no field: its name, and what attaches it.
    func open(fallback: RetainedCaretTarget?, live: (label: String, attach: (String) -> Void)?) {
        turn &+= 1
        isOpening = true
        currentTarget { [weak self, turn] target in
            guard let self, turn == self.turn else { return }
            self.isOpening = false
            self.show(target: target ?? fallback, live: live)
        }
    }

    private func show(target: RetainedCaretTarget?, live: (label: String, attach: (String) -> Void)?) {
        aim(at: target, live: live)
        let panel = ensurePanel()
        position(panel)
        panel.orderFrontRegardless()
        camera.start()
    }

    func aim(at target: RetainedCaretTarget?, live: (label: String, attach: (String) -> Void)?) {
        model.reset()
        self.target = target
        attach = live?.attach
        model.destination = target.map { .field($0.label) } ?? live.map { .live($0.label) } ?? .clipboard
    }

    func hide() {
        turn &+= 1
        isOpening = false
        if let panel {
            panel.orderOut(nil)
            camera.stop()
        }
        target = nil
        attach = nil
        model.reset()
    }

    /// A line was clicked. The field is looked at again first; if it is not the one that was
    /// remembered, nothing is typed and the line is copied, unless the user has just copied something.
    func pick(_ line: ScanToCursorModel.Line) {
        guard let target else {
            if let attach {
                attach(line.text)
                say(.attached, of: line)
            } else {
                copy(line.text)
                say(.copied, of: line)
            }
            return
        }
        // One at a time: a second click of a double-click is not another line.
        guard !isPasting else { return }
        isPasting = true
        paster.paste(line.text + trailing(), into: target, exactSelection: false) { [weak self, copy, turn] refusal in
            // What was asked for is not lost, also when the panel was closed meanwhile.
            if let refusal, refusal.allowsCopy { copy(line.text) }
            guard let self else { return }
            self.isPasting = false
            guard turn == self.turn else { return }
            switch refusal {
            case nil: self.say(.inserted, of: line)
            case let refusal? where refusal.allowsCopy:
                self.say(.copied, of: line, notice: "\(refusal.reason). Copied instead.")
            case let refusal?: self.say(nil, of: line, notice: refusal.reason)
            }
        }
    }

    private func say(_ mark: ScanToCursorModel.Mark?, of line: ScanToCursorModel.Line, notice: String? = nil) {
        model.marks[line.id] = mark
        model.notice = notice
        if let said = notice ?? mark?.label { HUD.announceAccessibility(said) }
        guard let mark else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak model] in
            if model?.marks[line.id] == mark { model?.marks[line.id] = nil }
        }
    }

    func ensurePanel() -> ScanToCursorPanel {
        if let panel { return panel }
        let root = ScanToCursorView(
            model: model, camera: camera, onPick: { [weak self] in self?.pick($0) }, onClose: { [weak self] in self?.hide() })
        let panel = ScanToCursorPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.isReleasedWhenClosed = false
        panel.contentView = FirstClickHostingView(rootView: root)
        FloatingOverlaySpaces.shared.adopt(panel, as: .card)
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame else { return }
        let height = min(Self.panelSize.height, visible.height - 24)
        panel.setFrame(
            NSRect(
                x: round(visible.maxX - Self.panelSize.width - 28), y: round(max(visible.minY + 12, visible.maxY - height - 44)),
                width: Self.panelSize.width, height: height),
            display: true)
    }
}

// MARK: - View

struct ScanToCursorView: View {
    @ObservedObject var model: ScanToCursorModel
    @ObservedObject var camera: QuickCaptureCamera
    let onPick: (ScanToCursorModel.Line) -> Void
    let onClose: () -> Void
    /// A still to draw in the viewfinder for an off-screen render, in place of the camera.
    var previewFrame: NSImage? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var hovered: String?

    private var deck: DeckTheme { scheme == .dark ? .teDark : .alabasterLight }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            DeckSeam(deck: deck).allowsHitTesting(false)
            VStack(spacing: 12) {
                destination
                viewfinder.frame(height: 210)
                lines
            }
            .padding(14)
            .background(deck.chassis.allowsHitTesting(false))
        }
        .frame(width: ScanToCursorController.panelSize.width)
        .frame(maxHeight: .infinity)
        .background { WindowDragArea() }
        .background(scheme == .dark ? Color(deckHex: 0x24272A) : Color(deckHex: 0xEDEDEB))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(deck.dark ? Color.white.opacity(0.14) : Color.black.opacity(0.16), lineWidth: 0.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Scan to Cursor")
    }

    private var titleBar: some View {
        ZStack {
            HStack {
                Button(action: onClose) {
                    Circle()
                        .fill(deck.ink.opacity(0.16))
                        .frame(width: 13, height: 13)
                        .overlay(Image(systemName: "xmark").font(.system(size: 6.5, weight: .heavy)).foregroundStyle(deck.ink2))
                        .contentShape(Rectangle().inset(by: -5))
                }
                .buttonStyle(DeckGlyphButtonStyle())
                .help("Close (Esc)")
                .accessibilityLabel("Close")
                Spacer()
            }
            .padding(.horizontal, 13)
            Text("Scan to Cursor").font(.deckUI(12.5, .semibold)).foregroundStyle(deck.ink)
                .allowsHitTesting(false)
        }
        .frame(height: 36)
    }

    /// Where a clicked line goes.
    private var destination: some View {
        HStack(spacing: 6) {
            Image(systemName: model.destination.symbol).font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(DeckLamp.orange)
            Text(model.destination.label).font(.deckUI(12, .medium)).foregroundStyle(deck.ink)
                .lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 11)
        .frame(height: 24)
        .background(Capsule().fill(deck.ink.opacity(0.07)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Text goes to \(model.destination.label)")
    }

    private var viewfinder: some View {
        DeckOLED(radius: 12) {
            ZStack {
                if let previewFrame {
                    Color.clear
                        .overlay(Image(nsImage: previewFrame).resizable().aspectRatio(contentMode: .fill))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(3)
                } else if camera.availability == .live {
                    QuickCapturePreviewView(session: camera.session, readsText: true)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(3)
                }
                WindowDragArea()
                if previewFrame == nil, camera.availability != .live {
                    QuickCaptureCameraNotice(availability: camera.availability)
                }
                QuickCaptureCameraMenu(camera: camera, previewName: previewFrame == nil ? nil : "iPhone Camera")
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.deckUI(11)).foregroundStyle(deck.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
                    .allowsHitTesting(false)
            }
            if model.lines.isEmpty {
                Text("Point the camera at some text")
                    .font(.deckUI(12)).foregroundStyle(deck.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            } else {
                ScrollView {
                    VStack(spacing: 4) { ForEach(model.lines) { row($0) } }
                }
                .onHover { model.isPointing = $0 }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ line: ScanToCursorModel.Line) -> some View {
        let mark = model.marks[line.id]
        let hot = hovered == line.id
        return Button { onPick(line) } label: {
            HStack(spacing: 8) {
                Text(line.text).font(.deckUI(12.5)).foregroundStyle(deck.ink)
                    .multilineTextAlignment(.leading).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let mark {
                    Label(mark.label, systemImage: mark.symbol).font(.deckUI(11, .semibold))
                        .foregroundStyle(mark == .copied ? deck.ink2 : DeckLamp.orange).fixedSize()
                } else if hot {
                    Text(model.destination.verb).font(.deckUI(11, .semibold)).foregroundStyle(deck.ink2).fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(deck.card))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(hot ? DeckLamp.orange.opacity(0.7) : deck.cardStroke, lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = line.id } else if hovered == line.id { hovered = nil }
        }
        .animation(.easeOut(duration: 0.15), value: mark)
        .accessibilityLabel("\(model.destination.verb) \(line.text)")
    }
}
